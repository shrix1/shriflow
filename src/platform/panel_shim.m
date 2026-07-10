// Shriflow Obj-C shim — the only Obj-C in the app.
// P0: proves the .m compile/link path and exposes activation-policy control.
// P1 extends this file with: non-activating NSPanel HUD host (Path B),
// NSWindow level/collectionBehavior munging (Path A), pasteboard
// save/restore with org.nspasteboard.ConcealedType, and screen geometry.

#import <AppKit/AppKit.h>

// Pure-C linkage probe: safe to call from headless tests (touches no NSApp).
int shriflow_shim_version(void) { return 1; }

// Menu-bar-only (accessory) mode: hides the Dock icon. Call on the main
// thread after NSApp exists. P3 flips this once onboarding completes.
void shriflow_set_activation_policy_accessory(void) {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}

void shriflow_set_activation_policy_regular(void) {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
}
