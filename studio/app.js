import {
  evalFrame,
  mapOutputToSourceMs,
  parseHexColor,
  parseTrackJsonl,
  totalOutputDurationMs,
} from "./eval.mjs";

const VERT_SRC = `#version 300 es
out vec2 v_uv;
void main() {
  vec2 pos = vec2((gl_VertexID == 1) ? 3.0 : -1.0, (gl_VertexID == 2) ? 3.0 : -1.0);
  gl_Position = vec4(pos, 0.0, 1.0);
  v_uv = vec2(pos.x * 0.5 + 0.5, 0.5 - pos.y * 0.5);
}`;

const GRADIENT_PRESETS = [
  ["#1e293b", "#0f172a"],
  ["#312e81", "#0f172a"],
  ["#0f766e", "#042f2e"],
  ["#7c2d12", "#1c1917"],
  ["#3f3f46", "#18181b"],
];

const $ = (id) => document.getElementById(id);

const state = {
  project: null,
  projectPath: "",
  trackEvents: [],
  screenVideo: null,
  camVideo: null,
  srcDurationMs: 0,
  playing: false,
  tOutMs: 0,
  lastTickMs: 0,
  selectedClipIdx: 0,
  selectedZoomIdx: -1,
  dirty: false,
};

function setStatus(text) {
  $("status-pill").textContent = text;
}

function fmtTime(ms) {
  const s = Math.max(0, ms) / 1000;
  const mins = Math.floor(s / 60);
  const secs = (s % 60).toFixed(2).padStart(5, "0");
  return `${String(mins).padStart(2, "0")}:${secs}`;
}

function createVideo(src, muted) {
  return new Promise((resolve) => {
    const v = document.createElement("video");
    v.src = src;
    v.muted = muted;
    v.playsInline = true;
    v.preload = "auto";
    v.addEventListener("loadedmetadata", () => resolve(v), { once: true });
    v.addEventListener("error", () => resolve(null), { once: true });
  });
}

function initWebGl(canvas, fragSrc) {
  const gl = canvas.getContext("webgl2", { preserveDrawingBuffer: true, antialias: false });
  if (!gl) throw new Error("WebGL2 unavailable");

  const compile = (type, src) => {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      throw new Error(gl.getShaderInfoLog(sh) || "Shader compile failed");
    }
    return sh;
  };

  const prog = gl.createProgram();
  gl.attachShader(prog, compile(gl.VERTEX_SHADER, VERT_SRC));
  gl.attachShader(prog, compile(gl.FRAGMENT_SHADER, fragSrc));
  gl.linkProgram(prog);
  if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
    throw new Error(gl.getProgramInfoLog(prog) || "Program link failed");
  }

  const makeTex = (unit) => {
    const t = gl.createTexture();
    gl.activeTexture(gl.TEXTURE0 + unit);
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA8, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 255]));
    return t;
  };

  const locs = {};
  for (const name of [
    "u_resolution",
    "u_bg_top",
    "u_bg_bottom",
    "u_screen_rect",
    "u_radius",
    "u_shadow",
    "u_zoom",
    "u_cam_rect",
    "u_cam_radius",
    "u_cursor",
    "u_screen_tex",
    "u_cam_tex",
  ]) {
    locs[name] = gl.getUniformLocation(prog, name);
  }

  return { gl, prog, locs, screenTex: makeTex(0), camTex: makeTex(1) };
}

function uploadVideo(gl, unit, tex, video) {
  if (!video || video.readyState < 2) return;
  gl.activeTexture(gl.TEXTURE0 + unit);
  gl.bindTexture(gl.TEXTURE_2D, tex);
  gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);
}

function syncVideoToTime(video, tSrcMs, playing) {
  if (!video || video.readyState < 1) return;
  const targetSec = Math.min(Math.max(0, tSrcMs / 1000), Math.max(0, (video.duration || 0) - 0.01));
  if (playing) {
    if (Math.abs(video.currentTime - targetSec) > 0.14) video.currentTime = targetSec;
    if (video.paused) {
      video.play().catch((err) => {
        if (err && err.name !== "AbortError") console.warn("video play warning:", err.message || err);
      });
    }
  } else {
    if (!video.paused) video.pause();
    if (Math.abs(video.currentTime - targetSec) > 0.02) video.currentTime = targetSec;
  }
}

function ensureEditableClips() {
  if (state.project.clips.length === 0 && state.srcDurationMs > 0) {
    state.project.clips.push({ start_ms: 0, end_ms: Math.round(state.srcDurationMs) });
  }
}

function markDirty() {
  state.dirty = true;
  setStatus("Unsaved");
}

function renderTimeline() {
  const proj = state.project;
  const totalOut = totalOutputDurationMs(proj.clips, state.srcDurationMs) || 1;
  $("timecode").textContent = `${fmtTime(state.tOutMs)} / ${fmtTime(totalOut)}`;
  $("playhead").style.left = `${Math.min(100, Math.max(0, (state.tOutMs / totalOut) * 100))}%`;

  const clipsTrack = $("clips-track");
  clipsTrack.innerHTML = "";
  const clips = proj.clips.length ? proj.clips : [{ start_ms: 0, end_ms: state.srcDurationMs }];
  let acc = 0;
  clips.forEach((cl, idx) => {
    const len = Math.max(0, cl.end_ms - cl.start_ms);
    const el = document.createElement("div");
    el.className = `segment clip${idx === state.selectedClipIdx ? " selected" : ""}`;
    el.style.left = `${(acc / totalOut) * 100}%`;
    el.style.width = `${Math.max(1, (len / totalOut) * 100)}%`;
    el.textContent = `${(cl.start_ms / 1000).toFixed(1)}s–${(cl.end_ms / 1000).toFixed(1)}s`;
    el.onclick = () => {
      state.selectedClipIdx = idx;
      renderTimeline();
    };
    clipsTrack.appendChild(el);
    acc += len;
  });

  const zoomsTrack = $("zooms-track");
  zoomsTrack.innerHTML = "";
  const srcDur = state.srcDurationMs || 1;
  proj.zooms.forEach((z, idx) => {
    const el = document.createElement("div");
    el.className = `segment zoom${idx === state.selectedZoomIdx ? " selected" : ""}`;
    el.style.left = `${(z.start_ms / srcDur) * 100}%`;
    el.style.width = `${Math.max(2, ((z.end_ms - z.start_ms) / srcDur) * 100)}%`;
    el.textContent = `${z.scale.toFixed(1)}×`;
    el.onclick = () => {
      state.selectedZoomIdx = idx;
      syncInspectorFromProject();
      renderTimeline();
    };
    zoomsTrack.appendChild(el);
  });
}

function syncInspectorFromProject() {
  const p = state.project;
  $("in-bg-top").value = p.style.bg_top;
  $("in-bg-bottom").value = p.style.bg_bottom;
  $("in-padding").value = p.style.padding;
  $("in-radius").value = p.style.radius;
  $("in-shadow").value = p.style.shadow;

  $("in-cam-enabled").checked = p.camera.enabled;
  $("in-cam-corner").value = p.camera.corner;
  $("in-cam-size").value = p.camera.size;
  $("in-cam-radius").value = p.camera.radius;
  $("in-cam-margin").value = p.camera.margin;

  $("in-cur-enabled").checked = p.cursor.enabled;
  $("in-cur-size").value = p.cursor.size;
  $("in-cur-smooth").value = p.cursor.smooth_ms;

  $("in-out-preset").value = `${p.output.width}x${p.output.height}`;
  $("in-out-fps").value = String(p.output.fps);

  const zPanel = $("zoom-inspector");
  const z = p.zooms[state.selectedZoomIdx];
  if (z) {
    zPanel.hidden = false;
    $("in-zoom-start").value = (z.start_ms / 1000).toFixed(2);
    $("in-zoom-end").value = (z.end_ms / 1000).toFixed(2);
    $("in-zoom-scale").value = z.scale;
    $("in-zoom-tr").value = z.transition_ms ?? 320;
    $("in-zoom-follow").checked = z.x === null || z.y === null;
    $("stage-hint").textContent =
      z.x === null ? "Selected zoom follows cursor (click canvas to pin focus)" : `Pinned zoom focus (${z.x.toFixed(2)}, ${z.y.toFixed(2)})`;
  } else {
    zPanel.hidden = true;
    $("stage-hint").textContent = "";
  }
}

async function saveProject() {
  setStatus("Saving…");
  const res = await fetch("/api/project", {
    method: "PUT",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify(state.project),
  });
  const data = await res.json();
  if (!res.ok) {
    setStatus(`Save error: ${data.error}`);
    return false;
  }
  state.dirty = false;
  setStatus("Saved");
  return true;
}

function bindControls(canvas) {
  const swatches = $("bg-swatches");
  for (const [top, bot] of GRADIENT_PRESETS) {
    const btn = document.createElement("button");
    btn.className = "swatch";
    btn.style.background = `linear-gradient(180deg, ${top}, ${bot})`;
    btn.onclick = () => {
      state.project.style.bg_top = top;
      state.project.style.bg_bottom = bot;
      syncInspectorFromProject();
      markDirty();
    };
    swatches.appendChild(btn);
  }

  const bind = (id, fn) => $(id).addEventListener("input", (e) => { fn(e.target); markDirty(); });
  bind("in-bg-top", (t) => (state.project.style.bg_top = t.value));
  bind("in-bg-bottom", (t) => (state.project.style.bg_bottom = t.value));
  bind("in-padding", (t) => (state.project.style.padding = parseFloat(t.value)));
  bind("in-radius", (t) => (state.project.style.radius = parseFloat(t.value)));
  bind("in-shadow", (t) => (state.project.style.shadow = parseFloat(t.value)));

  bind("in-cam-enabled", (t) => (state.project.camera.enabled = t.checked));
  bind("in-cam-corner", (t) => (state.project.camera.corner = t.value));
  bind("in-cam-size", (t) => (state.project.camera.size = parseFloat(t.value)));
  bind("in-cam-radius", (t) => (state.project.camera.radius = parseFloat(t.value)));
  bind("in-cam-margin", (t) => (state.project.camera.margin = parseFloat(t.value)));

  bind("in-cur-enabled", (t) => (state.project.cursor.enabled = t.checked));
  bind("in-cur-size", (t) => (state.project.cursor.size = parseFloat(t.value)));
  bind("in-cur-smooth", (t) => (state.project.cursor.smooth_ms = parseFloat(t.value)));

  bind("in-out-preset", (t) => {
    const [w, h] = t.value.split("x").map(Number);
    state.project.output.width = w;
    state.project.output.height = h;
    canvas.width = w;
    canvas.height = h;
  });
  bind("in-out-fps", (t) => (state.project.output.fps = Number(t.value)));

  bind("in-zoom-start", (t) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    const ms = Math.round(parseFloat(t.value) * 1000);
    if (z && Number.isFinite(ms) && ms >= 0 && ms < z.end_ms - 50) { z.start_ms = ms; renderTimeline(); }
  });
  bind("in-zoom-end", (t) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    const ms = Math.round(parseFloat(t.value) * 1000);
    if (z && Number.isFinite(ms) && ms > z.start_ms + 50 && ms <= state.srcDurationMs) { z.end_ms = ms; renderTimeline(); }
  });
  bind("in-zoom-scale", (t) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    if (z) { z.scale = parseFloat(t.value); renderTimeline(); }
  });
  bind("in-zoom-tr", (t) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    if (z) z.transition_ms = parseFloat(t.value);
  });
  bind("in-zoom-follow", (t) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    if (!z) return;
    if (t.checked) { z.x = null; z.y = null; } else { z.x = 0.5; z.y = 0.5; }
    syncInspectorFromProject();
  });

  $("btn-zoom-delete").onclick = () => {
    if (state.selectedZoomIdx < 0) return;
    state.project.zooms.splice(state.selectedZoomIdx, 1);
    state.selectedZoomIdx = -1;
    syncInspectorFromProject();
    renderTimeline();
    markDirty();
  };

  $("btn-play").onclick = togglePlay;
  $("btn-save").onclick = saveProject;

  $("btn-trim-in").onclick = () => {
    ensureEditableClips();
    const tSrc = mapOutputToSourceMs(state.project.clips, state.srcDurationMs, state.tOutMs);
    const cl = state.project.clips[state.selectedClipIdx];
    if (tSrc === null || !cl || tSrc <= cl.start_ms + 40 || tSrc >= cl.end_ms - 80) return;
    cl.start_ms = Math.round(tSrc);
    state.tOutMs = Math.min(state.tOutMs, totalOutputDurationMs(state.project.clips, state.srcDurationMs));
    renderTimeline();
    markDirty();
  };

  $("btn-trim-out").onclick = () => {
    ensureEditableClips();
    const tSrc = mapOutputToSourceMs(state.project.clips, state.srcDurationMs, state.tOutMs);
    const cl = state.project.clips[state.selectedClipIdx];
    if (tSrc === null || !cl || tSrc <= cl.start_ms + 80 || tSrc >= cl.end_ms - 40) return;
    cl.end_ms = Math.round(tSrc);
    state.tOutMs = Math.min(state.tOutMs, totalOutputDurationMs(state.project.clips, state.srcDurationMs));
    renderTimeline();
    markDirty();
  };

  $("btn-split").onclick = () => {
    ensureEditableClips();
    const tSrc = mapOutputToSourceMs(state.project.clips, state.srcDurationMs, state.tOutMs);
    if (tSrc === null) return;
    const idx = state.project.clips.findIndex((c) => tSrc > c.start_ms + 80 && tSrc < c.end_ms - 80);
    if (idx < 0) return;
    const orig = state.project.clips[idx];
    const splitAt = Math.round(tSrc);
    state.project.clips.splice(idx, 1, { start_ms: orig.start_ms, end_ms: splitAt }, { start_ms: splitAt, end_ms: orig.end_ms });
    state.selectedClipIdx = idx + 1;
    renderTimeline();
    markDirty();
  };

  $("btn-del-clip").onclick = () => {
    ensureEditableClips();
    if (state.project.clips.length <= 1) return;
    state.project.clips.splice(state.selectedClipIdx, 1);
    state.selectedClipIdx = Math.max(0, state.selectedClipIdx - 1);
    state.tOutMs = Math.min(state.tOutMs, totalOutputDurationMs(state.project.clips, state.srcDurationMs));
    renderTimeline();
    markDirty();
  };

  $("btn-reset-clips").onclick = () => {
    state.project.clips = [];
    state.selectedClipIdx = 0;
    renderTimeline();
    markDirty();
  };

  $("btn-add-zoom").onclick = () => {
    const tSrc = mapOutputToSourceMs(state.project.clips, state.srcDurationMs, state.tOutMs) ?? 0;
    const start = Math.round(tSrc);
    const end = Math.min(Math.round(state.srcDurationMs), start + 2000);
    if (end <= start + 100) return;
    state.project.zooms.push({ start_ms: start, end_ms: end, scale: 1.8, x: null, y: null, transition_ms: 320 });
    state.selectedZoomIdx = state.project.zooms.length - 1;
    syncInspectorFromProject();
    renderTimeline();
    markDirty();
  };

  $("scrub-bar").addEventListener("pointerdown", (e) => {
    const rect = $("scrub-bar").getBoundingClientRect();
    const total = totalOutputDurationMs(state.project.clips, state.srcDurationMs);
    const seek = (ev) => {
      const frac = Math.min(1, Math.max(0, (ev.clientX - rect.left) / rect.width));
      state.tOutMs = frac * total;
      renderTimeline();
    };
    seek(e);
    const onMove = (ev) => seek(ev);
    const onUp = () => {
      window.removeEventListener("pointermove", onMove);
      window.removeEventListener("pointerup", onUp);
    };
    window.addEventListener("pointermove", onMove);
    window.addEventListener("pointerup", onUp);
  });

  canvas.addEventListener("click", (e) => {
    const z = state.project.zooms[state.selectedZoomIdx];
    if (!z) return;
    const rect = canvas.getBoundingClientRect();
    z.x = Math.min(1, Math.max(0, (e.clientX - rect.left) / rect.width));
    z.y = Math.min(1, Math.max(0, (e.clientY - rect.top) / rect.height));
    syncInspectorFromProject();
    markDirty();
  });

  const dialog = $("export-dialog");
  $("btn-export-open").onclick = () => {
    $("exp-log").hidden = true;
    dialog.showModal();
  };
  $("btn-export-close").onclick = () => dialog.close();
  $("export-form").addEventListener("submit", async (e) => {
    e.preventDefault();
    const log = $("exp-log");
    const runBtn = $("btn-export-run");
    runBtn.disabled = true;
    log.hidden = false;
    log.textContent = "Rendering with wlrec-render…";
    try {
      const res = await fetch("/api/export", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({
          project: state.project,
          output: $("exp-output").value,
          encoder: $("exp-encoder").value,
          qp: parseInt($("exp-qp").value, 10) || 23,
        }),
      });
      if (!res.ok || !res.body) {
        const errData = await res.json().catch(() => ({ error: `HTTP ${res.status}` }));
        log.textContent = `Failed: ${errData.error || res.status}`;
        return;
      }
      const reader = res.body.getReader();
      const dec = new TextDecoder();
      let buf = "";
      let lines = [];
      while (true) {
        const { value, done } = await reader.read();
        if (done) break;
        buf += dec.decode(value, { stream: true });
        let nl;
        while ((nl = buf.indexOf("\n")) >= 0) {
          const raw = buf.slice(0, nl).trim();
          buf = buf.slice(nl + 1);
          if (!raw) continue;
          const ev = JSON.parse(raw);
          if (ev.type === "log") {
            lines.push(ev.line);
            if (lines.length > 40) lines = lines.slice(-40);
            log.textContent = lines.join("\n");
          } else if (ev.type === "done") {
            if (ev.ok) {
              state.dirty = false;
              setStatus("Exported");
              lines.push(`Done in ${(ev.elapsedMs / 1000).toFixed(2)}s -> ${ev.outputPath}`);
            } else {
              lines.push(`Failed (code ${ev.code}): ${ev.error || ""}`);
            }
            log.textContent = lines.join("\n");
          }
        }
      }
    } finally {
      runBtn.disabled = false;
    }
  });

  window.addEventListener("keydown", (e) => {
    if (e.target instanceof HTMLInputElement || e.target instanceof HTMLSelectElement) return;
    if (e.code === "Space") { e.preventDefault(); togglePlay(); }
    if ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === "s") { e.preventDefault(); saveProject(); }
  });
}

function togglePlay() {
  state.playing = !state.playing;
  state.lastTickMs = performance.now();
  $("btn-play").textContent = state.playing ? "Pause" : "Play";
}

async function boot() {
  const [projRes, fragSrc, trackRes] = await Promise.all([
    fetch("/api/project").then((r) => r.json()),
    fetch("/shaders/compose.frag").then((r) => r.text()),
    fetch("/media/track"),
  ]);
  state.project = projRes.project;
  state.projectPath = projRes.projectPath;
  $("project-label").textContent = state.projectPath;

  if (trackRes.status === 200) {
    state.trackEvents = parseTrackJsonl(await trackRes.text());
  }

  state.screenVideo = await createVideo("/media/screen", false);
  if (state.project.sources.camera) {
    state.camVideo = await createVideo("/media/camera", true);
  }
  state.srcDurationMs = state.screenVideo ? state.screenVideo.duration * 1000 : 1000;

  const canvas = $("preview-canvas");
  canvas.width = state.project.output.width;
  canvas.height = state.project.output.height;
  const renderer = initWebGl(canvas, fragSrc);

  bindControls(canvas);
  syncInspectorFromProject();
  renderTimeline();

  function frame(now) {
    const totalOut = totalOutputDurationMs(state.project.clips, state.srcDurationMs);
    if (state.playing) {
      const dt = Math.min(100, now - state.lastTickMs);
      state.tOutMs += dt;
      if (state.tOutMs >= totalOut) {
        state.tOutMs = 0;
      }
      renderTimeline();
    }
    state.lastTickMs = now;

    const u = evalFrame(
      state.project,
      state.trackEvents,
      state.srcDurationMs,
      state.screenVideo?.videoWidth || state.project.output.width,
      state.screenVideo?.videoHeight || state.project.output.height,
      state.camVideo?.videoWidth || 0,
      state.camVideo?.videoHeight || 0,
      state.tOutMs,
    );

    if (u) {
      syncVideoToTime(state.screenVideo, u.t_src_ms, state.playing);
      if (state.camVideo && state.project.camera.enabled) {
        syncVideoToTime(state.camVideo, u.t_src_ms, state.playing);
      }

      const { gl, prog, locs, screenTex, camTex } = renderer;
      uploadVideo(gl, 0, screenTex, state.screenVideo);
      if (state.project.camera.enabled) uploadVideo(gl, 1, camTex, state.camVideo);

      gl.viewport(0, 0, canvas.width, canvas.height);
      gl.useProgram(prog);
      const bgTop = parseHexColor(state.project.style.bg_top);
      const bgBot = parseHexColor(state.project.style.bg_bottom);
      gl.uniform2f(locs.u_resolution, canvas.width, canvas.height);
      gl.uniform3f(locs.u_bg_top, bgTop[0], bgTop[1], bgTop[2]);
      gl.uniform3f(locs.u_bg_bottom, bgBot[0], bgBot[1], bgBot[2]);
      gl.uniform4f(locs.u_screen_rect, u.screen_rect[0], u.screen_rect[1], u.screen_rect[2], u.screen_rect[3]);
      gl.uniform1f(locs.u_radius, state.project.style.radius);
      gl.uniform1f(locs.u_shadow, state.project.style.shadow);
      gl.uniform3f(locs.u_zoom, u.zoom[0], u.zoom[1], u.zoom[2]);
      gl.uniform4f(locs.u_cam_rect, u.cam_rect[0], u.cam_rect[1], u.cam_rect[2], u.cam_rect[3]);
      gl.uniform1f(locs.u_cam_radius, state.project.camera.radius);
      gl.uniform3f(locs.u_cursor, u.cursor[0], u.cursor[1], u.cursor[2]);
      gl.uniform1i(locs.u_screen_tex, 0);
      gl.uniform1i(locs.u_cam_tex, 1);
      gl.drawArrays(gl.TRIANGLES, 0, 3);
    }
    requestAnimationFrame(frame);
  }
  requestAnimationFrame(frame);
}

boot().catch((err) => {
  setStatus(`Error: ${err.message}`);
  console.error(err);
});
