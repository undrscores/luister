const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });

    // Makes the C declarations of miniaudio available to Zig, as the import "c".
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(b.path("vendor"));
    c.linkSystemLibrary("dbus-1", .{});

    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{.{ .name = "c", .module = c.createModule() }},
    });

    // What `luister --version` says; nix/package.nix passes both.
    const options = b.addOptions();
    options.addOption([]const u8, "version", b.option([]const u8, "version", "Version number") orelse "dev");
    options.addOption(?[]const u8, "commit", b.option([]const u8, "commit", "Commit it is built from"));
    module.addOptions("build_options", options);

    module.addIncludePath(b.path("vendor"));
    module.addCSourceFile(.{
        .file = b.path("src/miniaudio.c"),
        // Code of others: always fast, and without Zig's extra checks for C.
        .flags = &.{ "-O2", "-fno-sanitize=undefined" },
    });
    module.linkSystemLibrary("libpulse", .{});
    module.linkSystemLibrary("alsa", .{});
    module.linkSystemLibrary("dbus-1", .{});

    const exe = b.addExecutable(.{ .name = "luister", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run luister").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}
