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
#import <CoreGraphics/CoreGraphics.h>
#import <AudioToolbox/AudioToolbox.h>
#import <AudioUnit/AudioUnit.h>
#import <CoreAudio/CoreAudio.h>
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

// Theme metric ids (mirror panel.zig shriflow_theme_metric).
enum { M_PILL_W = 0, M_PILL_H = 1, M_BOTTOM_MARGIN = 2, M_CARD_W = 3, M_CARD_H = 4, M_RADIUS_PILL = 5, M_RADIUS_CARD = 6 };
// Theme color tokens.
enum { C_BG = 0, C_TEXT = 1, C_MUTED = 2, C_CANCEL = 3, C_CONFIRM = 4, C_WAVE = 5, C_ERROR = 6 };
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

// Interactive rects (in view coords), recomputed each draw for hit-testing.
static NSRect gCancelRect, gConfirmRect, gCopyRect, gDismissRect;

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

    const double pillW = shriflow_theme_metric(M_PILL_W);
    const double pillH = shriflow_theme_metric(M_PILL_H);
    const double cardW = shriflow_theme_metric(M_CARD_W);
    const double cardH = shriflow_theme_metric(M_CARD_H);
    const double rPill = shriflow_theme_metric(M_RADIUS_PILL);
    const double rCard = shriflow_theme_metric(M_RADIUS_CARD);
    const double W = self.bounds.size.width;

    NSRect pillRect = NSMakeRect((W - pillW) / 2, 0, pillW, pillH);
    [self drawPill:pillRect radius:rPill];

    if (gHudState == HUD_CARD) {
        NSRect cardRect = NSMakeRect((W - cardW) / 2, pillH + 12, cardW, cardH);
        [self drawCard:cardRect radius:rCard];
    }
}

- (void)drawPill:(NSRect)rect radius:(double)radius {
    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:rect xRadius:radius / 2 yRadius:radius / 2];
    NSColor *fill = (gHudState == HUD_ERROR) ? themeColor(C_ERROR) : themeColor(C_BG);
    [fill set];
    [bg fill];

    const CGFloat chip = rect.size.height - 12;
    const CGFloat pad = 6;
    gCancelRect = NSMakeRect(rect.origin.x + pad, rect.origin.y + 6, chip, chip);
    gConfirmRect = NSMakeRect(NSMaxX(rect) - pad - chip, rect.origin.y + 6, chip, chip);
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
            [self drawSpinnerAt:NSMakePoint(NSMidX(rect), NSMidY(rect)) radius:8];
            break;
        }
        case HUD_SUCCESS: {
            [self drawCheckAt:NSMakePoint(NSMidX(rect), NSMidY(rect)) size:12 color:themeColor(C_CONFIRM)];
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

- (void)drawCancelChip:(NSRect)r {
    [themeColor(C_CANCEL) set];
    [[NSBezierPath bezierPathWithOvalInRect:r] fill];
    [self drawGlyph:@"✕" at:NSMakePoint(NSMidX(r), NSMidY(r)) color:themeColor(C_TEXT)];
}
- (void)drawConfirmChip:(NSRect)r {
    [themeColor(C_CONFIRM) set];
    [[NSBezierPath bezierPathWithOvalInRect:r] fill];
    [self drawCheckAt:NSMakePoint(NSMidX(r), NSMidY(r)) size:r.size.width * 0.4 color:[NSColor blackColor]];
}

- (void)drawWaveBetween:(CGFloat)left right:(CGFloat)right mid:(CGFloat)mid {
    const int n = 16;
    CGFloat span = right - left - 8;
    if (span <= 0) return;
    CGFloat bw = span / n;
    [themeColor(C_WAVE) set];
    for (int i = 0; i < n; i++) {
        CGFloat h = 3 + gBars[i] * 16;
        NSRect bar = NSMakeRect(left + 4 + i * bw, mid - h / 2, bw * 0.6, h);
        [[NSBezierPath bezierPathWithRoundedRect:bar xRadius:1 yRadius:1] fill];
    }
}

- (void)drawSpinnerAt:(NSPoint)c radius:(CGFloat)r {
    NSBezierPath *arc = [NSBezierPath bezierPath];
    CGFloat start = gSpinnerPhase * 360;
    [arc appendBezierPathWithArcWithCenter:c radius:r startAngle:start endAngle:start + 270];
    arc.lineWidth = 2.5;
    [themeColor(C_TEXT) set];
    [arc stroke];
}

- (void)drawCheckAt:(NSPoint)c size:(CGFloat)s color:(NSColor *)color {
    NSBezierPath *p = [NSBezierPath bezierPath];
    [p moveToPoint:NSMakePoint(c.x - s, c.y)];
    [p lineToPoint:NSMakePoint(c.x - s * 0.25, c.y - s * 0.7)];
    [p lineToPoint:NSMakePoint(c.x + s, c.y + s * 0.7)];
    p.lineWidth = 2.0;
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
    // Decay the waveform toward zero so it settles when audio is quiet.
    for (int i = 0; i < 16; i++) gBars[i] *= 0.90;
    gSpinnerPhase += 0.03;
    if (gSpinnerPhase > 1) gSpinnerPhase -= 1;
    [gHudView setNeedsDisplay:YES];
}

void shriflow_hud_set_action_cb(void (*cb)(void *, int), void *ctx) {
    gActionCb = cb;
    gActionCtx = ctx;
}

void shriflow_hud_set_level(float rms) {
    // Shift left, newest sample at the right (a scrolling waveform).
    for (int i = 0; i < 15; i++) gBars[i] = gBars[i + 1];
    float v = rms * 4.0f;  // perceptual gain; RMS is small for speech
    if (v > 1) v = 1;
    gBars[15] = v;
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
        [gHudPanel orderOut:nil];
        return;
    }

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

// CoreAudio (default-device query + hot-swap) is not linked; dlopen it once.
typedef OSStatus (*AOGetData_t)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32 *, void *);
typedef OSStatus (*AOAddListener_t)(AudioObjectID, const AudioObjectPropertyAddress *, AudioObjectPropertyListenerProc, void *);

static AOGetData_t pAOGetData;
static AOAddListener_t pAOAddListener;

static void coreaudio_load(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        void *h = dlopen("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", RTLD_LAZY);
        if (h) {
            pAOGetData = (AOGetData_t)dlsym(h, "AudioObjectGetPropertyData");
            pAOAddListener = (AOAddListener_t)dlsym(h, "AudioObjectAddPropertyListener");
        }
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

    AudioDeviceID dev = default_input_device();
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

    if (AudioUnitInitialize(gMicUnit) != noErr) return -3;
    return 0;
}

// Pre-warm at launch so start_mic on key-down is instant (< 50 ms budget).
int shriflow_mic_prewarm(void) {
    if (gMicUnit) return 0;
    return mic_configure();
}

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
    if (gMicDrain) {
        dispatch_source_cancel(gMicDrain);
        gMicDrain = nil;
    }
    if (gMicUnit) {
        AudioUnitUninitialize(gMicUnit);
        AudioComponentInstanceDispose(gMicUnit);
        gMicUnit = NULL;
    }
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
