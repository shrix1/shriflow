//! Shared macOS C-API externs for the platform layer (P1).
//! Hand-declared (the SDK's own style — it uses no @cImport) so the exact
//! surface we depend on is explicit and both the exe and the headless test
//! module link identically. Only CoreGraphics event-tap reading, AX, and
//! IOKit-HID live here; NSPasteboard / AudioUnit / AVFoundation / NSPanel and
//! all main-thread-only Obj-C live in panel_shim.m behind C entry points.
//!
//! Frameworks: CoreFoundation, CoreGraphics, ApplicationServices, IOKit — all
//! linked by build.zig on BOTH the exe and the Debug test module.

const std = @import("std");

// ------------------------------------------------------------ CoreFoundation

pub const Boolean = u8;
pub const CFIndex = c_long;
pub const CFTypeRef = ?*anyopaque;
pub const CFAllocatorRef = ?*anyopaque;
pub const CFStringRef = ?*anyopaque;
pub const CFDictionaryRef = ?*anyopaque;
pub const CFBooleanRef = ?*anyopaque;
pub const CFRunLoopRef = ?*anyopaque;
pub const CFRunLoopSourceRef = ?*anyopaque;
pub const CFMachPortRef = ?*anyopaque;

pub const kCFStringEncodingUTF8: u32 = 0x0800_0100;

pub extern "c" fn CFRelease(cf: CFTypeRef) void;
pub extern "c" fn CFStringCreateWithBytes(
    alloc: CFAllocatorRef,
    bytes: [*]const u8,
    num_bytes: CFIndex,
    encoding: u32,
    is_external: Boolean,
) CFStringRef;
pub extern "c" fn CFStringGetCString(
    str: CFStringRef,
    buffer: [*]u8,
    buffer_size: CFIndex,
    encoding: u32,
) Boolean;
pub extern "c" fn CFStringGetLength(str: CFStringRef) CFIndex;

pub extern "c" fn CFRunLoopGetCurrent() CFRunLoopRef;
pub extern "c" fn CFRunLoopRun() void;
pub extern "c" fn CFRunLoopStop(rl: CFRunLoopRef) void;
pub extern "c" fn CFRunLoopAddSource(rl: CFRunLoopRef, source: CFRunLoopSourceRef, mode: CFStringRef) void;
pub extern "c" fn CFMachPortCreateRunLoopSource(alloc: CFAllocatorRef, port: CFMachPortRef, order: CFIndex) CFRunLoopSourceRef;
pub extern "c" const kCFRunLoopCommonModes: CFStringRef;

/// Make a CFString from a Zig slice. Caller CFReleases. Returns null on failure.
pub fn cfString(s: []const u8) CFStringRef {
    return CFStringCreateWithBytes(null, s.ptr, @intCast(s.len), kCFStringEncodingUTF8, 0);
}

/// Copy a CFString into `buf`; returns the slice actually written (empty on
/// failure). Safe for names/roles/bundle ids.
pub fn cfToSlice(str: CFStringRef, buf: []u8) []const u8 {
    if (str == null or buf.len == 0) return buf[0..0];
    if (CFStringGetCString(str, buf.ptr, @intCast(buf.len), kCFStringEncodingUTF8) == 0) return buf[0..0];
    const n = std.mem.indexOfScalar(u8, buf, 0) orelse buf.len;
    return buf[0..n];
}

// -------------------------------------------------- CoreGraphics event tap
// (hotkeys.zig owns the session tap; only reading + tap lifecycle here.)

pub const CGEventRef = ?*anyopaque;
pub const CGEventTapProxy = ?*anyopaque;
pub const CGEventType = u32;
pub const CGEventMask = u64;
pub const CGEventFlags = u64;
pub const CGEventField = u32;
pub const CGEventSourceRef = ?*anyopaque;

pub const kCGEventKeyDown: CGEventType = 10;
pub const kCGEventKeyUp: CGEventType = 11;
pub const kCGEventFlagsChanged: CGEventType = 12;
/// Delivered by the OS when a slow callback disables the tap; we re-enable.
pub const kCGEventTapDisabledByTimeout: CGEventType = 0xFFFF_FFFE;
pub const kCGEventTapDisabledByUserInput: CGEventType = 0xFFFF_FFFF;

pub const kCGKeyboardEventKeycode: CGEventField = 9;

// CGEventFlags bits (Carbon/CG modifier masks).
pub const kCGEventFlagMaskShift: CGEventFlags = 1 << 17;
pub const kCGEventFlagMaskControl: CGEventFlags = 1 << 18;
pub const kCGEventFlagMaskAlternate: CGEventFlags = 1 << 19; // Option
pub const kCGEventFlagMaskCommand: CGEventFlags = 1 << 20;
pub const kCGEventFlagMaskSecondaryFn: CGEventFlags = 1 << 23; // Fn / Globe

// Tap location / placement / options.
pub const kCGHIDEventTap: u32 = 0; // earliest point — needed to suppress Globe
pub const kCGSessionEventTap: u32 = 1;
pub const kCGHeadInsertEventTap: u32 = 0;
pub const kCGEventTapOptionDefault: u32 = 0; // active: may modify/consume
pub const kCGEventTapOptionListenOnly: u32 = 1;

pub const CGEventTapCallBack = *const fn (
    proxy: CGEventTapProxy,
    event_type: CGEventType,
    event: CGEventRef,
    user_info: ?*anyopaque,
) callconv(.c) CGEventRef;

pub extern "c" fn CGEventTapCreate(
    tap: u32,
    place: u32,
    options: u32,
    events_of_interest: CGEventMask,
    callback: CGEventTapCallBack,
    user_info: ?*anyopaque,
) CFMachPortRef;
pub extern "c" fn CGEventTapEnable(tap: CFMachPortRef, enable: Boolean) void;
pub extern "c" fn CGEventGetType(event: CGEventRef) CGEventType;
pub extern "c" fn CGEventGetFlags(event: CGEventRef) CGEventFlags;
pub extern "c" fn CGEventGetIntegerValueField(event: CGEventRef, field: CGEventField) i64;

/// The bit for one event type in a CGEventMask.
pub fn maskBit(t: CGEventType) CGEventMask {
    return @as(CGEventMask, 1) << @intCast(t);
}

// -------------------------------------------------------- ApplicationServices
// AXUIElement focus probe + text insertion (focus.zig / inject.zig).

pub const AXUIElementRef = ?*anyopaque;
pub const AXError = i32;
pub const kAXErrorSuccess: AXError = 0;

pub extern "c" fn AXUIElementCreateSystemWide() AXUIElementRef;
pub extern "c" fn AXUIElementCopyAttributeValue(element: AXUIElementRef, attribute: CFStringRef, value: *CFTypeRef) AXError;
pub extern "c" fn AXUIElementSetAttributeValue(element: AXUIElementRef, attribute: CFStringRef, value: CFTypeRef) AXError;
pub extern "c" fn AXUIElementIsAttributeSettable(element: AXUIElementRef, attribute: CFStringRef, settable: *Boolean) AXError;
pub extern "c" fn AXIsProcessTrustedWithOptions(options: CFDictionaryRef) Boolean;
pub extern "c" const kAXTrustedCheckOptionPrompt: CFStringRef;

// Minimal CoreFoundation dictionary construction for the AX prompt options
// (`{kAXTrustedCheckOptionPrompt: true}`). Null callbacks are fine for a
// short-lived dict that outlives no keys/values we own.
pub extern "c" const kCFBooleanTrue: CFBooleanRef;
pub extern "c" fn CFDictionaryCreate(
    alloc: CFAllocatorRef,
    keys: [*]const ?*const anyopaque,
    values: [*]const ?*const anyopaque,
    num: CFIndex,
    key_cbs: ?*const anyopaque,
    value_cbs: ?*const anyopaque,
) CFDictionaryRef;

/// Build `{kAXTrustedCheckOptionPrompt: true}` and ask whether the process is
/// AX-trusted, prompting the user to grant if not. Returns current trust.
pub fn axRequestTrustPrompt() bool {
    const keys = [_]?*const anyopaque{@ptrCast(kAXTrustedCheckOptionPrompt)};
    const values = [_]?*const anyopaque{@ptrCast(kCFBooleanTrue)};
    const dict = CFDictionaryCreate(null, &keys, &values, 1, null, null);
    defer if (dict != null) CFRelease(dict);
    return AXIsProcessTrustedWithOptions(dict) != 0;
}

// ---------------------------------------------------------------- IOKit HID
// Input Monitoring (event-tap) permission (permissions.zig).

pub const IOHIDRequestType = u32;
pub const IOHIDAccessType = u32;
pub const kIOHIDRequestTypeListenEvent: IOHIDRequestType = 1;
pub const kIOHIDAccessTypeGranted: IOHIDAccessType = 0;
pub const kIOHIDAccessTypeDenied: IOHIDAccessType = 1;
pub const kIOHIDAccessTypeUnknown: IOHIDAccessType = 2;

pub extern "c" fn IOHIDCheckAccess(request: IOHIDRequestType) IOHIDAccessType;
pub extern "c" fn IOHIDRequestAccess(request: IOHIDRequestType) Boolean;

test "maskBit packs the right bits" {
    try std.testing.expectEqual(@as(CGEventMask, 1) << 10, maskBit(kCGEventKeyDown));
    try std.testing.expectEqual(@as(CGEventMask, 1) << 12, maskBit(kCGEventFlagsChanged));
}
