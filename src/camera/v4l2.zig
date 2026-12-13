const std = @import("std");
const linux = std.os.linux;
const c = @import("c");
const common = @import("../common/lib.zig");

pub const max_video_nodes: usize = 64;
pub const preferred_max_width: u32 = 1280;
pub const preferred_max_height: u32 = 720;
pub const preferred_max_fps: u32 = 30;
pub const max_mmap_buffers: usize = 4;

pub const V4l2Error = error{
    OutOfMemory,
    InvalidDevicePath,
    OpenFailed,
    NotCaptureDevice,
    UnsupportedFormat,
    FormatSetFailed,
    BufferRequestFailed,
    BufferQueryFailed,
    MmapFailed,
    QueueFailed,
    StreamStartFailed,
    PollFailed,
    DequeueFailed,
    DeviceDisconnected,
    Timeout,
    Stopped,
};

pub const PixelFormat = enum {
    mjpg,
    yuyv,

    pub fn name(self: PixelFormat) []const u8 {
        return switch (self) {
            .mjpg => "MJPG",
            .yuyv => "YUYV",
        };
    }

    pub fn fourcc(self: PixelFormat) u32 {
        return switch (self) {
            .mjpg => c.V4L2_PIX_FMT_MJPEG,
            .yuyv => c.V4L2_PIX_FMT_YUYV,
        };
    }
};

pub fn fourccToPixelFormat(fourcc: u32) ?PixelFormat {
    return switch (fourcc) {
        c.V4L2_PIX_FMT_MJPEG => .mjpg,
        c.V4L2_PIX_FMT_YUYV => .yuyv,
        else => null,
    };
}

pub const CameraMode = struct {
    pixel_format: PixelFormat,
    width: u32,
    height: u32,
    fps: u32,

    pub fn pixelCount(self: CameraMode) u64 {
        return @as(u64, self.width) * @as(u64, self.height);
    }

    pub fn fitsPreferredCap(self: CameraMode) bool {
        return self.width <= preferred_max_width and self.height <= preferred_max_height;
    }
};

pub const CameraInfo = struct {
    device: common.BoundedString(64) = .{},
    name: common.BoundedString(128) = .{},
    driver: common.BoundedString(64) = .{},
    pixel_format: PixelFormat = .mjpg,
    width: u32 = 0,
    height: u32 = 0,
    fps: u32 = 0,

    pub fn deviceSlice(self: *const CameraInfo) []const u8 {
        return self.device.slice();
    }

    pub fn nameSlice(self: *const CameraInfo) []const u8 {
        return self.name.slice();
    }

    pub fn driverSlice(self: *const CameraInfo) []const u8 {
        return self.driver.slice();
    }
};

pub fn effectiveCapabilities(cap: *const c.v4l2_capability) u32 {
    if ((cap.capabilities & c.V4L2_CAP_DEVICE_CAPS) != 0) {
        return cap.device_caps;
    }
    return cap.capabilities;
}

pub fn isCaptureCapabilities(caps: u32) bool {
    const required: u32 = c.V4L2_CAP_VIDEO_CAPTURE | c.V4L2_CAP_STREAMING;
    return (caps & required) == required;
}

fn fpsPreferenceRank(fps: u32) u32 {
    if (fps == 0) return 0;
    if (fps <= preferred_max_fps) return fps;
    // Prefer 30fps over ultra-high fps when resolution ties, while still ranking >24fps highly.
    return preferred_max_fps;
}

fn isBetterWithinCap(candidate: CameraMode, current: CameraMode) bool {
    const cand_px = candidate.pixelCount();
    const curr_px = current.pixelCount();
    if (cand_px != curr_px) return cand_px > curr_px;
    return fpsPreferenceRank(candidate.fps) > fpsPreferenceRank(current.fps);
}

fn isBetterAboveCap(candidate: CameraMode, current: CameraMode) bool {
    const cand_px = candidate.pixelCount();
    const curr_px = current.pixelCount();
    if (cand_px != curr_px) return cand_px < curr_px;
    return fpsPreferenceRank(candidate.fps) > fpsPreferenceRank(current.fps);
}

fn updateBestMode(slot: *?CameraMode, candidate: CameraMode, better: *const fn (CameraMode, CameraMode) bool) void {
    if (slot.*) |curr| {
        if (!better(candidate, curr)) return;
    }
    slot.* = candidate;
}

/// Select the best mode for a single format: highest resolution up to 1280x720 (tie-broken by fps <= 30),
/// falling back to the smallest resolution above 1280x720 when no <=720p mode exists.
pub fn selectBestMode(modes: []const CameraMode) ?CameraMode {
    var best_fit: ?CameraMode = null;
    var best_over: ?CameraMode = null;

    for (modes) |m| {
        if (m.width == 0 or m.height == 0) continue;
        if (m.fitsPreferredCap()) {
            updateBestMode(&best_fit, m, isBetterWithinCap);
        } else {
            updateBestMode(&best_over, m, isBetterAboveCap);
        }
    }
    return best_fit orelse best_over;
}

/// Convert a V4L2 buffer timestamp to `CLOCK_MONOTONIC` nanoseconds, falling back when not monotonic.
pub fn extractTimestampNs(buf_flags: u32, tv_sec: i64, tv_usec: i64, fallback_ns: u64) u64 {
    const ts_type = buf_flags & c.V4L2_BUF_FLAG_TIMESTAMP_MASK;
    if (ts_type != c.V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC) return fallback_ns;
    if (tv_sec < 0 or tv_usec < 0) return fallback_ns;
    const sec: u64 = @intCast(tv_sec);
    const usec: u64 = @intCast(tv_usec);
    const ns = sec *| std.time.ns_per_s +| usec *| std.time.ns_per_us;
    return if (ns > 0) ns else fallback_ns;
}

fn intervalToFps(numerator: u32, denominator: u32) u32 {
    if (numerator == 0 or denominator == 0) return 0;
    return @max(@as(u32, 1), denominator / numerator);
}

fn xioctl(fd: std.posix.fd_t, request: u32, arg: ?*anyopaque) linux.E {
    while (true) {
        const rc = linux.ioctl(fd, request, @intFromPtr(arg));
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        return err;
    }
}

fn stepwisePreferredFps(sw: c.v4l2_frmival_stepwise) ?u32 {
    const max_fps = intervalToFps(sw.min.numerator, sw.min.denominator);
    const min_fps = intervalToFps(sw.max.numerator, sw.max.denominator);
    if (max_fps == 0) return null;
    if (min_fps <= preferred_max_fps and max_fps >= preferred_max_fps) return preferred_max_fps;
    return @min(max_fps, preferred_max_fps);
}

fn recordDiscreteFps(fps: u32, best_fit: *u32, min_over: *u32) void {
    if (fps == 0) return;
    if (fps <= preferred_max_fps) {
        best_fit.* = @max(best_fit.*, fps);
    } else {
        min_over.* = @min(min_over.*, fps);
    }
}

fn queryBestFps(fd: std.posix.fd_t, fourcc: u32, width: u32, height: u32) u32 {
    var best_fit: u32 = 0;
    var min_over: u32 = std.math.maxInt(u32);
    var idx: u32 = 0;

    while (idx < 64) : (idx += 1) {
        var ival: c.v4l2_frmivalenum = std.mem.zeroes(c.v4l2_frmivalenum);
        ival.index = idx;
        ival.pixel_format = fourcc;
        ival.width = width;
        ival.height = height;
        if (xioctl(fd, @intCast(c.VIDIOC_ENUM_FRAMEINTERVALS), &ival) != .SUCCESS) break;

        if (ival.type == c.V4L2_FRMIVAL_TYPE_DISCRETE) {
            const fps = intervalToFps(ival.unnamed_0.discrete.numerator, ival.unnamed_0.discrete.denominator);
            recordDiscreteFps(fps, &best_fit, &min_over);
            continue;
        }
        if (ival.type == c.V4L2_FRMIVAL_TYPE_STEPWISE or ival.type == c.V4L2_FRMIVAL_TYPE_CONTINUOUS) {
            if (stepwisePreferredFps(ival.unnamed_0.stepwise)) |fps| return fps;
            break;
        }
    }

    if (best_fit > 0) return best_fit;
    if (min_over < std.math.maxInt(u32)) return min_over;
    return preferred_max_fps;
}

fn clampStepwiseDim(min_v: u32, max_v: u32, step_v: u32, cap_v: u32) u32 {
    const step = if (step_v == 0) 1 else step_v;
    if (max_v <= cap_v) return max_v;
    if (min_v >= cap_v) return min_v;
    return min_v + ((cap_v - min_v) / step) * step;
}

fn probeModeForFormat(fd: std.posix.fd_t, pix_fmt: PixelFormat) ?CameraMode {
    var modes_buf: [64]CameraMode = undefined;
    var count: usize = 0;
    var idx: u32 = 0;

    while (idx < modes_buf.len) : (idx += 1) {
        var fsize: c.v4l2_frmsizeenum = std.mem.zeroes(c.v4l2_frmsizeenum);
        fsize.index = idx;
        fsize.pixel_format = pix_fmt.fourcc();
        if (xioctl(fd, @intCast(c.VIDIOC_ENUM_FRAMESIZES), &fsize) != .SUCCESS) break;

        if (fsize.type == c.V4L2_FRMSIZE_TYPE_DISCRETE) {
            const w = fsize.unnamed_0.discrete.width;
            const h = fsize.unnamed_0.discrete.height;
            modes_buf[count] = .{
                .pixel_format = pix_fmt,
                .width = w,
                .height = h,
                .fps = queryBestFps(fd, pix_fmt.fourcc(), w, h),
            };
            count += 1;
        } else if (fsize.type == c.V4L2_FRMSIZE_TYPE_STEPWISE or fsize.type == c.V4L2_FRMSIZE_TYPE_CONTINUOUS) {
            const sw = fsize.unnamed_0.stepwise;
            const w = clampStepwiseDim(sw.min_width, sw.max_width, sw.step_width, preferred_max_width);
            const h = clampStepwiseDim(sw.min_height, sw.max_height, sw.step_height, preferred_max_height);
            modes_buf[count] = .{
                .pixel_format = pix_fmt,
                .width = w,
                .height = h,
                .fps = queryBestFps(fd, pix_fmt.fourcc(), w, h),
            };
            count += 1;
            break;
        }
    }

    if (count > 0) return selectBestMode(modes_buf[0..count]);

    // Fallback for drivers that omit VIDIOC_ENUM_FRAMESIZES: inspect current format dimensions.
    var fmt: c.v4l2_format = std.mem.zeroes(c.v4l2_format);
    fmt.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
    if (xioctl(fd, @intCast(c.VIDIOC_G_FMT), &fmt) != .SUCCESS) return null;
    if (fmt.fmt.pix.width == 0 or fmt.fmt.pix.height == 0) return null;
    return .{
        .pixel_format = pix_fmt,
        .width = fmt.fmt.pix.width,
        .height = fmt.fmt.pix.height,
        .fps = preferred_max_fps,
    };
}

fn negotiatePreferredMode(fd: std.posix.fd_t) ?CameraMode {
    var has_mjpg = false;
    var has_yuyv = false;
    var idx: u32 = 0;

    while (idx < 64) : (idx += 1) {
        var fmtdesc: c.v4l2_fmtdesc = std.mem.zeroes(c.v4l2_fmtdesc);
        fmtdesc.index = idx;
        fmtdesc.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        if (xioctl(fd, @intCast(c.VIDIOC_ENUM_FMT), &fmtdesc) != .SUCCESS) break;

        if (fourccToPixelFormat(fmtdesc.pixelformat)) |pf| {
            switch (pf) {
                .mjpg => has_mjpg = true,
                .yuyv => has_yuyv = true,
            }
        }
    }

    if (has_mjpg) {
        if (probeModeForFormat(fd, .mjpg)) |m| return m;
    }
    if (has_yuyv) {
        if (probeModeForFormat(fd, .yuyv)) |m| return m;
    }
    return null;
}

fn cArraySlice(bytes: []const u8) []const u8 {
    const end = std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len;
    return bytes[0..end];
}

fn openVideoDevice(path_z: [:0]const u8) V4l2Error!std.posix.fd_t {
    const fd = c.open(path_z.ptr, c.O_RDWR | c.O_NONBLOCK | c.O_CLOEXEC);
    if (fd < 0) return V4l2Error.OpenFailed;
    return fd;
}

fn probeCameraPath(path_z: [:0]const u8) ?CameraInfo {
    const fd = openVideoDevice(path_z) catch return null;
    defer _ = c.close(fd);

    var cap: c.v4l2_capability = std.mem.zeroes(c.v4l2_capability);
    if (xioctl(fd, @intCast(c.VIDIOC_QUERYCAP), &cap) != .SUCCESS) return null;
    if (!isCaptureCapabilities(effectiveCapabilities(&cap))) return null;

    const mode = negotiatePreferredMode(fd) orelse return null;

    var info = CameraInfo{
        .pixel_format = mode.pixel_format,
        .width = mode.width,
        .height = mode.height,
        .fps = mode.fps,
    };
    info.device.set(path_z);
    info.name.set(cArraySlice(&cap.card));
    info.driver.set(cArraySlice(&cap.driver));
    return info;
}

/// Scan `/dev/video0..63` and return true video-capture cameras with preferred MJPG/YUYV mode.
pub fn listCameras(allocator: std.mem.Allocator) V4l2Error![]CameraInfo {
    var list: std.ArrayList(CameraInfo) = .empty;
    errdefer list.deinit(allocator);

    var path_buf: [32]u8 = undefined;
    for (0..max_video_nodes) |i| {
        const path = std.fmt.bufPrint(path_buf[0 .. path_buf.len - 1], "/dev/video{}", .{i}) catch continue;
        path_buf[path.len] = 0;
        if (probeCameraPath(path_buf[0..path.len :0])) |info| {
            list.append(allocator, info) catch return V4l2Error.OutOfMemory;
        }
    }

    return list.toOwnedSlice(allocator) catch return V4l2Error.OutOfMemory;
}

const MmapBuffer = struct {
    ptr: [*]u8 = undefined,
    len: usize = 0,
};

pub const CapturedFrame = struct {
    capture: *V4l2Capture,
    index: u32,
    data: []const u8,
    pts_ns: u64,
    is_error: bool,
    released: bool = false,

    pub fn release(self: *CapturedFrame) void {
        if (self.released) return;
        self.released = true;
        self.capture.requeueBuffer(self.index);
    }
};

/// Exclusive OwningHandle for V4L2 mmap streaming capture.
pub const V4l2Capture = struct {
    fd: std.posix.fd_t,
    pixel_format: PixelFormat,
    width: u32,
    height: u32,
    fps: u32,
    buffers: [max_mmap_buffers]MmapBuffer = undefined,
    mapped_count: usize = 0,
    streaming: bool = false,

    fn applyFormat(fd: std.posix.fd_t, mode: CameraMode) V4l2Error!CameraMode {
        var fmt: c.v4l2_format = std.mem.zeroes(c.v4l2_format);
        fmt.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        fmt.fmt.pix.width = mode.width;
        fmt.fmt.pix.height = mode.height;
        fmt.fmt.pix.pixelformat = mode.pixel_format.fourcc();
        fmt.fmt.pix.field = c.V4L2_FIELD_NONE;

        if (xioctl(fd, @intCast(c.VIDIOC_S_FMT), &fmt) != .SUCCESS) {
            return V4l2Error.FormatSetFailed;
        }
        const actual_pf = fourccToPixelFormat(fmt.fmt.pix.pixelformat) orelse return V4l2Error.UnsupportedFormat;
        if (fmt.fmt.pix.width == 0 or fmt.fmt.pix.height == 0) return V4l2Error.FormatSetFailed;

        var actual_fps = mode.fps;
        var stream_param: c.v4l2_streamparm = std.mem.zeroes(c.v4l2_streamparm);
        stream_param.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        stream_param.parm.capture.timeperframe.numerator = 1;
        stream_param.parm.capture.timeperframe.denominator = if (mode.fps > 0) mode.fps else preferred_max_fps;
        if (xioctl(fd, @intCast(c.VIDIOC_S_PARM), &stream_param) == .SUCCESS) {
            const negotiated = intervalToFps(
                stream_param.parm.capture.timeperframe.numerator,
                stream_param.parm.capture.timeperframe.denominator,
            );
            if (negotiated > 0) actual_fps = negotiated;
        }

        return .{
            .pixel_format = actual_pf,
            .width = fmt.fmt.pix.width,
            .height = fmt.fmt.pix.height,
            .fps = actual_fps,
        };
    }

    fn mapAndQueueBuffers(self: *V4l2Capture) V4l2Error!void {
        var req: c.v4l2_requestbuffers = std.mem.zeroes(c.v4l2_requestbuffers);
        req.count = max_mmap_buffers;
        req.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        req.memory = c.V4L2_MEMORY_MMAP;
        if (xioctl(self.fd, @intCast(c.VIDIOC_REQBUFS), &req) != .SUCCESS or req.count < 2) {
            return V4l2Error.BufferRequestFailed;
        }

        const count: usize = @min(@as(usize, req.count), max_mmap_buffers);
        for (0..count) |i| {
            var buf: c.v4l2_buffer = std.mem.zeroes(c.v4l2_buffer);
            buf.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
            buf.memory = c.V4L2_MEMORY_MMAP;
            buf.index = @intCast(i);
            if (xioctl(self.fd, @intCast(c.VIDIOC_QUERYBUF), &buf) != .SUCCESS) {
                return V4l2Error.BufferQueryFailed;
            }

            const mapped = c.mmap(
                null,
                buf.length,
                c.PROT_READ | c.PROT_WRITE,
                c.MAP_SHARED,
                self.fd,
                @intCast(buf.m.offset),
            );
            if (mapped == c.MAP_FAILED) return V4l2Error.MmapFailed;

            self.buffers[i] = .{
                .ptr = @ptrCast(mapped),
                .len = buf.length,
            };
            self.mapped_count = i + 1;

            if (xioctl(self.fd, @intCast(c.VIDIOC_QBUF), &buf) != .SUCCESS) {
                return V4l2Error.QueueFailed;
            }
        }
    }

    pub fn init(device_path: []const u8) V4l2Error!V4l2Capture {
        if (device_path.len == 0 or device_path.len >= 256 or std.mem.indexOfScalar(u8, device_path, 0) != null) {
            return V4l2Error.InvalidDevicePath;
        }
        var path_buf: [256]u8 = undefined;
        @memcpy(path_buf[0..device_path.len], device_path);
        path_buf[device_path.len] = 0;

        var raw_fd = try openVideoDevice(path_buf[0..device_path.len :0]);
        errdefer if (raw_fd >= 0) {
            _ = c.close(raw_fd);
        };

        var cap: c.v4l2_capability = std.mem.zeroes(c.v4l2_capability);
        if (xioctl(raw_fd, @intCast(c.VIDIOC_QUERYCAP), &cap) != .SUCCESS) return V4l2Error.NotCaptureDevice;
        if (!isCaptureCapabilities(effectiveCapabilities(&cap))) return V4l2Error.NotCaptureDevice;

        const preferred = negotiatePreferredMode(raw_fd) orelse return V4l2Error.UnsupportedFormat;
        const actual = try applyFormat(raw_fd, preferred);

        var self = V4l2Capture{
            .fd = raw_fd,
            .pixel_format = actual.pixel_format,
            .width = actual.width,
            .height = actual.height,
            .fps = actual.fps,
        };
        // Ownership transferred to `self`; disarm raw fd cleanup to prevent double-close.
        raw_fd = -1;
        errdefer self.deinit();

        try self.mapAndQueueBuffers();

        var buf_type: c_int = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        if (xioctl(self.fd, @intCast(c.VIDIOC_STREAMON), &buf_type) != .SUCCESS) {
            return V4l2Error.StreamStartFailed;
        }
        self.streaming = true;
        return self;
    }

    pub fn deinit(self: *V4l2Capture) void {
        if (self.streaming) {
            var buf_type: c_int = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
            _ = xioctl(self.fd, @intCast(c.VIDIOC_STREAMOFF), &buf_type);
            self.streaming = false;
        }
        for (0..self.mapped_count) |i| {
            _ = c.munmap(self.buffers[i].ptr, self.buffers[i].len);
        }
        self.mapped_count = 0;
        if (self.fd >= 0) {
            _ = c.close(self.fd);
            self.fd = -1;
        }
    }

    fn requeueBuffer(self: *V4l2Capture, index: u32) void {
        if (!self.streaming or index >= self.mapped_count) return;
        var buf: c.v4l2_buffer = std.mem.zeroes(c.v4l2_buffer);
        buf.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        buf.memory = c.V4L2_MEMORY_MMAP;
        buf.index = index;
        const err = xioctl(self.fd, @intCast(c.VIDIOC_QBUF), &buf);
        if (err != .SUCCESS) {
            std.log.warn("v4l2: requeue buffer {} failed: {s}", .{ index, @tagName(err) });
        }
    }

    fn waitReadable(self: *const V4l2Capture, stop_fd: ?std.posix.fd_t, timeout_ms: i32) V4l2Error!void {
        var pfds = [_]std.posix.pollfd{
            .{ .fd = self.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = stop_fd orelse -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const nfds: usize = if (stop_fd != null) 2 else 1;
        const ready = std.posix.poll(pfds[0..nfds], timeout_ms) catch return V4l2Error.PollFailed;
        if (nfds == 2 and (pfds[1].revents & std.posix.POLL.IN) != 0) return V4l2Error.Stopped;
        if (ready == 0) return V4l2Error.Timeout;
        if ((pfds[0].revents & (std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL)) != 0) {
            return V4l2Error.DeviceDisconnected;
        }
    }

    /// Wait for the next frame and dequeue its mmap buffer. Caller must invoke `frame.release()`.
    pub fn acquireFrame(self: *V4l2Capture, stop_fd: ?std.posix.fd_t, timeout_ms: i32) V4l2Error!CapturedFrame {
        try self.waitReadable(stop_fd, timeout_ms);

        var buf: c.v4l2_buffer = std.mem.zeroes(c.v4l2_buffer);
        buf.type = c.V4L2_BUF_TYPE_VIDEO_CAPTURE;
        buf.memory = c.V4L2_MEMORY_MMAP;
        const err = xioctl(self.fd, @intCast(c.VIDIOC_DQBUF), &buf);
        if (err == .AGAIN) return V4l2Error.Timeout;
        if (err == .NODEV or err == .IO) return V4l2Error.DeviceDisconnected;
        if (err != .SUCCESS) return V4l2Error.DequeueFailed;

        if (buf.index >= self.mapped_count) {
            self.requeueBuffer(buf.index);
            return V4l2Error.DequeueFailed;
        }

        const slot = self.buffers[buf.index];
        const used: usize = @min(@as(usize, buf.bytesused), slot.len);
        const pts_ns = extractTimestampNs(
            buf.flags,
            @intCast(buf.timestamp.tv_sec),
            @intCast(buf.timestamp.tv_usec),
            common.clock.monotonicNs(),
        );

        return .{
            .capture = self,
            .index = buf.index,
            .data = slot.ptr[0..used],
            .pts_ns = pts_ns,
            .is_error = (buf.flags & c.V4L2_BUF_FLAG_ERROR) != 0,
        };
    }
};

test "isCaptureCapabilities filters metadata nodes and prefers device_caps" {
    const cap_video: u32 = c.V4L2_CAP_VIDEO_CAPTURE;
    const cap_meta: u32 = c.V4L2_CAP_META_CAPTURE;
    const cap_stream: u32 = c.V4L2_CAP_STREAMING;
    const cap_dev: u32 = c.V4L2_CAP_DEVICE_CAPS;

    var meta_cap: c.v4l2_capability = std.mem.zeroes(c.v4l2_capability);
    meta_cap.capabilities = cap_video | cap_meta | cap_stream | cap_dev;
    meta_cap.device_caps = cap_meta | cap_stream;
    try std.testing.expect(!isCaptureCapabilities(effectiveCapabilities(&meta_cap)));

    var video_cap: c.v4l2_capability = std.mem.zeroes(c.v4l2_capability);
    video_cap.capabilities = cap_video | cap_stream | cap_dev;
    video_cap.device_caps = cap_video | cap_stream;
    try std.testing.expect(isCaptureCapabilities(effectiveCapabilities(&video_cap)));

    var legacy_cap: c.v4l2_capability = std.mem.zeroes(c.v4l2_capability);
    legacy_cap.capabilities = cap_video | cap_stream;
    try std.testing.expect(isCaptureCapabilities(effectiveCapabilities(&legacy_cap)));
}

test "selectBestMode prefers highest resolution up to 720p30 and falls back cleanly" {
    const ugreen_modes = [_]CameraMode{
        .{ .pixel_format = .mjpg, .width = 2560, .height = 1440, .fps = 30 },
        .{ .pixel_format = .mjpg, .width = 1920, .height = 1080, .fps = 30 },
        .{ .pixel_format = .mjpg, .width = 1280, .height = 720, .fps = 15 },
        .{ .pixel_format = .mjpg, .width = 1280, .height = 720, .fps = 30 },
        .{ .pixel_format = .mjpg, .width = 640, .height = 480, .fps = 30 },
    };
    const best = selectBestMode(&ugreen_modes).?;
    try std.testing.expectEqual(@as(u32, 1280), best.width);
    try std.testing.expectEqual(@as(u32, 720), best.height);
    try std.testing.expectEqual(@as(u32, 30), best.fps);

    const hi_only = [_]CameraMode{
        .{ .pixel_format = .mjpg, .width = 3840, .height = 2160, .fps = 30 },
        .{ .pixel_format = .mjpg, .width = 1920, .height = 1080, .fps = 30 },
    };
    const fallback = selectBestMode(&hi_only).?;
    try std.testing.expectEqual(@as(u32, 1920), fallback.width);
    try std.testing.expectEqual(@as(u32, 1080), fallback.height);

    try std.testing.expect(selectBestMode(&.{}) == null);
}

test "extractTimestampNs converts monotonic V4L2 timestamps and falls back otherwise" {
    const mono = extractTimestampNs(c.V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC, 12, 345_000, 999);
    try std.testing.expectEqual(@as(u64, 12_345_000_000), mono);

    const non_mono = extractTimestampNs(c.V4L2_BUF_FLAG_TIMESTAMP_UNKNOWN, 12, 345_000, 999);
    try std.testing.expectEqual(@as(u64, 999), non_mono);

    const neg = extractTimestampNs(c.V4L2_BUF_FLAG_TIMESTAMP_MONOTONIC, -1, 0, 777);
    try std.testing.expectEqual(@as(u64, 777), neg);
}

test "fourccToPixelFormat and V4l2Capture invalid path validation" {
    try std.testing.expectEqual(PixelFormat.mjpg, fourccToPixelFormat(c.V4L2_PIX_FMT_MJPEG).?);
    try std.testing.expectEqual(PixelFormat.yuyv, fourccToPixelFormat(c.V4L2_PIX_FMT_YUYV).?);
    try std.testing.expect(fourccToPixelFormat(0x12345678) == null);
    try std.testing.expectEqualStrings("MJPG", PixelFormat.mjpg.name());
    try std.testing.expectEqualStrings("YUYV", PixelFormat.yuyv.name());

    try std.testing.expectError(V4l2Error.InvalidDevicePath, V4l2Capture.init(""));
    try std.testing.expectError(V4l2Error.OpenFailed, V4l2Capture.init("/dev/video_wlrec_nonexistent"));

    const padded = [_]u8{ 'U', 'V', 'C', 0, 'X', 'Y' };
    try std.testing.expectEqualStrings("UVC", cArraySlice(&padded));
    const full = [_]u8{ 'A', 'B', 'C' };
    try std.testing.expectEqualStrings("ABC", cArraySlice(&full));
}
