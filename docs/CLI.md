# wlrec CLI Specification

This document defines the command-line interface contract for `wlrec`. It follows the GitHub CLI (`gh`) convention: a small set of top-level verbs paired with `<resource> <action>` subcommand groups, consistent flags, and script-friendly output.

---

## 1. Design Principles

1. **Minimal Core, Extensible Surface**: Add new capabilities under resource groups (`<resource> <action>`) rather than multiplying top-level flags.
2. **No Legacy Aliases**: When a command or option is renamed or removed (e.g., `probe` -> `doctor`, `--audio desktop|mic|both`), do not keep compatibility aliases.
3. **Explicit Over Magic**: Pass real system identifiers (PulseAudio/PipeWire source names, Wayland output names) rather than inventing wrapper enums. Always pair explicit inputs with a `list` subcommand for discovery.
4. **Script-First Output**: `stdout` carries structured or primary output; `stderr` carries logs, progress, and warnings.

---

## 2. Command Tree

```text
wlrec <command> [subcommand] [flags]
```

### Core Verbs
- `wlrec record [flags]` — Capture and encode video/audio to one or more files or RTMP endpoints.
- `wlrec doctor [flags]` — Inspect wlroots Wayland protocols (capture, DMA-BUF, optional foreign-toplevel), VAAPI/DRM hardware (required H.264 + optional HEVC/AV1 encode), and audio availability, with actionable hints in text mode. Replaces `probe`.
- `wlrec version` — Print version and build metadata.
- `wlrec help [command]` — Print help for the root command or a specific subcommand.

### Resource Groups (`<resource> <action>`)
- `wlrec source list [flags]` — List available capture sources (Wayland outputs, toplevels when supported).
- `wlrec audio list [flags]` — List available PulseAudio/PipeWire audio sources (marking default monitor and default input).
- `wlrec camera list [flags]` — List available V4L2 video-capture cameras (filtering metadata nodes, reporting preferred MJPG/YUYV mode).

Future extensions (e.g., `wlrec replay save`, `wlrec config get`) follow the same `<resource> <action>` pattern.

---

## 3. Flag Conventions

- **Long flags**: `--kebab-case`. Both `--flag value` and `--flag=value` are accepted.
- **Boolean flags**: Bare switches (`--json`, `--no-cursor`), never `yes|no` values.
- **Short flags**: Reserved for high-frequency options only:
  - `-o`, `--output <target>` (repeatable)
  - `-f`, `--fps <num>`
  - `-q`, `--qp <num>`
  - `-b`, `--bitrate <bps>`
  - `-h`, `--help`
  - `-v`, `--version`
- **Environment overrides**: Development/hardware overrides stay out of CLI flags (e.g., `WLREC_DRM_DEVICE` overrides the default `/dev/dri/renderD128` render node).
- **Universal help**: `-h` / `--help` works at any level (`wlrec --help`, `wlrec record --help`, `wlrec audio list --help`).
- **Repeatable flags**: Only `-o`/`--output`, `--audio`, and FFmpeg option passthrough flags may be repeated. Repeating any other flag is a usage error.

---

## 4. Key Domain Rules

### Audio Selection (`--audio`)
- Omitting `--audio` disables audio capture.
- `--audio <source>` is repeatable; each occurrence adds one PulseAudio/PipeWire source name (including native system names such as `@DEFAULT_MONITOR@` and `@DEFAULT_SOURCE@`).
- No `wlrec`-specific magic words (`none`, `desktop`, `mic`, `both`).
- Multiple `--audio` sources are recorded as **separate independent AAC tracks** (each tagged with its source name in `title`/`handler_name` metadata) when all outputs are `.mp4`/`.mkv`, so mic and desktop audio can be adjusted or denoised independently in post-editing. When any output is `.flv` or `rtmp://` (single-audio-track protocol), sources are automatically mixed into one AAC track.
- Discovery is provided by `wlrec audio list` (human-readable table by default, structured with `--json`).

### Capture Source Selection (`--source`)
- `--source <spec>` selects what to capture using explicit identifiers discovered via `wlrec source list [--json]`:
  - `output:<name>` — capture a named Wayland output (via `ext-output-image-capture-source-manager-v1`).
  - `window:<id>` — capture a single foreign toplevel window by its 32-char identifier (via `ext-foreign-toplevel-list-v1` + `ext-foreign-toplevel-image-capture-source-manager-v1`).
- Omitting `--source` captures the default output.

### Video Codecs (`--codec`)
- Use short, backend-agnostic names: `h264` (default), `hevc`, `av1`.
- Do not expose FFmpeg-internal encoder names such as `h264_vaapi` as primary CLI values.
- Advanced FFmpeg parameters use dedicated passthrough flags (e.g., `--video-opt key=value`, `--audio-opt key=value`, `--mux-opt key=value`).

### FFmpeg Passthrough (`--video-opt`, `--audio-opt`, `--mux-opt`)
- All three flags are repeatable (up to 32 values per flag) and accept `key=value` (for example `--mux-opt movflags=faststart` or `--audio-opt aac_coder=fast`).
- Malformed values (missing `=`, empty key, or an overlong key/value over 255 bytes) are rejected during CLI parsing with exit code `2`.
- Matching keys override wlrec's defaults through the codec or muxer option dictionary (`avcodec_open2` / `avformat_write_header`).
- Unknown or unconsumed FFmpeg keys are rejected with a clear error instead of being silently ignored, so typos do not go unnoticed.
- `--video-opt` applies to the screen encoder and camera encoder; `--mux-opt` applies to every configured output container/RTMP header. RTMP sinks retain the options and reapply them after reconnects.
- Because one flag applies to all matching destinations, an option must be supported by every output format in use (for example `flvflags` cannot be combined with an `.mp4` output in the same invocation).

### Frame Pacing (`--cfr`)
- `--cfr` emits a constant-frame-rate stream: when the compositor has no new frame, the previous picture is re-sent, so `avg_frame_rate` matches `--fps` exactly.
- Without it the output is variable frame rate — idle screens emit nothing — which live platforms and some players handle badly (timestamp jitter, stutter).
- Repeated frames still count in the encoder loop, so `--keyint` stays aligned with wall-clock seconds.

### Color
- Captured frames are full-range RGB; the VA-API filter graph converts them to limited-range BT.709 NV12 and the H.264 stream is tagged `tv` / `bt709` (range, matrix, primaries, transfer) so players and streaming transcoders do not expand the range.

### Keyframe Interval (`--keyint`)
- `--keyint <seconds>` sets the H.264 keyframe interval by fixing `gop_size = fps * seconds` on the encoder; both the screen track and the camera track use it.
- Omitting it leaves the encoder default. Live platforms typically want 2 seconds so a viewer joining mid-stream gets a picture quickly.
- `gop_size` counts encoded frames, so under variable frame rate (static screens emit no new frames) the wall-clock spacing drifts above the requested value.

### Camera Track (`--camera`, `--camera-output`)
- `--camera <device>` and `--camera-output <path>` must be passed together (passing only one is a usage error, exit code `2`).
- Captures a V4L2 webcam (`MJPG` preferred, `YUYV` fallback, up to `1280x720@30fps`) into an **independent local video file** (`.mp4`/`.mkv`/`.flv`/`.h264`) encoded with VA-API H.264 (`nv12`, BT.709).
- Timestamps are anchored to the same `CLOCK_MONOTONIC` session origin (`VfrClock` `t0 = 0`) as the screen recording, audio tracks, and `--track` cursor sidecar for frame-accurate post-composition.
- Runtime camera faults (e.g., USB unplug) are isolated: the webcam track flushes and stops cleanly without aborting the main screen recording.
- Discovery is provided by `wlrec camera list [--json]`.

### Cursor & Track Sidecar (`--no-cursor`, `--track`)
- By default, `wlrec record` paints the compositor cursor into captured video frames (`EXT_IMAGE_COPY_CAPTURE_MANAGER_V1_OPTIONS_PAINT_CURSORS`). Pass `--no-cursor` to omit the cursor for clean post-production footage.
- `--track <path>` writes a JSONL sidecar of protocol-native cursor trajectory events from `ext_image_copy_capture_cursor_session_v1` (zero extra permissions; no `evdev`/`libinput`).
- Omitting `--track` disables the cursor session with zero runtime overhead.
- Event kinds: `meta` (`version`, `width`, `height`, `fps`), `enter`, `leave`, `move` (normalized `x`/`y` + buffer pixel `px`/`py`), `hotspot` (`hx`/`hy`), and trailing `stop`; all timestamps (`t_ms`) are milliseconds anchored to `VfrClock` zero.

### Runtime Control (Signals)
- `SIGINT` / `SIGTERM` — Graceful stop, flush queues, write trailers.
- `SIGUSR1` — Save replay buffer (when replay mode is implemented).
- `SIGUSR2` — Pause / resume recording (when implemented).

---

## 5. Output Streams & Exit Codes

- **`stdout`**: Primary output only (tables, `--json` payloads, saved file paths).
- **`stderr`**: Diagnostics, warnings, progress, and error messages.
- **`--json`**: Supported by `doctor` and every `list` subcommand.
- **Exit codes**:
  - `0` — Success (`doctor` passes with only `OK` / `WARN`).
  - `1` — Runtime failure or `doctor` reports at least one `FAIL`.
  - `2` — CLI usage / argument parsing error.

---

## 6. Non-Goals

- Non-wlroots Wayland capture paths (xdg-desktop-portal / PipeWire screen capture, direct KMS helpers), X11 capture, NVIDIA-specific capture/encode paths, GUI, screenshots, or plugin systems.
- Single-dash multi-letter flags (e.g., `-bm`, `-keyint`).
