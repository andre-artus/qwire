//! qwire: the SVG renderer and math typesetter, and the modules they share.
//!
//! Apps import `svg` and/or `math` (and `css`, `draw`, `diag` if they want them):
//!
//!     const qwire = b.dependency("qwire", .{ .target = target, .optimize = optimize });
//!     exe.root_module.addImport("svg", qwire.module("svg"));
//!
//! The `qwire` executable (tools/) is for testing and debugging; apps never depend on it.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{
        .default_target = .{ .cpu_arch = .x86_64, .os_tag = .windows, .abi = .gnu },
    });
    const optimize = b.standardOptimizeOption(.{});

    // ------------------------------------------------------------ library modules
    const diag = b.addModule("diag", .{
        .root_source_file = b.path("src/diag.zig"),
        .target = target,
        .optimize = optimize,
    });
    const win = b.addModule("win", .{
        .root_source_file = b.path("src/win/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    for ([_][]const u8{ "kernel32", "ole32", "d2d1", "d3d11", "dwrite", "xmllite", "shlwapi" }) |lib| {
        win.linkSystemLibrary(lib, .{});
    }
    const css = b.addModule("css", .{
        .root_source_file = b.path("src/css/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "diag", .module = diag }},
    });
    const draw = b.addModule("draw", .{
        .root_source_file = b.path("src/draw/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
        },
    });
    const font = b.addModule("font", .{
        .root_source_file = b.path("src/font/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
            .{ .name = "draw", .module = draw },
        },
    });
    const svg = b.addModule("svg", .{
        .root_source_file = b.path("src/svg/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
            .{ .name = "css", .module = css },
            .{ .name = "font", .module = font },
            .{ .name = "draw", .module = draw },
        },
    });
    const math = b.addModule("math", .{
        .root_source_file = b.path("src/math/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
            .{ .name = "css", .module = css },
            .{ .name = "font", .module = font },
            .{ .name = "draw", .module = draw },
        },
    });

    // ------------------------------------------------------------ the qwire tool (SVG)
    const tool = b.createModule(.{
        .root_source_file = b.path("tools/cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
            .{ .name = "draw", .module = draw },
            .{ .name = "css", .module = css },
            .{ .name = "svg", .module = svg },
        },
    });
    const exe = b.addExecutable(.{ .name = "qwire", .root_module = tool });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.setCwd(b.path("."));
    run_cmd.addPassthruArgs();
    b.step("run", "Run the qwire SVG tool: zig build run -- svg in.svg out.png").dependOn(&run_cmd.step);

    // ------------------------------------------------------------ the qwire-math tool (separate exe)
    const math_tool = b.createModule(.{
        .root_source_file = b.path("tools/math_cli.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "diag", .module = diag },
            .{ .name = "win", .module = win },
            .{ .name = "draw", .module = draw },
            .{ .name = "css", .module = css },
            .{ .name = "math", .module = math },
        },
    });
    const math_exe = b.addExecutable(.{ .name = "qwire-math", .root_module = math_tool });
    b.installArtifact(math_exe);

    const run_math_cmd = b.addRunArtifact(math_exe);
    run_math_cmd.step.dependOn(b.getInstallStep());
    run_math_cmd.setCwd(b.path("."));
    run_math_cmd.addPassthruArgs();
    b.step("run-math", "Run the qwire-math testbed CLI: zig build run-math -- render \"\\frac{a}{b}\" out.png").dependOn(&run_math_cmd.step);

    // ------------------------------------------------------------ tests
    // Unit tests of every module, then the approved-baseline regression for both libraries.
    const test_step = b.step("test", "Unit tests and the approved-baseline regression");
    const unit_step = b.step("unit", "Unit tests only");
    for ([_]*std.Build.Module{ diag, win, css, font, draw, svg, math, tool, math_tool }) |m| {
        const t = b.addTest(.{ .root_module = m });
        const run_t = b.addRunArtifact(t);
        unit_step.dependOn(&run_t.step);
        test_step.dependOn(&run_t.step);
    }
    const regression = b.addRunArtifact(exe);
    regression.setCwd(b.path("."));
    regression.addArgs(&.{ "run", "--check" });
    regression.step.dependOn(unit_step);
    test_step.dependOn(&regression.step);

    const math_regression = b.addRunArtifact(math_exe);
    math_regression.setCwd(b.path("."));
    math_regression.addArgs(&.{ "run", "--check" });
    math_regression.step.dependOn(unit_step);
    test_step.dependOn(&math_regression.step);
}
