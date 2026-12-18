#import <os/lock.h>
#import "AppKit.h"
#import "EventMonitors.h"
#import "Images.h"
#import "TextInput.h"
#import "TouchControls.h"
#import <GameController/GameController.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <stdatomic.h>

NSApplication *NSApp;

@interface NSWindow (ProcessLifetime)
+ (BOOL)ak_hasExited:(NSWindow *)window;
@end

@interface NSView (ProcessLifetime)
+ (void)ak_retireObservers:(NSView *)view;
- (void)ak_placeLayerOfSubview:(NSView *)view;
@end

@interface NSApplication (AKWindowClosed)
- (void)ak_windowClosed;
@end
@interface NSWindow (ContentLayer)
- (void)ak_contentLayerChanged;
@end

#pragma mark - NSResponder

@implementation NSResponder
- (void)interpretKeyEvents:(NSArray<NSEvent *> *)events {
    for(NSEvent *event in events) if(event.type==NSEventTypeKeyDown) AKInterpretTextKey(self,event.characters,event.keyCode,event.modifierFlags);
}
- (void)insertText:(id)text { [self.nextResponder insertText:text]; }
- (void)doCommandBySelector:(SEL)selector {
    if([self respondsToSelector:selector]) ((void (*)(id,SEL,id))[self methodForSelector:selector])(self,selector,nil);
    else [self.nextResponder doCommandBySelector:selector];
}
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)becomeFirstResponder { return YES; }
- (BOOL)resignFirstResponder { return YES; }
#define PASS(sel) - (void)sel(NSEvent *)e { [self.nextResponder sel e]; }
PASS(keyDown:) PASS(keyUp:) PASS(flagsChanged:) PASS(mouseDown:) PASS(mouseUp:) PASS(mouseMoved:)
PASS(mouseDragged:) PASS(rightMouseDown:) PASS(rightMouseUp:) PASS(rightMouseDragged:) PASS(scrollWheel:)
PASS(otherMouseDown:) PASS(otherMouseUp:) PASS(otherMouseDragged:)
@end

// Local monitors are experimental and opt-in (launch argument
// --appkit-event-monitors): handlers see events before window dispatch, and
// one returning nil consumes the event. Off by default, adding a monitor does
// nothing, as before: World of Warcraft installs one and was validated so.
static BOOL eventMonitorsEnabled(void) {
    static BOOL enabled; static dispatch_once_t once;
    dispatch_once(&once, ^{
        enabled=[NSProcessInfo.processInfo.arguments containsObject:@"--appkit-event-monitors"];
        AKLog(@"local event monitors %s", enabled ? "enabled (--appkit-event-monitors)" : "ignored; launch with --appkit-event-monitors to run them");
    });
    return enabled;
}
// Where the pointer is, in screen coordinates (bottom-left origin), as the
// last mouse event left it.
static NSPoint mouseScreenLocation;
@implementation NSEvent { AKQuartzEvent *_quartz; }
+ (NSPoint)mouseLocation { return mouseScreenLocation; }
// The Quartz view of the event, made once: its location in global display
// coordinates (top-left origin), and the fields Wine's Mac driver reads.
- (CFTypeRef)CGEvent {
    @synchronized (self) {
        if (!_quartz) {
            AKQuartzEvent *event = [AKQuartzEvent new];
            event.type = (uint32_t)_type;   // AppKit's and Quartz's numbers agree for these events
            NSWindow *window = self.window;
            NSPoint screen = window ? [window convertPointToScreen:_locationInWindow] : mouseScreenLocation;
            event.location = CGPointMake(screen.x, NSScreen.screens.firstObject.frame.size.height - screen.y);
            event.timestamp = (uint64_t)(_timestamp * 1e9);
            event.flags = _modifierFlags;
            [event setIntegerValueField:1 value:_clickCount];                  // kCGMouseEventClickState
            [event setIntegerValueField:3 value:_buttonNumber];                // kCGMouseEventButtonNumber
            [event setDoubleValueField:4 value:_deltaX];                       // kCGMouseEventDeltaX
            [event setDoubleValueField:5 value:_deltaY];                       // kCGMouseEventDeltaY
            [event setIntegerValueField:8 value:_isARepeat];                   // kCGKeyboardEventAutorepeat
            [event setIntegerValueField:9 value:_keyCode];                     // kCGKeyboardEventKeycode
            [event setIntegerValueField:10 value:40];                          // kCGKeyboardEventKeyboardType: ANSI, as LMGetKbdType
            [event setIntegerValueField:11 value:(int64_t)lround(_deltaY)];    // kCGScrollWheelEventDeltaAxis1
            [event setIntegerValueField:12 value:(int64_t)lround(_deltaX)];    // kCGScrollWheelEventDeltaAxis2
            [event setIntegerValueField:40 value:getpid()];                    // kCGEventTargetUnixProcessID
            _quartz = event;
        }
        return (__bridge CFTypeRef)_quartz;
    }
}
- (NSString *)description { return [NSString stringWithFormat:@"<NSEvent type=%lu loc=%@ key=%d>", (unsigned long)_type, NSStringFromCGPoint(_locationInWindow), _keyCode]; }
+ (id)addLocalMonitorForEventsMatchingMask:(NSUInteger)mask handler:(id)handler {
    return eventMonitorsEnabled() ? AKEventMonitorAdd(mask, handler) : nil;
}
// Events of other applications never reach this one.
+ (id)addGlobalMonitorForEventsMatchingMask:(NSUInteger)mask handler:(id)handler { (void)mask; (void)handler; return nil; }
+ (void)removeMonitor:(id)monitor { AKEventMonitorRemove(monitor); }
@end

#pragma mark - NSView

@implementation NSTrackingArea
- (instancetype)initWithRect:(NSRect)rect options:(NSUInteger)options owner:(id)owner userInfo:(NSDictionary *)userInfo {
    if ((self = [super init])) { _rect = rect; _options = options; _owner = owner; _userInfo = [userInfo copy]; }
    return self;
}
@end

@implementation NSView { NSMutableArray<NSView *> *_subviews; NSMutableArray<NSDictionary *> *_cursorRects; NSMutableArray<NSTrackingArea *> *_trackingAreas; __weak NSView *_superview; }
+ (void)ak_retireObservers:(NSView *)view {
    if (!view) return;
    [NSNotificationCenter.defaultCenter removeObserver:view];
    for (NSView *child in view->_subviews) [NSView ak_retireObservers:child];
}
- (instancetype)init { return [self initWithFrame:CGRectZero]; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super init])) { _frame = frame; _bounds = (CGRect){CGPointZero, frame.size}; _subviews = [NSMutableArray new]; _cursorRects=[NSMutableArray new]; _trackingAreas=[NSMutableArray new]; _autoresizesSubviews=YES; }
    return self;
}
- (CALayer *)makeBackingLayer { return [CALayer layer]; }
- (void)setWantsLayer:(BOOL)w {
    _wantsLayer = w;
    if (w && !_layer) { self.layer = [self makeBackingLayer]; }
}
- (void)setLayer:(CALayer *)l {
    CALayer *old = _layer;
    _layer = l;
    // As AppKit's: a view's layer is placed by its origin, which Wine's Mac driver sets as the position.
    l.anchorPoint = CGPointZero;
    l.frame = _frame; l.delegate = nil; l.hidden=_hidden;
    if (old == l) return;
    // As AppKit's: the view's new layer takes the old one's place on screen,
    // and the subviews' layers move into it. A game that makes a new Metal
    // layer for its view (World of Warcraft does when the graphics card is
    // chosen in its settings) otherwise draws into a layer nobody sees, while
    // the old layer keeps showing its last frame.
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (NSView *child in _subviews) {
        CALayer *sublayer = child.layer;
        if (!sublayer || (old && sublayer.superlayer != old)) continue;
        if (l) [l addSublayer:sublayer]; else [sublayer removeFromSuperlayer];
    }
    CALayer *parent = old.superlayer;
    if (parent && l) [parent replaceSublayer:old with:l];
    else {
        [old removeFromSuperlayer];
        if (l && !l.superlayer) {
            if (_superview) [_superview ak_placeLayerOfSubview:self];
            else if (_window.contentView == self) [_window ak_contentLayerChanged];
        }
    }
    [CATransaction commit];
    if (old) {
        AKLog(@"view %@ layer replaced: %@ -> %@ (%@)", NSStringFromClass(self.class), NSStringFromClass(old.class),
              l ? NSStringFromClass(l.class) : @"none", l.superlayer ? @"on screen in its place" : @"not in a layer tree");
        // The window gives its content view's layer the screen's scale.
        if (l && parent && _window.contentView == self) [_window ak_hostBoundsChanged:parent.bounds];
    }
}
// The subview's layer among its siblings' layers, in the subviews' order.
- (void)ak_placeLayerOfSubview:(NSView *)view {
    if (!_layer || !view.layer) return;
    NSUInteger index = [_subviews indexOfObjectIdenticalTo:view];
    if (index == NSNotFound) return;
    for (NSUInteger i = index + 1; i < _subviews.count; i++) {
        CALayer *next = _subviews[i].layer;
        if (next.superlayer == _layer) { [_layer insertSublayer:view.layer below:next]; return; }
    }
    [_layer addSublayer:view.layer];
}
- (void)setHidden:(BOOL)hidden { _hidden=hidden; _layer.hidden=hidden; [self ak_geometryChanged]; }
- (void)setFrame:(NSRect)f {
    NSSize oldSize=_bounds.size;
    _frame = f; _bounds.size = f.size;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    _layer.frame = f;
    [CATransaction commit];
    if(_autoresizesSubviews && !CGSizeEqualToSize(oldSize,f.size)) [self resizeSubviewsWithOldSize:oldSize];
    [self ak_geometryChanged];
}
// This view or one above it moved, was resized, hidden, shown or changed
// windows: views backed by a UIKit view (Controls.m) place it again.
- (void)ak_geometryChanged { for (NSView *child in _subviews) [child ak_geometryChanged]; }
- (BOOL)ak_effectivelyHidden { for (NSView *v = self; v; v = v->_superview) if (v->_hidden) return YES; return NO; }
// Whether the view is in its window's content view tree.
- (BOOL)ak_inWindow {
    if (!_window) return NO;
    NSView *top = self; while (top->_superview) top = top->_superview;
    return top == _window.contentView;
}
- (CGFloat)alphaValue { return _layer ? _layer.opacity : 1; }
- (void)setAlphaValue:(CGFloat)alpha { if (!_layer) self.wantsLayer = YES; _layer.opacity = (float)alpha; [self ak_geometryChanged]; }
- (BOOL)isFlipped { return NO; }
- (void)setNextKeyView:(NSView *)view { (void)view; }
- (void)setTranslatesAutoresizingMaskIntoConstraints:(BOOL)flag { (void)flag; }
- (void)resizeSubviewsWithOldSize:(NSSize)oldSize {
    for(NSView *view in self.subviews) {
        CGRect frame=view.frame;
        for(unsigned axis=0;axis<2;axis++) {
            unsigned mask=(unsigned)(view.autoresizingMask>>(axis*3))&7;
            if(!mask) continue;
            CGFloat old=axis?oldSize.height:oldSize.width;
            CGFloat delta=(axis?_bounds.size.height:_bounds.size.width)-old;
            CGFloat origin=axis?frame.origin.y:frame.origin.x;
            CGFloat length=axis?frame.size.height:frame.size.width;
            CGFloat segments[3]={MAX(origin,0),MAX(length,0),MAX(old-origin-length,0)};
            CGFloat total=0;unsigned count=0;
            for(unsigned i=0;i<3;i++) if(mask&(1u<<i)) { total+=segments[i];count++; }
            CGFloat offset=(mask&1)?delta*(total?segments[0]/total:1.0/count):0;
            CGFloat growth=(mask&2)?delta*(total?segments[1]/total:1.0/count):0;
            if(axis) { frame.origin.y+=offset;frame.size.height=MAX(0,length+growth); }
            else { frame.origin.x+=offset;frame.size.width=MAX(0,length+growth); }
        }
        view.frame=frame;
    }
}
- (void)setFrameSize:(NSSize)s { self.frame = (CGRect){_frame.origin, s}; }
- (NSView *)superview { return _superview; }
- (NSArray<NSView *> *)subviews { return [_subviews copy]; }
- (void)addSubview:(NSView *)v {
    [self addSubview:v positioned:1 relativeTo:nil];
}
- (void)addSubview:(NSView *)v positioned:(NSInteger)ordering relativeTo:(NSView *)relative {
    if(!v) return;
    for(NSView *ancestor=self;ancestor;ancestor=ancestor.superview) if(ancestor==v) return;
    [v removeFromSuperview];
    NSUInteger index=ordering<0?0:_subviews.count;
    NSUInteger sibling=[_subviews indexOfObjectIdenticalTo:relative];
    if(sibling!=NSNotFound) index=sibling+(ordering<0?0:1);
    NSView *next=index<_subviews.count?_subviews[index]:nil;
    [_subviews insertObject:v atIndex:index]; v->_superview = self; v.nextResponder = self; v.window = _window;
    if (!_layer) self.wantsLayer = YES;
    if (!v.layer) v.wantsLayer = YES;
    if(next) [_layer insertSublayer:v.layer below:next.layer];
    else [_layer addSublayer:v.layer];
    [v ak_geometryChanged];
}
- (void)removeFromSuperview {
    [_layer removeFromSuperlayer];
    if (_superview) [_superview->_subviews removeObject:self]; _superview = nil;
    [self ak_geometryChanged];
}
- (void)setWindow:(NSWindow *)w {
    _window = w;
    for (NSView *v in _subviews) v.window = w;
    [self viewDidMoveToWindow];
    [self ak_geometryChanged];
}
- (void)viewDidMoveToWindow {}
- (NSArray<NSTrackingArea *> *)trackingAreas { return [_trackingAreas copy]; }
- (void)addTrackingArea:(NSTrackingArea *)area { if (area && ![_trackingAreas containsObject:area]) [_trackingAreas addObject:area]; }
- (void)removeTrackingArea:(NSTrackingArea *)area { if (area) [_trackingAreas removeObject:area]; }
- (void)updateTrackingAreas {}
- (BOOL)wantsUpdateLayer { return NO; }
- (void)updateLayer {}
- (void)setNeedsDisplay:(BOOL)flag {
    if (!flag) { _needsDisplay = NO; return; }
    if (_needsDisplay) return;
    _needsDisplay = YES;
    // One pass per turn of the main run loop, however often it is asked for.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (![NSWindow ak_hasExited:self->_window]) [self displayIfNeeded];
    });
}
- (void)setNeedsDisplayInRect:(NSRect)rect { (void)rect; self.needsDisplay = YES; }
- (void)displayIfNeeded { if (_needsDisplay) [self display]; }
- (void)display {
    _needsDisplay = NO;
    if ([NSWindow ak_hasExited:_window]) return;
    if (!self.wantsUpdateLayer) return;
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self updateLayer];
    [CATransaction commit];
}
- (void)discardCursorRects { [_cursorRects removeAllObjects]; }
- (void)resetCursorRects { [self discardCursorRects]; }
- (void)addCursorRect:(NSRect)rect cursor:(NSCursor *)cursor { if(cursor) [_cursorRects addObject:@{@"rect":[NSValue valueWithCGRect:rect],@"cursor":cursor}]; }
- (NSCursor *)ak_cursorAtPoint:(NSPoint)point {
    for(NSDictionary *entry in _cursorRects.reverseObjectEnumerator) if(CGRectContainsPoint([entry[@"rect"] CGRectValue],point)) return entry[@"cursor"];
    return nil;
}
- (NSPoint)convertPointToBacking:(NSPoint)p { NSSize s=[self convertSizeToBacking:CGSizeMake(p.x,p.y)]; return CGPointMake(s.width,s.height); }
- (NSPoint)convertPointFromBacking:(NSPoint)p { NSSize s=[self convertSizeFromBacking:CGSizeMake(p.x,p.y)]; return CGPointMake(s.width,s.height); }
- (NSSize)convertSizeFromBacking:(NSSize)s { CGFloat f = self.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor; return CGSizeMake(s.width/f,s.height/f); }
- (NSSize)convertSizeToBacking:(NSSize)s { CGFloat f = self.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor; return CGSizeMake(s.width*f,s.height*f); }
- (NSRect)convertRectFromBacking:(NSRect)r { NSSize p=[self convertSizeFromBacking:(NSSize){r.origin.x,r.origin.y}]; return (NSRect){{p.width,p.height},[self convertSizeFromBacking:r.size]}; }
- (NSRect)convertRectToBacking:(NSRect)r { NSSize p=[self convertSizeToBacking:(NSSize){r.origin.x,r.origin.y}]; return (NSRect){{p.width,p.height},[self convertSizeToBacking:r.size]}; }
- (NSPoint)ak_originInWindow { NSPoint o = _frame.origin; for (NSView *v = _superview; v; v = v->_superview) { o.x += v->_frame.origin.x; o.y += v->_frame.origin.y; } return o; }
- (NSPoint)convertPoint:(NSPoint)p fromView:(NSView *)v {
    NSPoint a = [self ak_originInWindow], b = v ? [v ak_originInWindow] : CGPointZero;
    return CGPointMake(p.x + b.x - a.x, p.y + b.y - a.y);
}
- (NSPoint)convertPoint:(NSPoint)p toView:(NSView *)v {
    NSPoint a = [self ak_originInWindow], b = v ? [v ak_originInWindow] : CGPointZero;
    return CGPointMake(p.x + a.x - b.x, p.y + a.y - b.y);
}
@end

#pragma mark - UIKit host side

// HID usage -> macOS virtual key code (kVK_*). 0xFF = unmapped.
static unsigned short AKKeyCode(UIKeyboardHIDUsage u) {
    static const unsigned char letters[26] = {0,11,8,2,14,3,5,4,34,38,40,37,46,45,31,35,12,15,1,17,32,9,13,7,16,6};
    static const unsigned char digits[10] = {18,19,20,21,23,22,26,28,25,29};
    static const unsigned char fkeys[12] = {122,120,99,118,96,97,98,100,101,109,103,111};
    if (u >= 0x04 && u <= 0x1D) return letters[u - 0x04];
    if (u >= 0x1E && u <= 0x27) return digits[u - 0x1E];
    if (u >= 0x3A && u <= 0x45) return fkeys[u - 0x3A];
    switch ((int)u) {
        case 0x28: return 36; case 0x29: return 53; case 0x2A: return 51; case 0x2B: return 48; case 0x2C: return 49;
        case 0x2D: return 27; case 0x2E: return 24; case 0x2F: return 33; case 0x30: return 30; case 0x31: return 42;
        case 0x33: return 41; case 0x34: return 39; case 0x35: return 50; case 0x36: return 43; case 0x37: return 47;
        case 0x38: return 44; case 0x39: return 57; case 0x4A: return 115; case 0x4B: return 116; case 0x4C: return 117;
        case 0x4D: return 119; case 0x4E: return 121; case 0x4F: return 124; case 0x50: return 123; case 0x51: return 125;
        case 0x52: return 126; case 0xE0: return 59; case 0xE1: return 56; case 0xE2: return 58; case 0xE3: return 55;
        case 0xE4: return 62; case 0xE5: return 60; case 0xE6: return 61; case 0xE7: return 54;
    }
    return 0xFF;
}

static NSEventModifierFlags AKMods(UIKeyModifierFlags f) {
    NSEventModifierFlags m = 0;
    if (f & UIKeyModifierAlphaShift) m |= NSEventModifierFlagCapsLock;
    if (f & UIKeyModifierShift) m |= NSEventModifierFlagShift;
    if (f & UIKeyModifierControl) m |= NSEventModifierFlagControl;
    if (f & UIKeyModifierAlternate) m |= NSEventModifierFlagOption;
    if (f & UIKeyModifierCommand) m |= NSEventModifierFlagCommand;
    return m;
}

// A modifier key's flag and its device-dependent bit, left or right, as AppKit
// reports them (Wine's Mac driver tells the keys apart by these bits).
static const struct { UIKeyboardHIDUsage usage; NSEventModifierFlags flag, bit; } AKModifierKeys[] = {
    {0xE0, NSEventModifierFlagControl, 0x0001}, {0xE4, NSEventModifierFlagControl, 0x2000},
    {0xE1, NSEventModifierFlagShift, 0x0002}, {0xE5, NSEventModifierFlagShift, 0x0004},
    {0xE2, NSEventModifierFlagOption, 0x0020}, {0xE6, NSEventModifierFlagOption, 0x0040},
    {0xE3, NSEventModifierFlagCommand, 0x0008}, {0xE7, NSEventModifierFlagCommand, 0x0010},
};
static NSEventModifierFlags AKHeldFlags(NSEventModifierFlags held) {
    NSEventModifierFlags flags = held & NSEventModifierFlagCapsLock;
    for (size_t i = 0; i < sizeof AKModifierKeys / sizeof *AKModifierKeys; i++)
        if (held & AKModifierKeys[i].bit) flags |= AKModifierKeys[i].flag | AKModifierKeys[i].bit;
    return flags;
}
NSEventModifierFlags AKModifiersAfterKey(NSEventModifierFlags held, UIKeyboardHIDUsage usage, BOOL down) {
    for (size_t i = 0; i < sizeof AKModifierKeys / sizeof *AKModifierKeys; i++)
        if (AKModifierKeys[i].usage == usage) held = down ? held | AKModifierKeys[i].bit : held & ~AKModifierKeys[i].bit;
    return AKHeldFlags(held);
}
NSEventModifierFlags AKModifiersReconciled(NSEventModifierFlags held, NSEventModifierFlags reported) {
    held = (held & ~NSEventModifierFlagCapsLock) | (reported & NSEventModifierFlagCapsLock);
    for (size_t i = 0; i < sizeof AKModifierKeys / sizeof *AKModifierKeys; i += 2) {
        NSEventModifierFlags keys = AKModifierKeys[i].bit | AKModifierKeys[i + 1].bit;
        if (!(reported & AKModifierKeys[i].flag)) held &= ~keys;
        else if (!(held & keys)) held |= AKModifierKeys[i].bit;
    }
    return AKHeldFlags(held);
}

static BOOL AKWindowInputDiagnostics(void) {
    static BOOL enabled; static dispatch_once_t once;
    dispatch_once(&once, ^{ enabled=[NSProcessInfo.processInfo.arguments containsObject:@"--window-input-diagnostics"]; });
    return enabled;
}
@interface AKGuestUIWindow : UIWindow
@end
@implementation AKGuestUIWindow
- (void)sendEvent:(UIEvent *)event {
    static unsigned reports;
    if(AKWindowInputDiagnostics() && reports++<24)
        AKLog(@"UIKit event type=%ld touches=%lu key=%d hidden=%d level=%g",(long)event.type,(unsigned long)event.allTouches.count,self.keyWindow,self.hidden,self.windowLevel);
    [super sendEvent:event];
}
@end

@class AKHostView;
@interface AKHostContainerView : UIView
@property (nonatomic, weak) AKHostView *host;
@end

@interface AKHostView : UIView <UIPointerInteractionDelegate, AKTouchControlsDelegate>
@property (nonatomic, weak) NSWindow *nsWindow;
@end

@implementation AKHostView { CGPoint _last; NSEventModifierFlags _mods; BOOL _pressedRight, _pressedLeft, _pointerInside, _softwareCursor; CALayer *_cursorLayer; UIPointerInteraction *_pointer; UIPointerStyle *_gamePointerStyle; unsigned _hoverUpdates, _pointerUpdates, _cursorVisibilityReasons; NSCursor *_shownCursor; NSImage *_shownImage; BOOL _shownHidden; NSTimeInterval _pointerReportTime; CGPoint _cursorHotSpot;
    AKCursorOutline *_cursorOutline;
    AKTouchControls *_touchControls;
    BOOL _touchCursorActive, _touchCursorInitialized, _pressedMiddle;
    NSTimeInterval _lastTouchClickTime;
    CGPoint _lastTouchClickPoint;
    unsigned _lastTouchButton;
    NSInteger _touchClickCount;
    CGSize _touchViewportSize;
    NSArray<NSLayoutConstraint *> *_touchRow, *_touchColumn;
    CGRect _touchStrip;
    CGSize _touchStripSize;
    // A touch drag with the right button held (a game's camera): what it
    // sent and when the game captured the pointer, for the log.
    BOOL _cameraDragging;
    CGPoint _cameraTotal;
    NSTimeInterval _cameraPressed, _cameraCaptured;
    CGFloat _cameraLargestStep;
    unsigned _cameraSteps, _cameraWarps, _cameraReports, _cameraEdgeSteps;
    // A touch step's own motion, for the event that carries it (postMouse).
    BOOL _motionGiven;
    CGPoint _motion;
    // Raw pointer (pointer acceleration switched off, AKPointerAccelerationEnabled):
    // with a mouse attached the iPadOS pointer stays locked, as it is while a
    // game captures it, and the free pointer too moves by the mouse's own
    // motion times _rawSpeed. iPadOS draws no pointer then; _cursorLayer does.
    // Where iPadOS grants no lock (a window that is not full screen), the
    // iPadOS pointer drives the game as before.
    BOOL _rawPointer, _rawCursorActive;
    double _rawSpeed;
    // The pointer Tolkara draws (raw pointer) moves on the mouse's own queue, so it keeps
    // its pace when the main thread is busy with the application's frame. The main thread
    // still takes every step, in order, and gives it to the application as before.
    // _fast* are shared between the two under _fastLock; _fastPending counts steps the
    // main thread has not taken yet, while the drawn place runs ahead of _last.
    os_unfair_lock _fastLock; CGPoint _fastPoint, _fastHot; CGSize _fastBounds, _fastSize;
    double _fastSpeed; BOOL _fastDraw; unsigned _fastPending;
}
- (instancetype)initWithFrame:(CGRect)f {
    if ((self = [super initWithFrame:f])) {
        self.multipleTouchEnabled = NO;
        // Before the first pointer event the cursor rests mid-window, as a
        // Mac's would somewhere on screen: not in a corner, where a game that
        // polls the position would hover whatever sits there.
        _last = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        _touchStrip = CGRectNull;
        _softwareCursor=[NSProcessInfo.processInfo.arguments containsObject:@"--software-cursor"];
        AKLog(@"cursor presentation=%@",_softwareCursor?@"software overlay":@"native iPad pointer");
        _rawPointer=!AKPointerAccelerationEnabled(); _rawSpeed=AKPointerSpeed();
        if(_rawPointer) AKLog(@"pointer acceleration off: raw mouse pointer, speed %.2f",_rawSpeed);
        // Only move a standalone layer off main. A UIView backing layer belongs to UIKit.
        _cursorLayer=[CALayer layer];
        _cursorLayer.zPosition=100000; _cursorLayer.hidden=YES; [self.layer addSublayer:_cursorLayer];
        _pointer=[[UIPointerInteraction alloc] initWithDelegate:self]; [self addInteraction:_pointer];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(cursorChanged:) name:@"AKCursorDidChange" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(captureChanged:) name:@"AKMouseCaptureDidChange" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(anchorChanged:) name:@"AKMouseAnchorChanged" object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(mouseConnected:) name:GCMouseDidConnectNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(captureChanged:) name:GCMouseDidDisconnectNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(lockChanged:) name:UIPointerLockStateDidChangeNotification object:nil];
        for(GCMouse *mouse in GCMouse.mice)[self installMouse:mouse];
        [self addGestureRecognizer:[[UIHoverGestureRecognizer alloc] initWithTarget:self action:@selector(hover:)]];
        // Optional on-screen keyboard and trackpad: on by default on iPhone,
        // off on iPad, where their columns would take part of the screen.
        if (AKTouchControls.enabled) [self installTouchControls];
    }
    return self;
}
- (void)installTouchControls {
    _touchControls = [[AKTouchControls alloc] initWithFrame:CGRectZero];
    _touchControls.delegate = self;
    _touchControls.gameView = self;
    _touchControls.translatesAutoresizingMaskIntoConstraints = NO;
    [self placeTouchControlsIn:self];
    [self touchTrackpadChanged:_touchControls.trackpadEnabled];
}
// The controls live in the game's container where it has one, so that their
// columns stand beside the game instead of over it.
- (void)placeTouchControlsIn:(UIView *)parent {
    if (_touchControls.superview == parent) return;
    if (_touchRow) [NSLayoutConstraint deactivateConstraints:_touchRow];
    if (_touchColumn) [NSLayoutConstraint deactivateConstraints:_touchColumn];
    [parent addSubview:_touchControls];
    _touchRow = @[
        [_touchControls.widthAnchor constraintEqualToConstant:200],
        [_touchControls.heightAnchor constraintEqualToConstant:44],
        [_touchControls.trailingAnchor constraintEqualToAnchor:self.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [_touchControls.bottomAnchor constraintEqualToAnchor:parent.keyboardLayoutGuide.topAnchor constant:-8],
    ];
    // In a column layout the controls cover the container (they take touches
    // only on their buttons) down to the iOS keyboard's top. Only that edge
    // moves with the keyboard: the buttons keep their places, and those the
    // open keyboard would cover are hidden.
    _touchColumn = @[
        [_touchControls.leadingAnchor constraintEqualToAnchor:parent.leadingAnchor],
        [_touchControls.trailingAnchor constraintEqualToAnchor:parent.trailingAnchor],
        [_touchControls.topAnchor constraintEqualToAnchor:parent.topAnchor],
        [_touchControls.bottomAnchor constraintEqualToAnchor:parent.keyboardLayoutGuide.topAnchor],
    ];
    [NSLayoutConstraint activateConstraints:_touchControls.vertical ? _touchColumn : _touchRow];
}
// The iPhone Duo's inner display keeps a column at one side for the status
// bar, an occlusion region; Apple's own bars stack their buttons under it.
// Returns that column below the status bar in the view's coordinates, narrowed
// to the buttons' width (AKTouchControlsColumnWidth) at the screen's edge, or a
// null rect on other screens. The region is also looked for while inactive:
// on the device it goes once the game hides the status bar, and safe-area
// insets never mark the strip.
+ (CGRect)touchControlsStripIn:(UIView *)view regions:(NSUInteger *)count {
    *count = 0;
    // UIView's reserved regions (iOS 27.1), named at run time: an Xcode whose
    // SDK is older, as on the release's build machine, does not declare them.
    // Options 1 is UIViewReservedRegionQueryOptionsIncludeInactive.
    SEL query = NSSelectorFromString(@"reservedRegionsOfKind:options:"), occlusion = NSSelectorFromString(@"occlusionRegionKind");
    Class kinds = NSClassFromString(@"UIViewReservedRegionKind");
    if (kinds && [kinds respondsToSelector:occlusion] && [view respondsToSelector:query]) {
        CGRect bounds = view.bounds;
        id kind = ((id (*)(id, SEL))objc_msgSend)(kinds, occlusion);
        NSArray *regions = ((NSArray *(*)(id, SEL, id, NSUInteger))objc_msgSend)(view, query, kind, 1);
        *count = regions.count;
        for (id region in regions) {
            if (![region respondsToSelector:@selector(frame)]) continue;
            CGRect frame = ((CGRect (*)(id, SEL))objc_msgSend)(region, @selector(frame));
            BOOL trailing = CGRectGetMaxX(frame) >= CGRectGetMaxX(bounds) - 1, leading = CGRectGetMinX(frame) <= CGRectGetMinX(bounds) + 1;
            if (trailing == leading || frame.size.width < 44 || frame.size.width > bounds.size.width / 4 ||
                CGRectGetMinY(frame) > CGRectGetMinY(bounds) + 1 || CGRectGetMaxY(frame) > CGRectGetMidY(bounds)) continue;
            // Only as wide as the buttons need, against the screen's edge.
            CGFloat width = MIN(frame.size.width, AKTouchControlsColumnWidth);
            CGFloat x = trailing ? CGRectGetMaxX(frame) - width : frame.origin.x;
            return CGRectMake(x, CGRectGetMaxY(frame) + 8, width, CGRectGetMaxY(bounds) - CGRectGetMaxY(frame) - 8);
        }
    }
    return CGRectNull;
}
// Called by the container (or, without one, by this view itself).
- (void)layoutTouchControlsIn:(UIView *)parent {
    if (!_touchControls) {
        if (parent != self && !CGRectEqualToRect(self.frame, parent.bounds)) self.frame = parent.bounds;
        return;
    }
    [self placeTouchControlsIn:parent];
    NSUInteger regions;
    CGRect strip = [AKHostView touchControlsStripIn:parent regions:&regions];
    CGSize size = parent.bounds.size;
    // The strip is part of the screen: once found it stays for this screen
    // size even if UIKit stops reporting it; a new size looks again.
    BOOL kept = CGRectIsNull(strip) && !CGRectIsNull(_touchStrip) && CGSizeEqualToSize(_touchStripSize, size);
    if (kept) strip = _touchStrip;
    _touchStrip = strip;
    _touchStripSize = size;
    // Row, one column a side or two: from the container's size, its safe area
    // and the strip, never from the iOS keyboard, so that opening it moves
    // neither the game nor a button.
    AKTouchLayout layout = AKTouchLayoutFor(size, parent.safeAreaInsets, strip), old = _touchControls.layout;
    CGRect game = parent == self ? self.bounds : layout.game;
    if (memcmp(&layout, &old, sizeof layout)) {
        // Positions only: no screen contents or touches.
        AKLog(@"touch controls layout=%@ strip=%@ game=%@ size=%@ safe=%@ regions=%lu",
              @[@"row", @"column", @"two columns"][layout.columns], NSStringFromCGRect(strip), NSStringFromCGRect(game),
              NSStringFromCGSize(size), NSStringFromUIEdgeInsets(parent.safeAreaInsets), (unsigned long)regions);
        [NSLayoutConstraint deactivateConstraints:layout.columns ? _touchRow : _touchColumn];
        [NSLayoutConstraint activateConstraints:layout.columns ? _touchColumn : _touchRow];
        _touchControls.layout = layout;
    }
    if (parent == self) return;
    // The game draws only between the columns, and sees a display that size,
    // as a Mac whose screen ends where the columns begin.
    if (!CGRectEqualToRect(self.frame, game)) self.frame = game;
    AKScreenSetGameSize(game.size.width, game.size.height);
}
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *target=[super hitTest:point withEvent:event];
    static unsigned reports;
    if(AKWindowInputDiagnostics() && reports++<24)
        AKLog(@"host hit-test target=%@ enabled=%d hidden=%d bounds=%@",NSStringFromClass(target.class),self.userInteractionEnabled,self.hidden,NSStringFromCGRect(self.bounds));
    return target;
}
- (BOOL)canBecomeFirstResponder { return YES; }
- (void)setNsWindow:(NSWindow *)window {
    _nsWindow = window;
    window.ak_mouseLocation = CGPointMake(_last.x, self.bounds.size.height - _last.y);
    if (window) mouseScreenLocation = [window convertPointToScreen:window.ak_mouseLocation];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.nsWindow ak_hostBoundsChanged:self.bounds];
    if (![self.superview isKindOfClass:AKHostContainerView.class]) [self layoutTouchControlsIn:self];
    if (!_touchCursorInitialized && _touchControls.trackpadEnabled) [self touchTrackpadChanged:YES];
    if (!CGSizeEqualToSize(_touchViewportSize, self.bounds.size)) {
        [_touchControls cancelTouches];
        _touchViewportSize = self.bounds.size;
        _last.x = MAX(0, MIN(self.bounds.size.width - 1, _last.x));
        _last.y = MAX(0, MIN(self.bounds.size.height - 1, _last.y));
        self.nsWindow.ak_mouseLocation = CGPointMake(_last.x, self.bounds.size.height - _last.y);
        if (self.nsWindow) mouseScreenLocation = [self.nsWindow convertPointToScreen:self.nsWindow.ak_mouseLocation];
        [self positionCursor];
    }
}
- (void)touchTrackpadChanged:(BOOL)enabled {
    self.multipleTouchEnabled = enabled;
    if (enabled && !_touchCursorInitialized && self.bounds.size.width > 0 && self.bounds.size.height > 0) {
        _last = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        self.nsWindow.ak_mouseLocation = CGPointMake(_last.x, self.bounds.size.height - _last.y);
        _touchCursorInitialized = YES;
    }
    _touchCursorActive = enabled;
    _pointerInside = enabled;
    [self cursorChanged:nil];
}
- (void)activateTouchCursor {
    if (!_touchCursorActive) { _touchCursorActive = YES; [self cursorChanged:nil]; }
    _pointerInside = YES;
}
// Touch motion reaches the game as a mouse's would, as it happens: a button
// press, then drags, each with its delta. A game that captures the pointer a
// frame after the right button goes down takes the drags before that as any
// Mac game does. Nothing is held back to be sent later in one piece: that
// made a camera stand still and then jump.
- (void)touchMoveBy:(CGPoint)delta {
    if (!isfinite(delta.x) || !isfinite(delta.y)) return;
    [self activateTouchCursor];
    [self sendTouchMotion:delta];
}
- (void)sendTouchMotion:(CGPoint)delta {
    if (_cameraDragging) {
        _cameraSteps++;
        _cameraTotal.x += delta.x; _cameraTotal.y += delta.y;
        _cameraLargestStep = MAX(_cameraLargestStep, hypot(delta.x, delta.y));
    }
    if (AKMouseIsCaptured()) {
        // Camera motion uses deltas even at a screen edge, without a physical
        // mouse: the same confined path as a mouse's (which takes y up).
        [self postRelativeMouseX:delta.x y:-delta.y];
        [self positionCursor];
    } else {
        [self movePointerBy:delta];
    }
}
// Moves the free pointer by a relative step (touch trackpad, raw mouse).
- (void)movePointerBy:(CGPoint)delta {
    NSEventType type = _pressedRight ? NSEventTypeRightMouseDragged : _pressedLeft ? NSEventTypeLeftMouseDragged : _pressedMiddle ? NSEventTypeOtherMouseDragged : NSEventTypeMouseMoved;
    CGPoint wanted = CGPointMake(_last.x + delta.x, _last.y + delta.y);
    CGPoint point = CGPointMake(MAX(0, MIN(self.bounds.size.width - 1, wanted.x)),
                               MAX(0, MIN(self.bounds.size.height - 1, wanted.y)));
    if (_cameraDragging && !CGPointEqualToPoint(point, wanted)) _cameraEdgeSteps++;
    // As a Mac's mouse: the pointer stops at the window's edge, but the
    // event still carries the motion. A game that turns its camera by the
    // deltas without capturing the pointer keeps turning there.
    _motionGiven = YES; _motion = delta;
    [self postMouse:type at:point button:_pressedRight ? 1 : _pressedMiddle ? 2 : 0];
    _motionGiven = NO;
}
- (void)touchScrollBy:(CGPoint)delta {
    [self activateTouchCursor];
    NSEvent *event = [NSEvent new];
    event.type = NSEventTypeScrollWheel; event.window = self.nsWindow;
    event.locationInWindow = self.nsWindow.ak_mouseLocation; event.modifierFlags = _mods;
    event.deltaX = event.scrollingDeltaX = delta.x;
    event.deltaY = event.scrollingDeltaY = delta.y;
    event.timestamp = NSProcessInfo.processInfo.systemUptime;
    [NSApp postEvent:event atStart:NO];
}
// Camera mode: the pointer goes where the finger touched, so a tap clicks what
// is under it and a camera drag starts there. A pointer the game holds
// (captured) stays where it is.
- (void)touchPointAt:(CGPoint)point {
    if (!isfinite(point.x) || !isfinite(point.y)) return;
    [self activateTouchCursor];
    if (AKMouseIsCaptured()) return;
    point = CGPointMake(MAX(0, MIN(self.bounds.size.width - 1, point.x)), MAX(0, MIN(self.bounds.size.height - 1, point.y)));
    if (CGPointEqualToPoint(point, _last)) return;
    NSEventType type = _pressedRight ? NSEventTypeRightMouseDragged : _pressedLeft ? NSEventTypeLeftMouseDragged :
                       _pressedMiddle ? NSEventTypeOtherMouseDragged : NSEventTypeMouseMoved;
    [self postMouse:type at:point button:_pressedRight ? 1 : _pressedMiddle ? 2 : 0];
}
- (void)touchButton:(unsigned)button pressed:(BOOL)pressed {
    if (button > 2) return;
    [self activateTouchCursor];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (button == 1) [self touchCamera:pressed];
    if (pressed) {
        BOOL twice = _touchClickCount == 1 && button == _lastTouchButton && now - _lastTouchClickTime < 0.5 &&
                     hypot(_last.x - _lastTouchClickPoint.x, _last.y - _lastTouchClickPoint.y) < 4;
        _touchClickCount = twice ? 2 : 1;
        _lastTouchClickTime = now; _lastTouchClickPoint = _last; _lastTouchButton = button;
    }
    NSEventType type = button == 2 ? (pressed ? NSEventTypeOtherMouseDown : NSEventTypeOtherMouseUp) :
                       button == 1 ? (pressed ? NSEventTypeRightMouseDown : NSEventTypeRightMouseUp) :
                                     (pressed ? NSEventTypeLeftMouseDown : NSEventTypeLeftMouseUp);
    [self postMouse:type at:_last button:button clicks:_touchClickCount];
}
- (void)touchCamera:(BOOL)pressed {
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (pressed) {
        _cameraDragging = YES;
        _cameraPressed = now;
        _cameraCaptured = AKMouseIsCaptured() ? now : 0;
        _cameraTotal = CGPointZero;
        _cameraLargestStep = 0; _cameraSteps = _cameraWarps = _cameraEdgeSteps = 0;
        return;
    }
    if (!_cameraDragging) return;
    _cameraDragging = NO;
    // Motion sizes only, in points, for the first drags of a session.
    if (_cameraReports++ < 150)
        AKLog(@"touch camera drag capture_ms=%.0f steps=%u total=(%.0f,%.0f) largest_step=%.0f warps=%u captured=%d edge_steps=%u",
              _cameraCaptured ? (_cameraCaptured - _cameraPressed) * 1000 : -1, _cameraSteps, _cameraTotal.x, _cameraTotal.y,
              _cameraLargestStep, _cameraWarps, AKMouseIsCaptured(), _cameraEdgeSteps);
}
- (void)postTextKey:(unsigned short)code characters:(NSString *)characters unmodified:(NSString *)unmodified modifiers:(NSEventModifierFlags)modifiers {
    for (unsigned index = 0; index < 2; index++) {
        NSEvent *event = [NSEvent new];
        event.type = index == 0 ? NSEventTypeKeyDown : NSEventTypeKeyUp;
        event.window = self.nsWindow; event.keyCode = code; event.modifierFlags = modifiers;
        event.characters = characters; event.charactersIgnoringModifiers = unmodified;
        event.timestamp = NSProcessInfo.processInfo.systemUptime;
        [NSApp postEvent:event atStart:NO];
    }
}
- (void)touchInsertText:(NSString *)text {
    AKEnumerateTextKeys(text, ^(NSString *characters, NSString *unmodified, unsigned short code, NSUInteger modifiers) {
        [self postTextKey:code characters:characters unmodified:unmodified modifiers:modifiers];
    });
}
- (void)touchSpecialKey:(unsigned short)code characters:(NSString *)characters {
    [self postTextKey:code characters:characters unmodified:characters modifiers:0];
}
// The on-screen Shift: the left Shift key's press and release, and the
// modifier on every mouse and key event while it is held.
- (void)touchShift:(BOOL)pressed { [self touchModifier:0xE1 pressed:pressed]; }
// The left Control, Shift or Option key, by its keyboard usage.
- (void)touchModifier:(unsigned)usage pressed:(BOOL)pressed {
    if (usage < 0xE0 || usage > 0xE2) return;
    NSEventModifierFlags now = AKModifiersAfterKey(_mods, usage, pressed);
    if (now == _mods) return;
    _mods = now;
    NSEvent *event = [NSEvent new];
    event.type = NSEventTypeFlagsChanged; event.window = self.nsWindow; event.keyCode = (unsigned short[]){59, 56, 58}[usage - 0xE0]; event.modifierFlags = _mods;
    event.timestamp = NSProcessInfo.processInfo.systemUptime;
    [NSApp postEvent:event atStart:NO];
}
// A held key from the movement stick, with the hardware keyboard's modifiers.
- (void)touchKey:(unsigned short)code characters:(NSString *)characters pressed:(BOOL)pressed {
    NSEvent *event = [NSEvent new];
    event.type = pressed ? NSEventTypeKeyDown : NSEventTypeKeyUp;
    event.window = self.nsWindow; event.keyCode = code; event.modifierFlags = _mods;
    event.characters = event.charactersIgnoringModifiers = characters;
    event.timestamp = NSProcessInfo.processInfo.systemUptime;
    [NSApp postEvent:event atStart:NO];
}
- (BOOL)wantsPointerLock { return (AKMouseIsCaptured() || _rawPointer) && GCMouse.mice.count>0; }
// The free pointer follows the mouse's raw motion: only while iPadOS holds
// its own pointer still, or both would move the game's.
- (BOOL)rawPointerActive { return _rawPointer && GCMouse.mice.count>0 && self.window.windowScene.pointerLockState.locked; }
- (BOOL)usesRelativeMouse { return GCMouse.mice.count>0 && (AKMouseIsCaptured() || [self rawPointerActive]); }
- (void)captureChanged:(NSNotification *)notification {
    (void)notification;
    if(!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(),^{[self captureChanged:nil];});return; }
    [self.window.rootViewController setNeedsUpdateOfPrefersPointerLocked];
    AKLog(@"mouse capture requested=%d raw_devices=%lu",AKMouseIsCaptured(),(unsigned long)GCMouse.mice.count);
    if (_cameraDragging && AKMouseIsCaptured() && !_cameraCaptured) _cameraCaptured = NSProcessInfo.processInfo.systemUptime;
}
- (void)lockChanged:(NSNotification *)notification {
    (void)notification;
    AKLog(@"pointer lock active=%d",self.window.windowScene.pointerLockState.locked);
    // The raw pointer appears where the iPadOS pointer was, and hides once
    // iPadOS draws its own again.
    if(_rawPointer) { _rawCursorActive=[self rawPointerActive]; if(_rawCursorActive)_pointerInside=YES; [self positionCursor]; }
}
- (void)anchorChanged:(NSNotification *)notification {
    if(!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(),^{[self anchorChanged:notification];});return; }
    NSPoint screen=CGPointMake([notification.userInfo[@"x"] doubleValue],
        NSScreen.mainScreen.frame.size.height-[notification.userInfo[@"y"] doubleValue]);
    self.nsWindow.ak_mouseLocation=[self.nsWindow convertPointFromScreen:screen];
    mouseScreenLocation=screen;
    _last=CGPointMake(self.nsWindow.ak_mouseLocation.x,self.bounds.size.height-self.nsWindow.ak_mouseLocation.y);
    if(_cameraDragging)_cameraWarps++;
}
- (void)mouseConnected:(NSNotification *)notification { [self installMouse:notification.object]; [self captureChanged:nil]; }
- (void)installMouse:(GCMouse *)mouse {
    // TOLKARA_POINTER_MAIN_THREAD=1: everything on the main thread, as before.
    static dispatch_queue_t mouseQueue; static dispatch_once_t once;
    dispatch_once(&once,^{
        if(!getenv("TOLKARA_POINTER_MAIN_THREAD"))
            mouseQueue=dispatch_queue_create("tolkara.mouse",dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INTERACTIVE,0));
        AKLog(@"raw mouse handlers on %s",mouseQueue?"their own queue":"the main thread");
    });
    BOOL own=mouseQueue!=nil;
    mouse.handlerQueue=own?mouseQueue:dispatch_get_main_queue();
    // Every handler's work still happens on the main thread, in the order it arrived.
    void (^onMain)(dispatch_block_t)=^(dispatch_block_t block) { if(own)dispatch_async(dispatch_get_main_queue(),block); else block(); };
    __weak AKHostView *weakSelf=self;
    mouse.mouseInput.mouseMovedHandler=^(GCMouseInput *input,float dx,float dy) {
        (void)input;
        if(!isfinite(dx) || !isfinite(dy))return;
        if(own) [weakSelf rawMouseDrawnX:dx y:dy];
        onMain(^{
            AKHostView *view=weakSelf; if(!view)return;
            if(own) { os_unfair_lock_lock(&view->_fastLock); if(view->_fastPending)view->_fastPending--; os_unfair_lock_unlock(&view->_fastLock); }
            if(!view.window.isKeyWindow || ![view usesRelativeMouse]) { if(own)[view positionCursor]; return; }
            [view rawMouseMovedX:dx y:dy];
        });
    };
    mouse.mouseInput.leftButton.pressedChangedHandler=^(GCControllerButtonInput *button,float value,BOOL pressed) { (void)button;(void)value;onMain(^{ [weakSelf rawButton:0 pressed:pressed]; }); };
    mouse.mouseInput.rightButton.pressedChangedHandler=^(GCControllerButtonInput *button,float value,BOOL pressed) { (void)button;(void)value;onMain(^{ [weakSelf rawButton:1 pressed:pressed]; }); };
    mouse.mouseInput.scroll.valueChangedHandler=^(GCControllerDirectionPad *pad,float x,float y) { (void)pad; onMain(^{
        AKHostView *view=weakSelf;if(!view || !view.window.isKeyWindow)return;
        NSEvent *event=[NSEvent new];event.window=view.nsWindow;event.type=NSEventTypeScrollWheel;
        event.locationInWindow=view.nsWindow.ak_mouseLocation;event.modifierFlags=view->_mods;
        // GCMouse reports the device's own direction. AppKit's deltas follow
        // natural scrolling, the default on the iPad as on the Mac.
        event.deltaX=event.scrollingDeltaX=-x;event.deltaY=event.scrollingDeltaY=-y;
        event.timestamp=NSProcessInfo.processInfo.systemUptime;[NSApp postEvent:event atStart:NO];
    }); };
    AKLog(@"raw mouse input installed");
}
// On the mouse's own queue: one step of the mouse moves the drawn pointer at once, by the
// same rule the main thread applies to _last when the step reaches it (movePointerBy).
- (void)rawMouseDrawnX:(CGFloat)dx y:(CGFloat)dy {
    if(!isfinite(dx) || !isfinite(dy))return;
    os_unfair_lock_lock(&_fastLock);
    _fastPending++;
    BOOL draw=_fastDraw; CGPoint centre=CGPointZero;
    if(draw) {
        CGPoint p=CGPointMake(_fastPoint.x+dx*_fastSpeed,_fastPoint.y-dy*_fastSpeed);
        p.x=MAX(0,MIN(_fastBounds.width-1,p.x)); p.y=MAX(0,MIN(_fastBounds.height-1,p.y));
        _fastPoint=p;
        centre=CGPointMake(p.x-_fastHot.x+_fastSize.width/2,p.y-_fastHot.y+_fastSize.height/2);
    }
    // The layer is moved under the lock, as the main thread's own placing is, so that
    // neither puts back an older place over a newer one.
    if(draw) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _cursorLayer.position=centre;
        [CATransaction commit];
    }
    os_unfair_lock_unlock(&_fastLock);
    if(draw)[CATransaction flush];
}
// A mouse's own motion (y up), with the iPadOS pointer locked. A pointer the
// game holds takes it as it is. The free pointer (raw pointer only) moves by
// it at a constant speed, with no acceleration, and stops at the view's edge.
- (void)rawMouseMovedX:(CGFloat)dx y:(CGFloat)dy {
    if(!isfinite(dx) || !isfinite(dy))return;
    if(AKMouseIsCaptured()) { [self postRelativeMouseX:dx y:dy]; if(_rawCursorActive)[self positionCursor]; return; }
    _touchCursorActive=NO; _rawCursorActive=YES; _pointerInside=YES;
    [self movePointerBy:CGPointMake(dx*_rawSpeed,-dy*_rawSpeed)];
}
// Preserve physical deltas while keeping a virtual cursor inside the desktop
// confinement rect. Wine uses absolute positions inside it and deltas at its edges.
- (void)postRelativeMouseX:(CGFloat)dx y:(CGFloat)dy {
    if(!isfinite(dx) || !isfinite(dy))return;
    NSPoint point=self.nsWindow.ak_mouseLocation;
    point.x+=dx;point.y+=dy;
    NSRect rect=self.nsWindow.mouseConfinementRect;
    if(CGRectIsEmpty(rect))rect=(NSRect){CGPointZero,self.bounds.size};
    point.x=fmax(CGRectGetMinX(rect),fmin(CGRectGetMaxX(rect)-1,point.x));
    point.y=fmax(CGRectGetMinY(rect)+1,fmin(CGRectGetMaxY(rect),point.y));
    self.nsWindow.ak_mouseLocation=point;
    mouseScreenLocation=[self.nsWindow convertPointToScreen:point];
    _last=CGPointMake(point.x,self.bounds.size.height-point.y);
    NSEvent *event=[NSEvent new];event.window=self.nsWindow;event.modifierFlags=_mods;
    event.type=_pressedRight?NSEventTypeRightMouseDragged:_pressedLeft?NSEventTypeLeftMouseDragged:_pressedMiddle?NSEventTypeOtherMouseDragged:NSEventTypeMouseMoved;
    event.buttonNumber=_pressedRight?1:_pressedMiddle?2:0;event.locationInWindow=point;
    event.deltaX=dx;event.deltaY=-dy;event.timestamp=NSProcessInfo.processInfo.systemUptime;
    [NSApp postEvent:event atStart:NO];
}
- (void)rawButton:(NSInteger)button pressed:(BOOL)pressed {
    if(!self.window.isKeyWindow)return;
    BOOL previous=button?_pressedRight:_pressedLeft;
    if(previous==pressed || (pressed && ![self usesRelativeMouse]))return;
    NSEventType type=button?(pressed?NSEventTypeRightMouseDown:NSEventTypeRightMouseUp):(pressed?NSEventTypeLeftMouseDown:NSEventTypeLeftMouseUp);
    [self postMouse:type at:_last button:button];
}

- (void)postMouse:(NSEventType)t at:(CGPoint)p button:(NSInteger)b {
    [self postMouse:t at:p button:b clicks:1];
}
- (void)postMouse:(NSEventType)t at:(CGPoint)p button:(NSInteger)b clicks:(NSInteger)clicks {
    if(t==NSEventTypeLeftMouseDown)_pressedLeft=YES;
    if(t==NSEventTypeLeftMouseUp)_pressedLeft=NO;
    if(t==NSEventTypeRightMouseDown)_pressedRight=YES;
    if(t==NSEventTypeRightMouseUp)_pressedRight=NO;
    if(t==NSEventTypeOtherMouseDown)_pressedMiddle=YES;
    if(t==NSEventTypeOtherMouseUp)_pressedMiddle=NO;
    NSEvent *e = [NSEvent new];
    e.type = t; e.window = self.nsWindow; e.modifierFlags = _mods; e.buttonNumber = b; e.clickCount = clicks;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    e.locationInWindow = CGPointMake(p.x, self.bounds.size.height - p.y); self.nsWindow.ak_mouseLocation=e.locationInWindow;   // AppKit: bottom-left origin
    mouseScreenLocation=[self.nsWindow convertPointToScreen:e.locationInWindow];
    e.deltaX = _motionGiven ? _motion.x : p.x - _last.x; e.deltaY = _motionGiven ? _motion.y : p.y - _last.y; _last = p;
    NSView *view=self.nsWindow.contentView;
    NSCursor *cursor=[view ak_cursorAtPoint:[view convertPoint:e.locationInWindow fromView:nil]];
    if(cursor && cursor!=NSCursor.currentCursor) [cursor set];
    [self positionCursor];
    static unsigned loggedMouse; if(loggedMouse<8 && t!=NSEventTypeMouseMoved) { loggedMouse++; AKLog(@"mouse event type=%lu point=(%g,%g)",(unsigned long)t,e.locationInWindow.x,e.locationInWindow.y); }
    [NSApp postEvent:e atStart:NO];
}
- (void)cursorChanged:(NSNotification *)notification {
    if(!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(),^{ [self cursorChanged:notification]; }); return; }
    NSCursor *cursor=NSCursor.currentCursor;
    // An application may set the cursor it already has on every frame (Path of Exile 2 does):
    // the same cursor with the same image needs no new picture and no new pointer shape, only
    // its place and whether it shows. What is shown is kept per view: each window has its own
    // picture and pointer shape. A window coming on screen (no notification) always rebuilds.
    // Off unless TOLKARA_CURSOR_SHORTCUT=1: with it the pointer Tolkara draws moved in jerks in
    // Path of Exile 2 on an iPad (2026-12-15), for a reason not yet found.
    static int rebuild=-1;
    if(rebuild<0) rebuild=getenv("TOLKARA_CURSOR_SHORTCUT")==NULL;
    BOOL hidden=AKCursorIsHidden();
    if(!rebuild && notification && _shownCursor && cursor==_shownCursor && cursor.image==_shownImage) {
        // The pointer is still asked to look again each time, as it always was: UIKit then
        // requests its region, and that request is what brings the pointer's place up to date
        // while the application's own loop holds events back.
        _shownHidden=hidden;
        [self positionCursor]; [_pointer invalidate];
        return;
    }
    _shownHidden=hidden;
    _shownCursor=cursor; _shownImage=cursor.image;
    CGImageRef image=[cursor.image CGImageForProposedRect:NULL context:nil hints:nil];
    CGSize size=image ? cursor.image.size : CGSizeMake(18,24);
    static UIImage *arrow;
    if(!image && !arrow) {
        // SF Symbols need rasterizing before they can be used as layer contents.
        UIImage *symbol=[[UIImage systemImageNamed:@"cursorarrow"] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal];
        arrow=[[[UIGraphicsImageRenderer alloc] initWithSize:size] imageWithActions:^(UIGraphicsImageRendererContext *context) {
            [symbol drawInRect:(CGRect){CGPointZero,size}];
        }];
    }
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _cursorLayer.contents=(__bridge id)(image ?: arrow.CGImage);
    _cursorLayer.bounds=(CGRect){CGPointZero,size};
    [CATransaction commit];
    _gamePointerStyle=nil;
    if(!_softwareCursor && image) {
        if(!_cursorOutline) _cursorOutline=[AKCursorOutline new];
        CGPathRef path=[_cursorOutline copyPathForImage:image size:cursor.image.size hotSpot:cursor.hotSpot];
        if(path) {
            _gamePointerStyle=[UIPointerStyle styleWithShape:[UIPointerShape shapeWithPath:[UIBezierPath bezierPathWithCGPath:path]] constrainedAxes:UIAxisNeither];
            CGPathRelease(path);
        }
    }
    _cursorHotSpot=image ? cursor.hotSpot : CGPointZero;   // the fallback arrow's tip is its corner
    [self positionCursor]; [_pointer invalidate];
}
- (void)positionCursor {
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    // While steps of the mouse are still on their way here, the drawn pointer is ahead of
    // _last and stays where its own queue put it; with none on the way the two agree.
    os_unfair_lock_lock(&_fastLock);
    if(!_fastPending) _fastPoint=_last;
    CGPoint drawn=_fastPoint;
    _fastHot=_cursorHotSpot; _fastSize=_cursorLayer.bounds.size; _fastBounds=self.bounds.size; _fastSpeed=_rawSpeed;
    _cursorLayer.frame=(CGRect){CGPointMake(drawn.x-_cursorHotSpot.x,drawn.y-_cursorHotSpot.y),_cursorLayer.bounds.size};
    os_unfair_lock_unlock(&_fastLock);
    unsigned reasons=(!_pointerInside?1:0) | (AKCursorIsHidden()?2:0) | (!_cursorLayer.contents?4:0);
    // Camera mode touches the game where the finger is: no pointer is drawn,
    // except in a left drag, where the game shows what is being carried on it.
    // Gamepad mode aims with the pointer, so it stays.
    BOOL cameraMode=_touchCursorActive && _touchControls.trackpadEnabled && !_touchControls.cursorMode && !_pressedLeft && !_touchControls.gamepad;
    _cursorLayer.hidden=!(_softwareCursor || _touchCursorActive || _rawCursorActive) || reasons!=0 || cameraMode;
    BOOL fastDraw=_rawCursorActive && !_touchCursorActive && !_cursorLayer.hidden && !AKMouseIsCaptured() && self.window.isKeyWindow;
    os_unfair_lock_lock(&_fastLock); _fastDraw=fastDraw; os_unfair_lock_unlock(&_fastLock);
    if(reasons!=_cursorVisibilityReasons) { _cursorVisibilityReasons=reasons; AKLog(@"cursor visibility hidden=%d outside=%d game_hidden=%d no_image=%d",reasons!=0,!!(reasons&1),!!(reasons&2),!!(reasons&4)); }
    [CATransaction commit];
    // The desktop client owns a nested event loop. UIKit's outer-loop commit
    // can wait until pointer tracking ends; publish each cursor update now.
    [CATransaction flush];
}
- (UIPointerStyle *)pointerInteraction:(UIPointerInteraction *)interaction styleForRegion:(UIPointerRegion *)region {
    (void)interaction; (void)region;
    if(AKCursorIsHidden())return UIPointerStyle.hiddenPointerStyle;
    if(_softwareCursor && NSCursor.currentCursor.image)return UIPointerStyle.hiddenPointerStyle;
    return _gamePointerStyle ?: UIPointerStyle.systemPointerStyle;
}
- (UIPointerRegion *)pointerInteraction:(UIPointerInteraction *)interaction regionForRequest:(UIPointerRegionRequest *)request defaultRegion:(UIPointerRegion *)defaultRegion {
    (void)interaction;
    // UIKit requests a region as the hardware pointer moves. Feed this direct
    // location into the desktop bridge as well as the hover recognizer, whose
    // recognition can be deferred by the client's nested event loop.
    _pointerUpdates++;
    [self reconcileModifiers:AKMods(request.modifiers)];
    [self moveHoverTo:request.location inside:YES];
    return defaultRegion;
}
- (void)moveHoverTo:(CGPoint)point inside:(BOOL)inside {
    if([self usesRelativeMouse])return;
    BOOL wasTouchCursor = _touchCursorActive || _rawCursorActive;
    _touchCursorActive = NO; _rawCursorActive = NO;
    BOOL changed=wasTouchCursor || _pointerInside!=inside || !CGPointEqualToPoint(_last,point);
    _pointerInside=inside;
    if(changed) [self postMouse:_pressedRight?NSEventTypeRightMouseDragged:_pressedLeft?NSEventTypeLeftMouseDragged:NSEventTypeMouseMoved at:point button:_pressedRight?1:0];
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    if(now-_pointerReportTime>=2) {
        // Counts only: no keys, text, screen contents or pointer coordinates.
        AKLog(@"pointer delivery hover=%u region=%u",_hoverUpdates,_pointerUpdates);
        _hoverUpdates=0; _pointerUpdates=0; _pointerReportTime=now;
    }
}
- (void)hover:(UIHoverGestureRecognizer *)g {
    _hoverUpdates++;
    // An ended or cancelled hover (iPadOS hides an idle pointer) neither
    // establishes that the pointer left the window nor reports where it is:
    // its location reads as the view's corner. The pointer stays where it
    // last was, as on a Mac.
    if(g.state!=UIGestureRecognizerStateBegan && g.state!=UIGestureRecognizerStateChanged)return;
    CGPoint point=[g locationInView:self];
    [self moveHoverTo:point inside:CGRectContainsPoint(self.bounds,point)];
}
- (void)dealloc { [NSNotificationCenter.defaultCenter removeObserver:self]; }
static BOOL AKTouchesAreIndirect(NSSet<UITouch *> *touches) {
    for (UITouch *touch in touches) if (touch.type != UITouchTypeIndirectPointer) return NO;
    return touches.count > 0;
}
static BOOL AKIsRight(UIEvent *ev) { return (ev.buttonMask & UIEventButtonMaskSecondary) != 0; }
- (BOOL)handleTrackpadTouches:(NSSet<UITouch *> *)touches event:(UIEvent *)event {
    if (!_touchControls.trackpadEnabled) return NO;
    for (UITouch *touch in touches) if (touch.type == UITouchTypeDirect) {
        [_touchControls processTouches:touches withEvent:event];
        return YES;
    }
    return NO;
}
// With the raw pointer, the mouse reports its own buttons (rawButton) at the
// game's pointer. UIKit's pointer touches are at the locked iPadOS pointer,
// somewhere else, and are not used.
- (BOOL)rawPointerOwns:(NSSet<UITouch *> *)touches {
    return AKTouchesAreIndirect(touches) && [self rawPointerActive];
}
- (void)touchesBegan:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev {
    if ([self handleTrackpadTouches:t event:ev]) return;
    if ([self rawPointerOwns:t]) return;
    BOOL r = AKIsRight(ev);if(r?_pressedRight:_pressedLeft)return; _last = [t.anyObject locationInView:self];
    [self reconcileModifiers:AKMods(ev.modifierFlags)];
    // A finger's pointer arrives where it landed before the button goes down.
    // A game's hover state follows mouse-moved events (World of Warcraft's
    // login buttons do), so without this a tap presses nothing until a drag
    // has brought the pointer over the button. The move's delta is zero: the
    // location was already taken. A pointer the game holds (captured) is not
    // moved, and a mouse or trackpad has hovered there already.
    if (t.anyObject.type == UITouchTypeDirect && !AKMouseIsCaptured()) [self postMouse:NSEventTypeMouseMoved at:_last button:0];
    [self postMouse:r ? NSEventTypeRightMouseDown : NSEventTypeLeftMouseDown at:_last button:r];
}
- (void)touchesMoved:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev {
    if ([self handleTrackpadTouches:t event:ev]) return;
    if([self usesRelativeMouse])return;
    BOOL r = _pressedRight;
    CGPoint point=[t.anyObject locationInView:self];if(CGPointEqualToPoint(point,_last))return;
    [self postMouse:r ? NSEventTypeRightMouseDragged : NSEventTypeLeftMouseDragged at:point button:r];
}
- (void)touchesEnded:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev {
    if ([self handleTrackpadTouches:t event:ev]) return;
    if ([self rawPointerOwns:t]) return;
    if(!_pressedRight && !_pressedLeft)return;
    [self postMouse:_pressedRight ? NSEventTypeRightMouseUp : NSEventTypeLeftMouseUp at:[self usesRelativeMouse]?_last:[t.anyObject locationInView:self] button:_pressedRight];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)t withEvent:(UIEvent *)ev { [self touchesEnded:t withEvent:ev]; }

// UIKit's modifiers at a key or pointer event: a modifier it no longer reports
// is released, so the guest hears of that even when the key's own release was
// reported with the modifier still set.
- (void)reconcileModifiers:(NSEventModifierFlags)reported {
    NSEventModifierFlags now = AKModifiersReconciled(_mods, reported);
    if (now == _mods) return;
    BOOL released = (_mods & ~now & ~NSEventModifierFlagCapsLock) != 0;
    _mods = now;
    if (!released) return;
    NSEvent *e = [NSEvent new];
    e.window = self.nsWindow; e.type = NSEventTypeFlagsChanged; e.modifierFlags = now;
    e.timestamp = NSProcessInfo.processInfo.systemUptime;
    [NSApp postEvent:e atStart:NO];
}
- (void)postKeys:(NSSet<UIPress *> *)presses down:(BOOL)down {
    for (UIPress *p in presses) {
        UIKey *k = p.key; if (!k) continue;
        NSEvent *e = [NSEvent new];
        e.window = self.nsWindow; e.keyCode = AKKeyCode(k.keyCode); e.timestamp = p.timestamp;
        BOOL isMod = k.keyCode >= 0xE0 && k.keyCode <= 0xE7;
        // A modifier key's own press and release set and clear it; other keys carry UIKit's state.
        if (isMod) _mods = AKModifiersAfterKey(_mods, k.keyCode, down);
        else [self reconcileModifiers:AKMods(k.modifierFlags)];
        e.modifierFlags = _mods;
        e.type = isMod || k.keyCode == 0x39 ? NSEventTypeFlagsChanged : down ? NSEventTypeKeyDown : NSEventTypeKeyUp;
        e.characters = k.characters; e.charactersIgnoringModifiers = k.charactersIgnoringModifiers;
        static unsigned loggedKeys; if(loggedKeys<8) { loggedKeys++; AKLog(@"keyboard event type=%lu",(unsigned long)e.type); }
        [NSApp postEvent:e atStart:NO];
    }
}
- (void)pressesBegan:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self postKeys:p down:YES]; }
- (void)pressesEnded:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self postKeys:p down:NO]; }
- (void)pressesCancelled:(NSSet<UIPress *> *)p withEvent:(UIPressesEvent *)e { [self postKeys:p down:NO]; }
@end

@implementation AKHostContainerView
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.host layoutTouchControlsIn:self];
}
// The columns depend on the safe area, which UIKit sets after the first layout.
- (void)safeAreaInsetsDidChange {
    [super safeAreaInsetsDidChange];
    [self setNeedsLayout];
}
@end

@interface AKHostViewController : UIViewController
@property (nonatomic, readonly) AKHostView *host;
@end
@implementation AKHostViewController
// The game's view sits in a container that also holds the on-screen controls,
// so that their side columns can take screen space from the game.
- (void)loadView {
    AKHostContainerView *container = [[AKHostContainerView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    container.backgroundColor = UIColor.blackColor;
    _host = [[AKHostView alloc] initWithFrame:container.bounds];
    _host.backgroundColor = UIColor.blackColor;
    container.host = _host;
    [container addSubview:_host];
    self.view = container;
}
- (BOOL)prefersStatusBarHidden { return YES; }
// Ask UIKit to require a deliberate repeat of edge gestures while gaming.
// This is an immersive preference, not a device-wide kiosk lock.
- (UIRectEdge)preferredScreenEdgesDeferringSystemGestures { return UIRectEdgeAll; }
- (BOOL)prefersHomeIndicatorAutoHidden { return YES; }
- (BOOL)prefersPointerLocked { return [self.host wantsPointerLock]; }
- (void)viewDidAppear:(BOOL)a { [super viewDidAppear:a]; [self.host becomeFirstResponder]; }
@end

#pragma mark - NSWindow

// Experimental and opt-in (launch argument --guest-window-covers-launcher): while
// a guest window is up, the launcher's other normal-level windows are hidden
// (the shader-pause overlay, at alert level, stays above). Only the windows
// hidden here are shown again, once no guest window is visible. Not yet
// validated on a device.
static NSHashTable<UIWindow *> *guestUIWindows, *coveredWindows;
static BOOL guestWindowOption(NSString *argument, const char *name) {
    const char *value=getenv(name);
    return [NSProcessInfo.processInfo.arguments containsObject:argument] || (value && !strcmp(value,"1"));
}
static BOOL coversLauncher(void) {
    static BOOL enabled; static dispatch_once_t once;
    dispatch_once(&once, ^{
        enabled=guestWindowOption(@"--guest-window-covers-launcher","TOLKARA_GUEST_WINDOW_COVERS_LAUNCHER");
        guestUIWindows=[NSHashTable weakObjectsHashTable]; coveredWindows=[NSHashTable weakObjectsHashTable];
    });
    return enabled;
}
// The display the guest is told before it has a window: the scene's size less
// the on-screen controls' columns, as the window will be laid out. UIScreen's
// bounds are another size on a folding iPhone, and an application that asks
// for its display first keeps the answer.
static __weak UIWindowScene *notedScene;
static CGRect sceneBoundsBeforeWindow(void);
static CGRect sceneBoundsBeforeWindow(void) {
    static CGRect known; static BOOL have;
    // Another thread gets what the main thread found, and waits a moment for
    // it the first time: UIKit answers only there.
    if (!NSThread.isMainThread) {
        @synchronized (AKHostView.class) { if (have) return known; }
        dispatch_semaphore_t found = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{ (void)sceneBoundsBeforeWindow(); dispatch_semaphore_signal(found); });
        dispatch_semaphore_wait(found, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC));
        @synchronized (AKHostView.class) { if (have) return known; }
        AKLog(@"display asked before the first window and the scene's size is not known: UIScreen's bounds");
        return UIScreen.mainScreen.bounds;
    }
    UIWindowScene *scene = notedScene;
    if (!scene) for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
        if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
    UIWindow *window = scene.keyWindow ?: scene.windows.firstObject;
    // A scene without a window yet still has its size.
    CGRect bounds = window && !CGRectIsEmpty(window.bounds) ? window.bounds : scene.coordinateSpace.bounds;
    if (!scene || CGRectIsEmpty(bounds)) return UIScreen.mainScreen.bounds;
    bounds.origin = CGPointZero;
    if (AKTouchControls.enabled) {
        NSUInteger regions = 0;
        AKTouchLayout layout = AKTouchLayoutFor(bounds.size, window ? window.safeAreaInsets : UIEdgeInsetsZero,
                                                window ? [AKHostView touchControlsStripIn:window regions:&regions] : CGRectNull);
        bounds = (CGRect){CGPointZero, layout.game.size};
    }
    @synchronized (AKHostView.class) {
        if (!have || !CGRectEqualToRect(known, bounds))
            AKLog(@"display before the first window: %.0fx%.0f (UIScreen %.0fx%.0f)", bounds.size.width, bounds.size.height,
                  UIScreen.mainScreen.bounds.size.width, UIScreen.mainScreen.bounds.size.height);
        known = bounds; have = YES;
    }
    return bounds;
}
// The launcher's scene as it connects, before anything of the guest runs.
void AKScreenNoteScene(UIScene *scene) {
    if ([scene isKindOfClass:UIWindowScene.class]) notedScene = (UIWindowScene *)scene;
    (void)sceneBoundsBeforeWindow();
}
// Known from the launcher's scene on, so that a guest thread that asks gets it.
__attribute__((constructor)) static void registerSceneBounds(void) {
    AKScreenSetBoundsBeforeWindow(sceneBoundsBeforeWindow);
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneDidActivateNotification object:nil queue:NSOperationQueue.mainQueue
        usingBlock:^(NSNotification *note) { (void)note; (void)sceneBoundsBeforeWindow(); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UISceneWillConnectNotification object:nil queue:nil
        usingBlock:^(NSNotification *note) { (void)note; dispatch_async(dispatch_get_main_queue(), ^{ (void)sceneBoundsBeforeWindow(); }); }];
}
static void coverLauncher(UIWindow *guest) {
    if (!coversLauncher()) return;
    [guestUIWindows addObject:guest];
    for (UIWindow *window in guest.windowScene.windows)
        if (![guestUIWindows containsObject:window] && window.windowLevel==UIWindowLevelNormal && !window.hidden) {
            window.hidden=YES; [coveredWindows addObject:window];
        }
}
static void uncoverLauncher(void) {
    if (!coversLauncher() || !coveredWindows.count) return;
    for (UIWindow *window in guestUIWindows) if (!window.hidden) return;
    for (UIWindow *window in coveredWindows.allObjects) window.hidden=NO;
    [coveredWindows removeAllObjects];
}
static void logLayer(CALayer *layer,unsigned depth) {
    if(depth>5) return;
    AKLog(@"layer depth=%u ptr=%p class=%@ frame=%@ bounds=%@ hidden=%d opacity=%g super=%p",depth,layer,NSStringFromClass(layer.class),NSStringFromCGRect(layer.frame),NSStringFromCGRect(layer.bounds),layer.hidden,layer.opacity,layer.superlayer);
    for(CALayer *child in layer.sublayers) logLayer(child,depth+1);
}
@implementation NSWindow { UIWindow *_uiWindow; AKHostView *_host; NSRect _contentRect; NSResponder *_firstResponder; NSUInteger _collectionBehavior; id _backgroundColor; BOOL _opaque; size_t _processSlot; BOOL _processExited; }
- (instancetype)initWithContentRect:(NSRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d {
    static _Atomic NSInteger numbers;
    if ((self = [super init])) { _contentRect = r; _styleMask=m; _opaque=YES; self.nextResponder = NSApp; _windowNumber = ++numbers;
        _processSlot=SIZE_MAX;
    }
    return self;
}
+ (BOOL)ak_hasExited:(NSWindow *)window { return window && window->_processExited; }
+ (void)ak_setProcess:(size_t)slot forWindow:(NSWindow *)window {
    window->_processSlot=slot;
    AKLog(@"window owner number=%ld process=%zu",(long)window->_windowNumber,slot);
}
// Do not call guest overrides, delegates, or destructors after process exit.
// Retain retired objects until host exit; their guest code/data is retired too.
+ (void)ak_retireProcess:(size_t)slot {
    static NSMutableArray<NSWindow *> *retired;
    if (!retired) retired=[NSMutableArray new];
    NSMutableArray *windows=(NSMutableArray *)NSApp.windows;
    for (NSWindow *window in windows.copy) {
        if (window->_processSlot!=slot) continue;
        window->_processExited=YES;
        window->_uiWindow.hidden=YES;
        if (!CGRectIsEmpty(window->_mouseConfinementRect)) {
            window->_mouseConfinementRect=CGRectZero;
            AKMouseSetConfined(NO);
        }
        [retired addObject:window];
        [NSNotificationCenter.defaultCenter removeObserver:window];
        [NSView ak_retireObservers:window->_contentView];
        [windows removeObjectIdenticalTo:window];
        AKLog(@"window retired number=%ld process=%zu",(long)window->_windowNumber,slot);
    }
    for (NSWindow *window in windows.reverseObjectEnumerator)
        if (window->_uiWindow && !window->_uiWindow.hidden) {
            [window->_uiWindow makeKeyWindow];
            break;
        }
    uncoverLauncher();
}
// Visible windows, frontmost first: the window shown last is in front.
+ (NSArray<NSNumber *> *)windowNumbersWithOptions:(NSUInteger)options {
    (void)options;
    NSMutableArray<NSNumber *> *numbers = [NSMutableArray new];
    for (NSWindow *window in NSApp.windows.reverseObjectEnumerator) if (window.visible) [numbers addObject:@(window.windowNumber)];
    return numbers;
}
+ (NSInteger)windowNumberAtPoint:(NSPoint)point belowWindowWithWindowNumber:(NSInteger)above {
    BOOL below = above == 0;
    for (NSWindow *window in NSApp.windows.reverseObjectEnumerator) {
        if (!below) { below = window.windowNumber == above; continue; }
        if (window.visible && CGRectContainsPoint(window.frame, point)) return window.windowNumber;
    }
    return 0;
}
- (instancetype)initWithContentRect:(NSRect)r styleMask:(NSUInteger)m backing:(NSUInteger)b defer:(BOOL)d screen:(id)s {
    return [self initWithContentRect:r styleMask:m backing:b defer:d];
}
- (void)ak_applyWindowAppearance {
    UIColor *color=UIColor.blackColor;
    if ([_backgroundColor respondsToSelector:@selector(CGColor)]) {
        CGColorRef cgColor=((CGColorRef (*)(id, SEL))objc_msgSend)(_backgroundColor,@selector(CGColor));
        if (cgColor) color=[UIColor colorWithCGColor:cgColor];
    }
    _host.backgroundColor=color;
    _host.opaque=_opaque;
    _uiWindow.backgroundColor=color;
    _uiWindow.opaque=_opaque;
}
- (id)backgroundColor { return _backgroundColor; }
- (void)setBackgroundColor:(id)color { _backgroundColor=color; [self ak_applyWindowAppearance]; }
- (BOOL)isOpaque { return _opaque; }
- (void)setOpaque:(BOOL)opaque { _opaque=opaque; [self ak_applyWindowAppearance]; }
- (id)screen { return NSScreen.mainScreen; }
- (BOOL)isMiniaturized { return NO; }
- (void)invalidateCursorRectsForView:(NSView *)view { [view discardCursorRects]; [view resetCursorRects]; }
- (void)setContentSize:(NSSize)size { _contentRect.size=size; [_contentView setFrameSize:size]; }
- (void)setFrame:(NSRect)frame display:(BOOL)display animate:(BOOL)animate {
    (void)display; (void)animate;
    _contentRect=frame;
    // UIKit owns the scene's available geometry. Translate desktop sizing into
    // that viewport, and notify the guest of the actual content dimensions.
    if(_host) [self ak_hostBoundsChanged:_host.bounds];
    else _contentView.frame=(NSRect){CGPointZero,frame.size};
}
- (void)setFrame:(NSRect)frame display:(BOOL)display { [self setFrame:frame display:display animate:NO]; }
- (NSRect)frame { return _host ? (CGRect){CGPointZero, _host.bounds.size} : _contentRect; }
- (CGFloat)backingScaleFactor { UIScreen *s = _uiWindow.screen ?: UIScreen.mainScreen; return AKBackingScale(s.scale, s.nativeScale); }
- (BOOL)isKeyWindow { return _uiWindow.isKeyWindow; }
- (BOOL)isVisible { return _uiWindow && !_uiWindow.hidden; }
- (NSUInteger)occlusionState { return self.isVisible && _uiWindow.windowScene.activationState!=UISceneActivationStateBackground ? 2 : 0; }
- (NSPoint)mouseLocationOutsideOfEventStream { return _ak_mouseLocation; }
- (void)setMouseConfinementRect:(NSRect)rect {
    if(!isfinite(rect.origin.x) || !isfinite(rect.origin.y) || !isfinite(rect.size.width) || !isfinite(rect.size.height))rect=CGRectZero;
    _mouseConfinementRect=CGRectIsEmpty(rect)?CGRectZero:rect;
    AKMouseSetConfined(!CGRectIsEmpty(_mouseConfinementRect));
}

// Struct and scalar results: the stub forwarding would leave them undefined.
- (NSRect)contentLayoutRect { return _contentView ? _contentView.frame : (NSRect){CGPointZero,_contentRect.size}; }
// One surface: the window's frame is the screen space it is shown in.
- (NSPoint)convertPointToScreen:(NSPoint)p { NSRect f=self.frame; return (NSPoint){f.origin.x+p.x,f.origin.y+p.y}; }
- (NSPoint)convertPointFromScreen:(NSPoint)p { NSRect f=self.frame; return (NSPoint){p.x-f.origin.x,p.y-f.origin.y}; }
- (NSRect)convertRectFromScreen:(NSRect)rect { rect.origin=[self convertPointFromScreen:rect.origin];return rect; }
- (NSRect)convertRectToScreen:(NSRect)rect { rect.origin=[self convertPointToScreen:rect.origin];return rect; }
- (void)setCollectionBehavior:(NSUInteger)b { _collectionBehavior=b; }
- (NSUInteger)collectionBehavior { return _collectionBehavior; }
- (void)setMinSize:(NSSize)size { _contentMinSize=size; }   // frame and content sizes coincide here
- (NSSize)minSize { return _contentMinSize; }
- (void)setFrameOrigin:(NSPoint)origin { _contentRect.origin=origin; }
- (NSRect)frameRectForContentRect:(NSRect)rect { return rect; }
- (NSRect)contentRectForFrameRect:(NSRect)rect { return rect; }
+ (NSRect)frameRectForContentRect:(NSRect)rect styleMask:(NSUInteger)style { (void)style; return rect; }
+ (NSRect)contentRectForFrameRect:(NSRect)rect styleMask:(NSUInteger)style { (void)style; return rect; }
- (NSResponder *)firstResponder { return _firstResponder ?: self; }
- (BOOL)makeFirstResponder:(NSResponder *)r {
    if (r && ![r acceptsFirstResponder]) return NO;
    [_firstResponder resignFirstResponder];
    _firstResponder = r; [r becomeFirstResponder];
    return YES;
}
- (void)setContentView:(NSView *)v {
    [_contentView.layer removeFromSuperlayer];
    NSView *old = _contentView;
    _contentView = v; v.window = self; v.nextResponder = self;
    if (old != v) { old.window = nil; }
    if (!v.layer) v.wantsLayer = YES;
    if (_host) [self ak_attach];
    [v ak_geometryChanged];
}
- (UIView *)ak_hostView { return _host; }
- (void)center {}
// The content view was given a layer after it had none.
- (void)ak_contentLayerChanged { if (_host && _contentView.layer && !_contentView.layer.superlayer) [self ak_attach]; }
- (void)ak_attach {
    [_host.layer addSublayer:_contentView.layer];
    [self ak_hostBoundsChanged:_host.bounds];
}
- (void)ak_hostBoundsChanged:(CGRect)b {
    if (_processExited || CGSizeEqualToSize(b.size, CGSizeZero)) return;
    // As AppKit: the view may keep its own scale, as Wine's does when it draws
    // one pixel a point.
    CALayer *layer = _contentView.layer; CGFloat scale = self.backingScaleFactor;
    SEL keep = @selector(layer:shouldInheritContentsScale:fromWindow:);
    if (layer.contentsScale != scale && (![_contentView respondsToSelector:keep] ||
        ((BOOL (*)(id, SEL, CALayer *, CGFloat, NSWindow *))objc_msgSend)(_contentView, keep, layer, scale, self)))
        layer.contentsScale = scale;
    BOOL resized = !CGSizeEqualToSize(_contentView.frame.size, b.size);
    _contentView.frame = b;
    if (resized) {
        AKLog(@"window content size -> %.0fx%.0f @%.0fx", b.size.width, b.size.height, self.backingScaleFactor);
        if ([_delegate respondsToSelector:@selector(windowDidResize:)])
            [_delegate performSelector:@selector(windowDidResize:) withObject:[NSNotification notificationWithName:@"NSWindowDidResizeNotification" object:self]];
        [NSNotificationCenter.defaultCenter postNotificationName:@"NSWindowDidResizeNotification" object:self];
    }
}
- (void)toggleFullScreen:(id)sender {
    (void)sender;
    AKLog(@"fullscreen transition requested entering=%d", !(self.styleMask&(1UL<<14)));
    AKToggleFullscreenWindow(self);
}
- (void)ak_layoutFullscreenWindow {
    UIView *root = _host.superview ?: _host;
    [root setNeedsLayout];
    [root layoutIfNeeded];
    if(_host) [self ak_hostBoundsChanged:_host.bounds];
}
// Every way of showing a window ends here, never in a method a guest's window
// class may override: Wine's makeKeyAndOrderFront: orders with orderFront:.
- (void)makeKeyAndOrderFront:(id)sender { (void)sender; [self ak_orderFront]; }
- (BOOL)ak_prepareWindow {
    if (_processExited) return NO;
    if (!_uiWindow) {
        UIWindowScene *scene = nil;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes)
            if ([s isKindOfClass:UIWindowScene.class]) { scene = (UIWindowScene *)s; break; }
        if (!scene) { AKLog(@"show window: no UIWindowScene connected"); return NO; }
        _uiWindow = [[AKGuestUIWindow alloc] initWithWindowScene:scene];
        AKHostViewController *vc = [AKHostViewController new];
        _uiWindow.rootViewController = vc;
        [vc loadViewIfNeeded];
        // The scene's size, laid out before the guest first sees its view:
        // UIScreen's bounds are not the scene's on every device (a folding
        // iPhone reports another size), and an application that sizes its
        // rendering from the first size keeps it, with bars around the picture.
        if (NSThread.isMainThread && !CGRectIsEmpty(_uiWindow.bounds)) {
            vc.view.frame = _uiWindow.bounds;
            [vc.view layoutIfNeeded];
        }
        _host = vc.host; _host.nsWindow = self;
        [self ak_applyWindowAppearance];
        if (_contentView) { [self ak_attach]; [_contentView ak_geometryChanged]; }
        if(AKWindowInputDiagnostics()) {
            __weak NSWindow *weakWindow=self;
            __block unsigned ticks=0;
            NSTimer *timer=[NSTimer timerWithTimeInterval:15 repeats:YES block:^(NSTimer *timer) {
                NSWindow *window=weakWindow;
                if ([NSWindow ak_hasExited:window]) { [timer invalidate]; return; }
                AKLog(@"window input heartbeat number=%ld visible=%d key=%d",(long)window.windowNumber,window.visible,window.keyWindow);
                if(window && ticks==0) [window ak_logLayers];
                if(++ticks>=4 || !window) [timer invalidate];
            }];
            [NSRunLoop.mainRunLoop addTimer:timer forMode:NSRunLoopCommonModes];
        }
    }
    return YES;
}
// Keep the adapter's back-to-front list and UIKit's stacking in agreement.
// Fractional levels leave guest surfaces below UIKit alerts and system UI.
- (void)ak_order:(NSInteger)mode relativeTo:(NSInteger)number {
    NSMutableArray *windows=(NSMutableArray *)NSApp.windows;
    NSWindow *other=[NSApp windowWithWindowNumber:number];
    if (other==self) return;
    [windows removeObjectIdenticalTo:self];
    NSUInteger index=other ? [windows indexOfObjectIdenticalTo:other] : NSNotFound;
    if(index==NSNotFound) index=mode<0 ? 0 : windows.count;
    else if(mode>0) index++;
    [windows insertObject:self atIndex:index];
    NSUInteger rank=0;
    for(NSWindow *window in windows) window->_uiWindow.windowLevel=UIWindowLevelNormal+(CGFloat)(++rank)/(windows.count+1);
}
- (void)ak_orderFront {
    BOOL wasKey=self.keyWindow;
    if (![self ak_prepareWindow]) return;
    [self ak_order:1 relativeTo:0];
    [_uiWindow makeKeyAndVisible];
    // A window that becomes key after another guest window was up keeps the
    // status bar of the moment unless UIKit is asked to look again.
    {
        // Wine shows its windows from its own threads and more than once; UIKit
        // takes a status bar request only on the main thread, so ask there too,
        // again once the window has settled.
        UIViewController *controller=_uiWindow.rootViewController;
        static unsigned logged; if(logged<4) { logged++; AKLog(@"window shown on main thread=%d",NSThread.isMainThread); }
        dispatch_async(dispatch_get_main_queue(), ^{ [controller setNeedsStatusBarAppearanceUpdate]; });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            [controller setNeedsStatusBarAppearanceUpdate];
            AKLog(@"status bar after show hidden=%d",controller.view.window.windowScene.statusBarManager.statusBarHidden);
        });
    }
    coverLauncher(_uiWindow);
    [_host cursorChanged:nil];
    [self ak_windowShown];
    if(!wasKey && self.keyWindow) {
        [self ak_notify:@"NSWindowDidBecomeKeyNotification" selector:@selector(windowDidBecomeKey:)];
        [self ak_notify:@"NSWindowDidBecomeMainNotification" selector:@selector(windowDidBecomeMain:)];
        [NSApp activateIgnoringOtherApps:YES];
    }
    AKLog(@"window '%@' on screen", self.title);
}
- (void)ak_notify:(NSString *)name selector:(SEL)selector {
    if (_processExited) return;
    NSNotification *notification=[NSNotification notificationWithName:name object:self];
    if([_delegate respondsToSelector:selector]) ((void (*)(id,SEL,id))[_delegate methodForSelector:selector])(_delegate,selector,notification);
    [NSNotificationCenter.defaultCenter postNotification:notification];
}
- (void)ak_logLayers {
    AKLog(@"window diagnostic visible=%d key=%d scene=%ld view=%p viewLayer=%p",self.visible,self.keyWindow,(long)_uiWindow.windowScene.activationState,_contentView,_contentView.layer);
    AKLog(@"status bar hidden=%d frame=%@",_uiWindow.windowScene.statusBarManager.statusBarHidden,NSStringFromCGRect(_uiWindow.windowScene.statusBarManager.statusBarFrame));
    for(UIWindow *window in _uiWindow.windowScene.windows) AKLog(@"UIKit window %@ hidden=%d key=%d level=%g root=%@",window,window.hidden,window.keyWindow,window.windowLevel,window.rootViewController);
    logLayer(_uiWindow.layer,0);
}
// One game surface: shown is key.
- (void)orderFront:(id)sender { (void)sender; [self ak_orderFront]; }
- (void)orderWindow:(NSInteger)mode relativeTo:(NSInteger)number {
    if(mode==0) { [self orderOut:nil]; return; }
    if(mode!=1 && mode!=-1) return;
    if (![self ak_prepareWindow]) return;
    [self ak_order:mode relativeTo:number];
    _uiWindow.hidden=NO;
    if (guestWindowOption(@"--frontmost-guest-input","TOLKARA_FRONTMOST_GUEST_INPUT") && mode>0)
        [_uiWindow makeKeyWindow];
    coverLauncher(_uiWindow);
    [_host cursorChanged:nil];
    AKLog(@"window ordered number=%ld mode=%ld relative=%ld visible=%d style=%#lx opaque=%d requested=(%.0f,%.0f %.0fx%.0f) actual=(%.0f,%.0f %.0fx%.0f)",
          (long)self.windowNumber,(long)mode,(long)number,self.visible,(unsigned long)self.styleMask,self.opaque,
          _contentRect.origin.x,_contentRect.origin.y,_contentRect.size.width,_contentRect.size.height,
          self.frame.origin.x,self.frame.origin.y,self.frame.size.width,self.frame.size.height);
}
- (void)makeKeyWindow { if (self.visible) [self ak_orderFront]; }
- (void)orderOut:(id)sender {
    if(!CGRectIsEmpty(_mouseConfinementRect))self.mouseConfinementRect=CGRectZero;
    BOOL wasKey=_uiWindow.keyWindow;
    _uiWindow.hidden = YES;
    if (wasKey && guestWindowOption(@"--frontmost-guest-input","TOLKARA_FRONTMOST_GUEST_INPUT"))
        for (NSWindow *window in NSApp.windows.reverseObjectEnumerator)
            if (window.visible) { [window->_uiWindow makeKeyWindow]; break; }
    uncoverLauncher();
}
- (void)setIsVisible:(BOOL)visible { visible ? [self ak_orderFront] : [self orderOut:nil]; }
- (void)makeMainWindow { }   // single game surface; already key
- (void)close {
    [self ak_notify:@"NSWindowWillCloseNotification" selector:@selector(windowWillClose:)];
    [self orderOut:nil]; [(NSMutableArray *)NSApp.windows removeObject:self];
    [NSApp ak_windowClosed];
}
- (void)sendEvent:(NSEvent *)e {
    if (_processExited) return;
    switch (e.type) {
        case NSEventTypeKeyDown: [self.firstResponder keyDown:e]; break;
        case NSEventTypeKeyUp: [self.firstResponder keyUp:e]; break;
        case NSEventTypeFlagsChanged: [self.firstResponder flagsChanged:e]; break;
        // Single full-window content view for now; hit-testing of subviews comes with the first guest that needs it.
        case NSEventTypeLeftMouseDown: [_contentView mouseDown:e]; break;
        case NSEventTypeLeftMouseUp: [_contentView mouseUp:e]; break;
        case NSEventTypeLeftMouseDragged: [_contentView mouseDragged:e]; break;
        case NSEventTypeRightMouseDragged: [_contentView rightMouseDragged:e]; break;
        case NSEventTypeRightMouseDown: [_contentView rightMouseDown:e]; break;
        case NSEventTypeRightMouseUp: [_contentView rightMouseUp:e]; break;
        case NSEventTypeOtherMouseDown: [_contentView otherMouseDown:e]; break;
        case NSEventTypeOtherMouseUp: [_contentView otherMouseUp:e]; break;
        case NSEventTypeOtherMouseDragged: [_contentView otherMouseDragged:e]; break;
        case NSEventTypeMouseMoved:
            if (_acceptsMouseMovedEvents) [self.firstResponder mouseMoved:e];
            else {
                // A tracking area that asks for movement (NSTrackingMouseMoved) gets it at its owner.
                for (NSTrackingArea *area in _contentView.trackingAreas) {
                    id owner = area.owner;
                    if ((area.options & 0x2) && [owner respondsToSelector:@selector(mouseMoved:)]) { [owner mouseMoved:e]; break; }
                }
            }
            break;
        case NSEventTypeScrollWheel: [_contentView scrollWheel:e]; break;
    }
}
@end

void AKSetWindowProcess(NSWindow *window, size_t slot) {
    [NSWindow ak_setProcess:slot forWindow:window];
}
static atomic_bool retiredProcessUI[64];
bool AKProcessRetirementComplete(size_t slot) {
    return slot < 64 && atomic_load(&retiredProcessUI[slot]) && AKProcessCallbacksDrained(slot);
}
static void retireProcessUI(size_t slot) {
    [NSWindow ak_retireProcess:slot];
    if (slot < 64) atomic_store(&retiredProcessUI[slot],true);
}
void AKGuestProcessDidExit(size_t slot) {
    AKRetireProcessCallbacks(slot);
    if (NSThread.isMainThread) retireProcessUI(slot);
    else dispatch_async(dispatch_get_main_queue(), ^{ retireProcessUI(slot); });
}

#pragma mark - NSWindowController

@implementation NSPanel
@end
@implementation NSWindowController { NSWindow *_window; }
- (instancetype)initWithWindow:(NSWindow *)window { if ((self=[super init])) _window=window; return self; }
- (NSWindow *)window { return _window; }
- (void)setWindow:(NSWindow *)window { _window=window; }
- (void)showWindow:(id)sender { [_window makeKeyAndOrderFront:sender]; }
- (void)close { [_window close]; }
- (BOOL)isWindowLoaded { return _window != nil; }
- (void)loadWindow {}
- (void)windowWillLoad {}
- (void)windowDidLoad {}
- (NSViewController *)contentViewController { return _window.contentViewController; }
- (void)setContentViewController:(NSViewController *)controller { _window.contentViewController = controller; }
@end

#pragma mark - NSApplication

@implementation NSApplication { NSMutableArray<NSEvent *> *_queue; NSMutableArray<NSWindow *> *_windows; NSEvent *_currentEvent; BOOL _launched, _inRun, _active, _terminating, _terminationPending, _terminationApproved; }
+ (NSApplication *)sharedApplication {
    if (NSApp) return NSApp; // Super init publishes the singleton before subclass init callbacks.
    static dispatch_once_t once;
    dispatch_once(&once, ^{ NSApp = [self new]; });
    return NSApp;
}
- (instancetype)init {
    if ((self = [super init])) {
        NSApp=self; _queue = [NSMutableArray new]; _windows = [NSMutableArray new];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(ak_becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(ak_resignedActive:) name:UIApplicationWillResignActiveNotification object:nil];
    }
    return self;
}
- (NSArray<NSWindow *> *)windows { return _windows; }
- (NSEvent *)currentEvent { return _currentEvent; }
- (NSWindow *)keyWindow { for(NSWindow *window in _windows.reverseObjectEnumerator) if(window.visible && window.keyWindow) return window; return nil; }
- (NSWindow *)windowWithWindowNumber:(NSInteger)number { for (NSWindow *window in _windows) if (window.windowNumber == number) return window; return nil; }
- (NSWindow *)mainWindow { for(NSWindow *window in _windows.reverseObjectEnumerator) if(window.visible) return window; return nil; }
- (BOOL)setActivationPolicy:(NSInteger)p { return YES; }
- (BOOL)isActive { return _active; }
- (void)ak_becameActive:(NSNotification *)notification {
    (void)notification;
    if(!_active) {
        // As AppKit: "will" before "did" (Path of Exile 2 keeps its own active flag from the first).
        [self ak_notify:@"NSApplicationWillBecomeActiveNotification" sel:@selector(applicationWillBecomeActive:)];
        _active=YES; AKLog(@"application became active");
        [self ak_notify:@"NSApplicationDidBecomeActiveNotification" sel:@selector(applicationDidBecomeActive:)];
    }
}
- (void)ak_resignedActive:(NSNotification *)notification {
    (void)notification;
    if(_active) {
        [self ak_notify:@"NSApplicationWillResignActiveNotification" sel:@selector(applicationWillResignActive:)];
        _active=NO; [self ak_notify:@"NSApplicationDidResignActiveNotification" sel:@selector(applicationDidResignActive:)];
    }
}
- (void)activateIgnoringOtherApps:(BOOL)f { (void)f; if(UIApplication.sharedApplication.applicationState==UIApplicationStateActive) [self ak_becameActive:nil]; }
- (void)ak_notify:(NSString *)name sel:(SEL)sel {
    NSNotification *n = [NSNotification notificationWithName:name object:self];
    if ([_delegate respondsToSelector:sel]) ((void (*)(id, SEL, id))[_delegate methodForSelector:sel])(_delegate, sel, n);
    [NSNotificationCenter.defaultCenter postNotification:n];
}
- (void)finishLaunching {
    if (_launched) return; _launched = YES;
    [self ak_notify:@"NSApplicationWillFinishLaunchingNotification" sel:@selector(applicationWillFinishLaunching:)];
    [self ak_notify:@"NSApplicationDidFinishLaunchingNotification" sel:@selector(applicationDidFinishLaunching:)];
}
// The guest calls this from its main(), which the host entered from a run loop
// timer callout on the UIKit main thread. We never return; we pump the same
// run loop re-entrantly, which keeps UIKit, CADisplayLink, timers and the main
// dispatch queue alive underneath the guest's stack frame.
- (void)run {
    [self finishLaunching];
    _running = YES; _inRun = YES;
    AKLog(@"-[NSApplication run]: pumping main run loop re-entrantly");
    while (_running) {
        @autoreleasepool {
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:NSDate.distantFuture];
            [self ak_drain];
        }
    }
    _inRun = NO;
}
- (void)ak_drain { while (_queue.count) { NSEvent *e = _queue.firstObject; [_queue removeObjectAtIndex:0]; _currentEvent=e; [self sendEvent:e]; } }
- (void)stop:(id)sender { _running = NO; }
// As AppKit: once the last window has closed, an application whose delegate
// says so ends. Asked after the current turn of the run loop, so that a window
// opened in place of the closed one counts.
- (void)ak_windowClosed {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->_terminating || self->_windows.count) return;
        SEL selector = @selector(applicationShouldTerminateAfterLastWindowClosed:);
        if (![self->_delegate respondsToSelector:selector]) return;
        if (!((BOOL (*)(id, SEL, id))[self->_delegate methodForSelector:selector])(self->_delegate, selector, self)) return;
        AKLog(@"last window closed: the application asks to end");
        [self terminate:nil];
    });
}
- (void)terminate:(id)sender {
    (void)sender;
    if(!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(),^{[self terminate:nil];});return; }
    if(_terminating)return;
    _terminating=YES;
    NSUInteger reply=1;
    SEL selector=@selector(applicationShouldTerminate:);
    if([_delegate respondsToSelector:selector])reply=((NSUInteger (*)(id,SEL,id))[_delegate methodForSelector:selector])(_delegate,selector,self);
    AKLog(@"termination delegate reply=%lu",(unsigned long)reply);
    if(reply==2) {
        _terminationPending=YES;_terminationApproved=NO;
        while(_terminationPending)CFRunLoopRunInMode(kCFRunLoopDefaultMode,.01,false);
        reply=_terminationApproved?1:0;
    }
    if(reply!=1) { _terminating=NO;return; }
    [self ak_notify:@"NSApplicationWillTerminateNotification" sel:@selector(applicationWillTerminate:)];
    AKLog(@"terminate: requested by guest"); AKEndProcess(0);
}
- (void)replyToApplicationShouldTerminate:(BOOL)shouldTerminate {
    if(!NSThread.isMainThread) { dispatch_async(dispatch_get_main_queue(),^{[self replyToApplicationShouldTerminate:shouldTerminate];});return; }
    if(_terminationPending) { _terminationApproved=shouldTerminate;_terminationPending=NO; }
}
- (void)postEvent:(NSEvent *)e atStart:(BOOL)atStart {
    // Preserve button/key boundaries, but combine consecutive motion samples.
    // This prevents a fast pointer from queuing stale movement ahead of key-up.
    NSEvent *last=_queue.lastObject;
    BOOL motion=e.type==NSEventTypeMouseMoved || e.type==NSEventTypeLeftMouseDragged || e.type==NSEventTypeRightMouseDragged || e.type==NSEventTypeOtherMouseDragged;
    if(!atStart && motion && last.type==e.type && last.window==e.window && last.modifierFlags==e.modifierFlags && last.buttonNumber==e.buttonNumber) {
        e.deltaX+=last.deltaX;e.deltaY+=last.deltaY;[_queue removeLastObject];
    }
    if (atStart) [_queue insertObject:e atIndex:0]; else [_queue addObject:e];
    static unsigned inputReports;
    if (AKWindowInputDiagnostics() && inputReports++<24)
        AKLog(@"input dispatch app=%@ window=%@ number=%ld type=%lu inRun=%d pending=%lu responder=%@",
              NSStringFromClass(self.class),NSStringFromClass(e.window.class),(long)e.window.windowNumber,
              (unsigned long)e.type,_inRun,(unsigned long)_queue.count,NSStringFromClass(e.window.firstResponder.class));
    static BOOL deferInput; static dispatch_once_t deferOnce;
    dispatch_once(&deferOnce, ^{ deferInput=[NSProcessInfo.processInfo.arguments containsObject:@"--defer-appkit-input"]; });
    // The opt-in trial lets UIKit finish its callback before Wine handles the
    // translated event. The outer application loop drains the queue next.
    if (_inRun && !deferInput) [self ak_drain];
    else if (_inRun) CFRunLoopWakeUp(CFRunLoopGetMain());
}
- (void)sendEvent:(NSEvent *)e {
    if ([NSWindow ak_hasExited:e.window]) return;
    _currentEvent=e;
    e=AKEventMonitorRun(e,e.type);
    if (!e) return;   // a local monitor consumed it
    NSWindow *target=e.window ?: self.keyWindow;
    if (![NSWindow ak_hasExited:target]) [target sendEvent:e];
}
- (NSEvent *)nextEventMatchingMask:(NSUInteger)mask untilDate:(NSDate *)date inMode:(NSString *)mode dequeue:(BOOL)dq {
    static NSTimeInterval nextDiagnostic; static unsigned diagnostics;
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    if(diagnostics<3 && now>=nextDiagnostic && [NSProcessInfo.processInfo.arguments containsObject:@"--sample-native"]) {
        diagnostics++; nextDiagnostic=now+15; [self.keyWindow ak_logLayers];
    }
    for (BOOL pumped = NO;; pumped = YES) {
        for (NSUInteger i = 0; i < _queue.count; i++) {
            NSEvent *e = _queue[i];
            if (mask & (1ULL << e.type)) {
                if (dq) {
                    [_queue removeObjectAtIndex:i]; _currentEvent=e;
                    if(e.type==NSEventTypeKeyDown || e.type==NSEventTypeKeyUp) {
                        double age=NSProcessInfo.processInfo.systemUptime-e.timestamp;
                        static unsigned loggedDelivery;
                        if(loggedDelivery<16) { loggedDelivery++; AKLog(@"keyboard dequeued type=%lu age_ms=%.1f pending=%lu",(unsigned long)e.type,age*1000,(unsigned long)_queue.count); }
                    }
                }
                return e;
            }
        }
        NSTimeInterval left = date ? date.timeIntervalSinceNow : 0;
        if (pumped && left <= 0) return nil;
        // A zero-duration poll can starve UIKit's deferred gesture/key work
        // when the desktop loop polls continuously. Allow a short complete
        // UIKit turn for nonblocking polls; blocking polls still wake on input.
        if(left<=0) CFRunLoopRunInMode(kCFRunLoopDefaultMode,.001,false);
        else CFRunLoopRunInMode(kCFRunLoopDefaultMode,MIN(left,.25),true);
    }
}
@end

int NSApplicationMain(int argc, const char *argv[]) {
    // No nib loading: a guest relying on MainMenu.nib for its delegate is not supported yet.
    [[NSApplication sharedApplication] run];
    return 0;
}
