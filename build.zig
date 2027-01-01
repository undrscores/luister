const std = @import("std");

/// The parts of Wayland that the window uses.
const protocols = [_]struct { []const u8, []const u8 }{
    .{ "xdg-shell", "stable/xdg-shell/xdg-shell.xml" },
    .{ "viewporter", "stable/viewporter/viewporter.xml" },
    .{ "fractional-scale-v1", "staging/fractional-scale/fractional-scale-v1.xml" },
    .{ "cursor-shape-v1", "staging/cursor-shape/cursor-shape-v1.xml" },
    .{ "tablet-v2", "stable/tablet/tablet-v2.xml" }, // (cursor-shape refers to it)
    .{ "xdg-activation-v1", "staging/xdg-activation/xdg-activation-v1.xml" },
    .{ "xdg-decoration-unstable-v1", "unstable/xdg-decoration/xdg-decoration-unstable-v1.xml" },
};

const libraries = [_][]const u8{
    "dbus-1",      "wayland-client", "xkbcommon", "fontconfig",    "freetype2",
    "libavformat", "libavcodec",     "libavutil", "libswresample", "libswscale",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });

    // Makes the C declarations of the libraries available to Zig, as the import "c".
    const c = b.addTranslateC(.{
        .root_source_file = b.path("src/c.h"),
        .target = target,
        .optimize = optimize,
    });
    c.addIncludePath(b.path("vendor"));
    for (libraries) |name| c.linkSystemLibrary(name, .{});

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
    module.addCSourceFile(.{ .file = b.path("src/ff.c"), .flags = &.{"-O2"} });
    module.linkSystemLibrary("libpulse", .{});
    module.linkSystemLibrary("alsa", .{});
    for (libraries) |name| module.linkSystemLibrary(name, .{});
    for (protocols) |protocol| {
        const name, const xml = protocol;
        c.addIncludePath(scan(b, "client-header", xml, b.fmt("{s}-client-protocol.h", .{name})).dirname());
        module.addCSourceFile(.{ .file = scan(b, "private-code", xml, b.fmt("{s}-protocol.c", .{name})) });
    }

    const exe = b.addExecutable(.{ .name = "luister", .root_module = module });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run luister").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = module });
    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
}

fn scan(b: *std.Build, kind: []const u8, xml: []const u8, out_name: []const u8) std.Build.LazyPath {
    const cmd = b.addSystemCommand(&.{
        "sh",                                                                                              "-c",
        "exec wayland-scanner \"$1\" \"$(pkg-config --variable=pkgdatadir wayland-protocols)/$2\" \"$3\"", "sh",
        kind,                                                                                              xml,
    });
    return cmd.addOutputFileArg(out_name);
}
