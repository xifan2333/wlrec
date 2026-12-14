import test from "node:test";
import assert from "node:assert/strict";
import {
  computeCamRect,
  computeScreenRect,
  evalFrame,
  evalZoom,
  mapOutputToSourceMs,
  normalizeProject,
  parseHexColor,
  parseTrackJsonl,
  sampleCursor,
  totalOutputDurationMs,
} from "./eval.mjs";

test("mapOutputToSourceMs and totalOutputDurationMs match renderer/src/eval.zig", () => {
  assert.equal(totalOutputDurationMs([], 5000), 5000);
  assert.equal(mapOutputToSourceMs([], 5000, 1234), 1234);
  assert.equal(mapOutputToSourceMs([], 5000, 5010), null);

  const clips = [
    { start_ms: 1000, end_ms: 3000 },
    { start_ms: 8000, end_ms: 11000 },
  ];
  assert.equal(totalOutputDurationMs(clips, 20000), 5000);
  assert.equal(mapOutputToSourceMs(clips, 20000, 500), 1500);
  assert.equal(mapOutputToSourceMs(clips, 20000, 2500), 8500);
  assert.equal(mapOutputToSourceMs(clips, 20000, 6000), null);
});

test("sampleCursor settles smoothly after deduplicated move and hides on leave", () => {
  const events = parseTrackJsonl(
    [
      '{"kind":"meta","version":1,"width":1920,"height":1080,"fps":60}',
      '{"kind":"enter","t_ms":0}',
      '{"kind":"move","t_ms":0,"x":0,"y":0}',
      '{"kind":"move","t_ms":16,"x":1,"y":0.5}',
      '{"kind":"leave","t_ms":1000}',
    ].join("\n"),
  );
  assert.equal(events.length, 4);

  const atMove = sampleCursor(events, 60, 16);
  assert.equal(atMove.visible, true);
  assert.ok(atMove.x > 0.1 && atMove.x < 0.4);

  const settled = sampleCursor(events, 60, 416);
  assert.equal(settled.visible, true);
  assert.ok(settled.x > 0.99);

  const afterLeave = sampleCursor(events, 60, 1005);
  assert.equal(afterLeave.visible, false);
});

test("evalZoom handles smoothstep ramp, tr == 0, cursor follow, and overlap tie-break", () => {
  const zooms = [
    { start_ms: 1000, end_ms: 3000, scale: 2.0, x: null, y: null, transition_ms: 400 },
    { start_ms: 2000, end_ms: 2500, scale: 2.5, x: 0.8, y: 0.2, transition_ms: 0 },
  ];
  const cur = { x: 0.3, y: 0.7, visible: true };

  const zIn = evalZoom(zooms, cur, 1200);
  assert.ok(Math.abs(zIn[0] - 1.5) < 1e-5);
  assert.ok(Math.abs(zIn[1] - 0.3) < 1e-5);
  assert.ok(Math.abs(zIn[2] - 0.7) < 1e-5);

  const zOv = evalZoom(zooms, cur, 2100);
  assert.ok(Math.abs(zOv[0] - 2.5) < 1e-5);
  assert.ok(Math.abs(zOv[1] - 0.8) < 1e-5);
  assert.ok(Math.abs(zOv[2] - 0.2) < 1e-5);
});

test("layout rects, hex colors, and evalFrame produce complete shader uniforms", () => {
  const sr = computeScreenRect(1920, 1080, 1920, 1080, 0.05);
  assert.ok(Math.abs(sr[0] - 0.05) < 1e-5);
  assert.ok(Math.abs(sr[2] - 0.9) < 1e-5);

  const cr = computeCamRect(1920, 1080, 1280, 720, { enabled: true, corner: "top-left", size: 0.2, margin: 0.05 });
  assert.ok(Math.abs(cr[2] - 0.2) < 1e-5);
  assert.ok(Math.abs(cr[3] - 0.2) < 1e-5);

  const rgb = parseHexColor("#ff0080");
  assert.ok(Math.abs(rgb[0] - 1.0) < 1e-4);
  assert.equal(rgb[1], 0);

  const proj = normalizeProject({
    version: "wlrec.project/v1",
    output: { width: 1280, height: 720, fps: 30 },
    sources: { screen: "screen.mp4" },
  });
  const frame = evalFrame(proj, [], 2000, 1280, 720, 0, 0, 500);
  assert.equal(frame.t_src_ms, 500);
  assert.deepEqual(frame.cursor, [0, 0, 0]);
});
