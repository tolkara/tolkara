#include <sys/mman.h>
#include <sys/stat.h>
#include <fcntl.h>
#include <unistd.h>
#import <Metal/Metal.h>
#import <Foundation/Foundation.h>
#import "AKSupport.h"
#import "LibraryContainer.h"
#import "RealFunction.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <CommonCrypto/CommonDigest.h>
#import <UIKit/UIKit.h>
#include <stdatomic.h>
static atomic_uint shaderWaiters;
bool AKShaderWaitPending(void) { return atomic_load(&shaderWaiters)>0; }
static UIWindow *shaderPauseWindow;
static void updateShaderPause(void) {
    dispatch_async(dispatch_get_main_queue(),^{
        if(!AKShaderWaitPending()) { shaderPauseWindow.hidden=YES; shaderPauseWindow=nil; return; }
        if(shaderPauseWindow)return;
        UIWindowScene *scene=nil;
        for(UIScene *candidate in UIApplication.sharedApplication.connectedScenes)
            if([candidate isKindOfClass:UIWindowScene.class] && candidate.activationState==UISceneActivationStateForegroundActive) { scene=(UIWindowScene *)candidate; break; }
        if(!scene)return;
        shaderPauseWindow=[[UIWindow alloc] initWithWindowScene:scene];
        shaderPauseWindow.windowLevel=UIWindowLevelAlert+1;
        UIViewController *controller=[UIViewController new];
        controller.view.backgroundColor=[UIColor.blackColor colorWithAlphaComponent:.8];
        UILabel *label=[UILabel new];label.translatesAutoresizingMaskIntoConstraints=NO;
        label.numberOfLines=0;label.textAlignment=NSTextAlignmentCenter;label.textColor=UIColor.whiteColor;
        label.font=[UIFont preferredFontForTextStyle:UIFontTextStyleTitle2];
        label.text=getenv("TOLKARA_LOCAL_SHADERS_ONLY")
            ? @"Local shader test paused\n\nThe iPad compiler could not accept this shader. Close the app to end this test."
            : @"Game paused for a shader the iPad could not compile\n\nConnect the Mac with the shader service running (tools/serve_shader_translation.py).\nThe game will resume when the translation is ready.";
        [controller.view addSubview:label];
        [NSLayoutConstraint activateConstraints:@[
            [label.centerXAnchor constraintEqualToAnchor:controller.view.centerXAnchor],
            [label.centerYAnchor constraintEqualToAnchor:controller.view.centerYAnchor],
            [label.widthAnchor constraintLessThanOrEqualToAnchor:controller.view.safeAreaLayoutGuide.widthAnchor constant:-64],
            [label.widthAnchor constraintLessThanOrEqualToConstant:640]]];
        shaderPauseWindow.rootViewController=controller;
        // Do not replace the game's key window or keyboard focus.
        shaderPauseWindow.hidden=NO;
    });
}
static void shaderWaitTick(void) {
    if(NSThread.isMainThread) CFRunLoopRunInMode(kCFRunLoopDefaultMode,.05,false);
    else [NSThread sleepForTimeInterval:.05];
}
// Apple Silicon has a fixed integrated GPU. Keep observer lifetime semantics,
// while returning the actual Metal device without emulating GPU capability.
@interface AKDeviceObserver : NSObject
@property(copy) void (^handler)(id<MTLDevice>,NSString *);
@end
@implementation AKDeviceObserver @end
static NSMutableSet *observers;
// Desktop topology queries have no iOS selector. They describe the fixed GPU;
// all actual capability queries and resource operations stay on native Metal.
static BOOL desktopFalse(id self,SEL selector) { (void)self; (void)selector; return NO; }
static NSUInteger builtInLocation(id self,SEL selector) { (void)self; (void)selector; return 0; }
// A Mac with Apple silicon reports its GPU as built in, location number 0.
static NSUInteger builtInNumber(id self,SEL selector) { (void)self; (void)selector; return 0; }
static uint64_t gpuMemoryTold;
static uint64_t toldWorkingSet(id self,SEL selector) { (void)self; (void)selector; return gpuMemoryTold; }
// What this adapter answered before (--native-gpu-identity keeps it for comparison).
static NSUInteger previousNumber(id self,SEL selector) { (void)self; (void)selector; return 1; }
typedef id<MTLLibrary> (*LibraryLoader)(id,SEL,dispatch_data_t,NSError *__autoreleasing *) __attribute__((ns_returns_retained));
static LibraryLoader originalLibraryLoader;
static NSCache<NSString *,id<MTLLibrary>> *libraryCache(id<MTLDevice> device) {
    static NSMapTable *devices; static dispatch_once_t once;
    dispatch_once(&once,^{ devices=[NSMapTable weakToStrongObjectsMapTable]; });
    @synchronized(devices) {
        NSCache *cache=[devices objectForKey:device];
        if(!cache) {
            cache=[NSCache new]; cache.countLimit=1024;
            cache.totalCostLimit=64*1024*1024;
            [devices setObject:cache forKey:device];
        }
        return cache;
    }
}
static NSData *translatedLibraryData(NSString *path) {
    NSData *manifest=[NSData dataWithContentsOfFile:[path stringByAppendingString:@".json"]];
    NSDictionary *ready=manifest ? [NSJSONSerialization JSONObjectWithData:manifest options:0 error:nil] : nil;
    if(![ready isKindOfClass:NSDictionary.class]) return nil;
    NSData *bytes=[NSData dataWithContentsOfFile:path];
    if(!bytes || bytes.length!=[ready[@"length"] unsignedLongLongValue]) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(bytes.bytes,(CC_LONG)bytes.length,digest);
    NSMutableString *hash=[NSMutableString new]; for(unsigned i=0;i<sizeof digest;i++) [hash appendFormat:@"%02x",digest[i]];
    return [hash isEqual:ready[@"sha256"]] ? bytes : nil;
}
extern void AKTraceMetalLibrary(id library);
static id<MTLLibrary> loadLibrary(id receiver,SEL selector,dispatch_data_t data,NSError *__autoreleasing *error) __attribute__((ns_returns_retained));
static id<MTLLibrary> captureLibrary(id receiver,SEL selector,dispatch_data_t data,NSError *__autoreleasing *error) __attribute__((ns_returns_retained));
static id<MTLLibrary> captureLibrary(id receiver,SEL selector,dispatch_data_t data,NSError *__autoreleasing *error) {
    id<MTLLibrary> library=loadLibrary(receiver,selector,data,error);
    AKTraceMetalLibrary(library);
    return library;
}
// Metal keeps a library's bytes for as long as the library lives. Handed over
// as a copy they are the app's own memory for good (some 140 MB for a large
// game); handed over as a read-only mapping of a file in Caches they are the
// file's pages, which the system can drop and read again. The file is written
// once per library content; anything that fails falls back to the copy.
static dispatch_data_t libraryInput(NSData *local,NSString *key) {
    static NSString *folder; static dispatch_once_t once;
    dispatch_once(&once,^{
        NSString *caches=NSSearchPathForDirectoriesInDomains(NSCachesDirectory,NSUserDomainMask,YES).firstObject;
        NSString *path=[caches stringByAppendingPathComponent:@"TolkaraMetalLibraries"];
        if(caches && !getenv("TOLKARA_METAL_LIBRARY_COPIES") &&
           [NSFileManager.defaultManager createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:nil]) folder=path;
    });
    if(folder && local.length) {
        NSString *path=[folder stringByAppendingPathComponent:[key stringByAppendingString:@".metallib"]];
        struct stat status;
        if((stat(path.fileSystemRepresentation,&status)==0 && (size_t)status.st_size==local.length) || [local writeToFile:path atomically:YES]) {
            int fd=open(path.fileSystemRepresentation,O_RDONLY);
            if(fd>=0) {
                size_t length=local.length;
                void *mapped=fstat(fd,&status)==0 && (size_t)status.st_size==length ? mmap(NULL,length,PROT_READ,MAP_PRIVATE,fd,0) : MAP_FAILED;
                close(fd);
                // The same bytes as the caller's, or the file is not this library's.
                if(mapped!=MAP_FAILED && memcmp(mapped,local.bytes,length<4096?length:4096)==0)
                    return dispatch_data_create(mapped,length,NULL,^{ munmap(mapped,length); });
                if(mapped!=MAP_FAILED) munmap(mapped,length);
                unlink(path.fileSystemRepresentation);
            }
        }
    }
    return dispatch_data_create(local.bytes,local.length,NULL,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
}
static id<MTLLibrary> loadLibrary(id receiver,SEL selector,dispatch_data_t data,NSError *__autoreleasing *error) {
    size_t length=dispatch_data_get_size(data);
    if(!length || length>64*1024*1024) return originalLibraryLoader(receiver,selector,data,error);
    NSMutableData *bytes=[NSMutableData dataWithLength:length];
    dispatch_data_apply(data,^bool(dispatch_data_t region,size_t offset,const void *buffer,size_t size) {
        (void)region; memcpy((char *)bytes.mutableBytes+offset,buffer,size); return true;
    });
    unsigned char digest[CC_SHA256_DIGEST_LENGTH]; CC_SHA256(bytes.bytes,(CC_LONG)bytes.length,digest);
    NSMutableString *key=[NSMutableString new]; for(unsigned i=0;i<sizeof digest;i++) [key appendFormat:@"%02x",digest[i]];
    // Library contents are immutable. Reuse native library objects for identical
    // guest bytes on the same device, preserving this create method's +1 result.
    // NSCache bounds retention and can purge objects under memory pressure.
    NSCache *libraries=libraryCache(receiver);
    id<MTLLibrary> existing=[libraries objectForKey:key];
    if(existing) { if(error)*error=nil; return existing; }
    NSString *documents=[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSString *name=[key stringByAppendingString:@".metallib"];
    NSString *cached=[[documents stringByAppendingPathComponent:@"TranslatedShaders"] stringByAppendingPathComponent:name];
    BOOL localOnly=getenv("TOLKARA_LOCAL_SHADERS_ONLY")!=NULL;
    // The iPad first: the desktop container rewrapped around its unchanged AIR,
    // which the iPad's own Metal compiles. Only a library the iPad refuses falls
    // back to a translation made on a Mac, and failing that to a wait for one.
    NSData *local=AKLocalMetalLibraryData(bytes);
    if(local) {
        dispatch_data_t input=libraryInput(local,key);
        NSError *localError=nil;
        id<MTLLibrary> library=originalLibraryLoader(receiver,selector,input,&localError);
        AKLog(@"On-device Metal library %@: %@%@",key,library?@"loaded":@"rejected",library?@"":[NSString stringWithFormat:@" error=%@",localError]);
        if(library) {
            [libraries setObject:library forKey:[key copy] cost:local.length];
            if(error)*error=nil;return library;
        }
    } else AKLog(@"Metal library %@: container version %u is not rewrapped on the device",key,(unsigned)(length>8?((const uint8_t *)bytes.bytes)[8]:0));
    NSData *translated=localOnly?nil:translatedLibraryData(cached);
    if(!translated && ([NSProcessInfo.processInfo.arguments containsObject:@"--translate-shaders"] || getenv("TOLKARA_WAIT_FOR_MISSING_SHADERS"))) {
        // Serialize misses so a single USB request file represents one job.
        // Cache hits and all draw/resource calls stay on the device.
        static NSLock *translationLock;static dispatch_once_t once;
        dispatch_once(&once,^{ translationLock=[NSLock new]; });
        atomic_fetch_add(&shaderWaiters,1);
        // Queue the notice after a short compile; ordinary cache misses need not
        // flash an overlay. A stalled guest job wait pumps this main queue too.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC),dispatch_get_main_queue(),^{ updateShaderPause(); });
        while(![translationLock tryLock]) shaderWaitTick();
        @try {
            translated=localOnly?nil:translatedLibraryData(cached);
            if(!translated) {
                NSString *requests=[documents stringByAppendingPathComponent:@"ShaderRequests"];
                NSString *cache=[documents stringByAppendingPathComponent:@"TranslatedShaders"];
                [NSFileManager.defaultManager createDirectoryAtPath:requests withIntermediateDirectories:YES attributes:nil error:nil];
                [NSFileManager.defaultManager createDirectoryAtPath:cache withIntermediateDirectories:YES attributes:nil error:nil];
                if([bytes writeToFile:[requests stringByAppendingPathComponent:name] atomically:YES]) {
                    NSData *job=[NSJSONSerialization dataWithJSONObject:@{@"sha256":key} options:0 error:nil];
                    [job writeToFile:[documents stringByAppendingPathComponent:@"shader-request.json"] atomically:YES];
                    AKLog(@"Waiting for shader translation %@ (%zu bytes)",key,length);
                    NSString *failure=[cache stringByAppendingPathComponent:[key stringByAppendingString:@".error"]];
                    BOOL reportedFailure=NO;
                    for(;;) {
                        translated=localOnly?nil:translatedLibraryData(cached);
                        if(translated) break;
                        if(!reportedFailure && [NSFileManager.defaultManager fileExistsAtPath:failure]) {
                            AKLog(@"Shader translation failed; keeping game paused until a valid replacement arrives: %@",key);reportedFailure=YES;
                        }
                        shaderWaitTick();
                    }
                    AKLog(@"Shader pause resolved: %@",key);
                }
            }
        } @finally {
            [translationLock unlock];
            if(atomic_fetch_sub(&shaderWaiters,1)==1)updateShaderPause();
        }
    }
    if(translated) {
        dispatch_data_t input=dispatch_data_create(translated.bytes,translated.length,NULL,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        id<MTLLibrary> library=originalLibraryLoader(receiver,selector,input,error);
        AKLog(@"Translated Metal library %@: %@ (%zu bytes)%@",key,library?@"loaded":@"rejected",translated.length,library?@"":[NSString stringWithFormat:@" error=%@",error?*error:nil]);
        if(library) { [libraries setObject:library forKey:[key copy] cost:translated.length]; return library; }
    }
    NSError *localError=nil;
    id<MTLLibrary> library=originalLibraryLoader(receiver,selector,data,&localError);
    if(error) *error=localError;
    if(!library) {
        AKLog(@"Metal library %@ rejected: %@",key,localError);
        NSString *requests=[documents stringByAppendingPathComponent:@"ShaderRequests"];
        [NSFileManager.defaultManager createDirectoryAtPath:requests withIntermediateDirectories:YES attributes:nil error:nil];
        if([bytes writeToFile:[requests stringByAppendingPathComponent:name] atomically:YES])
            AKLog(@"Captured shader request %@: %zu bytes",key,length);
    }
    return library;
}
extern void AKInstallMetalPresentationDiagnostics(id<MTLDevice> device);
extern void AKInstallManagedStorage(Class device);   // opt-in; see ManagedStorage.m
extern void AKInstallBCTextureFallback(id<MTLDevice> device);   // GPUs without BC; see BCTextures.m
extern void AKInstallMetalTrace(Class device);       // opt-in; see MetalTrace.m
extern void AKInstallMetalCensus(id<MTLDevice> device);   // opt-in; see MemoryCensus.m
static void addDesktopProperties(id<MTLDevice> device) {
    AKInstallMetalPresentationDiagnostics(device);
    Class cls=object_getClass(device);
    static dispatch_once_t once;
    dispatch_once(&once,^{
        SEL selector=@selector(newLibraryWithData:error:);
        Method method=class_getInstanceMethod(cls,selector);
        originalLibraryLoader=(LibraryLoader)method_getImplementation(method);
        class_replaceMethod(cls,selector,(IMP)captureLibrary,method_getTypeEncoding(method));
        AKInstallManagedStorage(cls);
        AKInstallBCTextureFallback(device);
        AKInstallMetalTrace(cls);
        AKInstallMetalCensus(device);
    });
    // The GPU's place in the machine, as a Mac with Apple silicon describes it:
    // built in, number 0, neither low power, headless nor removable. Games
    // infer the GPU's vendor from these when the I/O Registry does not tell
    // them; iPadOS answers some of these selectors itself, differently.
    // --native-gpu-identity keeps the iPad's own answers, for comparison.
    static dispatch_once_t identity;
    dispatch_once(&identity,^{
        NSMutableArray *native=[NSMutableArray new];
        for(NSString *name in @[@"location",@"locationNumber",@"isLowPower",@"isHeadless",@"isRemovable"]) {
            SEL selector=NSSelectorFromString(name);
            if(![device respondsToSelector:selector]) { [native addObject:[name stringByAppendingString:@"=absent"]]; continue; }
            NSUInteger value=((NSUInteger (*)(id,SEL))objc_msgSend)(device,selector);
            [native addObject:[NSString stringWithFormat:@"%@=%lu",name,(unsigned long)(name.length>8 && [name hasPrefix:@"is"] ? (value&0xff) : value)]];
        }
        AKLog(@"Metal device %@: iPadOS answers %@",device.name,[native componentsJoinedByString:@" "]);
    });
    // The memory the GPU may use, as the device says it, and TOLKARA_GPU_MEMORY_MB
    // (a profile or one launch): a lower figure for an application that fills
    // what it is told, on a device whose limit for one app is below that.
    static dispatch_once_t working;
    dispatch_once(&working,^{
        SEL selector=@selector(recommendedMaxWorkingSetSize);
        uint64_t native=[device respondsToSelector:selector] ? device.recommendedMaxWorkingSetSize : 0;
        const char *text=getenv("TOLKARA_GPU_MEMORY_MB");
        gpuMemoryTold=text ? strtoull(text,NULL,10)<<20 : 0;
        if(gpuMemoryTold<(64u<<20) || (native && gpuMemoryTold>=native)) gpuMemoryTold=0;
        AKLog(@"Metal device: recommended working set %llu MB%@",(unsigned long long)(native>>20),
              gpuMemoryTold?[NSString stringWithFormat:@", the application is told %llu MB (TOLKARA_GPU_MEMORY_MB)",(unsigned long long)(gpuMemoryTold>>20)]:@"");
        if(gpuMemoryTold) {
            Method method=class_getInstanceMethod(cls,selector);
            if(method) class_replaceMethod(cls,selector,(IMP)toldWorkingSet,method_getTypeEncoding(method));
            else class_addMethod(cls,selector,(IMP)toldWorkingSet,"Q@:");
        }
    });
    BOOL mac=![NSProcessInfo.processInfo.arguments containsObject:@"--native-gpu-identity"];
    struct { NSString *name; IMP imp; const char *types; } answers[]={
        {@"isLowPower",(IMP)desktopFalse,"B@:"},{@"isHeadless",(IMP)desktopFalse,"B@:"},{@"isRemovable",(IMP)desktopFalse,"B@:"},
        {@"isDepth24Stencil8PixelFormatSupported",(IMP)desktopFalse,"B@:"},
        {@"location",(IMP)builtInLocation,"Q@:"},{@"locationNumber",mac?(IMP)builtInNumber:(IMP)previousNumber,"Q@:"}};
    for(size_t i=0;i<sizeof answers/sizeof *answers;i++) {
        SEL selector=NSSelectorFromString(answers[i].name);
        if(![device respondsToSelector:selector]) class_addMethod(cls,selector,answers[i].imp,answers[i].types);
        else if(mac && ![answers[i].name isEqualToString:@"isDepth24Stencil8PixelFormatSupported"])
            class_replaceMethod(cls,selector,answers[i].imp,answers[i].types);
    }
}
NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id<NSObject> __strong *observer,
    void (^handler)(id<MTLDevice>,NSString *)) __attribute__((ns_returns_retained));
NSArray<id<MTLDevice>> *MTLCopyAllDevicesWithObserver(id<NSObject> __strong *observer,
    void (^handler)(id<MTLDevice>,NSString *)) {
    AKDeviceObserver *token=[AKDeviceObserver new]; token.handler=handler;
    @synchronized(AKDeviceObserver.class) { if(!observers) observers=[NSMutableSet new]; [observers addObject:token]; }
    if(observer) *observer=token;
    id<MTLDevice> device=MTLCreateSystemDefaultDevice();
    if(device) addDesktopProperties(device);
    AKLog(@"Metal device enumeration: %@",device.name);
    return device ? @[device] : @[];
}
void MTLRemoveDeviceObserver(id<NSObject> observer) {
    @synchronized(AKDeviceObserver.class) { [observers removeObject:observer]; }
}
// The guest can also reach Metal without the observer entry points; wrap those
// so every device it gets carries the desktop translations. The real functions
// are those of the Metal this adapter re-exports (tests/test_real_function.m).
static void *realMetalFunction(const char *name, void *wrapper) {
    void *function=AKRealFunction(name,AK_METAL_PATH,wrapper);
    if(!function) AKLog(@"Metal: the system has no %s to forward to",name);
    return function;
}
typedef id<MTLDevice> (*DeviceFactory)(void) __attribute__((ns_returns_retained));
id<MTLDevice> MTLCreateSystemDefaultDevice(void) {
    static DeviceFactory real; static dispatch_once_t once;
    dispatch_once(&once,^{ real=(DeviceFactory)realMetalFunction("MTLCreateSystemDefaultDevice",(void *)MTLCreateSystemDefaultDevice); });
    id<MTLDevice> device=real?real():nil;
    if(device) addDesktopProperties(device);
    return device;
}
typedef NSArray<id<MTLDevice>> *(*DeviceEnumerator)(void) __attribute__((ns_returns_retained));
NSArray<id<MTLDevice>> *MTLCopyAllDevices(void) {
    static DeviceEnumerator real; static dispatch_once_t once;
    dispatch_once(&once,^{ real=(DeviceEnumerator)realMetalFunction("MTLCopyAllDevices",(void *)MTLCopyAllDevices); });
    // iPadOS 17 has no MTLCopyAllDevices; on iOS it answers the default device alone.
    if(!real) { id<MTLDevice> device=MTLCreateSystemDefaultDevice(); return device?@[device]:@[]; }
    NSArray<id<MTLDevice>> *devices=real();
    for(id<MTLDevice> device in devices) addDesktopProperties(device);
    return devices?:@[];
}
