//! This build belongs to your app, written once by `native eject`:
//! the `native` CLI drives this file through `zig build`.
//! `addAppArtifacts` wires the standard app build (executable, run, test,
//! -Dplatform/-Dautomation/-Doptimize flags); we extend it with the
//! Shriflow platform shim (Obj-C), extra macOS frameworks, and — behind
//! `-Dlocal-stt` — the vendored whisper.cpp local engine (wired in P2b).

const std = @import("std");
const native_sdk = @import("native_sdk");

pub fn build(b: *std.Build) void {
    const local_stt = b.option(bool, "local-stt", "Compile the whisper.cpp local STT engine") orelse false;

    const artifacts = native_sdk.addAppArtifacts(b, b.dependency("native_sdk", .{}), .{ .name = "shriflow" });

    const build_opts = b.addOptions();
    build_opts.addOption(bool, "local_stt", local_stt);
    const build_opts_mod = build_opts.createModule();

    // exe and tests may share one module (same optimize mode) or not; extend
    // each distinct module exactly once.
    const exe_mod = artifacts.exe.root_module;
    const test_mod = artifacts.tests.root_module;
    extendModule(b, exe_mod, build_opts_mod);
    if (test_mod != exe_mod) extendModule(b, test_mod, build_opts_mod);
}

fn extendModule(b: *std.Build, mod: *std.Build.Module, build_opts_mod: *std.Build.Module) void {
    mod.addImport("shriflow_build", build_opts_mod);

    const target = mod.resolved_target orelse return;
    if (target.result.os.tag != .macos) return;

    // Obj-C shim: activation policy, NSPanel host (P1), pasteboard save/restore
    // helpers. AppKit/AVFoundation/Accelerate are already linked by the SDK's
    // linkPlatform; add what the dictation platform layer needs beyond that.
    // Flags mirror the SDK's own appkit_host.m recipe (addAppArtifacts sets
    // b.sysroot from xcrun before we run).
    const sdk_include = if (b.sysroot) |sysroot| b.fmt("-I{s}/usr/include", .{sysroot}) else "";
    const objc_flags: []const []const u8 = if (b.sysroot) |sysroot|
        &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", "-mmacosx-version-min=11.0", "-isysroot", sysroot, sdk_include }
    else
        &.{ "-fobjc-arc", "-fno-sanitize=builtin", "-ObjC", "-mmacosx-version-min=11.0" };
    mod.addCSourceFile(.{
        .file = b.path("src/platform/panel_shim.m"),
        .flags = objc_flags,
    });
    // linkPlatform only adds the framework search path to the exe module;
    // the Debug test/model-contract module needs it too (duplicate adds on
    // the exe module are harmless).
    if (b.sysroot) |sysroot| {
        mod.addFrameworkPath(.{ .cwd_relative = b.pathJoin(&.{ sysroot, "System/Library/Frameworks" }) });
    }
    mod.linkFramework("AppKit", .{}); // shim (NSApp/NSPanel); exe gets it from linkPlatform, tests need it here
    mod.linkFramework("ApplicationServices", .{}); // AXUIElement*
    mod.linkFramework("CoreGraphics", .{}); // CGEventTap / CGEventPost
    mod.linkFramework("AudioToolbox", .{}); // AudioUnit HAL mic capture
    mod.linkFramework("IOKit", .{}); // IOHIDCheckAccess (Input Monitoring)

    // P2b wires vendor/whisper.cpp sources + Metal here behind local_stt.
}
