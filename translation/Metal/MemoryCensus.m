// Development diagnostics, opt-in (TOLKARA_METAL_CENSUS=1): what the application's live Metal
// textures, buffers and heaps add up to, by kind, every 30 seconds. Each created object carries a
// small companion that takes its bytes off the tally when the object goes. Nothing is changed:
// each call goes to the original method with the original arguments.
#import <Metal/Metal.h>
#import <objc/runtime.h>
#import "AKSupport.h"

#define RETAINED __attribute__((ns_returns_retained))
static NSMutableDictionary<NSString *, NSMutableArray<NSNumber *> *> *tally;   // kind -> [count, bytes]
static void count(NSString *kind, long long objects, long long bytes) {
    @synchronized(tally) {
        NSMutableArray *entry = tally[kind];
        if (!entry) tally[kind] = entry = [@[@0, @0] mutableCopy];
        entry[0] = @([entry[0] longLongValue] + objects); entry[1] = @([entry[1] longLongValue] + bytes);
    }
}
@interface AKCensusCompanion : NSObject
@property(nonatomic, copy) NSString *kind;
@property(nonatomic) long long bytes;
@end
@implementation AKCensusCompanion
- (void)dealloc { count(_kind, -1, -_bytes); }
@end
static char companionKey;
static void follow(id object, NSString *kind, long long bytes) {
    if (!object) return;
    AKCensusCompanion *companion = [AKCensusCompanion new]; companion.kind = kind; companion.bytes = bytes;
    count(kind, 1, bytes);
    objc_setAssociatedObject(object, &companionKey, companion, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
static NSString *textureKind(MTLTextureDescriptor *d, NSString *source) {
    NSUInteger side = MAX(d.width, d.height);
    NSString *size = side <= 256 ? @"<=256" : side <= 512 ? @"<=512" : side <= 1024 ? @"<=1024" : side <= 2048 ? @"<=2048" : @">2048";
    return [NSString stringWithFormat:@"texture%@ format %lu %@ %@%@ storage %lu%@", source, (unsigned long)d.pixelFormat, size,
            d.mipmapLevelCount > 1 ? @"mips" : @"1 level", d.arrayLength > 1 || d.textureType == MTLTextureTypeCube ? @" array/cube" : @"",
            (unsigned long)d.storageMode, (d.usage & MTLTextureUsageRenderTarget) ? @" target" : @""];
}
static IMP oTexture, oBuffer, oBytes, oNoCopy, oHeap, oHeapTexture, oHeapBuffer;
static id RETAINED newTexture(id self, SEL _cmd, MTLTextureDescriptor *d) {
    id<MTLTexture> made = ((id RETAINED (*)(id, SEL, id))oTexture)(self, _cmd, d);
    if (made) follow(made, textureKind(d, @""), (long long)made.allocatedSize);
    return made;
}
static NSString *bufferKind(NSUInteger length, MTLResourceOptions options, NSString *source) {
    NSString *size = length <= 65536 ? @"<=64K" : length <= 1 << 20 ? @"<=1M" : length <= 16 << 20 ? @"<=16M" : @">16M";
    return [NSString stringWithFormat:@"buffer%@ %@ storage %lu", source, size, (unsigned long)((options >> 4) & 0xf)];
}
static id RETAINED newBuffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) {
    id<MTLBuffer> made = ((id RETAINED (*)(id, SEL, NSUInteger, MTLResourceOptions))oBuffer)(self, _cmd, length, options);
    if (made) follow(made, bufferKind(length, options, @""), (long long)made.allocatedSize);
    return made;
}
static id RETAINED newBytes(id self, SEL _cmd, const void *bytes, NSUInteger length, MTLResourceOptions options) {
    id<MTLBuffer> made = ((id RETAINED (*)(id, SEL, const void *, NSUInteger, MTLResourceOptions))oBytes)(self, _cmd, bytes, length, options);
    if (made) follow(made, bufferKind(length, options, @" with bytes"), (long long)made.allocatedSize);
    return made;
}
static id RETAINED newNoCopy(id self, SEL _cmd, void *bytes, NSUInteger length, MTLResourceOptions options, id deallocator) {
    id<MTLBuffer> made = ((id RETAINED (*)(id, SEL, void *, NSUInteger, MTLResourceOptions, id))oNoCopy)(self, _cmd, bytes, length, options, deallocator);
    if (made) follow(made, bufferKind(length, options, @" no copy"), (long long)length);
    return made;
}
static id RETAINED heapTexture(id self, SEL _cmd, MTLTextureDescriptor *d) {
    id<MTLTexture> made = ((id RETAINED (*)(id, SEL, id))oHeapTexture)(self, _cmd, d);
    if (made) follow(made, textureKind(d, @" in a heap"), (long long)made.allocatedSize);
    return made;
}
static id RETAINED heapBuffer(id self, SEL _cmd, NSUInteger length, MTLResourceOptions options) {
    id<MTLBuffer> made = ((id RETAINED (*)(id, SEL, NSUInteger, MTLResourceOptions))oHeapBuffer)(self, _cmd, length, options);
    if (made) follow(made, bufferKind(length, options, @" in a heap"), (long long)made.allocatedSize);
    return made;
}
static IMP swap(Class cls, SEL selector, IMP replacement) {
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return NULL;
    return class_replaceMethod(cls, selector, replacement, method_getTypeEncoding(method)) ?: method_getImplementation(method);
}
static id RETAINED newHeap(id self, SEL _cmd, MTLHeapDescriptor *d) {
    id<MTLHeap> made = ((id RETAINED (*)(id, SEL, id))oHeap)(self, _cmd, d);
    if (!made) return made;
    follow(made, [NSString stringWithFormat:@"heap storage %lu", (unsigned long)d.storageMode], (long long)d.size);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class cls = object_getClass(made);
        oHeapTexture = swap(cls, @selector(newTextureWithDescriptor:), (IMP)heapTexture);
        oHeapBuffer = swap(cls, @selector(newBufferWithLength:options:), (IMP)heapBuffer);
    });
    return made;
}
static void report(id<MTLDevice> device) {
    NSMutableArray *lines = [NSMutableArray new]; long long total = 0, objects = 0;
    @synchronized(tally) {
        for (NSString *kind in tally) {
            long long n = [tally[kind][0] longLongValue], bytes = [tally[kind][1] longLongValue];
            total += bytes; objects += n;
            if (bytes >= 8 << 20) [lines addObject:@[@(bytes), [NSString stringWithFormat:@"%lld MB in %lld: %@", bytes >> 20, n, kind]]];
        }
    }
    [lines sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) { return [b[0] compare:a[0]]; }];
    NSMutableString *text = [NSMutableString new];
    for (NSUInteger i = 0; i < lines.count && i < 40; i++) [text appendFormat:@"; %@", lines[i][1]];
    AKLog(@"Metal census: the device reports %llu MB allocated; followed %lld MB in %lld objects%@",
          (unsigned long long)device.currentAllocatedSize >> 20, total >> 20, objects, text);
}
void AKInstallMetalCensus(id<MTLDevice> device) {
    if (!getenv("TOLKARA_METAL_CENSUS")) return;
    tally = [NSMutableDictionary new];
    Class cls = object_getClass(device);
    oTexture = swap(cls, @selector(newTextureWithDescriptor:), (IMP)newTexture);
    oBuffer = swap(cls, @selector(newBufferWithLength:options:), (IMP)newBuffer);
    oBytes = swap(cls, @selector(newBufferWithBytes:length:options:), (IMP)newBytes);
    oNoCopy = swap(cls, @selector(newBufferWithBytesNoCopy:length:options:deallocator:), (IMP)newNoCopy);
    oHeap = swap(cls, @selector(newHeapWithDescriptor:), (IMP)newHeap);
    AKLog(@"Metal census: following live textures, buffers and heaps (TOLKARA_METAL_CENSUS)");
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC), 30 * NSEC_PER_SEC, NSEC_PER_SEC);
    dispatch_source_set_event_handler(timer, ^{ report(device); });
    dispatch_resume(timer);
    static dispatch_source_t kept; kept = timer;
}
