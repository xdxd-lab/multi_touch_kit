// Test-only AppKit measurements. No MTK calls, view conversions or input events.
#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>

typedef struct {
    double left, bottom, width, height, x, y, w, h, scale;
    uint32_t display, window, windowDisplay;
} Geometry;

static CGDirectDisplayID displayID(NSScreen *screen) {
    return [screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
}

// Require a unique EDID match, independent of MultiTouchKit's display selector.
static NSScreen *panel(uint32_t vendor, uint32_t model) {
    NSScreen *result = nil;
    for (NSScreen *screen in NSScreen.screens) {
        CGDirectDisplayID d = displayID(screen);
        if (CGDisplayVendorNumber(d) != vendor || CGDisplayModelNumber(d) != model) continue;
        if (result) return nil;
        result = screen;
    }
    return result;
}

// Request activation only at launch. Never reclaim focus while someone is testing.
void focusPlayer(void) {
    if (!NSApp.isActive) {
        if (@available(macOS 14.0, *)) [NSApp activate];
        else [NSRunningApplication.currentApplication activateWithOptions:0];
    }
    if (!NSApp.keyWindow) {
        for (NSWindow *window in NSApp.windows) {
            if (!window.isVisible || !window.canBecomeMainWindow || !window.canBecomeKeyWindow) continue;
            [window makeKeyAndOrderFront:nil];
            break;
        }
    }
}

int placeWindow(uint32_t vendor, uint32_t model, int layout) {
    NSScreen *target = panel(vendor, model);
    NSWindow *window = NSApp.keyWindow;
    if (!target) return -1;
    if (!NSApp.isActive) return 2;
    if (!window) return 3;
    if (window != NSApp.mainWindow || !window.isVisible) return 4;
    NSRect area = target.visibleFrame;
    NSRect content = NSMakeRect(round(area.origin.x + area.size.width * (layout ? .16 : .05)),
                                round(area.origin.y + area.size.height * (layout ? .12 : .27)),
                                round(area.size.width * (layout ? .78 : .59)),
                                round(area.size.height * (layout ? .79 : .61)));
    [window setFrame:[window frameRectForContentRect:content] display:YES animate:NO];
    return 1;
}

int readWindow(uint32_t vendor, uint32_t model, Geometry *g) {
    NSScreen *target = panel(vendor, model);
    NSWindow *window = NSApp.mainWindow;
    if (!target || !window) return 0;
    NSRect d = target.frame;
    NSRect c = [window contentRectForFrameRect:window.frame];
    *g = (Geometry){d.origin.x, d.origin.y, d.size.width, d.size.height,
                    c.origin.x, c.origin.y, c.size.width, c.size.height,
                    window.backingScaleFactor, displayID(target), (uint32_t)window.windowNumber,
                    displayID(window.screen)};
    // Compare display IDs, not the identity of two AppKit screen objects.
    if (window != NSApp.keyWindow) return -1;
    if (!window.isVisible || window.isMiniaturized || window.styleMask & NSWindowStyleMaskFullScreen) return -2;
    if (g->windowDisplay != g->display) return -3;
    if (!NSContainsRect(target.visibleFrame, c) || NSIsEmptyRect(c)) return -4;
    return 1;
}
