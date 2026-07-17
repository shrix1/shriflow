//! Global hotkeys via one session CGEventTap (P1).
//! keyDown/keyUp/flagsChanged on a dedicated thread + run loop (OS callbacks
//! off the UI thread → Bridge). Binding {Fn/Globe via kCGEventFlagMaskSecondaryFn}
//! | {modifiers+keycode}; consume the Fn event to suppress the system Globe
//! action; hold-vs-tap (< contracts.hold_tap_threshold_ms); Esc while active →
//! .cancel; auto re-enable on kCGEventTapDisabledByTimeout; capture-next-binding
//! mode → .binding_captured.

const std = @import("std");
const contracts = @import("../contracts.zig");
const native_sdk = @import("native_sdk");
const mac = @import("mac.zig");
const bus = @import("bus.zig");

const kVK_Escape: u16 = 53;

/// Pure hold-vs-tap disambiguator (unit-testable state machine).
pub const HoldTap = struct {
    down_at_ms: u64 = 0,
    is_down: bool = false,

    pub fn onDown(self: *HoldTap, at_ms: u64) void {
        self.down_at_ms = at_ms;
        self.is_down = true;
    }

    /// Returns .tap for a quick press, .up for a hold release.
    pub fn onUp(self: *HoldTap, at_ms: u64) contracts.HotkeyAction {
        self.is_down = false;
        return if (at_ms -| self.down_at_ms < contracts.hold_tap_threshold_ms) .tap else .up;
    }
};

// -------------------------------------------------- pure binding logic (tested)

pub const Mods = struct {
    cmd: bool = false,
    opt: bool = false,
    ctrl: bool = false,
    shift: bool = false,
};

pub fn modsFromFlags(flags: mac.CGEventFlags) Mods {
    return .{
        .cmd = flags & mac.kCGEventFlagMaskCommand != 0,
        .opt = flags & mac.kCGEventFlagMaskAlternate != 0,
        .ctrl = flags & mac.kCGEventFlagMaskControl != 0,
        .shift = flags & mac.kCGEventFlagMaskShift != 0,
    };
}

pub fn flagsHaveFn(flags: mac.CGEventFlags) bool {
    return flags & mac.kCGEventFlagMaskSecondaryFn != 0;
}

/// Does a keyDown (keycode + current modifier flags) satisfy a chord binding?
/// Requires an exact modifier match so ⌥Space never fires on ⌘⌥Space.
pub fn matchesChord(binding: contracts.Binding, keycode: u16, flags: mac.CGEventFlags) bool {
    if (binding.kind != .chord) return false;
    if (binding.key_code != keycode) return false;
    const m = modsFromFlags(flags);
    return m.cmd == binding.cmd and m.opt == binding.opt and
        m.ctrl == binding.ctrl and m.shift == binding.shift;
}

/// Build a Binding from a captured event (settings recorder). Fn alone (no
/// other modifier, no key) → the Fn binding; otherwise a modifiers+key chord.
pub fn bindingFromEvent(keycode: u16, flags: mac.CGEventFlags, is_flags_changed: bool) contracts.Binding {
    const m = modsFromFlags(flags);
    if (is_flags_changed and flagsHaveFn(flags) and !m.cmd and !m.opt and !m.ctrl and !m.shift) {
        return .{ .kind = .fn_key };
    }
    return .{
        .kind = .chord,
        .key_code = keycode,
        .cmd = m.cmd,
        .opt = m.opt,
        .ctrl = m.ctrl,
        .shift = m.shift,
    };
}

// ---------------------------------------------------------------- session tap

/// Owns the single CGEventTap. Config (bindings, capture/esc modes) is read on
/// the tap thread and written from the loop thread — guarded by `mutex` for
/// bindings and atomics for the mode flags.
pub const Tap = struct {
    poster: bus.Poster = .{},

    mutex: bus.SpinLock = .{},
    dictation: contracts.Binding = .{ .kind = .fn_key },
    paste_last: contracts.Binding = .{ .kind = .chord, .key_code = 9, .opt = true, .shift = true },

    capture: std.atomic.Value(bool) = .init(false),
    esc_armed: std.atomic.Value(bool) = .init(false),
    running: std.atomic.Value(bool) = .init(false),

    // Tap-thread-owned session state (only touched inside the callback).
    hold: HoldTap = .{},
    down_active: bool = false,
    active_keycode: u16 = 0,
    fn_down: bool = false,

    port: mac.CFMachPortRef = null,
    run_loop: mac.CFRunLoopRef = null,
    thread: ?std.Thread = null,

    pub fn bind(self: *Tap, poster: bus.Poster) void {
        self.poster = poster;
    }

    pub fn setDictation(self: *Tap, b: contracts.Binding) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.dictation = b;
    }
    pub fn setPasteLast(self: *Tap, b: contracts.Binding) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.paste_last = b;
    }
    fn bindings(self: *Tap) struct { dictation: contracts.Binding, paste_last: contracts.Binding } {
        self.mutex.lock();
        defer self.mutex.unlock();
        return .{ .dictation = self.dictation, .paste_last = self.paste_last };
    }

    pub fn captureNext(self: *Tap) void {
        self.capture.store(true, .release);
    }
    /// The recorder was dismissed (Cancel / navigated away). Without this the
    /// tap stays armed and CONSUMES the next key pressed anywhere in macOS,
    /// silently rebinding it.
    pub fn captureCancel(self: *Tap) void {
        self.capture.store(false, .release);
    }
    pub fn setEscArmed(self: *Tap, v: bool) void {
        self.esc_armed.store(v, .release);
    }

    pub fn start(self: *Tap) void {
        if (self.thread != null) return;
        self.thread = std.Thread.spawn(.{}, threadMain, .{self}) catch null;
    }

    pub fn stop(self: *Tap) void {
        if (self.run_loop) |rl| mac.CFRunLoopStop(rl);
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn threadMain(self: *Tap) void {
        const mask = mac.maskBit(mac.kCGEventKeyDown) | mac.maskBit(mac.kCGEventKeyUp) | mac.maskBit(mac.kCGEventFlagsChanged);
        const port = mac.CGEventTapCreate(mac.kCGHIDEventTap, mac.kCGHeadInsertEventTap, mac.kCGEventTapOptionDefault, mask, tapCallback, self);
        if (port == null) {
            // No Accessibility/Input-Monitoring grant yet: surface via the mic
            // error channel so onboarding can prompt (best-effort, no panic).
            self.poster.post(.{ .mic_error = contracts.Buf(160).init("event tap unavailable (grant Accessibility + Input Monitoring)") });
            return;
        }
        self.port = port;
        const src = mac.CFMachPortCreateRunLoopSource(null, port, 0);
        self.run_loop = mac.CFRunLoopGetCurrent();
        mac.CFRunLoopAddSource(self.run_loop, src, mac.kCFRunLoopCommonModes);
        mac.CGEventTapEnable(port, 1);
        self.running.store(true, .release);
        mac.CFRunLoopRun(); // blocks until stop() → CFRunLoopStop
        self.running.store(false, .release);
    }

    /// The tap callback. Returns `event` to pass through, or null to consume.
    fn tapCallback(proxy: mac.CGEventTapProxy, etype: mac.CGEventType, event: mac.CGEventRef, user_info: ?*anyopaque) callconv(.c) mac.CGEventRef {
        _ = proxy;
        const self: *Tap = @ptrCast(@alignCast(user_info.?));

        if (etype == mac.kCGEventTapDisabledByTimeout or etype == mac.kCGEventTapDisabledByUserInput) {
            mac.CGEventTapEnable(self.port, 1); // auto re-enable
            return event;
        }

        const flags = mac.CGEventGetFlags(event);
        const keycode: u16 = @truncate(@as(u64, @bitCast(mac.CGEventGetIntegerValueField(event, mac.kCGKeyboardEventKeycode))));
        const now = native_sdk.monotonicMs();
        const is_down = etype == mac.kCGEventKeyDown;
        const is_up = etype == mac.kCGEventKeyUp;
        const is_flags = etype == mac.kCGEventFlagsChanged;

        // --- capture mode (settings recorder): report the next chord/Fn ---
        if (self.capture.load(.acquire)) {
            if (is_down) {
                self.capture.store(false, .release);
                self.poster.post(.{ .binding_captured = bindingFromEvent(keycode, flags, false) });
                return null; // don't let the captured chord act
            }
            if (is_flags and flagsHaveFn(flags) and !self.fn_down) {
                self.fn_down = true;
                self.capture.store(false, .release);
                self.poster.post(.{ .binding_captured = .{ .kind = .fn_key } });
                return null;
            }
            if (is_flags) self.fn_down = flagsHaveFn(flags);
            return event;
        }

        const cfg = self.bindings();

        // --- Esc while a session is active → cancel (consume) ---
        if (is_down and keycode == kVK_Escape and self.esc_armed.load(.acquire)) {
            self.poster.post(.{ .hotkey = .{ .action = .cancel, .at_ms = now } });
            return null;
        }

        // --- paste-last binding (chord) → one-shot action (consume) ---
        if (is_down and matchesChord(cfg.paste_last, keycode, flags)) {
            self.poster.post(.{ .hotkey = .{ .action = .paste_last, .at_ms = now } });
            return null;
        }

        // --- dictation binding: Fn key ---
        if (cfg.dictation.kind == .fn_key) {
            if (is_flags) {
                const now_fn = flagsHaveFn(flags);
                if (now_fn and !self.fn_down) {
                    self.fn_down = true;
                    self.hold.onDown(now);
                    self.down_active = true;
                    self.poster.post(.{ .hotkey = .{ .action = .down, .at_ms = now } });
                    return null; // suppress the system Globe action
                } else if (!now_fn and self.fn_down) {
                    self.fn_down = false;
                    if (self.down_active) {
                        self.down_active = false;
                        const action = self.hold.onUp(now);
                        self.poster.post(.{ .hotkey = .{ .action = action, .at_ms = now } });
                    }
                    return null;
                }
                // A different modifier changed while Fn state held steady.
                self.fn_down = now_fn;
            }
            return event;
        }

        // --- dictation binding: modifiers+key chord ---
        if (is_down and !self.down_active and matchesChord(cfg.dictation, keycode, flags)) {
            self.down_active = true;
            self.active_keycode = keycode;
            self.hold.onDown(now);
            self.poster.post(.{ .hotkey = .{ .action = .down, .at_ms = now } });
            return null;
        }
        if (is_up and self.down_active and keycode == self.active_keycode) {
            self.down_active = false;
            const action = self.hold.onUp(now);
            self.poster.post(.{ .hotkey = .{ .action = action, .at_ms = now } });
            return null;
        }
        // Swallow auto-repeat keyDowns of our held chord key.
        if (is_down and self.down_active and keycode == self.active_keycode) return null;

        return event;
    }
};

// -------------------------------------------------------------------- tests

test "hold vs tap threshold" {
    var ht = HoldTap{};
    ht.onDown(1000);
    try std.testing.expectEqual(contracts.HotkeyAction.tap, ht.onUp(1000 + contracts.hold_tap_threshold_ms - 1));
    ht.onDown(2000);
    try std.testing.expectEqual(contracts.HotkeyAction.up, ht.onUp(2000 + contracts.hold_tap_threshold_ms));
}

test "matchesChord requires exact modifiers" {
    const opt_space = contracts.Binding{ .kind = .chord, .key_code = 49, .opt = true };
    try std.testing.expect(matchesChord(opt_space, 49, mac.kCGEventFlagMaskAlternate));
    // wrong key
    try std.testing.expect(!matchesChord(opt_space, 48, mac.kCGEventFlagMaskAlternate));
    // extra modifier (⌘ also held) must NOT match
    try std.testing.expect(!matchesChord(opt_space, 49, mac.kCGEventFlagMaskAlternate | mac.kCGEventFlagMaskCommand));
    // missing modifier
    try std.testing.expect(!matchesChord(opt_space, 49, 0));
    // an fn_key binding never matches a chord path
    try std.testing.expect(!matchesChord(.{ .kind = .fn_key }, 49, mac.kCGEventFlagMaskAlternate));
}

test "bindingFromEvent: Fn alone vs chord" {
    const b1 = bindingFromEvent(0, mac.kCGEventFlagMaskSecondaryFn, true);
    try std.testing.expectEqual(contracts.BindingKind.fn_key, b1.kind);

    // ⌥⇧V (keycode 9) → chord with opt+shift
    const b2 = bindingFromEvent(9, mac.kCGEventFlagMaskAlternate | mac.kCGEventFlagMaskShift, false);
    try std.testing.expectEqual(contracts.BindingKind.chord, b2.kind);
    try std.testing.expectEqual(@as(u16, 9), b2.key_code);
    try std.testing.expect(b2.opt and b2.shift and !b2.cmd and !b2.ctrl);

    // Fn WITH another modifier is a chord, not the bare Fn binding.
    const b3 = bindingFromEvent(9, mac.kCGEventFlagMaskSecondaryFn | mac.kCGEventFlagMaskCommand, false);
    try std.testing.expectEqual(contracts.BindingKind.chord, b3.kind);
}

test "captureCancel disarms an armed recorder" {
    var tap = Tap{};
    tap.captureNext();
    try std.testing.expect(tap.capture.load(.acquire));
    tap.captureCancel();
    try std.testing.expect(!tap.capture.load(.acquire));
}

test "modsFromFlags maps every modifier bit" {
    const all = mac.kCGEventFlagMaskCommand | mac.kCGEventFlagMaskAlternate | mac.kCGEventFlagMaskControl | mac.kCGEventFlagMaskShift;
    const m = modsFromFlags(all);
    try std.testing.expect(m.cmd and m.opt and m.ctrl and m.shift);
    const none = modsFromFlags(0);
    try std.testing.expect(!none.cmd and !none.opt and !none.ctrl and !none.shift);
}
