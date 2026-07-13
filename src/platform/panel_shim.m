// Shriflow Obj-C shim — the only Obj-C in the app (P0 seeded, P1 owns).
//
// Hosts every main-thread-only / Obj-C-heavy macOS integration behind flat C
// entry points the Zig platform modules call:
//   * activation policy (Dock hide/show), quit, open URL           [misc]
//   * Bridge fast-path hop: dispatch a fn onto the main queue        [module.zig]
//   * frontmost app bundle-id / name                                 [focus.zig]
//   * pasteboard save/restore (+ ConcealedType), ⌘V, unicode typing  [inject.zig]
//   * HUD: a NON-ACTIVATING NSPanel (Path B) drawn from theme tokens [panel.zig]
//   * mic: AudioUnit HAL capture (16 kHz mono f32) + hot-swap        [mic.zig]
//   * mic permission via AVFoundation (dlopen'd, keeps the headless  [permissions.zig]
//     test link free of an AVFoundation dependency)
//
// Threading: HUD + pasteboard + activation run on the main thread (called from
// the loop's update). The mic render callback runs on CoreAudio's realtime
// thread and only touches a lock-free ring; a drain timer hands batches to Zig.

// This TU pulls a much newer macOS SDK (26.x) than the build's deployment
// target (11.0) under `-I<sysroot>/usr/include`, so a handful of SDK-HEADER
// diagnostics (not our code) surface as errors: plain-C nullability gaps
// (signal.h), an objc-header pragma naming a warning group this clang lacks,
// and dispatch/queue.h declarations gated to macOS 14+. Silence exactly those
// SDK-header groups for the whole unit; our own code stays fully checked.
#pragma clang diagnostic ignored "-Wnullability-completeness"
#pragma clang diagnostic ignored "-Wunknown-warning-option"
#pragma clang diagnostic ignored "-Wunknown-pragmas"
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
#pragma clang diagnostic ignored "-Wunguarded-availability"
#pragma clang diagnostic ignored "-Wavailability"
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#pragma clang diagnostic ignored "-Wdeprecated"
#pragma clang diagnostic ignored "-Wnullability"

#import <AppKit/AppKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <CoreAudio/CoreAudio.h>
#import <Security/Security.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <stdatomic.h>

// ---- exported from Zig (panel.zig): theme tokens + tested HUD geometry ----
// WEAK fallbacks: the strong Zig `export fn`s override these in the app + test
// binaries. The check-only `model-contract` build links this shim but does not
// analyze panel.zig (so the Zig symbols are absent there) and never draws the
// HUD, so the stubs just satisfy the linker.
__attribute__((weak)) void shriflow_theme_color(int token, double *r, double *g, double *b, double *a) {
    (void)token;
    *r = 0;
    *g = 0;
    *b = 0;
    *a = 1;
}
__attribute__((weak)) double shriflow_theme_metric(int id) {
    (void)id;
    return 0;
}
__attribute__((weak)) void shriflow_panel_pill_origin(const double *screens, size_t n,
                                                       double cx, double cy, double w, double h,
                                                       double margin, double *ox, double *oy) {
    (void)screens;
    (void)n;
    (void)cx;
    (void)cy;
    (void)w;
    (void)h;
    (void)margin;
    *ox = 0;
    *oy = 0;
}
__attribute__((weak)) float shriflow_wave_gain(float rms) {
    (void)rms;
    return 0;
}
__attribute__((weak)) double shriflow_bar_height(double v, double min_h, double max_h) {
    (void)v;
    (void)max_h;
    return min_h;
}
__attribute__((weak)) double shriflow_bar_x(double left, double right, int n, double bar_w, int i) {
    (void)right;
    (void)n;
    (void)bar_w;
    (void)i;
    return left;
}
__attribute__((weak)) double shriflow_bar_level(const float *levels, int n, int i) {
    if (levels == NULL || i < 0 || i >= n) return 0;
    return levels[i];
}
__attribute__((weak)) int shriflow_panel_pick_screen(const double *screens, size_t n, double cx, double cy) {
    (void)screens;
    (void)n;
    (void)cx;
    (void)cy;
    return 0;
}
__attribute__((weak)) int shriflow_panel_resolve_mode(int placement, int target_is_notched, int builtin_has_notch) {
    (void)placement;
    (void)target_is_notched;
    (void)builtin_has_notch;
    return 0;
}
__attribute__((weak)) int shriflow_panel_notch_layout(double sx, double sy, double sw, double sh,
                                                       double safe_top, double aux_left_w, double aux_right_w,
                                                       double wing_w, double card_h, double *out) {
    (void)sx;
    (void)sy;
    (void)sw;
    (void)sh;
    (void)safe_top;
    (void)aux_left_w;
    (void)aux_right_w;
    (void)wing_w;
    (void)card_h;
    (void)out;
    return 0;
}

// Theme metric ids (mirror panel.zig shriflow_theme_metric).
enum { M_PILL_W = 0, M_PILL_H = 1, M_BOTTOM_MARGIN = 2, M_CARD_W = 3, M_CARD_H = 4, M_RADIUS_PILL = 5, M_RADIUS_CARD = 6,
       M_WAVE_BARS = 7, M_WAVE_BAR_W = 8, M_WAVE_MIN_H = 9, M_WAVE_MAX_H = 10, M_CHIP_DIAM = 11, M_CHIP_PAD = 12, M_WAVE_INNER_PAD = 13,
       M_NOTCH_WING_W = 14, M_NOTCH_BOTTOM_RADIUS = 15, M_NOTCH_BAR_COUNT = 16, M_NOTCH_BAR_W = 17, M_NOTCH_BAR_MIN_H = 18,
       M_NOTCH_BAR_MAX_H = 19, M_NOTCH_WAVE_INNER_PAD = 20, M_NOTCH_CARD_H = 21, M_NOTCH_CARD_RADIUS = 22 };
// Theme color tokens.
enum { C_BG = 0, C_TEXT = 1, C_MUTED = 2, C_CANCEL = 3, C_CONFIRM = 4, C_WAVE = 5, C_ERROR = 6, C_NOTCH_BG = 7 };
// HUD wire states (mirror panel.zig WireState).
enum { HUD_HIDDEN = 0, HUD_RECORDING = 1, HUD_PROCESSING = 2, HUD_SUCCESS = 3, HUD_ERROR = 4, HUD_CARD = 5 };
// Panel actions (mirror contracts.PanelAction ordering).
enum { ACT_CANCEL = 0, ACT_CONFIRM = 1, ACT_COPY = 2, ACT_DISMISS = 3 };

// ============================================================ P0: identity

int shriflow_shim_version(void) { return 2; }

void shriflow_set_activation_policy_accessory(void) {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
}
void shriflow_set_activation_policy_regular(void) {
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
}

// ================================================================ misc glue

// Bridge fast path: run `fn(ctx)` on the AppKit main queue (the loop thread).
// dispatch_async_f takes a bare C function pointer — no block, no ARC capture.
void shriflow_dispatch_async_main(void (*fn)(void *), void *ctx) {
    if (fn == NULL) return;
    dispatch_async_f(dispatch_get_main_queue(), ctx, fn);
}

void shriflow_open_url(const char *utf8, size_t len) {
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        NSURL *url = [NSURL URLWithString:s];
        if (url) [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

void shriflow_quit(void) { [NSApp terminate:nil]; }

static size_t copy_out(NSString *s, char *buf, size_t cap) {
    if (s == nil || cap == 0) return 0;
    const char *c = [s UTF8String];
    if (c == NULL) return 0;
    size_t n = strlen(c);
    if (n > cap) n = cap;
    memcpy(buf, c, n);
    return n;
}

size_t shriflow_frontmost_bundle_id(char *buf, size_t cap) {
    @autoreleasepool {
        NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
        return copy_out(app.bundleIdentifier, buf, cap);
    }
}
size_t shriflow_frontmost_app_name(char *buf, size_t cap) {
    @autoreleasepool {
        NSRunningApplication *app = [[NSWorkspace sharedWorkspace] frontmostApplication];
        return copy_out(app.localizedName, buf, cap);
    }
}

// ==================================================== sound feedback
// Short system sounds for dictation start/stop, played quietly. Ids mirror
// contracts.SoundId / sound.zig. NSSound soundNamed returns a shared cached
// instance; re-playing restarts it (fine for sub-second feedback blips).
// Main-thread only (called from Platform.cmd on the loop thread).

static NSString *const kShriflowSoundNames[] = { @"Pop", @"Bottle", @"Tink", @"Blow", @"Glass", @"Purr" };

void shriflow_play_sound(int id, double volume) {
    if (id < 0 || id >= (int)(sizeof(kShriflowSoundNames) / sizeof(kShriflowSoundNames[0]))) return;
    NSSound *s = [NSSound soundNamed:kShriflowSoundNames[id]];
    if (s == nil) return; // sound missing on this system — silently skip
    [s stop]; // restart if the previous blip is still tailing off
    s.volume = (float)volume;
    [s play];
}

// ==================================================== keychain (API keys)
// Generic-password items, service = contracts.keychain_service. Flat C entry
// points; src/platform/keychain.zig wraps them into the duck-typed Runtime
// that store/keys.zig's Store expects. Keys never touch settings.json/logs.

static NSString *const kShriflowKeychainService = @"com.shriflow.app";

static NSMutableDictionary *keychain_query(const char *account, size_t account_len) {
    NSString *acct = [[NSString alloc] initWithBytes:account length:account_len encoding:NSUTF8StringEncoding];
    if (acct == nil) return nil;
    return [NSMutableDictionary dictionaryWithDictionary:@{
        (__bridge NSString *)kSecClass : (__bridge NSString *)kSecClassGenericPassword,
        (__bridge NSString *)kSecAttrService : kShriflowKeychainService,
        (__bridge NSString *)kSecAttrAccount : acct,
    }];
}

// 0 ok, <0 = -OSStatus of the failing call.
int shriflow_keychain_set(const char *account, size_t account_len,
                          const uint8_t *secret, size_t secret_len) {
    @autoreleasepool {
        NSMutableDictionary *q = keychain_query(account, account_len);
        if (q == nil) return -1;
        NSData *data = [NSData dataWithBytes:secret length:secret_len];
        NSDictionary *update = @{(__bridge NSString *)kSecValueData : data};
        OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)update);
        if (st == errSecItemNotFound) {
            [q addEntriesFromDictionary:update];
            st = SecItemAdd((__bridge CFDictionaryRef)q, NULL);
        }
        return st == errSecSuccess ? 0 : (int)-st;
    }
}

// >=0 bytes copied into out, -1 not-found, -2 other error / truncation.
long shriflow_keychain_get(const char *account, size_t account_len,
                           uint8_t *out, size_t out_cap) {
    @autoreleasepool {
        NSMutableDictionary *q = keychain_query(account, account_len);
        if (q == nil) return -2;
        q[(__bridge NSString *)kSecReturnData] = @YES;
        q[(__bridge NSString *)kSecMatchLimit] = (__bridge NSString *)kSecMatchLimitOne;
        CFTypeRef result = NULL;
        OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)q, &result);
        if (st == errSecItemNotFound) return -1;
        if (st != errSecSuccess || result == NULL) return -2;
        NSData *data = CFBridgingRelease(result);
        if (data.length > out_cap) return -2;
        memcpy(out, data.bytes, data.length);
        return (long)data.length;
    }
}

// 0 ok (including already absent), <0 = -OSStatus.
int shriflow_keychain_delete(const char *account, size_t account_len) {
    @autoreleasepool {
        NSMutableDictionary *q = keychain_query(account, account_len);
        if (q == nil) return -1;
        OSStatus st = SecItemDelete((__bridge CFDictionaryRef)q);
        if (st == errSecSuccess || st == errSecItemNotFound) return 0;
        return (int)-st;
    }
}

// ============================================== injection: pasteboard + keys

static NSArray<NSDictionary<NSString *, NSData *> *> *gPbSnapshot;  // saved items

uint64_t shriflow_pb_change_count(void) {
    return (uint64_t)[[NSPasteboard generalPasteboard] changeCount];
}

// Snapshot every type of every item so we can restore byte-identically.
void shriflow_pb_save(void) {
    @autoreleasepool {
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        NSMutableArray *items = [NSMutableArray array];
        for (NSPasteboardItem *item in pb.pasteboardItems) {
            NSMutableDictionary *d = [NSMutableDictionary dictionary];
            for (NSPasteboardType type in item.types) {
                NSData *data = [item dataForType:type];
                if (data) d[type] = [data copy];
            }
            if (d.count) [items addObject:d];
        }
        gPbSnapshot = items;
    }
}

void shriflow_pb_write_text_concealed(const char *utf8, size_t len) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (text == nil) return;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
        [item setString:text forType:NSPasteboardTypeString];
        // Hint clipboard managers not to persist a dictation payload.
        [item setString:@"" forType:@"org.nspasteboard.ConcealedType"];
        [pb writeObjects:@[ item ]];
    }
}

void shriflow_pb_restore(void) {
    @autoreleasepool {
        if (gPbSnapshot == nil) return;
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        NSMutableArray *items = [NSMutableArray array];
        for (NSDictionary<NSString *, NSData *> *d in gPbSnapshot) {
            NSPasteboardItem *item = [[NSPasteboardItem alloc] init];
            for (NSString *type in d) [item setData:d[type] forType:type];
            [items addObject:item];
        }
        if (items.count) [pb writeObjects:items];
        gPbSnapshot = nil;
    }
}

void shriflow_pb_restore_after_ms(double ms) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(ms * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{ shriflow_pb_restore(); });
}

// Synthetic ⌘V (kVK_ANSI_V = 0x09) via a private HID event source.
void shriflow_send_cmd_v(void) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef down = CGEventCreateKeyboardEvent(src, (CGKeyCode)0x09, true);
    CGEventRef up = CGEventCreateKeyboardEvent(src, (CGKeyCode)0x09, false);
    CGEventSetFlags(down, kCGEventFlagMaskCommand);
    CGEventSetFlags(up, kCGEventFlagMaskCommand);
    CGEventPost(kCGHIDEventTap, down);
    CGEventPost(kCGHIDEventTap, up);
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (src) CFRelease(src);
}

// Type text as unicode in ~20 UTF-16 unit chunks (terminals / paste-hostile).
void shriflow_type_unicode(const char *utf8, size_t len) {
    @autoreleasepool {
        NSString *text = [[NSString alloc] initWithBytes:utf8 length:len encoding:NSUTF8StringEncoding];
        if (text == nil) return;
        NSUInteger total = text.length;  // UTF-16 units
        const NSUInteger chunk = 20;
        CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        for (NSUInteger off = 0; off < total; off += chunk) {
            NSUInteger n = MIN(chunk, total - off);
            unichar buf[20];
            [text getCharacters:buf range:NSMakeRange(off, n)];
            CGEventRef down = CGEventCreateKeyboardEvent(src, 0, true);
            CGEventKeyboardSetUnicodeString(down, n, buf);
            CGEventPost(kCGHIDEventTap, down);
            if (down) CFRelease(down);
            CGEventRef up = CGEventCreateKeyboardEvent(src, 0, false);
            CGEventKeyboardSetUnicodeString(up, n, buf);
            CGEventPost(kCGHIDEventTap, up);
            if (up) CFRelease(up);
        }
        if (src) CFRelease(src);
    }
}

// ==================================================== HUD: Path B NSPanel

static NSColor *themeColor(int token) {
    double r = 0, g = 0, b = 0, a = 1;
    shriflow_theme_color(token, &r, &g, &b, &a);
    return [NSColor colorWithSRGBRed:r green:g blue:b alpha:a];
}

@interface ShriflowHudView : NSView
@end

static NSPanel *gHudPanel;
static ShriflowHudView *gHudView;
static int gHudState = HUD_HIDDEN;
static int gHintNoTarget = 0;
static NSString *gHudText;     // error message or card transcript
static float gBars[16];        // scrolling waveform, newest at the right
static NSTimer *gAnimTimer;
static double gSpinnerPhase;
static void (*gActionCb)(void *, int);
static void *gActionCtx;

// Placement preference (0 auto, 1 notch, 2 bottom — mirrors panel.zig
// Placement) and the mode resolved from it per show (0 bottom, 1 notch).
static int gPlacement = 0;
static int gHudMode = 0;
// Fade-out generation: a show (or newer hide) invalidates an in-flight fade
// so its completion never orders out a panel that came back to life.
static int gHudHideGen = 0;
// Notch layout rects (view-local, from shriflow_panel_notch_layout).
static NSRect gNotchShape, gNotchWing, gNotchDropdown;

// Interactive rects (in view coords), recomputed each draw for hit-testing.
static NSRect gCancelRect, gConfirmRect, gCopyRect, gDismissRect;

// Active wave-bar count: theme-driven per layout mode (10 thick bars in the
// bottom pill, 5 small ones in the notch wing), capped by the gBars[] backing
// store and floored at 1. set_level / hud_tick / draw all read it so they agree.
static int hud_bar_count(void) {
    int n = (int)shriflow_theme_metric(gHudMode == 1 ? M_NOTCH_BAR_COUNT : M_WAVE_BARS);
    if (n > 16) n = 16;
    if (n < 1) n = 1;
    return n;
}

static void hud_fire(int action) {
    if (gActionCb) gActionCb(gActionCtx, action);
}

@implementation ShriflowHudView

- (BOOL)isFlipped { return NO; }  // Cocoa bottom-left, matches geometry math.

// Only claim clicks that land on a live control; everything else falls
// through to the app underneath (the HUD must never block the user).
- (NSView *)hitTest:(NSPoint)point {
    NSPoint p = [self convertPoint:point fromView:nil];
    if (gHudState == HUD_RECORDING) {
        if (NSPointInRect(p, gCancelRect) || NSPointInRect(p, gConfirmRect)) return self;
    } else if (gHudState == HUD_CARD) {
        if (NSPointInRect(p, gCopyRect) || NSPointInRect(p, gDismissRect)) return self;
    }
    return nil;
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    if (gHudState == HUD_RECORDING) {
        if (NSPointInRect(p, gCancelRect)) hud_fire(ACT_CANCEL);
        else if (NSPointInRect(p, gConfirmRect)) hud_fire(ACT_CONFIRM);
    } else if (gHudState == HUD_CARD) {
        if (NSPointInRect(p, gCopyRect)) hud_fire(ACT_COPY);
        else if (NSPointInRect(p, gDismissRect)) hud_fire(ACT_DISMISS);
    }
}

- (void)drawRect:(NSRect)dirty {
    (void)dirty;
    [[NSColor clearColor] set];
    NSRectFill(self.bounds);
    if (gHudState == HUD_HIDDEN) return;

    // Notch overlay (mode resolved per show in hud_position).
    if (gHudMode == 1) {
        [self drawNotch];
        return;
    }

    const double pillW = shriflow_theme_metric(M_PILL_W);
    const double pillH = shriflow_theme_metric(M_PILL_H);
    const double cardW = shriflow_theme_metric(M_CARD_W);
    const double cardH = shriflow_theme_metric(M_CARD_H);
    const double rPill = shriflow_theme_metric(M_RADIUS_PILL);
    const double rCard = shriflow_theme_metric(M_RADIUS_CARD);
    const double W = self.bounds.size.width;

    // The fallback card stands alone at the bottom — no empty pill behind it
    // (recording is over by the time it shows, so an idle pill just reads as a
    // stray oval). Every other state draws the pill.
    if (gHudState == HUD_CARD) {
        NSRect cardRect = NSMakeRect((W - cardW) / 2, 0, cardW, cardH);
        [self drawCard:cardRect radius:rCard];
        return;
    }

    NSRect pillRect = NSMakeRect((W - pillW) / 2, 0, pillW, pillH);
    [self drawPill:pillRect radius:rPill];
}

- (void)drawPill:(NSRect)rect radius:(double)radius {
    // A capsule, never an ellipse: the pill radius is a "fully round" sentinel
    // (999). Passing it straight to both x/y radii makes AppKit clamp each to
    // half its own dimension (width/2 AND height/2) → a rugby-ball oval. Clamp
    // to height/2 ourselves and use it for BOTH axes so the ends are true
    // semicircles and the top/bottom stay flat — the clean Wispr pill.
    const CGFloat r = MIN(radius, rect.size.height / 2.0);
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:r yRadius:r];
    NSColor *fill = (gHudState == HUD_ERROR) ? themeColor(C_ERROR) : themeColor(C_BG);
    [fill set];
    [bg fill];

    const CGFloat chip = shriflow_theme_metric(M_CHIP_DIAM);
    const CGFloat pad = shriflow_theme_metric(M_CHIP_PAD);
    const CGFloat chipY = rect.origin.y + (rect.size.height - chip) / 2;  // vertically centered
    gCancelRect = NSMakeRect(rect.origin.x + pad, chipY, chip, chip);
    gConfirmRect = NSMakeRect(NSMaxX(rect) - pad - chip, chipY, chip, chip);
    gCopyRect = NSZeroRect;
    gDismissRect = NSZeroRect;

    switch (gHudState) {
        case HUD_RECORDING: {
            [self drawCancelChip:gCancelRect];
            [self drawWaveBetween:NSMaxX(gCancelRect) right:NSMinX(gConfirmRect) mid:NSMidY(rect)];
            [self drawConfirmChip:gConfirmRect];
            break;
        }
        case HUD_PROCESSING: {
            [self drawCancelChip:gCancelRect];
            // Spinner/check scale with the pill so shrinking the theme
            // tokens shrinks everything in step.
            [self drawSpinnerAt:NSMakePoint(NSMidX(rect), NSMidY(rect)) radius:rect.size.height * 0.28];
            break;
        }
        case HUD_SUCCESS: {
            [self drawCheckAt:NSMakePoint(NSMidX(rect), NSMidY(rect)) size:rect.size.height * 0.32 width:2.0 color:themeColor(C_CONFIRM)];
            break;
        }
        case HUD_ERROR: {
            [self drawGlyph:@"⚠" at:NSMakePoint(rect.origin.x + 20, NSMidY(rect)) color:[NSColor whiteColor]];
            [self drawText:(gHudText ?: @"Error")
                        in:NSMakeRect(rect.origin.x + 34, rect.origin.y, rect.size.width - 40, rect.size.height)
                     color:[NSColor whiteColor] size:12 align:NSTextAlignmentLeft];
            break;
        }
        default: break;
    }
}

- (void)drawCard:(NSRect)rect radius:(double)radius {
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius yRadius:radius];
    [themeColor(C_BG) set];
    [bg fill];

    NSString *hint = gHintNoTarget ? @"Select a text field, then dictate" : @"Copied to clipboard";
    [self drawText:hint
                in:NSMakeRect(rect.origin.x + 16, NSMaxY(rect) - 28, rect.size.width - 60, 20)
             color:themeColor(C_MUTED) size:12 align:NSTextAlignmentLeft];
    [self drawText:(gHudText ?: @"")
                in:NSMakeRect(rect.origin.x + 16, rect.origin.y + 40, rect.size.width - 32, NSHeight(rect) - 74)
             color:themeColor(C_TEXT) size:13 align:NSTextAlignmentLeft];

    // Copy button (bottom-left) + dismiss ✕ (top-right).
    gCopyRect = NSMakeRect(rect.origin.x + 16, rect.origin.y + 12, 64, 24);
    NSBezierPath *copyBg = [NSBezierPath bezierPathWithRoundedRect:gCopyRect xRadius:6 yRadius:6];
    [themeColor(C_CONFIRM) set];
    [copyBg fill];
    [self drawText:@"Copy" in:gCopyRect color:[NSColor blackColor] size:12 align:NSTextAlignmentCenter];

    gDismissRect = NSMakeRect(NSMaxX(rect) - 30, NSMaxY(rect) - 30, 20, 20);
    [self drawGlyph:@"✕" at:NSMakePoint(NSMidX(gDismissRect), NSMidY(gDismissRect)) color:themeColor(C_MUTED)];
}

// One black body for the notch overlay: square TOP corners (flush with the
// screen edge, merging into the physical housing) and rounded BOTTOM corners
// only — the standard notch-app silhouette.
- (NSBezierPath *)notchBodyPath:(NSRect)r bottomRadius:(CGFloat)rad {
    const CGFloat x0 = NSMinX(r), x1 = NSMaxX(r), y0 = NSMinY(r), y1 = NSMaxY(r);
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(x0, y1)];                       // top-left (square)
    [p lineToPoint:NSMakePoint(x0, y0 + rad)];                 // down the left edge
    [p appendBezierPathWithArcWithCenter:NSMakePoint(x0 + rad, y0 + rad)
                                  radius:rad startAngle:180 endAngle:270];
    [p lineToPoint:NSMakePoint(x1 - rad, y0)];                 // across the bottom
    [p appendBezierPathWithArcWithCenter:NSMakePoint(x1 - rad, y0 + rad)
                                  radius:rad startAngle:270 endAngle:360];
    [p lineToPoint:NSMakePoint(x1, y1)];                       // up the right edge
    [p closePath];                                             // along the top
    return p;
}

// The notch overlay: pure-black wings extending the camera housing. Recording
// ripples a small equalizer in the LEFT wing; processing spins there; success
// flashes a ✓. The fallback card / error message expands as a dropdown BELOW
// the notch (one merged black shape). No chips: Esc cancels, release confirms,
// and every click on the closed shape falls through (rects stay zeroed).
- (void)drawNotch {
    gCancelRect = NSZeroRect;
    gConfirmRect = NSZeroRect;
    gCopyRect = NSZeroRect;
    gDismissRect = NSZeroRect;

    const BOOL open = (gHudState == HUD_CARD || gHudState == HUD_ERROR);
    const CGFloat rad = shriflow_theme_metric(open ? M_NOTCH_CARD_RADIUS : M_NOTCH_BOTTOM_RADIUS);
    NSRect body = open ? NSUnionRect(gNotchShape, gNotchDropdown) : gNotchShape;
    [themeColor(C_NOTCH_BG) set];
    [[self notchBodyPath:body bottomRadius:rad] fill];

    const NSPoint wingMid = NSMakePoint(NSMidX(gNotchWing), NSMidY(gNotchWing));
    switch (gHudState) {
        case HUD_RECORDING: {
            const CGFloat pad = shriflow_theme_metric(M_NOTCH_WAVE_INNER_PAD);
            [self drawBarsFrom:NSMinX(gNotchWing) + pad
                            to:NSMaxX(gNotchWing) - pad
                           mid:wingMid.y
                          barW:shriflow_theme_metric(M_NOTCH_BAR_W)
                          minH:shriflow_theme_metric(M_NOTCH_BAR_MIN_H)
                          maxH:shriflow_theme_metric(M_NOTCH_BAR_MAX_H)];
            break;
        }
        case HUD_PROCESSING:
            [self drawSpinnerAt:wingMid radius:8];
            break;
        case HUD_SUCCESS:
            [self drawCheckAt:wingMid size:6 width:2.0 color:themeColor(C_CONFIRM)];
            break;
        case HUD_ERROR: {
            const NSRect d = gNotchDropdown;
            [self drawGlyph:@"⚠" at:NSMakePoint(NSMinX(d) + 24, NSMaxY(d) - 20) color:themeColor(C_ERROR)];
            [self drawText:(gHudText ?: @"Error")
                        in:NSMakeRect(NSMinX(d) + 40, NSMinY(d) + 12, d.size.width - 56, d.size.height - 28)
                     color:[NSColor whiteColor] size:13 align:NSTextAlignmentLeft];
            break;
        }
        case HUD_CARD: {
            const NSRect d = gNotchDropdown;
            NSString *hint = gHintNoTarget ? @"Select a text field, then dictate" : @"Copied to clipboard";
            [self drawText:hint
                        in:NSMakeRect(NSMinX(d) + 16, NSMaxY(d) - 30, d.size.width - 60, 20)
                     color:themeColor(C_MUTED) size:12 align:NSTextAlignmentLeft];
            [self drawText:(gHudText ?: @"")
                        in:NSMakeRect(NSMinX(d) + 16, NSMinY(d) + 44, d.size.width - 32, d.size.height - 80)
                     color:[NSColor whiteColor] size:13 align:NSTextAlignmentLeft];

            gCopyRect = NSMakeRect(NSMinX(d) + 16, NSMinY(d) + 12, 64, 24);
            NSBezierPath *copyBg = [NSBezierPath bezierPathWithRoundedRect:gCopyRect xRadius:6 yRadius:6];
            [themeColor(C_CONFIRM) set];
            [copyBg fill];
            [self drawText:@"Copy" in:gCopyRect color:[NSColor blackColor] size:12 align:NSTextAlignmentCenter];

            gDismissRect = NSMakeRect(NSMaxX(d) - 30, NSMaxY(d) - 30, 20, 20);
            [self drawGlyph:@"✕" at:NSMakePoint(NSMidX(gDismissRect), NSMidY(gDismissRect)) color:themeColor(C_MUTED)];
            break;
        }
        default:
            break;
    }
}

- (void)drawCancelChip:(NSRect)r {
    [themeColor(C_CANCEL) set];  // subtle gray circle
    [[NSBezierPath bezierPathWithOvalInRect:r] fill];
    // Glyph scales with the chip (~half its diameter).
    [self drawText:@"✕"
                in:NSMakeRect(NSMidX(r) - 10, NSMidY(r) - 10, 20, 20)
             color:themeColor(C_TEXT) size:MAX(10, r.size.width * 0.45) align:NSTextAlignmentCenter];
}
- (void)drawConfirmChip:(NSRect)r {
    [themeColor(C_CONFIRM) set];  // solid white circle
    [[NSBezierPath bezierPathWithOvalInRect:r] fill];
    [self drawCheckAt:NSMakePoint(NSMidX(r), NSMidY(r)) size:r.size.width * 0.21 width:2.5 color:[NSColor blackColor]];
}

// Rounded "equalizer" bars shared by both layouts: n bars of width barW laid
// out with a uniform gap in [l, r] (barX), each rising from its idle nub to
// maxH with the live level (barHeight). Fully rounded ends (cap = w/2).
- (void)drawBarsFrom:(CGFloat)l to:(CGFloat)r mid:(CGFloat)mid barW:(CGFloat)barW minH:(CGFloat)minH maxH:(CGFloat)maxH {
    const int n = hud_bar_count();
    if (r - l <= 0) return;
    const CGFloat cap = barW / 2;
    [themeColor(C_WAVE) set];
    for (int i = 0; i < n; i++) {
        // Neighbor-smoothed level (1-2-1 kernel in panel.zig): dense thin
        // bars + smoothing = one organic Wispr-style wave, not an equalizer.
        CGFloat h = shriflow_bar_height(shriflow_bar_level(gBars, n, i), minH, maxH);
        CGFloat x = shriflow_bar_x(l, r, n, barW, i);
        NSRect bar = NSMakeRect(x, mid - h / 2, barW, h);
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:cap yRadius:cap] fill];
    }
}

// Bottom pill's thick wave between the chips (metrics 8-10, 13).
- (void)drawWaveBetween:(CGFloat)left right:(CGFloat)right mid:(CGFloat)mid {
    const CGFloat innerPad = shriflow_theme_metric(M_WAVE_INNER_PAD);
    [self drawBarsFrom:left + innerPad
                    to:right - innerPad
                   mid:mid
                  barW:shriflow_theme_metric(M_WAVE_BAR_W)
                  minH:shriflow_theme_metric(M_WAVE_MIN_H)
                  maxH:shriflow_theme_metric(M_WAVE_MAX_H)];
}

- (void)drawSpinnerAt:(NSPoint)c radius:(CGFloat)r {
    NSBezierPath *arc = [NSBezierPath bezierPath];
    CGFloat start = gSpinnerPhase * 360;
    [arc appendBezierPathWithArcWithCenter:c radius:r startAngle:start endAngle:start + 270];
    arc.lineWidth = 2.5;
    [themeColor(C_TEXT) set];
    [arc stroke];
}

- (void)drawCheckAt:(NSPoint)c size:(CGFloat)s width:(CGFloat)lw color:(NSColor *)color {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(c.x - s, c.y)];
    [p lineToPoint:NSMakePoint(c.x - s * 0.25, c.y - s * 0.7)];
    [p lineToPoint:NSMakePoint(c.x + s, c.y + s * 0.7)];
    p.lineWidth = lw;
    p.lineCapStyle = NSLineCapStyleRound;
    p.lineJoinStyle = NSLineJoinStyleRound;
    [color set];
    [p stroke];
}

- (void)drawGlyph:(NSString *)g at:(NSPoint)c color:(NSColor *)color {
    [self drawText:g in:NSMakeRect(c.x - 10, c.y - 10, 20, 20) color:color size:13 align:NSTextAlignmentCenter];
}

- (void)drawText:(NSString *)s in:(NSRect)rect color:(NSColor *)color size:(CGFloat)size align:(NSTextAlignment)align {
    if (s.length == 0) return;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = align;
    ps.lineBreakMode = NSLineBreakByTruncatingTail;
    NSDictionary *attrs = @{
        NSFontAttributeName : [NSFont systemFontOfSize:size],
        NSForegroundColorAttributeName : color,
        NSParagraphStyleAttributeName : ps,
    };
    // Vertically center a single line within rect.
    NSSize sz = [s sizeWithAttributes:attrs];
    NSRect r = rect;
    if (sz.height < rect.size.height) {
        r.origin.y += (rect.size.height - sz.height) / 2;
        r.size.height = sz.height;
    }
    [s drawInRect:r withAttributes:attrs];
}
@end

static void hud_position(void); // observer block below re-anchors on screen changes

static void hud_ensure_panel(void) {
    if (gHudPanel != nil) return;
    double pw = shriflow_theme_metric(M_CARD_W);
    double ph = shriflow_theme_metric(M_PILL_H) + 12 + shriflow_theme_metric(M_CARD_H);
    NSRect frame = NSMakeRect(0, 0, pw, ph);
    gHudPanel = [[NSPanel alloc] initWithContentRect:frame
                                           styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                             backing:NSBackingStoreBuffered
                                               defer:NO];
    gHudPanel.opaque = NO;
    gHudPanel.backgroundColor = [NSColor clearColor];
    gHudPanel.hasShadow = YES;
    gHudPanel.level = NSStatusWindowLevel;               // above normal windows
    gHudPanel.ignoresMouseEvents = NO;                   // buttons need clicks
    gHudPanel.hidesOnDeactivate = NO;
    gHudPanel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                                   NSWindowCollectionBehaviorFullScreenAuxiliary |
                                   NSWindowCollectionBehaviorStationary |
                                   NSWindowCollectionBehaviorIgnoresCycle;
    gHudView = [[ShriflowHudView alloc] initWithFrame:frame];
    gHudPanel.contentView = gHudView;

    // Re-anchor on display connect/disconnect or resolution changes (never
    // cache screen geometry). Debounced — the notification can fire several
    // times in quick succession during one change.
    static int gScreenGen = 0;
    [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                      object:nil
                                                       queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(NSNotification *note) {
        (void)note;
        const int gen = ++gScreenGen;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)),
                       dispatch_get_main_queue(), ^{
            if (gen != gScreenGen || gHudState == HUD_HIDDEN) return;
            hud_position();
            [gHudView setNeedsDisplay:YES];
        });
    }];
}

// Compute the frontmost app window's center in Cocoa (bottom-left) coords.
static BOOL hud_frontmost_center(double *cx, double *cy) {
    NSRunningApplication *front = [[NSWorkspace sharedWorkspace] frontmostApplication];
    pid_t pid = front ? front.processIdentifier : 0;
    NSArray *windows = CFBridgingRelease(CGWindowListCopyWindowInfo(
        kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
    double primaryH = [[NSScreen screens] firstObject].frame.size.height;
    for (NSDictionary *w in windows) {  // front-to-back order
        NSNumber *owner = w[(__bridge NSString *)kCGWindowOwnerPID];
        NSNumber *layer = w[(__bridge NSString *)kCGWindowLayer];
        if (layer.intValue != 0) continue;          // skip menus/overlays
        if (pid != 0 && owner.intValue != pid) continue;
        NSDictionary *b = w[(__bridge NSString *)kCGWindowBounds];
        CGRect bounds;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)b, &bounds)) continue;
        if (bounds.size.width < 40 || bounds.size.height < 40) continue;
        *cx = bounds.origin.x + bounds.size.width / 2;
        *cy = primaryH - (bounds.origin.y + bounds.size.height / 2);  // flip
        return YES;
    }
    return NO;
}

static void hud_position(void) {
    // Gather screen frames (Cocoa coords) into a flat array for the Zig picker.
    NSArray<NSScreen *> *screens = [NSScreen screens];
    double buf[32];
    NSUInteger n = MIN(screens.count, (NSUInteger)8);
    for (NSUInteger i = 0; i < n; i++) {
        NSRect f = screens[i].frame;
        buf[i * 4 + 0] = f.origin.x;
        buf[i * 4 + 1] = f.origin.y;
        buf[i * 4 + 2] = f.size.width;
        buf[i * 4 + 3] = f.size.height;
    }
    double cx, cy;
    if (!hud_frontmost_center(&cx, &cy)) {
        NSRect m = [NSScreen mainScreen].frame;
        cx = NSMidX(m);
        cy = NSMidY(m);
    }

    // The notch lives on the BUILT-IN display (never NSScreen.main — that
    // tracks key-window focus). Gather its housing facts under the 12.0
    // availability gate; zeros on macOS 11 / non-notch Macs mean "no notch"
    // and everything below resolves to the bottom pill.
    long builtinIdx = -1;
    double safeTop = 0, auxL = 0, auxR = 0;
    NSScreen *builtin = nil;
    for (NSUInteger i = 0; i < n; i++) {
        NSNumber *num = screens[i].deviceDescription[@"NSScreenNumber"];
        if (num && CGDisplayIsBuiltin((CGDirectDisplayID)num.unsignedIntValue)) {
            builtinIdx = (long)i;
            builtin = screens[i];
            break;
        }
    }
    if (builtin != nil) {
        if (@available(macOS 12.0, *)) {
            safeTop = builtin.safeAreaInsets.top;
            auxL = builtin.auxiliaryTopLeftArea.size.width;
            auxR = builtin.auxiliaryTopRightArea.size.width;
        }
    }

    // All layout math + the placement decision live in tested Zig.
    double layout[16];
    int hasNotch = 0;
    if (builtin != nil) {
        NSRect bf = builtin.frame;
        hasNotch = shriflow_panel_notch_layout(bf.origin.x, bf.origin.y, bf.size.width, bf.size.height,
                                               safeTop, auxL, auxR,
                                               shriflow_theme_metric(M_NOTCH_WING_W),
                                               shriflow_theme_metric(M_NOTCH_CARD_H), layout);
    }
    int target = shriflow_panel_pick_screen(buf, n, cx, cy);
    gHudMode = shriflow_panel_resolve_mode(gPlacement, hasNotch && (long)target == builtinIdx, hasNotch);

    if (gHudMode == 1) {
        // Notch overlay: flush with the housing, no shadow (a halo around the
        // "notch" breaks the illusion), above the menu-bar backing window.
        gNotchShape = NSMakeRect(layout[4], layout[5], layout[6], layout[7]);
        gNotchWing = NSMakeRect(layout[8], layout[9], layout[10], layout[11]);
        gNotchDropdown = NSMakeRect(layout[12], layout[13], layout[14], layout[15]);
        gHudPanel.hasShadow = NO;
        gHudPanel.level = NSMainMenuWindowLevel + 3;
        [gHudPanel setFrame:NSMakeRect(layout[0], layout[1], layout[2], layout[3]) display:YES];
        return;
    }

    // Bottom pill (field-tested path, unchanged math).
    gHudPanel.hasShadow = YES;
    gHudPanel.level = NSStatusWindowLevel;
    double panelW = shriflow_theme_metric(M_CARD_W);
    double panelH = shriflow_theme_metric(M_PILL_H) + 12 + shriflow_theme_metric(M_CARD_H);
    double ox = 0, oy = 0;
    shriflow_panel_pill_origin(buf, n, cx, cy, panelW, panelH, shriflow_theme_metric(M_BOTTOM_MARGIN), &ox, &oy);
    [gHudPanel setFrame:NSMakeRect(ox, oy, panelW, panelH) display:YES];
}

static void hud_stop_timer(void) {
    [gAnimTimer invalidate];
    gAnimTimer = nil;
}

static void hud_tick(NSTimer *t) {
    (void)t;
    // The single repaint clock (~30 Hz): decay the bars toward the idle floor so
    // the wave settles when audio is quiet, advance the spinner, repaint once.
    int n = hud_bar_count();
    for (int i = 0; i < n; i++) gBars[i] *= 0.86f;
    gSpinnerPhase += 0.03;
    if (gSpinnerPhase > 1) gSpinnerPhase -= 1;
    [gHudView setNeedsDisplay:YES];
}

void shriflow_hud_set_action_cb(void (*cb)(void *, int), void *ctx) {
    gActionCb = cb;
    gActionCtx = ctx;
}

// Settings → Behavior placement preference. Re-resolves live if showing.
void shriflow_hud_set_placement(int placement) {
    gPlacement = placement;
    if (gHudPanel != nil && gHudState != HUD_HIDDEN) {
        hud_position();
        [gHudView setNeedsDisplay:YES];
    }
}

void shriflow_hud_set_level(float rms) {
    int n = hud_bar_count();
    float v = shriflow_wave_gain(rms);  // perceptual gain, clamped 0..1
    // Scroll left, newest sample at the right, over the active n bars.
    for (int i = 0; i < n - 1; i++) gBars[i] = gBars[i + 1];
    // Attack via a rolling max (~330 ms of history at 30 Hz): a loud sample
    // jumps the newest bar up, quiet ones let it ease down by 0.72 — so the wave
    // ripples with speech instead of locking step to each individual frame.
    float prev = gBars[n - 1] * 0.72f;
    gBars[n - 1] = (v > prev) ? v : prev;
}

void shriflow_hud_apply(int state, const char *text, size_t text_len, int hint_no_target) {
    hud_ensure_panel();
    gHudState = state;
    gHintNoTarget = hint_no_target;

    if (state == HUD_ERROR) {
        gHudText = (text_len > 0) ? [[NSString alloc] initWithBytes:text length:text_len encoding:NSUTF8StringEncoding] : @"Error";
    } else if (state == HUD_CARD) {
        // The transcript is already on the clipboard when the card shows.
        gHudText = [[NSPasteboard generalPasteboard] stringForType:NSPasteboardTypeString] ?: @"";
    }

    if (state == HUD_HIDDEN) {
        hud_stop_timer();
        // Fade out (~180 ms) instead of vanishing — Copy/✕ dismissals and
        // auto-hides all leave gracefully through this one seam. A new show
        // arriving mid-fade bumps the generation and restores alpha, so the
        // stale completion must not order the LIVE panel out.
        const int gen = ++gHudHideGen;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.18;
            ctx.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseIn];
            gHudPanel.animator.alphaValue = 0.0;
        } completionHandler:^{
            if (gen != gHudHideGen) return; // superseded by a newer show/hide
            [gHudPanel orderOut:nil];
            gHudPanel.alphaValue = 1.0; // ready for the next show
        }];
        return;
    }

    ++gHudHideGen; // cancel any in-flight fade-out — this panel is live again
    gHudPanel.alphaValue = 1.0;
    hud_position();
    // orderFrontRegardless keeps us non-activating: show without becoming key.
    [gHudPanel orderFrontRegardless];
    [gHudView setNeedsDisplay:YES];

    hud_stop_timer();
    if (state == HUD_RECORDING || state == HUD_PROCESSING) {
        gAnimTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 / 30.0 repeats:YES block:^(NSTimer *t) { hud_tick(t); }];
    } else if (state == HUD_SUCCESS) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(600 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (gHudState == HUD_SUCCESS) shriflow_hud_apply(HUD_HIDDEN, "", 0, 0);
        });
    } else if (state == HUD_ERROR) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2500 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (gHudState == HUD_ERROR) shriflow_hud_apply(HUD_HIDDEN, "", 0, 0);
        });
    }
}

// ================================================= mic: AudioUnit HAL input

// CoreAudio (device query + enumeration) is not linked; dlopen it once.
typedef OSStatus (*AOGetData_t)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *, void *);
typedef OSStatus (*AOGetSize_t)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *);
typedef OSStatus (*AOAddListener_t)(AudioObjectID, const AudioObjectPropertyAddress *, AudioObjectPropertyListenerProc, void *);

static AOGetData_t pAOGetData;
static AOGetSize_t pAOGetSize;
static AOAddListener_t pAOAddListener;

static void coreaudio_load(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", RTLD_LAZY);
        if (h) {
            pAOGetData = (AOGetData_t)dlsym(h, "AudioObjectGetPropertyData");
            pAOGetSize = (AOGetSize_t)dlsym(h, "AudioObjectGetPropertyDataSize");
            pAOAddListener = (AOAddListener_t)dlsym(h, "AudioObjectAddPropertyListener");
        }
    });
}

// The device the user picked, as a CoreAudio device UID. Empty = follow the
// system default. A UID (not an AudioDeviceID) is what gets persisted: device
// IDs are reassigned across reboots and re-plugs, UIDs are stable.
static char gPreferredUID[128];

// The device the LIVE unit is bound to, so we can notice the world moved.
static AudioDeviceID gConfiguredDevice = kAudioObjectUnknown;

// Set by CoreAudio when the device list or the default input changes. The rebuild
// is deliberately NOT done here (a listener runs on CoreAudio's own thread, and
// AudioUnit calls are not thread-safe) and NOT on key-down (a HAL re-open costs
// ~16 ms against a 50 ms budget that AudioOutputUnitStart already eats 37 ms of).
// The loop thread reconciles while idle instead — see shriflow_mic_reconcile_device.
static _Atomic int gDevicesDirty;

void shriflow_mic_teardown(void);

static OSStatus devices_changed_cb(AudioObjectID obj, UInt32 n,
                                   const AudioObjectPropertyAddress *addrs, void *ctx) {
    (void)obj; (void)n; (void)addrs; (void)ctx;
    atomic_store_explicit(&gDevicesDirty, 1, memory_order_release);
    return noErr;
}

static void watch_devices(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        coreaudio_load();
        if (!pAOAddListener) return;
        AudioObjectPropertyAddress list = {kAudioHardwarePropertyDevices,
                                           kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectPropertyAddress def = {kAudioHardwarePropertyDefaultInputDevice,
                                          kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        pAOAddListener(kAudioObjectSystemObject, &list, devices_changed_cb, NULL);
        pAOAddListener(kAudioObjectSystemObject, &def, devices_changed_cb, NULL);
    });
}

#ifndef kAudioObjectPropertyElementMain
#define kAudioObjectPropertyElementMain 0
#endif

static AudioUnit gMicUnit;
static void (*gMicCb)(void *, const float *, size_t, uint64_t);
static void *gMicCtx;
static _Atomic int gMicRunning;

// Lock-free SPSC float ring: RT render thread writes, drain timer reads.
#define MIC_RING_CAP 48000
static float gMicRing[MIC_RING_CAP];
static _Atomic uint32_t gMicWrite, gMicRead;
static dispatch_source_t gMicDrain;
static float gRenderScratch[4096];

static AudioDeviceID default_input_device(void) {
    coreaudio_load();
    if (!pAOGetData) return kAudioObjectUnknown;
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultInputDevice,
                                       kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    pAOGetData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, &dev);
    return dev;
}

// --------------------------------------------- input-device enumeration

// A device is an INPUT device iff it exposes at least one input channel.
// Output-only devices (speakers, displays) share the same device list.
static int device_input_channels(AudioDeviceID dev) {
    if (!pAOGetData || !pAOGetSize) return 0;
    AudioObjectPropertyAddress addr = {kAudioDevicePropertyStreamConfiguration,
                                       kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (pAOGetSize(dev, &addr, 0, NULL, &sz) != noErr || sz == 0) return 0;
    AudioBufferList *list = (AudioBufferList *)malloc(sz);
    if (!list) return 0;
    int channels = 0;
    if (pAOGetData(dev, &addr, 0, NULL, &sz, list) == noErr) {
        for (UInt32 i = 0; i < list->mNumberBuffers; i++) channels += list->mBuffers[i].mNumberChannels;
    }
    free(list);
    return channels;
}

// Copy a CFString device property out as UTF-8. Returns 0 on success.
static int device_string(AudioDeviceID dev, AudioObjectPropertySelector sel, char *out, size_t cap) {
    if (!pAOGetData || cap == 0) return -1;
    out[0] = 0;
    AudioObjectPropertyAddress addr = {sel, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef str = NULL;
    UInt32 sz = sizeof(str);
    if (pAOGetData(dev, &addr, 0, NULL, &sz, &str) != noErr || !str) return -1;
    // CFStringGetCString NUL-terminates; ARC does not manage CF objects.
    Boolean ok = CFStringGetCString(str, out, (CFIndex)cap, kCFStringEncodingUTF8);
    CFRelease(str);
    return ok ? 0 : -1;
}

// Fill `ids` with every input-capable device. Returns how many were written.
static int input_devices(AudioDeviceID *ids, int cap) {
    coreaudio_load();
    if (!pAOGetData || !pAOGetSize) return 0;
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDevices,
                                       kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 sz = 0;
    if (pAOGetSize(kAudioObjectSystemObject, &addr, 0, NULL, &sz) != noErr || sz == 0) return 0;
    AudioDeviceID *all = (AudioDeviceID *)malloc(sz);
    if (!all) return 0;
    int n = 0;
    if (pAOGetData(kAudioObjectSystemObject, &addr, 0, NULL, &sz, all) == noErr) {
        // Recompute from the POST-call size: GetData overwrites `sz` with the bytes
        // it actually wrote and leaves the tail untouched. Trusting the pre-call
        // count (e.g. a device unplugged between the two calls) walks uninitialized
        // heap and can conjure a phantom device.
        const UInt32 total = sz / (UInt32)sizeof(AudioDeviceID);
        for (UInt32 i = 0; i < total && n < cap; i++) {
            if (device_input_channels(all[i]) > 0) ids[n++] = all[i];
        }
    }
    free(all);
    return n;
}

static AudioDeviceID device_for_uid(const char *uid) {
    if (!uid || !uid[0]) return kAudioObjectUnknown;
    AudioDeviceID ids[64];
    int n = input_devices(ids, 64);
    char buf[128];
    for (int i = 0; i < n; i++) {
        if (device_string(ids[i], kAudioDevicePropertyDeviceUID, buf, sizeof(buf)) == 0 &&
            strcmp(buf, uid) == 0)
            return ids[i];
    }
    return kAudioObjectUnknown; // unplugged since it was chosen → caller falls back
}

// The device capture should actually open: the user's pick when it is still
// present, otherwise the system default. An unplugged mic silently degrades to
// the built-in one rather than failing to record.
static AudioDeviceID preferred_input_device(void) {
    AudioDeviceID dev = device_for_uid(gPreferredUID);
    if (dev != kAudioObjectUnknown) return dev;
    return default_input_device();
}

// ---- exported to Zig (src/platform/mic.zig) ----

int shriflow_mic_device_count(void) {
    AudioDeviceID ids[64];
    return input_devices(ids, 64);
}

// Write device `idx`'s UID and human name. Returns 0 on success.
int shriflow_mic_device_at(int idx, char *uid, size_t uid_cap, char *name, size_t name_cap) {
    AudioDeviceID ids[64];
    int n = input_devices(ids, 64);
    if (idx < 0 || idx >= n) return -1;
    if (device_string(ids[idx], kAudioDevicePropertyDeviceUID, uid, uid_cap) != 0) return -2;
    if (device_string(ids[idx], kAudioObjectPropertyName, name, name_cap) != 0) {
        // A name we cannot read is no reason to hide a perfectly usable device.
        strlcpy(name, "Microphone", name_cap);
    }
    return 0;
}

static OSStatus mic_render_cb(void *ref, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                              UInt32 bus, UInt32 frames, AudioBufferList *ioData) {
    (void)ref;
    (void)ioData;
    if (frames > 4096) frames = 4096;
    AudioBufferList list;
    list.mNumberBuffers = 1;
    list.mBuffers[0].mNumberChannels = 1;
    list.mBuffers[0].mDataByteSize = frames * sizeof(float);
    list.mBuffers[0].mData = gRenderScratch;
    OSStatus st = AudioUnitRender(gMicUnit, flags, ts, bus, frames, &list);
    if (st != noErr) return st;
    uint32_t w = atomic_load_explicit(&gMicWrite, memory_order_relaxed);
    uint32_t rd = atomic_load_explicit(&gMicRead, memory_order_acquire);
    for (UInt32 i = 0; i < frames; i++) {
        uint32_t next = (w + 1) % MIC_RING_CAP;
        if (next == rd) break;  // ring full — drop (drain will catch up)
        gMicRing[w] = gRenderScratch[i];
        w = next;
    }
    atomic_store_explicit(&gMicWrite, w, memory_order_release);
    return noErr;
}

// Runs on a background serial queue (NOT realtime, NOT the loop) at ~60 Hz;
// hands contiguous float batches to Zig, which owns conversion + Bridge posts.
static void mic_drain(void) {
    uint32_t rd = atomic_load_explicit(&gMicRead, memory_order_relaxed);
    uint32_t w = atomic_load_explicit(&gMicWrite, memory_order_acquire);
    static float batch[MIC_RING_CAP];
    size_t n = 0;
    while (rd != w && n < MIC_RING_CAP) {
        batch[n++] = gMicRing[rd];
        rd = (rd + 1) % MIC_RING_CAP;
    }
    atomic_store_explicit(&gMicRead, rd, memory_order_release);
    // Zig stamps the arrival time with monotonicMs; the ~16 ms drain lag is
    // immaterial to HUD levels and STT chunking, so no mach clock here.
    if (n > 0 && gMicCb) gMicCb(gMicCtx, batch, n, 0);
}

static int mic_configure(void) {
    AudioComponentDescription desc = {kAudioUnitType_Output, kAudioUnitSubType_HALOutput,
                                      kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(NULL, &desc);
    if (!comp) return -1;
    if (AudioComponentInstanceNew(comp, &gMicUnit) != noErr) return -2;

    UInt32 one = 1, zero = 0;
    AudioUnitSetProperty(gMicUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, sizeof(one));
    AudioUnitSetProperty(gMicUnit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, sizeof(zero));

    AudioDeviceID dev = preferred_input_device();
    if (dev != kAudioObjectUnknown)
        AudioUnitSetProperty(gMicUnit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, sizeof(dev));

    // Ask AUHAL to convert to 16 kHz mono float32 for us (sample-rate + downmix).
    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = 16000.0;
    asbd.mFormatID = kAudioFormatLinearPCM;
    asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    asbd.mBytesPerPacket = 4;
    asbd.mFramesPerPacket = 1;
    asbd.mBytesPerFrame = 4;
    asbd.mChannelsPerFrame = 1;
    asbd.mBitsPerChannel = 32;
    AudioUnitSetProperty(gMicUnit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &asbd, sizeof(asbd));

    AURenderCallbackStruct cb = {mic_render_cb, NULL};
    AudioUnitSetProperty(gMicUnit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &cb, sizeof(cb));

    if (AudioUnitInitialize(gMicUnit) != noErr) {
        // Never leave a non-NULL, UNINITIALIZED unit behind: every other entry
        // point here treats `gMicUnit != NULL` as "ready", so a poisoned handle
        // made mic_start skip reconfigure and start a dead unit — the HUD and the
        // blips still fired while zero samples were captured, permanently.
        AudioComponentInstanceDispose(gMicUnit);
        gMicUnit = NULL;
        return -3;
    }
    // Read BACK what the unit actually bound to, rather than trusting what we asked
    // for: when `dev` was kAudioObjectUnknown we never set CurrentDevice at all and
    // AUHAL quietly kept the system default, so caching "unknown" would make
    // reconcile rebuild on every check.
    gConfiguredDevice = kAudioObjectUnknown;
    UInt32 cur_sz = sizeof(gConfiguredDevice);
    AudioUnitGetProperty(gMicUnit, kAudioOutputUnitProperty_CurrentDevice,
                         kAudioUnitScope_Global, 0, &gConfiguredDevice, &cur_sz);
    watch_devices(); // start noticing device changes now that a unit exists
    return 0;
}

// Pre-warm at launch so start_mic on key-down is instant (< 50 ms budget).
int shriflow_mic_prewarm(void) {
    if (gMicUnit) return 0;
    return mic_configure();
}

// Key-down. Deliberately does NO device resolution and NO rebuild: the unit is
// already pre-warmed, and AudioOutputUnitStart alone spends ~37 ms of the 50 ms
// budget. Device changes are picked up by reconcile below, off this path.
int shriflow_mic_start(void (*cb)(void *, const float *, size_t, uint64_t), void *ctx) {
    if (!gMicUnit) {
        int rc = mic_configure();
        if (rc != 0) return rc;
    }
    gMicCb = cb;
    gMicCtx = ctx;
    atomic_store_explicit(&gMicWrite, 0, memory_order_relaxed);
    atomic_store_explicit(&gMicRead, 0, memory_order_relaxed);
    if (gMicDrain == nil) {
        dispatch_queue_t q = dispatch_queue_create("com.shriflow.mic", DISPATCH_QUEUE_SERIAL);
        gMicDrain = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(gMicDrain, dispatch_time(DISPATCH_TIME_NOW, 0), NSEC_PER_SEC / 60, NSEC_PER_SEC / 240);
        dispatch_source_set_event_handler(gMicDrain, ^{ mic_drain(); });
        dispatch_resume(gMicDrain);
    }
    OSStatus st = AudioOutputUnitStart(gMicUnit);
    if (st != noErr) return -4;
    atomic_store_explicit(&gMicRunning, 1, memory_order_release);
    return 0;
}

void shriflow_mic_stop(void) {
    if (gMicUnit && atomic_load_explicit(&gMicRunning, memory_order_acquire)) {
        AudioOutputUnitStop(gMicUnit);
        atomic_store_explicit(&gMicRunning, 0, memory_order_release);
    }
}

void shriflow_mic_teardown(void) {
    shriflow_mic_stop();
    // The drain source is intentionally LEFT ALIVE. dispatch_source_cancel does not
    // wait for a handler already running, so tearing it down and recreating it (as a
    // device rebuild does) could leave two mic_drain bodies racing on the shared ring
    // and on Mic.staged — which overruns staging[]. It only ever drains an empty ring
    // while stopped, and it never touches gMicUnit.
    if (gMicUnit) {
        AudioUnitUninitialize(gMicUnit);
        AudioComponentInstanceDispose(gMicUnit);
        gMicUnit = NULL;
    }
    gConfiguredDevice = kAudioObjectUnknown;
}

// Point capture at `uid` ("" = follow the system default). Rebuilds the unit:
// kAudioOutputUnitProperty_CurrentDevice may only be set on a stopped unit, and
// changing it resets the input bus stream format — so the whole configure path
// (which re-applies the 16 kHz mono ASBD) has to run again. Returns 0 on success.
//
// Callers do this from the settings interaction, never on key-down, so the
// rebuild cost stays off the record-start budget. Recording must be idle.
// Rebuild the unit if the audio world moved under us (mic plugged in/out, system
// default changed). Called from the loop thread while the session is IDLE, so the
// HAL re-open never lands on the record-start budget. Cheap no-op otherwise: one
// relaxed atomic load. Returns 0 when nothing was done or the rebuild succeeded.
int shriflow_mic_reconcile_device(void) {
    if (!atomic_load_explicit(&gDevicesDirty, memory_order_acquire)) return 0;
    atomic_store_explicit(&gDevicesDirty, 0, memory_order_release);
    if (!gMicUnit) return 0; // nothing to rebuild; the next configure resolves fresh
    if (preferred_input_device() == gConfiguredDevice) return 0; // moved, but not for us
    shriflow_mic_teardown();
    return mic_configure();
}

int shriflow_mic_set_device(const char *uid, size_t len) {
    if (len >= sizeof(gPreferredUID)) return -1;
    char next[sizeof(gPreferredUID)];
    memcpy(next, uid ? uid : "", len);
    next[len] = 0;
    // Nothing changed and the unit is live → keep the prewarm. boot() calls this
    // right after Platform.start() has already configured, so without this guard
    // every launch threw away the pre-warmed unit and re-opened the HAL.
    if (gMicUnit && strcmp(gPreferredUID, next) == 0) return 0;
    memcpy(gPreferredUID, next, len + 1);
    shriflow_mic_teardown();
    return mic_configure(); // re-prewarm so the next dictation starts instantly
}

// ============================================ mic permission (AVFoundation)
// dlopen'd so the headless test binary need not link AVFoundation.

static Class avCaptureDeviceClass(void) {
    static Class cls;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        cls = objc_getClass("AVCaptureDevice");
    });
    return cls;
}
static NSString *avMediaTypeAudio(void) {
    static NSString *v;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/AVFoundation.framework/AVFoundation", RTLD_LAZY);
        if (h) {
            NSString *__unsafe_unretained *p = (NSString *__unsafe_unretained *)dlsym(h, "AVMediaTypeAudio");
            if (p) v = *p;
        }
    });
    return v;
}

// 0 notDetermined, 1 restricted, 2 denied, 3 authorized (AVAuthorizationStatus).
int shriflow_mic_auth_status(void) {
    Class cls = avCaptureDeviceClass();
    NSString *mt = avMediaTypeAudio();
    if (!cls || !mt) return 0;
    typedef NSInteger (*fn_t)(Class, SEL, NSString *);
    fn_t f = (fn_t)objc_msgSend;
    return (int)f(cls, sel_getUid("authorizationStatusForMediaType:"), mt);
}

void shriflow_mic_request(void (*cb)(void *, int), void *ctx) {
    Class cls = avCaptureDeviceClass();
    NSString *mt = avMediaTypeAudio();
    if (!cls || !mt) {
        if (cb) cb(ctx, 0);
        return;
    }
    void (^handler)(BOOL) = ^(BOOL granted) {
        if (cb) cb(ctx, granted ? 1 : 0);
    };
    typedef void (*fn_t)(Class, SEL, NSString *, void (^)(BOOL));
    fn_t f = (fn_t)objc_msgSend;
    f(cls, sel_getUid("requestAccessForMediaType:completionHandler:"), mt, handler);
}
