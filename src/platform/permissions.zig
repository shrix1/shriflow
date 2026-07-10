//! TCC permissions (P1).
//! Microphone (AVCaptureDevice via the shim), Accessibility
//! (AXIsProcessTrustedWithOptions), Input Monitoring
//! (IOHIDCheckAccess/IOHIDRequestAccess). Requests may prompt; mic is async and
//! its result arrives through the Bridge. Deep links to the System Settings
//! panes for the onboarding flow.

const std = @import("std");
const contracts = @import("../contracts.zig");
const mac = @import("mac.zig");
const bus = @import("bus.zig");

const MicResultCb = *const fn (ctx: ?*anyopaque, granted: c_int) callconv(.c) void;

extern fn shriflow_mic_auth_status() c_int;
extern fn shriflow_mic_request(cb: MicResultCb, ctx: ?*anyopaque) void;
extern fn shriflow_open_url(url: [*]const u8, len: usize) void;

// ------------------------------------------------------ pure mapping (tested)

/// AVAuthorizationStatus → PermState (0 notDetermined, 1 restricted, 2 denied,
/// 3 authorized). "not determined" is `unknown` so onboarding still offers the
/// request button; "restricted" is treated as denied.
pub fn mapMicStatus(av: c_int) contracts.PermState {
    return switch (av) {
        3 => .granted,
        1, 2 => .denied,
        else => .unknown,
    };
}

/// IOHIDAccessType → PermState.
pub fn mapHidAccess(a: mac.IOHIDAccessType) contracts.PermState {
    return switch (a) {
        mac.kIOHIDAccessTypeGranted => .granted,
        mac.kIOHIDAccessTypeDenied => .denied,
        else => .unknown,
    };
}

// --------------------------------------------------------------------- check

pub fn check(kind: contracts.PermKind) contracts.PermState {
    return switch (kind) {
        .accessibility => if (mac.AXIsProcessTrustedWithOptions(null) != 0) .granted else .denied,
        .input_monitoring => mapHidAccess(mac.IOHIDCheckAccess(mac.kIOHIDRequestTypeListenEvent)),
        .microphone => mapMicStatus(shriflow_mic_auth_status()),
    };
}

pub fn settingsPaneUrl(kind: contracts.PermKind) []const u8 {
    return switch (kind) {
        .microphone => "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone",
        .accessibility => "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
        .input_monitoring => "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent",
    };
}

pub fn openPane(kind: contracts.PermKind) void {
    const url = settingsPaneUrl(kind);
    shriflow_open_url(url.ptr, url.len);
}

// ----------------------------------------------------------------- requester

/// Posts `.permission` events for request results + re-checks. Accessibility
/// and Input Monitoring resolve synchronously (prompt + immediate re-check);
/// Microphone is async — its completion posts from the AV callback thread.
pub const Requester = struct {
    poster: bus.Poster = .{},

    pub fn bind(self: *Requester, poster: bus.Poster) void {
        self.poster = poster;
    }

    pub fn request(self: *Requester, kind: contracts.PermKind) void {
        switch (kind) {
            .microphone => shriflow_mic_request(onMic, self),
            .accessibility => {
                _ = mac.axRequestTrustPrompt(); // shows the "grant" prompt
                self.emit(.accessibility);
            },
            .input_monitoring => {
                _ = mac.IOHIDRequestAccess(mac.kIOHIDRequestTypeListenEvent);
                self.emit(.input_monitoring);
            },
        }
    }

    /// Re-check all three (e.g. on app activation) and post the states.
    pub fn checkAll(self: *Requester) void {
        self.emit(.microphone);
        self.emit(.accessibility);
        self.emit(.input_monitoring);
    }

    fn emit(self: *Requester, kind: contracts.PermKind) void {
        self.poster.post(.{ .permission = .{ .kind = kind, .state = check(kind) } });
    }

    fn onMic(ctx: ?*anyopaque, granted: c_int) callconv(.c) void {
        const self: *Requester = @ptrCast(@alignCast(ctx.?));
        self.poster.post(.{ .permission = .{
            .kind = .microphone,
            .state = if (granted != 0) .granted else .denied,
        } });
    }
};

// -------------------------------------------------------------------- tests

test "mic status mapping" {
    try std.testing.expectEqual(contracts.PermState.granted, mapMicStatus(3));
    try std.testing.expectEqual(contracts.PermState.denied, mapMicStatus(2));
    try std.testing.expectEqual(contracts.PermState.denied, mapMicStatus(1));
    try std.testing.expectEqual(contracts.PermState.unknown, mapMicStatus(0));
}

test "hid access mapping" {
    try std.testing.expectEqual(contracts.PermState.granted, mapHidAccess(mac.kIOHIDAccessTypeGranted));
    try std.testing.expectEqual(contracts.PermState.denied, mapHidAccess(mac.kIOHIDAccessTypeDenied));
    try std.testing.expectEqual(contracts.PermState.unknown, mapHidAccess(mac.kIOHIDAccessTypeUnknown));
}

test "pane urls" {
    try std.testing.expect(std.mem.endsWith(u8, settingsPaneUrl(.accessibility), "Privacy_Accessibility"));
    try std.testing.expect(std.mem.endsWith(u8, settingsPaneUrl(.microphone), "Privacy_Microphone"));
    try std.testing.expect(std.mem.endsWith(u8, settingsPaneUrl(.input_monitoring), "Privacy_ListenEvent"));
}
