# wlrec

Zero-copy Wayland screen recorder with **screen + camera + cursor trajectory** in one take.

`wlrec` captures a Wayland output (or a toplevel window) through the modern
`ext-image-copy-capture-v1` protocol pair, keeps frames as DMA-BUFs all the way to the
VAAPI encoder, and writes side by side:

- the screen recording,
- an independently synced webcam track (`--camera` / `--camera-output`),
- microphone and system audio on separate tracks for MP4/MKV or mixed for FLV/RTMP,
- a protocol-native cursor trajectory sidecar (`--track`).

The compositor supplies cursor movement and hotspot offsets directly. Downstream tools can
use this data to animate zooms and draw a custom cursor. The sidecar records no button presses.

## Status

Alpha. Verified against River on `ext-image-copy-capture-v1`; other compositors are
expected to work once they advertise the same protocol pair.

## Requirements

- A Wayland compositor implementing `ext-image-capture-source-v1` and
  `ext-image-copy-capture-v1`, plus `linux-dmabuf-v1` and `xdg-shell`
  (River, Sway, Hyprland, niri, COSMIC, Mir, Wayfire, Labwc, …).
- A VAAPI-capable GPU (Intel iGPU or AMD; Mesa VAAPI must accept the capture format).
- FFmpeg 7+, libpulse, libdrm, libva.

> GNOME (Mutter) and KDE (KWin) deliberately do not implement `ext-image-copy-capture-v1`
> and only expose screen capture through `xdg-desktop-portal` + PipeWire, so `wlrec` does
> not target them.

## Build

Requires Zig 0.17.1, `wayland-protocols`, and FFmpeg development headers (found via
pkg-config).

```sh
zig build
```

Run the checks the project gates on:

```sh
mise run fix
mise run check:changed
zig build test
```

## Usage

List what is available, then record:

```sh
wlrec source list
wlrec audio list
wlrec camera list

wlrec record \
  --source output:DP-1 \
  -o screen.mp4 \
  --camera /dev/video0 --camera-output camera.mp4 \
  --audio alsa_input.usb-MIC.analog-stereo \
  --audio alsa_output.pci-0000_00_1b.0.analog-stereo.monitor \
  --track cursor.jsonl
```

Capture a single window instead of an output:

```sh
wlrec source list            # copy the window id into window_id below
window_id=0123456789abcdef0123456789abcdef
wlrec record --source "window:$window_id" -o window.mp4
```

Stream to RTMP while still writing a local copy:

```sh
wlrec record -o screen.mkv -o rtmp://example.invalid/live/stream-key
```

Run `wlrec doctor` first when something fails: it checks the Wayland protocol surface, the
VAAPI/DRM capabilities, and available audio, and prints actionable hints.

The full CLI contract lives in [`docs/CLI.md`](docs/CLI.md).

## Cursor trajectory sidecar

`--track` writes JSONL, one event per line:

```json
{"kind":"meta","version":1,"width":1920,"height":1080,"fps":60}
{"kind":"enter","t_ms":12.480}
{"kind":"move","t_ms":16.900,"x":0.482133,"y":0.312400,"px":925,"py":337}
{"kind":"hotspot","t_ms":16.900,"hx":3,"hy":4}
{"kind":"move","t_ms":21.340,"x":0.501200,"y":0.298100,"px":962,"py":322}
{"kind":"leave","t_ms":33.020}
{"kind":"stop","t_ms":60.000}
```

`x`/`y` are normalised to the captured surface, `px`/`py` are pixels, and `hx`/`hy` are
the cursor hotspot within the cursor image.

## Layout

```text
src/capture/   Wayland ext-image-copy-capture + linux-dmabuf capture session
src/record/    Capture scheduling, frame pacing and recording sessions
src/encode/    VAAPI device selection, filter graph, H.264 encoder
src/audio/     PulseAudio capture, PCM ring buffers, AAC encoder
src/camera/    V4L2 camera capture pipeline
src/mux/       File workers, RTMP sink, fan-out to multiple outputs
src/telemetry/ Cursor trajectory JSONL writer
src/cli/       Argument parsing, doctor, list subcommands
```

## License

GPL-3.0. See [`LICENSE`](LICENSE).
