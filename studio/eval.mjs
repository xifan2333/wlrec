// Pure deterministic evaluator for `wlrec.project/v1` (docs/PROJECT_FORMAT.md §3).
// Shared between the browser WebGL2 preview (`studio/app.js`) and Node.js tests.

export const SCHEMA_VERSION = "wlrec.project/v1";

export const DEFAULT_STYLE = Object.freeze({
  bg_top: "#1e293b",
  bg_bottom: "#0f172a",
  padding: 0.06,
  radius: 18,
  shadow: 0.85,
});

export const DEFAULT_CAMERA = Object.freeze({
  enabled: true,
  corner: "bottom-right",
  size: 0.2,
  radius: 20,
  margin: 0.035,
});

export const DEFAULT_CURSOR = Object.freeze({
  enabled: true,
  size: 10,
  smooth_ms: 60,
});

export function clamp(v, lo, hi) {
  return Math.min(Math.max(v, lo), hi);
}

export function parseHexColor(hex) {
  if (typeof hex !== "string" || !/^#[0-9a-fA-F]{6}$/.test(hex)) {
    return [0.118, 0.161, 0.231];
  }
  return [
    parseInt(hex.slice(1, 3), 16) / 255,
    parseInt(hex.slice(3, 5), 16) / 255,
    parseInt(hex.slice(5, 7), 16) / 255,
  ];
}

export function normalizeProject(raw) {
  if (!raw || typeof raw !== "object") throw new Error("Project must be an object");
  if (raw.version !== SCHEMA_VERSION) throw new Error(`Unsupported version: ${raw.version}`);
  if (!raw.output || !raw.sources || !raw.sources.screen) {
    throw new Error("Project requires output and sources.screen");
  }
  return {
    version: SCHEMA_VERSION,
    output: {
      width: Number(raw.output.width) || 1920,
      height: Number(raw.output.height) || 1080,
      fps: Number(raw.output.fps) || 60,
    },
    sources: {
      screen: String(raw.sources.screen),
      camera: raw.sources.camera ? String(raw.sources.camera) : null,
      track: raw.sources.track ? String(raw.sources.track) : null,
    },
    style: { ...DEFAULT_STYLE, ...(raw.style || {}) },
    clips: Array.isArray(raw.clips)
      ? raw.clips.map((c) => ({ start_ms: Number(c.start_ms), end_ms: Number(c.end_ms) }))
      : [],
    zooms: Array.isArray(raw.zooms)
      ? raw.zooms.map((z) => ({
          start_ms: Number(z.start_ms),
          end_ms: Number(z.end_ms),
          scale: Number(z.scale),
          x: z.x === null || z.x === undefined ? null : Number(z.x),
          y: z.y === null || z.y === undefined ? null : Number(z.y),
          transition_ms: z.transition_ms === undefined ? 320 : Number(z.transition_ms),
        }))
      : [],
    camera: { ...DEFAULT_CAMERA, ...(raw.camera || {}) },
    cursor: { ...DEFAULT_CURSOR, ...(raw.cursor || {}) },
  };
}

export function parseTrackJsonl(text) {
  const events = [];
  if (!text) return events;
  for (const rawLine of text.split("\n")) {
    const line = rawLine.trim();
    if (!line) continue;
    let obj;
    try {
      obj = JSON.parse(line);
    } catch {
      continue;
    }
    if (typeof obj.t_ms !== "number") continue;
    if (obj.kind === "enter" || obj.kind === "leave") {
      events.push({ kind: obj.kind, t_ms: obj.t_ms, x: 0, y: 0 });
    } else if (obj.kind === "move" && typeof obj.x === "number" && typeof obj.y === "number") {
      events.push({ kind: "move", t_ms: obj.t_ms, x: obj.x, y: obj.y });
    }
  }
  return events;
}

export function totalOutputDurationMs(clips, sourceDurationMs) {
  if (!clips || clips.length === 0) return Math.max(0, sourceDurationMs || 0);
  let total = 0;
  for (const cl of clips) {
    if (cl.end_ms > cl.start_ms) total += cl.end_ms - cl.start_ms;
  }
  return total;
}

export function mapOutputToSourceMs(clips, sourceDurationMs, tOutMs) {
  if (tOutMs < 0) return null;
  if (!clips || clips.length === 0) {
    if (sourceDurationMs <= 0 || tOutMs > sourceDurationMs + 0.001) return null;
    return Math.min(tOutMs, sourceDurationMs);
  }
  let acc = 0;
  for (const cl of clips) {
    const len = cl.end_ms - cl.start_ms;
    if (len <= 0) continue;
    if (tOutMs < acc + len) return cl.start_ms + (tOutMs - acc);
    acc += len;
  }
  if (acc > 0 && tOutMs <= acc + 0.001) return clips[clips.length - 1].end_ms;
  return null;
}

export function computeScreenRect(outW, outH, srcW, srcH, padding) {
  if (!outW || !outH || !srcW || !srcH) return [0, 0, 0, 0];
  const availW = outW * Math.max(0, 1 - 2 * padding);
  const availH = outH * Math.max(0, 1 - 2 * padding);
  const fit = Math.min(availW / srcW, availH / srcH);
  const cardW = srcW * fit;
  const cardH = srcH * fit;
  return [(outW - cardW) * 0.5 / outW, (outH - cardH) * 0.5 / outH, cardW / outW, cardH / outH];
}

export function computeCamRect(outW, outH, camW, camH, spec) {
  if (!spec || !spec.enabled || !outW || !outH || !camW || !camH) return [0, 0, 0, 0];
  const pipW = outW * spec.size;
  const pipH = pipW * (camH / camW);
  const inset = Math.min(outW, outH) * spec.margin;
  const isLeft = spec.corner === "top-left" || spec.corner === "bottom-left";
  const isTop = spec.corner === "top-left" || spec.corner === "top-right";
  const xPx = isLeft ? inset : Math.max(0, outW - inset - pipW);
  const yPx = isTop ? inset : Math.max(0, outH - inset - pipH);
  return [xPx / outW, yPx / outH, pipW / outW, pipH / outH];
}

function smoothStep(pos, target, dtMs, smoothMs) {
  if (smoothMs <= 0 || dtMs <= 0) return target;
  const alpha = 1 - Math.exp(-dtMs / smoothMs);
  return pos + (target - pos) * alpha;
}

export function sampleCursor(events, smoothMs, tSrcMs) {
  let visible = false;
  let hasPos = false;
  let posX = 0.5;
  let posY = 0.5;
  let lastX = 0.5;
  let lastY = 0.5;
  let lastT = 0;

  for (const ev of events) {
    if (ev.t_ms > tSrcMs) break;
    if (ev.kind === "enter") {
      visible = true;
    } else if (ev.kind === "leave") {
      visible = false;
    } else if (ev.kind === "move") {
      visible = true;
      if (!hasPos || smoothMs <= 0) {
        posX = ev.x;
        posY = ev.y;
        hasPos = true;
      } else {
        const dt = Math.max(0, ev.t_ms - lastT);
        posX = smoothStep(posX, ev.x, dt, smoothMs);
        posY = smoothStep(posY, ev.y, dt, smoothMs);
      }
      lastX = ev.x;
      lastY = ev.y;
      lastT = ev.t_ms;
    }
  }

  if (!hasPos || !visible) return { x: 0.5, y: 0.5, visible: false };
  if (smoothMs > 0 && tSrcMs > lastT) {
    const dtTail = tSrcMs - lastT;
    posX = smoothStep(posX, lastX, dtTail, smoothMs);
    posY = smoothStep(posY, lastY, dtTail, smoothMs);
  }
  return { x: posX, y: posY, visible: true };
}

function evalSingleZoomScale(z, tSrcMs) {
  if (tSrcMs < z.start_ms || tSrcMs > z.end_ms) return 1.0;
  const tr = Math.min(z.transition_ms ?? 320, (z.end_ms - z.start_ms) * 0.5);
  const p =
    tr <= 0
      ? 1.0
      : Math.min(clamp((tSrcMs - z.start_ms) / tr, 0, 1), clamp((z.end_ms - tSrcMs) / tr, 0, 1));
  const e = p * p * (3 - 2 * p);
  return 1.0 + (z.scale - 1.0) * e;
}

export function evalZoom(zooms, cursor, tSrcMs) {
  let bestScale = 1.0;
  let bestX = cursor.visible ? cursor.x : 0.5;
  let bestY = cursor.visible ? cursor.y : 0.5;

  for (const z of zooms || []) {
    const s = evalSingleZoomScale(z, tSrcMs);
    if (s > 1.0 && s >= bestScale) {
      bestScale = s;
      if (z.x !== null && z.x !== undefined && z.y !== null && z.y !== undefined) {
        bestX = z.x;
        bestY = z.y;
      } else if (cursor.visible) {
        bestX = cursor.x;
        bestY = cursor.y;
      } else {
        bestX = 0.5;
        bestY = 0.5;
      }
    }
  }
  return [bestScale, bestX, bestY];
}

export function evalFrame(proj, trackEvents, srcDurationMs, srcW, srcH, camW, camH, tOutMs) {
  const tSrcMs = mapOutputToSourceMs(proj.clips, srcDurationMs, tOutMs);
  if (tSrcMs === null) return null;
  const cur = sampleCursor(trackEvents, proj.cursor.smooth_ms, tSrcMs);
  const cursorUniform = proj.cursor.enabled && cur.visible ? [cur.x, cur.y, proj.cursor.size] : [0, 0, 0];
  return {
    t_src_ms: tSrcMs,
    screen_rect: computeScreenRect(proj.output.width, proj.output.height, srcW, srcH, proj.style.padding),
    cam_rect: computeCamRect(proj.output.width, proj.output.height, camW, camH, proj.camera),
    zoom: evalZoom(proj.zooms, cur, tSrcMs),
    cursor: cursorUniform,
  };
}
