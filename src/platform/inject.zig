//! Text injection router — TODO(P1).
//! ① paste_restore: save pasteboard → write + ConcealedType → CGEventPost
//!   ⌘V → restore after ~300ms. ② type_unicode: CGEventKeyboardSetUnicodeString
//!   ~20-char chunks. ③ ax_insert: kAXSelectedTextAttribute.
//! Re-probe focus immediately before injecting; secure → .secure_field,
//! nothing editable → .no_target (caller shows card; text already on clipboard).

const std = @import("std");
const contracts = @import("../contracts.zig");

pub fn injectText(text: []const u8, method: ?contracts.InjectMethod) contracts.InjectOutcome {
    _ = text;
    _ = method; // TODO(P1)
    return .failed;
}

test {
    std.testing.refAllDecls(@This());
}
