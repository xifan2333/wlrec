#!/usr/bin/env node
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { spawn } from "node:child_process";
import { normalizeProject } from "./eval.mjs";

const STUDIO_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(STUDIO_DIR, "..");
const SHADER_PATH = path.join(REPO_ROOT, "shaders", "compose.frag");
const LOCAL_RENDERER = path.join(REPO_ROOT, "renderer", "zig-out", "bin", "wlrec-render");

const STATIC_ROUTES = new Map([
  ["/", { file: path.join(STUDIO_DIR, "index.html"), type: "text/html; charset=utf-8" }],
  ["/index.html", { file: path.join(STUDIO_DIR, "index.html"), type: "text/html; charset=utf-8" }],
  ["/style.css", { file: path.join(STUDIO_DIR, "style.css"), type: "text/css; charset=utf-8" }],
  ["/app.js", { file: path.join(STUDIO_DIR, "app.js"), type: "text/javascript; charset=utf-8" }],
  ["/eval.mjs", { file: path.join(STUDIO_DIR, "eval.mjs"), type: "text/javascript; charset=utf-8" }],
  ["/shaders/compose.frag", { file: SHADER_PATH, type: "text/plain; charset=utf-8" }],
]);

function mediaMime(filePath) {
  const ext = path.extname(filePath).toLowerCase();
  if (ext === ".mp4") return "video/mp4";
  if (ext === ".mkv") return "video/x-matroska";
  if (ext === ".webm") return "video/webm";
  if (ext === ".jsonl") return "application/x-ndjson; charset=utf-8";
  return "application/octet-stream";
}

function sendJson(res, status, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Content-Length": Buffer.byteLength(body),
    "Cache-Control": "no-store",
  });
  res.end(body);
}

async function readBodyJson(req, maxBytes = 2 * 1024 * 1024) {
  const chunks = [];
  let total = 0;
  for await (const chunk of req) {
    total += chunk.length;
    if (total > maxBytes) throw new Error("Request body too large");
    chunks.push(chunk);
  }
  const raw = Buffer.concat(chunks).toString("utf8");
  return raw ? JSON.parse(raw) : {};
}

function serveMediaWithRange(req, res, filePath) {
  if (!filePath || !fs.existsSync(filePath)) {
    res.writeHead(404);
    res.end("Not found");
    return;
  }
  const stat = fs.statSync(filePath);
  const size = stat.size;
  const mime = mediaMime(filePath);
  const range = req.headers.range;

  if (!range) {
    res.writeHead(200, {
      "Content-Type": mime,
      "Content-Length": size,
      "Accept-Ranges": "bytes",
      "Cache-Control": "no-store",
    });
    fs.createReadStream(filePath).pipe(res);
    return;
  }

  const m = /^bytes=(\d*)-(\d*)$/.exec(range);
  if (!m) {
    res.writeHead(416, { "Content-Range": `bytes */${size}` });
    res.end();
    return;
  }
  const start = m[1] ? parseInt(m[1], 10) : 0;
  const end = m[2] ? Math.min(parseInt(m[2], 10), size - 1) : size - 1;
  if (start > end || start >= size) {
    res.writeHead(416, { "Content-Range": `bytes */${size}` });
    res.end();
    return;
  }
  res.writeHead(206, {
    "Content-Type": mime,
    "Content-Length": end - start + 1,
    "Content-Range": `bytes ${start}-${end}/${size}`,
    "Accept-Ranges": "bytes",
    "Cache-Control": "no-store",
  });
  fs.createReadStream(filePath, { start, end }).pipe(res);
}

function validateIntervals(proj) {
  for (const cl of proj.clips) {
    if (!(cl.end_ms > cl.start_ms && cl.start_ms >= 0)) {
      throw new Error("Each clip must satisfy 0 <= start_ms < end_ms");
    }
  }
  for (const z of proj.zooms) {
    if (!(z.end_ms > z.start_ms && z.start_ms >= 0 && z.scale >= 1 && z.scale <= 6)) {
      throw new Error("Each zoom must satisfy 0 <= start_ms < end_ms and 1 <= scale <= 6");
    }
  }
}

function resolveRendererBin() {
  return fs.existsSync(LOCAL_RENDERER) ? LOCAL_RENDERER : "wlrec-render";
}

function runRenderer(bin, projectPath, outputPath, encoder, qp) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const args = [projectPath, "-o", outputPath, "--encoder", encoder, "--qp", String(qp)];
    const child = spawn(bin, args, { stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (d) => {
      stdout += d.toString();
    });
    child.stderr.on("data", (d) => {
      stderr += d.toString();
    });
    child.on("error", (err) => {
      resolve({ ok: false, code: -1, stdout, stderr: err.message, elapsedMs: Date.now() - t0 });
    });
    child.on("close", (code) => {
      resolve({ ok: code === 0, code, stdout: stdout.trim(), stderr: stderr.trim(), elapsedMs: Date.now() - t0 });
    });
  });
}

function parseCli(argv) {
  let projectArg = null;
  let port = 4173;
  for (let i = 2; i < argv.length; i++) {
    const a = argv[i];
    if (a === "-h" || a === "--help") {
      console.log("Usage: node studio/server.mjs <project.json> [--port 4173]");
      process.exit(0);
    } else if (a === "--port" && argv[i + 1]) {
      port = parseInt(argv[++i], 10);
    } else if (!a.startsWith("-") && !projectArg) {
      projectArg = a;
    } else {
      console.error(`Unknown argument: ${a}`);
      process.exit(2);
    }
  }
  if (!projectArg) {
    console.error("Usage: node studio/server.mjs <project.json> [--port 4173]");
    process.exit(2);
  }
  return { projectPath: path.resolve(projectArg), port };
}

export function createStudioServer(projectPath) {
  const projectDir = path.dirname(projectPath);
  let activeProject = normalizeProject(JSON.parse(fs.readFileSync(projectPath, "utf8")));
  let exporting = false;

  const resolveSource = (rel) => {
    if (!rel) return null;
    return path.isAbsolute(rel) ? rel : path.resolve(projectDir, rel);
  };

  const saveProjectAtomic = (nextRaw) => {
    const normalized = normalizeProject(nextRaw);
    validateIntervals(normalized);
    const tmpPath = `${projectPath}.tmp.${process.pid}`;
    fs.writeFileSync(tmpPath, `${JSON.stringify(normalized, null, 2)}\n`, "utf8");
    fs.renameSync(tmpPath, projectPath);
    activeProject = normalized;
    return normalized;
  };

  return http.createServer(async (req, res) => {
    const url = new URL(req.url || "/", "http://127.0.0.1");
    const pathname = url.pathname;

    try {
      if (req.method === "GET" && STATIC_ROUTES.has(pathname)) {
        const entry = STATIC_ROUTES.get(pathname);
        const data = fs.readFileSync(entry.file);
        res.writeHead(200, {
          "Content-Type": entry.type,
          "Content-Length": data.length,
          "Cache-Control": "no-store",
        });
        res.end(data);
        return;
      }

      if (req.method === "GET" && pathname === "/media/screen") {
        serveMediaWithRange(req, res, resolveSource(activeProject.sources.screen));
        return;
      }
      if (req.method === "GET" && pathname === "/media/camera") {
        serveMediaWithRange(req, res, resolveSource(activeProject.sources.camera));
        return;
      }
      if (req.method === "GET" && pathname === "/media/track") {
        const tp = resolveSource(activeProject.sources.track);
        if (!tp || !fs.existsSync(tp)) {
          res.writeHead(204);
          res.end();
          return;
        }
        const data = fs.readFileSync(tp);
        res.writeHead(200, { "Content-Type": "application/x-ndjson; charset=utf-8", "Content-Length": data.length });
        res.end(data);
        return;
      }

      if (req.method === "GET" && pathname === "/api/project") {
        sendJson(res, 200, {
          project: activeProject,
          projectPath,
          rendererBin: resolveRendererBin(),
        });
        return;
      }

      if (req.method === "PUT" && pathname === "/api/project") {
        const body = await readBodyJson(req);
        const saved = saveProjectAtomic(body);
        sendJson(res, 200, { ok: true, project: saved });
        return;
      }

      if (req.method === "POST" && pathname === "/api/export") {
        if (exporting) {
          sendJson(res, 409, { ok: false, error: "An export is already in progress" });
          return;
        }
        const body = await readBodyJson(req);
        if (body.project) saveProjectAtomic(body.project);
        const encoder = ["auto", "vaapi", "libx264"].includes(body.encoder) ? body.encoder : "auto";
        const qp = Number.isInteger(body.qp) && body.qp >= 0 && body.qp <= 51 ? body.qp : 23;
        const rawOut = typeof body.output === "string" && body.output.trim() ? body.output.trim() : "export.mp4";
        const outputPath = path.isAbsolute(rawOut) ? rawOut : path.resolve(projectDir, rawOut);

        exporting = true;
        try {
          const result = await runRenderer(resolveRendererBin(), projectPath, outputPath, encoder, qp);
          sendJson(res, result.ok ? 200 : 500, { ...result, outputPath });
        } finally {
          exporting = false;
        }
        return;
      }

      res.writeHead(404);
      res.end("Not found");
    } catch (err) {
      sendJson(res, 400, { ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const { projectPath, port } = parseCli(process.argv);
  const server = createStudioServer(projectPath);
  server.listen(port, "127.0.0.1", () => {
    const addr = server.address();
    console.log(`wlrec studio serving ${projectPath}`);
    console.log(`http://127.0.0.1:${addr.port}`);
  });
}
