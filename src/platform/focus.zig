//! Focused-element probe via AXUIElement (P1).
//! System-wide → kAXFocusedUIElementAttribute; editable roles / AXValue
//! settability; kAXSecureTextField subrole → secure; per-app quirks table
//! (terminals prefer type_unicode). Runs on the loop thread (probe is
//! infrequent — once per dictation, re-probed just before injection).

const std = @import("std");
const contracts = @import("../contracts.zig");
const mac = @import("mac.zig");

extern fn shriflow_frontmost_bundle_id(buf: [*]u8, cap: usize) usize;
extern fn shriflow_frontmost_app_name(buf: [*]u8, cap: usize) usize;

/// Per-app injection overrides (P1 seeds; P5 extends from the QA matrix).
pub fn preferredMethod(bundle_id: []const u8) ?contracts.InjectMethod {
    const typed_apps = [_][]const u8{ "com.apple.Terminal", "com.googlecode.iterm2" };
    for (typed_apps) |app| {
        if (std.mem.eql(u8, bundle_id, app)) return .type_unicode;
    }
    return null;
}

// ------------------------------------------------------ pure classification

pub const Classification = struct { editable: bool, secure: bool };

const editable_roles = [_][]const u8{
    "AXTextField", "AXTextArea", "AXComboBox", "AXSearchField",
};

/// Decide editable/secure from the AX role, subrole, and AXValue settability.
/// Secure fields are editable-but-never-inject (subrole AXSecureTextField).
/// A settable AXValue covers web contentEditable / custom text roles.
pub fn classify(role: []const u8, subrole: []const u8, value_settable: bool) Classification {
    const secure = std.mem.eql(u8, subrole, "AXSecureTextField");
    if (secure) return .{ .editable = true, .secure = true };
    for (editable_roles) |r| {
        if (std.mem.eql(u8, role, r)) return .{ .editable = true, .secure = false };
    }
    return .{ .editable = value_settable, .secure = false };
}

// ----------------------------------------------------------------- AX probe

fn copyStringAttr(element: mac.AXUIElementRef, attr: []const u8, buf: []u8) []const u8 {
    const cf_attr = mac.cfString(attr);
    defer if (cf_attr != null) mac.CFRelease(cf_attr);
    var value: mac.CFTypeRef = null;
    if (mac.AXUIElementCopyAttributeValue(element, cf_attr, &value) != mac.kAXErrorSuccess) return buf[0..0];
    defer if (value != null) mac.CFRelease(value);
    return mac.cfToSlice(value, buf);
}

/// Probe the system-wide focused element. Never panics: any AX failure yields
/// `ax_ok = false` (injection treats that as no_target).
pub fn probe() contracts.FocusInfo {
    var info: contracts.FocusInfo = .{};

    // Frontmost app identity (from NSWorkspace via the shim) — cheap + robust.
    var bundle_buf: [128]u8 = undefined;
    const bn = shriflow_frontmost_bundle_id(&bundle_buf, bundle_buf.len);
    info.app_bundle_id.set(bundle_buf[0..bn]);
    var name_buf: [64]u8 = undefined;
    const nn = shriflow_frontmost_app_name(&name_buf, name_buf.len);
    info.app_name.set(name_buf[0..nn]);

    const system = mac.AXUIElementCreateSystemWide();
    if (system == null) {
        info.ax_ok = false;
        return info;
    }
    defer mac.CFRelease(system);

    const cf_focused = mac.cfString("AXFocusedUIElement");
    defer if (cf_focused != null) mac.CFRelease(cf_focused);
    var focused: mac.CFTypeRef = null;
    if (mac.AXUIElementCopyAttributeValue(system, cf_focused, &focused) != mac.kAXErrorSuccess or focused == null) {
        // No focused element reachable (or Accessibility not granted).
        info.ax_ok = false;
        return info;
    }
    defer mac.CFRelease(focused);
    const element: mac.AXUIElementRef = focused;

    var role_buf: [48]u8 = undefined;
    const role = copyStringAttr(element, "AXRole", &role_buf);
    info.role.set(role);
    var subrole_buf: [48]u8 = undefined;
    const subrole = copyStringAttr(element, "AXSubrole", &subrole_buf);

    // Is AXValue settable? (covers web contentEditable and custom fields.)
    var settable: mac.Boolean = 0;
    const cf_value = mac.cfString("AXValue");
    defer if (cf_value != null) mac.CFRelease(cf_value);
    _ = mac.AXUIElementIsAttributeSettable(element, cf_value, &settable);

    const c = classify(role, subrole, settable != 0);
    info.editable = c.editable;
    info.secure = c.secure;
    info.ax_ok = role.len > 0;
    return info;
}

/// AX insertion path (inject method .ax_insert): set the focused element's
/// AXSelectedText, which most Cocoa text views honor as "replace selection /
/// insert at caret". Returns false on any AX failure (caller falls back).
pub fn insertViaAX(text: []const u8) bool {
    const system = mac.AXUIElementCreateSystemWide();
    if (system == null) return false;
    defer mac.CFRelease(system);

    const cf_focused = mac.cfString("AXFocusedUIElement");
    defer if (cf_focused != null) mac.CFRelease(cf_focused);
    var focused: mac.CFTypeRef = null;
    if (mac.AXUIElementCopyAttributeValue(system, cf_focused, &focused) != mac.kAXErrorSuccess or focused == null) return false;
    defer mac.CFRelease(focused);

    const cf_sel = mac.cfString("AXSelectedText");
    defer if (cf_sel != null) mac.CFRelease(cf_sel);
    const cf_text = mac.cfString(text);
    defer if (cf_text != null) mac.CFRelease(cf_text);
    if (cf_text == null) return false;

    return mac.AXUIElementSetAttributeValue(focused, cf_sel, cf_text) == mac.kAXErrorSuccess;
}

// -------------------------------------------------------------------- tests

test "terminal apps prefer typing" {
    try std.testing.expectEqual(contracts.InjectMethod.type_unicode, preferredMethod("com.apple.Terminal").?);
    try std.testing.expectEqual(@as(?contracts.InjectMethod, null), preferredMethod("com.google.Chrome"));
}

test "classify: editable text roles" {
    try std.testing.expect(classify("AXTextField", "", false).editable);
    try std.testing.expect(classify("AXTextArea", "", false).editable);
    try std.testing.expect(!classify("AXTextField", "", false).secure);
}

test "classify: secure field is editable but flagged secure" {
    const c = classify("AXTextField", "AXSecureTextField", false);
    try std.testing.expect(c.editable and c.secure);
}

test "classify: settable AXValue makes an unknown role editable" {
    try std.testing.expect(classify("AXWebArea", "", true).editable);
    try std.testing.expect(!classify("AXButton", "", false).editable);
}
