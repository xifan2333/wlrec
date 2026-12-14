#!/usr/bin/env node
import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import { pipeline } from "node:stream";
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

function isAllowedLocalHost(hostHeader) {
  if (!hostHeader) return false;
  return /^(127\.0\.0\.1|localhost)(:\d+)?$/.test(hostHeader);
}

function validateMutationHeaders(req) {
  if (!isAllowedLocalHost(req.headers.host)) throw new Error("Forbidden Host");
  const origin = req.headers.origin;
  if (origin && !/^https?:\/\/(127\.0\.0\.1|localhost)(:\d+)?$/.test(origin)) {
    throw new Error("Forbidden Origin");
  }
  const ct = String(req.headers["content-type"] || "").toLowerCase();
  if (!ct.startsWith("application/json")) throw new Error("Content-Type must be application/json");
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

function streamFileToRes(filePath, opts, res) {
  const rs = fs.createReadStream(filePath, opts);
  pipeline(rs, res, (err) => {
    if (err && err.code !== "ERR_STREAM_PREMATURE_CLOSE") {
      console.error(`media stream error (${filePath}): ${err.message}`);
    }
  });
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
    streamFileToRes(filePath, undefined, res);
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
  streamFileToRes(filePath, { start, end }, res);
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

function resolveConfinedOutput(projectDir, rawOut) {
  const name = typeof rawOut === "string" && rawOut.trim() ? rawOut.trim() : "export.mp4";
  if (path.isAbsolute(name)) throw new Error("Export output must be a relative filename inside the project directory");
  const resolved = path.resolve(projectDir, name);
  const rel = path.relative(projectDir, resolved);
  if (rel.startsWith("..") || path.isAbsolute(rel)) {
    throw new Error("Export output escapes project directory");
  }
  if (!/\.(mp4|mkv)$/i.test(resolved)) {
    throw new Error("Export output must end with .mp4 or .mkv");
  }
  return resolved;
}

function resolveRendererBin() {
  return fs.existsSync(LOCAL_RENDERER) ? LOCAL_RENDERER : "wlrec-render";
}

function streamRendererNdjson(res, bin, projectPath, outputPath, encoder, qp) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    res.writeHead(200, {
      "Content-Type": "application/x-ndjson; charset=utf-8",
      "Cache-Control": "no-store",
      "X-Accel-Buffering": "no",
    });

    const emit = (obj) => {
      if (!res.writableEnded) res.write(`${JSON.stringify(obj)}\n`);
    };

    const args = [projectPath, "-o", outputPath, "--encoder", encoder, "--qp", String(qp)];
    emit({ type: "start", outputPath, encoder, qp });
    const child = spawn(bin, args, { stdio: ["ignore", "pipe", "pipe"] });

    let capturedBytes = 0;
    const maxLogBytes = 256 * 1024;
    const forward = (streamName) => (chunk) => {
      if (capturedBytes >= maxLogBytes) return;
      const text = chunk.toString("utf8");
      capturedBytes += chunk.length;
      for (const line of text.split(/\r?\n/)) {
        if (line.trim()) emit({ type: "log", stream: streamName, line });
      }
    };

    child.stdout.on("data", forward("stdout"));
    child.stderr.on("data", forward("stderr"));

    child.on("error", (err) => {
      emit({ type: "done", ok: false, code: -1, error: err.message, outputPath, elapsedMs: Date.now() - t0 });
      res.end();
      resolve();
    });
    child.on("close", (code) => {
      emit({ type: "done", ok: code === 0, code, outputPath, elapsedMs: Date.now() - t0 });
      res.end();
      resolve();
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
  const initialProject = normalizeProject(JSON.parse(fs.readFileSync(projectPath, "utf8")));
  // Keep sources server-immutable over HTTP to prevent arbitrary local file reads via /media/*.
  const pinnedSources = Object.freeze({ ...initialProject.sources });
  let activeProject = initialProject;
  let exporting = false;

  const resolveSource = (rel) => {
    if (!rel) return null;
    return path.isAbsolute(rel) ? rel : path.resolve(projectDir, rel);
  };

  const saveProjectAtomic = (nextRaw) => {
    const normalized = normalizeProject({ ...nextRaw, sources: { ...pinnedSources } });
    validateIntervals(normalized);
    const tmpPath = `${projectPath}.tmp.${process.pid}`;
    fs.writeFileSync(tmpPath, `${JSON.stringify(normalized, null, 2)}\n`, "utf8");
    fs.renameSync(tmpPath, projectPath);
    activeProject = normalized;
    return normalized;
  };

  return http.createServer(async (req, res) => {
    if (!isAllowedLocalHost(req.headers.host)) {
      sendJson(res, 403, { ok: false, error: "Forbidden Host" });
      return;
    }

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
        serveMediaWithRange(req, res, resolveSource(pinnedSources.screen));
        return;
      }
      if (req.method === "GET" && pathname === "/media/camera") {
        serveMediaWithRange(req, res, resolveSource(pinnedSources.camera));
        return;
      }
      if (req.method === "GET" && pathname === "/media/track") {
        const tp = resolveSource(pinnedSources.track);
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
        validateMutationHeaders(req);
        const body = await readBodyJson(req);
        const saved = saveProjectAtomic(body);
        sendJson(res, 200, { ok: true, project: saved });
        return;
      }

      if (req.method === "POST" && pathname === "/api/export") {
        validateMutationHeaders(req);
        if (exporting) {
          sendJson(res, 409, { ok: false, error: "An export is already in progress" });
          return;
        }
        const body = await readBodyJson(req);
        if (body.project) saveProjectAtomic(body.project);
        const encoder = ["auto", "vaapi", "libx264"].includes(body.encoder) ? body.encoder : "auto";
        const qp = Number.isInteger(body.qp) && body.qp >= 0 && body.qp <= 51 ? body.qp : 23;
        const outputPath = resolveConfinedOutput(projectDir, body.output);

        exporting = true;
        try {
          await streamRendererNdjson(res, resolveRendererBin(), projectPath, outputPath, encoder, qp);
        } finally {
          exporting = false;
        }
        return;
      }

      res.writeHead(404);
      res.end("Not found");
    } catch (err) {
      if (!res.headersSent) {
        sendJson(res, 400, { ok: false, error: err instanceof Error ? err.message : String(err) });
      } else {
        res.end();
      }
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
