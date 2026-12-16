const std = @import("std");

fn linkSystemLibs(mod: *std.Build.Module) void {
    mod.linkSystemLibrary("sdl3", .{});
    mod.linkSystemLibrary("gbm", .{});
    mod.linkSystemLibrary("egl", .{});
    mod.linkSystemLibrary("glesv2", .{});
    mod.linkSystemLibrary("va", .{});
    mod.linkSystemLibrary("va-drm", .{});
    mod.linkSystemLibrary("drm", .{});
    mod.linkSystemLibrary("avformat", .{});
    mod.linkSystemLibrary("avcodec", .{});
    mod.linkSystemLibrary("avfilter", .{});
    mod.linkSystemLibrary("avutil", .{});
    mod.linkSystemLibrary("freetype2", .{});
    mod.linkSystemLibrary("fontconfig", .{});
    mod.link_libc = true;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const translate_c = b.addTranslateC(.{
        .root_source_file = b.path("src/c/c_deps.h"),
        .target = target,
        .optimize = optimize,
    });
    translate_c.addSystemIncludePath(.{ .cwd_relative = "/usr/include/freetype2" });
    const c_mod = translate_c.createModule();

    const engine_mod = b.createModule(.{
        .root_source_file = b.path("../renderer/src/lib.zig"),
        .target = target,
        .optimize = optimize,
    });
    engine_mod.addImport("c", c_mod);
    engine_mod.addAnonymousImport("compose_frag", .{
        .root_source_file = b.path("../shaders/compose.frag"),
    });
    engine_mod.addAnonymousImport("layer_frag", .{
        .root_source_file = b.path("../shaders/layer.frag"),
    });
    linkSystemLibs(engine_mod);

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    root_mod.addImport("c", c_mod);
    root_mod.addImport("engine", engine_mod);
    root_mod.addAnonymousImport("lucide_ttf", .{
        .root_source_file = b.path("assets/lucide-subset.ttf"),
    });
    linkSystemLibs(root_mod);

    const exe = b.addExecutable(.{
        .name = "wlrec-studio",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run wlrec-studio");
    run_step.dependOn(&run_cmd.step);

    const unit_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    unit_mod.addImport("c", c_mod);
    unit_mod.addImport("engine", engine_mod);
    unit_mod.addAnonymousImport("lucide_ttf", .{
        .root_source_file = b.path("assets/lucide-subset.ttf"),
    });
    linkSystemLibs(unit_mod);

    const unit_tests = b.addTest(.{ .root_module = unit_mod });
    const run_tests = b.addRunArtifact(unit_tests);
    const test_step = b.step("test", "Run wlrec-studio unit tests");
    test_step.dependOn(&run_tests.step);
}
