#import <QuartzCore/CAMetalLayer.h>
#import <Metal/Metal.h>
#import <CoreGraphics/CoreGraphics.h>
#import <ImageIO/ImageIO.h>
#import <objc/runtime.h>
#import "AKSupport.h"
#include <stdatomic.h>
#include "FramePacing.h"
#include <os/lock.h>
#include <sys/resource.h>
#include <dlfcn.h>

// Development-only presentation evidence. All normal execution stays native.
// The sample flag also saves one GPU readback after rendering, before present.
static id<CAMetalDrawable> (*originalNextDrawable)(id,SEL);
static void (*originalPresent)(id,SEL,id<MTLDrawable>);
static void (*originalPresentAt)(id,SEL,id<MTLDrawable>,CFTimeInterval);
static void (*originalPresentAfter)(id,SEL,id<MTLDrawable>,CFTimeInterval);
static void (*originalCommit)(id,SEL);
static atomic_uint_fast64_t obtained, presented;
static char captureMarker, captureTarget;
static char timingMarker;
static BOOL captureFrames, measureFrames;
// With --measure-native: GPU time of every command buffer and time spent waiting for a drawable, in microseconds since the last report.
static atomic_uint_fast64_t drawableWaitMicros;
static double gpuSeconds;
static unsigned long long commandBuffers;
static os_unfair_lock gpuLock = OS_UNFAIR_LOCK_INIT;
static AKGPUIntervals intervals;
static double processSeconds(void) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage)) return -1;
    return usage.ru_utime.tv_sec + usage.ru_stime.tv_sec +
        (usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) * 1e-6;
}
static void (*originalMeasuredCommit)(id,SEL);
@interface AKFrameTiming : NSObject
@property double start, previous, longest;
@property NSUInteger frames, slow;
- (void)presentedAt:(double)time;
@end
@implementation AKFrameTiming { AKFramePacing _pacing; double _cpuStart; }
- (void)presentedAt:(double)time {
    if(time<=0)return;
    @synchronized(self) {
        if(!_start) { _start=_previous=time; _cpuStart=processSeconds(); return; }
        if(time<=_previous)return;
        double gap=time-_previous; _previous=time; _frames++;
        AKRecordGap(&_pacing,gap);
        _longest=MAX(_longest,gap); if(gap>.05)_slow++;
        double elapsed=time-_start;
        if(elapsed>=5) {
            double cpu = processSeconds();
            double cores = _cpuStart >= 0 && cpu >= _cpuStart ? (cpu-_cpuStart)/elapsed : -1;
            _cpuStart = cpu;
            double wait = atomic_exchange(&drawableWaitMicros,0)/1000.0;
            os_unfair_lock_lock(&gpuLock);
            double gpu = gpuSeconds * 1000;
            double coverage = AKGPUCoverage(&intervals) * 1000;
            size_t dropped = intervals.dropped;
            unsigned long long buffers = commandBuffers;
            intervals.count = intervals.dropped = commandBuffers = 0;
            gpuSeconds = 0;
            os_unfair_lock_unlock(&gpuLock);
            double p95, p99; AKGapPercentiles(&_pacing,&p95,&p99);
            AKLog(@"frame timing seconds=%.2f fps=%.1f max_gap_ms=%.1f gaps_over_50ms=%lu gpu_ms_per_frame=%.1f drawable_wait_ms_per_frame=%.1f command_buffers_per_frame=%.1f thermal_state=%ld low_power=%d p95_ms=%.2f p99_ms=%.2f late_60=%zu frames=%lu gpu_union_ms_per_frame=%.2f gpu_invalid_or_dropped=%zu cpu_cores=%.2f",elapsed,_frames/elapsed,_longest*1000,(unsigned long)_slow,
                  _frames?gpu/_frames:0,_frames?wait/_frames:0,_frames?(double)buffers/_frames:0,(long)NSProcessInfo.processInfo.thermalState,(int)NSProcessInfo.processInfo.lowPowerModeEnabled,p95,p99,_pacing.late,(unsigned long)_frames,coverage/_frames,dropped,cores);
            _pacing.count=_pacing.late=0;
            _start=time; _frames=0; _slow=0; _longest=0;
        }
    }
}
@end
extern void AKInstallRenderDiagnostics(Class cls);
extern NSArray *AKRenderStatsForCommand(id command);
static id<CAMetalDrawable> observedNextDrawable(id layer, SEL selector) {
    // A framebuffer-only drawable cannot be copied for diagnostic readback.
    if(captureFrames) ((CAMetalLayer *)layer).framebufferOnly=NO;
    CFTimeInterval asked=measureFrames?CACurrentMediaTime():0;
    id<CAMetalDrawable> drawable=originalNextDrawable(layer,selector);
    if(measureFrames) atomic_fetch_add(&drawableWaitMicros,(uint64_t)((CACurrentMediaTime()-asked)*1e6));
    if(drawable) {
        uint64_t count=atomic_fetch_add(&obtained,1)+1;
        if(count==1 || count==60 || count==600 || count==1800) AKLog(@"Metal drawable %llu acquired: %lux%lu format=%lu",(unsigned long long)count,(unsigned long)drawable.texture.width,(unsigned long)drawable.texture.height,(unsigned long)drawable.texture.pixelFormat);
        if(captureFrames && (count==60 || count==600 || count==1800)) { objc_setAssociatedObject(drawable,&captureMarker,@(count),OBJC_ASSOCIATION_RETAIN_NONATOMIC); CGRect r=((CALayer *)layer).frame; AKLog(@"drawable layer=%p super=%p frame=(%g,%g,%g,%g) hidden=%d",layer,((CALayer *)layer).superlayer,r.origin.x,r.origin.y,r.size.width,r.size.height,((CALayer *)layer).hidden); }
        AKFrameTiming *timing=nil;
        if(measureFrames) {
            @synchronized(layer) {
                timing=objc_getAssociatedObject(layer,&timingMarker);
                if(!timing) { timing=[AKFrameTiming new]; objc_setAssociatedObject(layer,&timingMarker,timing,OBJC_ASSOCIATION_RETAIN_NONATOMIC); }
            }
        }
#if !TARGET_OS_SIMULATOR
        // Presentation timestamps are diagnostics; the simulator SDK lacks them.
        [drawable addPresentedHandler:^(id<MTLDrawable> frame) {
            [timing presentedAt:frame.presentedTime];
            uint64_t count=atomic_fetch_add(&presented,1)+1;
            if(count==1 || count==60 || count==600 || count==1800) AKLog(@"Metal frame %llu presented at %.6f",(unsigned long long)count,frame.presentedTime);
        }];
#else
        (void)timing;
#endif
    }
    return drawable;
}
static void markCapture(id command,id<MTLDrawable> drawable) {
    if(objc_getAssociatedObject(drawable,&captureMarker)) objc_setAssociatedObject(command,&captureTarget,drawable,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static void observedPresent(id command,SEL selector,id<MTLDrawable> drawable) { markCapture(command,drawable); originalPresent(command,selector,drawable); }
static void observedPresentAt(id command,SEL selector,id<MTLDrawable> drawable,CFTimeInterval time) { markCapture(command,drawable); originalPresentAt(command,selector,drawable,time); }
static void observedPresentAfter(id command,SEL selector,id<MTLDrawable> drawable,CFTimeInterval time) { markCapture(command,drawable); originalPresentAfter(command,selector,drawable,time); }
static void observedCommit(id<MTLCommandBuffer> command,SEL selector) {
    id<CAMetalDrawable> drawable=objc_getAssociatedObject(command,&captureTarget);
    if(drawable) {
        NSNumber *captureNumber=objc_getAssociatedObject(drawable,&captureMarker);
        AKLog(@"Frame %@ render passes: %@",captureNumber,AKRenderStatsForCommand(command));
        objc_setAssociatedObject(drawable,&captureMarker,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        id<MTLTexture> texture=drawable.texture;
        NSUInteger width=texture.width,height=texture.height,stride=(width*4+255)&~255UL;
        MTLPixelFormat format=texture.pixelFormat;
        if(width && height && width<=16384 && height<=16384 && (format==MTLPixelFormatBGRA8Unorm || format==MTLPixelFormatBGRA8Unorm_sRGB)) {
            id<MTLBuffer> buffer=[command.device newBufferWithLength:stride*height options:MTLResourceStorageModeShared];
            if(buffer) {
                id<MTLBlitCommandEncoder> blit=[command blitCommandEncoder];
                [blit copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(width,height,1) toBuffer:buffer destinationOffset:0 destinationBytesPerRow:stride destinationBytesPerImage:stride*height];
                [blit endEncoding];
                [command addCompletedHandler:^(id<MTLCommandBuffer> completed) { @autoreleasepool {
                    if(completed.status!=MTLCommandBufferStatusCompleted) { AKLog(@"Frame readback failed: %@",completed.error); return; }
                    NSData *pixels=[NSData dataWithBytes:buffer.contents length:stride*height];
                    CGDataProviderRef provider=CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
                    CGColorSpaceRef space=CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
                    CGImageRef image=CGImageCreate(width,height,8,32,stride,space,kCGBitmapByteOrder32Little|(CGBitmapInfo)kCGImageAlphaPremultipliedFirst,provider,NULL,false,kCGRenderingIntentDefault);
                    NSURL *url=[NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"Documents/native-frame-%@.png",captureNumber]]];
                    CGImageDestinationRef destination=CGImageDestinationCreateWithURL((__bridge CFURLRef)url,CFSTR("public.png"),1,NULL);
                    if(image && destination) { CGImageDestinationAddImage(destination,image,NULL); AKLog(@"GPU frame readback saved: %d",CGImageDestinationFinalize(destination)); }
                    if(destination) CFRelease(destination); if(image) CGImageRelease(image); CGColorSpaceRelease(space); CGDataProviderRelease(provider);
                } }];
            }
        }
        objc_setAssociatedObject(command,&captureTarget,nil,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    originalCommit(command,selector);
}
static void measuredCommit(id<MTLCommandBuffer> command,SEL selector) {
    [command addCompletedHandler:^(id<MTLCommandBuffer> done) {
        double start = done.GPUStartTime, end = done.GPUEndTime;
        os_unfair_lock_lock(&gpuLock);
        AKRecordGPU(&intervals,start,end);
        if (start > 0 && end > start && isfinite(end)) gpuSeconds += end-start;
        commandBuffers++;
        os_unfair_lock_unlock(&gpuLock);
    }];
    originalMeasuredCommit(command,selector);
}
static IMP replace(Class cls,SEL selector,IMP implementation) {
    Method method=class_getInstanceMethod(cls,selector); if(!method) return NULL;
    IMP original=method_getImplementation(method);
    class_replaceMethod(cls,selector,implementation,method_getTypeEncoding(method)); return original;
}
void AKInstallMetalPresentationDiagnostics(id<MTLDevice> device) {
    BOOL sample=[NSProcessInfo.processInfo.arguments containsObject:@"--sample-native"];
    BOOL measure=[NSProcessInfo.processInfo.arguments containsObject:@"--measure-native"];
    if(!sample && !measure) return;
    static dispatch_once_t once;
    dispatch_once(&once,^{
        captureFrames=sample; measureFrames=measure;
        originalNextDrawable=(void *)replace(CAMetalLayer.class,@selector(nextDrawable),(IMP)observedNextDrawable);
        // Timing observes presentation timestamps only. It never enables GPU
        // readback or changes framebuffer flags, even on authentication screens.
        id<MTLCommandQueue> queue=[device newCommandQueue]; id<MTLCommandBuffer> command=[queue commandBuffer]; Class cls=object_getClass(command);
        if(measure && !sample) originalMeasuredCommit=(void *)replace(cls,@selector(commit),(IMP)measuredCommit);
        if(!sample)return;
        AKInstallRenderDiagnostics(cls);
        originalPresent=(void *)replace(cls,@selector(presentDrawable:),(IMP)observedPresent);
        originalPresentAt=(void *)replace(cls,@selector(presentDrawable:atTime:),(IMP)observedPresentAt);
        originalPresentAfter=(void *)replace(cls,@selector(presentDrawable:afterMinimumDuration:),(IMP)observedPresentAfter);
        originalCommit=(void *)replace(cls,@selector(commit),(IMP)observedCommit);
    });
}
