// MetalKit's view for an AppKit application. iOS has an MTKView of its own,
// but it is a UIView; an application built for macOS gets one that is an
// NSView of the AppKit adapter, with the same properties and delegate calls.
// It registers as AKMTKView (iOS's class keeps the name) and the linker
// aliases the AppKit name to it; the rest of MetalKit is re-exported as it is.
#import <UIKit/UIKit.h>
#import "../AppKit/AppKit.h"
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/message.h>

@protocol AKMTKViewDelegate <NSObject>
- (void)mtkView:(id)view drawableSizeWillChange:(CGSize)size;
- (void)drawInMTKView:(id)view;
@end

__attribute__((objc_runtime_name("AKMTKView"))) @interface MTKView : NSView
- (instancetype)initWithFrame:(CGRect)frame device:(id<MTLDevice>)device;
@property (nonatomic, weak) id<AKMTKViewDelegate> delegate;
@property (nonatomic, strong) id<MTLDevice> device;
@property (nonatomic, readonly) id<CAMetalDrawable> currentDrawable;
@property (nonatomic) BOOL framebufferOnly, presentsWithTransaction, autoResizeDrawable, enableSetNeedsDisplay;
@property (nonatomic, getter=isPaused) BOOL paused;
@property (nonatomic) MTLPixelFormat colorPixelFormat, depthStencilPixelFormat;
@property (nonatomic) MTLTextureUsage depthStencilAttachmentTextureUsage, multisampleColorAttachmentTextureUsage;
@property (nonatomic) MTLStorageMode depthStencilStorageMode;
@property (nonatomic) NSUInteger sampleCount;
@property (nonatomic) MTLClearColor clearColor;
@property (nonatomic) double clearDepth;
@property (nonatomic) uint32_t clearStencil;
@property (nonatomic, readonly) id<MTLTexture> depthStencilTexture, multisampleColorTexture;
@property (nonatomic, readonly) MTLRenderPassDescriptor *currentRenderPassDescriptor;
@property (nonatomic) NSInteger preferredFramesPerSecond;
@property (nonatomic) CGSize drawableSize;
@property (nonatomic, readonly) CGSize preferredDrawableSize;
@property (nonatomic, readonly) id<MTLDevice> preferredDevice;
@property (nonatomic) CGColorSpaceRef colorspace;
- (void)releaseDrawables;
- (void)draw;
@end

@implementation MTKView { id<CAMetalDrawable> _drawable; id<MTLTexture> _depth, _multisample; CADisplayLink *_link; NSTimer *_timer; BOOL _drawing, _timerMode; }
- (instancetype)initWithFrame:(CGRect)frame { return [self initWithFrame:frame device:nil]; }
- (instancetype)initWithFrame:(CGRect)frame device:(id<MTLDevice>)device {
    if ((self = [super initWithFrame:frame])) {
        _colorPixelFormat = MTLPixelFormatBGRA8Unorm; _depthStencilPixelFormat = MTLPixelFormatInvalid;
        _sampleCount = 1; _clearColor = MTLClearColorMake(0, 0, 0, 1); _clearDepth = 1;
        _framebufferOnly = YES; _autoResizeDrawable = YES; _preferredFramesPerSecond = 60;
        _depthStencilAttachmentTextureUsage = MTLTextureUsageRenderTarget;
        _multisampleColorAttachmentTextureUsage = MTLTextureUsageRenderTarget;
        _depthStencilStorageMode = MTLStorageModePrivate;
        const char *timerMode = getenv("TOLKARA_MTK_TIMER");
        _timerMode = timerMode && !strcmp(timerMode, "1");
        if (_timerMode) AKLog(@"MTKView testing timer pacing up to 60 fps");
        self.wantsLayer = YES;
        self.device = device;
        AKLog(@"MTKView created %.0fx%.0f", frame.size.width, frame.size.height);
    }
    return self;
}
- (void)dealloc { [_link invalidate]; [_timer invalidate]; }
- (CALayer *)makeBackingLayer {
    CAMetalLayer *layer = [CAMetalLayer layer];
    layer.pixelFormat = _colorPixelFormat ?: MTLPixelFormatBGRA8Unorm;
    layer.framebufferOnly = YES; layer.opaque = YES;
    return layer;
}
- (CAMetalLayer *)ak_metalLayer { return [self.layer isKindOfClass:CAMetalLayer.class] ? (CAMetalLayer *)self.layer : nil; }
- (void)setDevice:(id<MTLDevice>)device { _device = device; self.ak_metalLayer.device = device; [self ak_discardAttachments]; }
- (id<MTLDevice>)preferredDevice { return _device ?: MTLCreateSystemDefaultDevice(); }
- (void)setColorPixelFormat:(MTLPixelFormat)format { _colorPixelFormat = format; self.ak_metalLayer.pixelFormat = format; [self ak_discardAttachments]; }
- (void)setDepthStencilPixelFormat:(MTLPixelFormat)format { _depthStencilPixelFormat = format; [self ak_discardAttachments]; }
- (void)setSampleCount:(NSUInteger)count { _sampleCount = count ?: 1; [self ak_discardAttachments]; }
- (void)setFramebufferOnly:(BOOL)only { _framebufferOnly = only; self.ak_metalLayer.framebufferOnly = only; }
- (void)setPresentsWithTransaction:(BOOL)with { _presentsWithTransaction = with; self.ak_metalLayer.presentsWithTransaction = with; }
- (void)setColorspace:(CGColorSpaceRef)space { self.ak_metalLayer.colorspace = space; }
- (CGColorSpaceRef)colorspace { return self.ak_metalLayer.colorspace; }
- (void)ak_discardAttachments { _depth = nil; _multisample = nil; }
- (CGFloat)ak_scale { return self.window.backingScaleFactor ?: NSScreen.mainScreen.backingScaleFactor ?: 1; }
- (CGSize)preferredDrawableSize { CGFloat scale = self.ak_scale; return CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale); }
- (CGSize)drawableSize { return self.ak_metalLayer.drawableSize; }
- (void)setDrawableSize:(CGSize)size {
    CAMetalLayer *layer = self.ak_metalLayer;
    if (size.width < 1 || size.height < 1 || CGSizeEqualToSize(layer.drawableSize, size)) return;
    id<AKMTKViewDelegate> delegate = _delegate;
    if ([delegate respondsToSelector:@selector(mtkView:drawableSizeWillChange:)]) [delegate mtkView:self drawableSizeWillChange:size];
    layer.drawableSize = size;
    _drawable = nil; [self ak_discardAttachments];
    AKLog(@"MTKView drawable size -> %.0fx%.0f", size.width, size.height);
}
- (void)ak_fitDrawable { if (_autoResizeDrawable) self.drawableSize = self.preferredDrawableSize; }
- (void)setFrame:(CGRect)frame { [super setFrame:frame]; [self ak_fitDrawable]; }
- (void)setLayer:(CALayer *)layer {
    [super setLayer:layer];
    CAMetalLayer *metal = self.ak_metalLayer;
    if (metal && _device && !metal.device) metal.device = _device;
}
- (void)viewDidMoveToWindow { [super viewDidMoveToWindow]; [self ak_fitDrawable]; [self ak_updateLink]; }
- (void)setPaused:(BOOL)paused { _paused = paused; [self ak_updateLink]; }
- (void)setEnableSetNeedsDisplay:(BOOL)enable { _enableSetNeedsDisplay = enable; [self ak_updateLink]; }
- (void)setPreferredFramesPerSecond:(NSInteger)rate {
    _preferredFramesPerSecond = rate;
    if (_link && rate > 0) _link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(30, rate), rate, rate);
}
// Opt-in experiment. If drawing runs past its deadline, let the run loop
// process input and start the next frame without waiting for a display tick.
// One pending timer per view, no catch-up burst after a slow frame.
- (void)ak_scheduleFrame:(double)delay {
    __weak MTKView *weakView = self;
    _timer = [NSTimer timerWithTimeInterval:delay repeats:NO block:^(NSTimer *timer) {
        MTKView *view = weakView;
        if (!view || view->_timer != timer) return;
        double start = CACurrentMediaTime();
        if (UIApplication.sharedApplication.applicationState == UIApplicationStateActive)
            [view draw];
        // The delegate may have paused or detached the view during draw.
        if (view->_timer != timer) return;
        NSInteger rate = view.preferredFramesPerSecond;
        double period = 1.0 / (rate > 0 ? MIN(60, rate) : 60);
        double remaining = period - (CACurrentMediaTime() - start);
        [view ak_scheduleFrame:MAX(0.0001, remaining)];
    }];
    [NSRunLoop.mainRunLoop addTimer:_timer forMode:NSRunLoopCommonModes];
}
// The view draws by itself, at the display's pace, while it is in a window and neither paused nor drawn on request.
- (void)ak_updateLink {
    BOOL wanted = self.window && !_paused && !_enableSetNeedsDisplay;
    if (_timerMode) {
        if (wanted && !_timer) [self ak_scheduleFrame:1.0/60];
        if (!wanted) { [_timer invalidate]; _timer = nil; }
        return;
    }
    if (wanted && !_link) {
        _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(ak_tick:)];
        if (_preferredFramesPerSecond > 0)
            _link.preferredFrameRateRange = CAFrameRateRangeMake(MIN(30, _preferredFramesPerSecond), _preferredFramesPerSecond, _preferredFramesPerSecond);
        [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    } else if (!wanted && _link) { [_link invalidate]; _link = nil; }
}
// No frame while the app is not in front. A frame begun then cannot present:
// the application waits inside its frame callback, on the main thread, for a
// drawable the system will not give, and the system ends an app whose main
// thread is stuck when it returns (seen with Path of Exile 2 after 40 seconds
// on the home screen). A Mac application whose window is hidden is simply not
// asked to draw.
- (void)ak_tick:(CADisplayLink *)link {
    (void)link;
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    [self draw];
}
- (BOOL)wantsUpdateLayer { return _enableSetNeedsDisplay; }
- (void)updateLayer { [self draw]; }
- (id<CAMetalDrawable>)currentDrawable {
    if (!_drawable) _drawable = [self.ak_metalLayer nextDrawable];
    return _drawable;
}
- (void)releaseDrawables { _drawable = nil; [self ak_discardAttachments]; }
- (id<MTLTexture>)ak_attachment:(MTLPixelFormat)format usage:(MTLTextureUsage)usage storage:(MTLStorageMode)storage {
    CGSize size = self.drawableSize;
    if (!_device || format == MTLPixelFormatInvalid || size.width < 1 || size.height < 1) return nil;
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
        width:(NSUInteger)size.width height:(NSUInteger)size.height mipmapped:NO];
    if (_sampleCount > 1) { descriptor.textureType = MTLTextureType2DMultisample; descriptor.sampleCount = _sampleCount; }
    descriptor.usage = usage ?: MTLTextureUsageRenderTarget; descriptor.storageMode = storage;
    return [_device newTextureWithDescriptor:descriptor];
}
- (id<MTLTexture>)depthStencilTexture {
    if (!_depth) _depth = [self ak_attachment:_depthStencilPixelFormat usage:_depthStencilAttachmentTextureUsage storage:_depthStencilStorageMode];
    return _depth;
}
- (id<MTLTexture>)multisampleColorTexture {
    if (!_multisample && _sampleCount > 1)
        _multisample = [self ak_attachment:_colorPixelFormat usage:_multisampleColorAttachmentTextureUsage storage:MTLStorageModePrivate];
    return _multisample;
}
- (MTLRenderPassDescriptor *)currentRenderPassDescriptor {
    id<CAMetalDrawable> drawable = self.currentDrawable;
    if (!drawable) return nil;
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    MTLRenderPassColorAttachmentDescriptor *color = pass.colorAttachments[0];
    color.clearColor = _clearColor; color.loadAction = MTLLoadActionClear;
    if (_sampleCount > 1) { color.texture = self.multisampleColorTexture; color.resolveTexture = drawable.texture; color.storeAction = MTLStoreActionMultisampleResolve; }
    else { color.texture = drawable.texture; color.storeAction = MTLStoreActionStore; }
    id<MTLTexture> depth = self.depthStencilTexture;
    if (depth) {
        MTLPixelFormat format = _depthStencilPixelFormat;
        BOOL stencil = format == MTLPixelFormatStencil8 || format == MTLPixelFormatDepth32Float_Stencil8 || format == MTLPixelFormatX32_Stencil8;
        if (format != MTLPixelFormatStencil8) {
            pass.depthAttachment.texture = depth; pass.depthAttachment.clearDepth = _clearDepth;
            pass.depthAttachment.loadAction = MTLLoadActionClear; pass.depthAttachment.storeAction = MTLStoreActionDontCare;
        }
        if (stencil) {
            pass.stencilAttachment.texture = depth; pass.stencilAttachment.clearStencil = _clearStencil;
            pass.stencilAttachment.loadAction = MTLLoadActionClear; pass.stencilAttachment.storeAction = MTLStoreActionDontCare;
        }
    }
    return pass;
}
- (void)drawRect:(CGRect)rect { (void)rect; }
- (void)draw {
    if (_drawing || !self.window) return;
    _drawing = YES;
    @autoreleasepool {
        id<AKMTKViewDelegate> delegate = _delegate;
        if ([delegate respondsToSelector:@selector(drawInMTKView:)]) [delegate drawInMTKView:self];
        else [self drawRect:self.bounds];
        _drawable = nil;
    }
    _drawing = NO;
}
@end
