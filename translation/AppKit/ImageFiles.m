// NSImage from files, drawing into an image, and an image as a layer's contents.
#import "AppKit.h"
#import "Drawing.h"
#import <objc/runtime.h>

@interface NSImage (AKRepresentations)
- (void)removeRepresentation:(NSImageRep *)rep;
@end

@implementation NSImage (AKFilesAndDrawing)
- (instancetype)initWithData:(NSData *)data {
    UIImage *image = data ? [UIImage imageWithData:data] : nil;
    if (!image.CGImage) return nil;
    return [self initWithCGImage:image.CGImage size:image.size];
}
- (instancetype)initWithContentsOfFile:(NSString *)path { return [self initWithData:path ? [NSData dataWithContentsOfFile:path] : nil]; }
- (instancetype)initWithContentsOfURL:(NSURL *)url { return [self initWithData:url ? [NSData dataWithContentsOfURL:url] : nil]; }
- (instancetype)initByReferencingFile:(NSString *)path { return [self initWithContentsOfFile:path]; }
// Drawing into the image: a bitmap of the image's size at the screen's scale
// becomes the current graphics context until unlockFocus, which keeps the
// result as the image's only representation.
- (void)lockFocus {
    CGFloat scale = UIScreen.mainScreen.scale ?: 1;
    size_t width = (size_t)MAX(1, ceil(self.size.width * scale)), height = (size_t)MAX(1, ceil(self.size.height * scale));
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    CGContextRef context = CGBitmapContextCreate(NULL, width, height, 8, 0, space, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    CGColorSpaceRelease(space);
    if (!context) return;
    CGContextScaleCTM(context, scale, scale);
    CGImageRef current = [self CGImageForProposedRect:NULL context:nil hints:nil];
    if (current) CGContextDrawImage(context, (CGRect){CGPointZero, self.size}, current);
    NSMutableArray *stack = NSThread.currentThread.threadDictionary[@"AKImageFocus"];
    if (!stack) NSThread.currentThread.threadDictionary[@"AKImageFocus"] = stack = [NSMutableArray new];
    [stack addObject:@[self, NSGraphicsContext.currentContext ?: NSNull.null]];
    [NSGraphicsContext setCurrentContext:[NSGraphicsContext graphicsContextWithCGContext:context flipped:NO]];
    CGContextRelease(context);
}
- (void)unlockFocus {
    NSMutableArray *stack = NSThread.currentThread.threadDictionary[@"AKImageFocus"];
    NSArray *entry = stack.lastObject;
    if (!entry || entry[0] != self) return;
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGImageRef image = context ? CGBitmapContextCreateImage(context) : NULL;
    if (image) {
        NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithCGImage:image];
        if (rep) {
            for (NSImageRep *old in self.representations) [self removeRepresentation:old];
            [self addRepresentation:rep];
        }
        CGImageRelease(image);
    }
    [NSGraphicsContext setCurrentContext:entry[1] == NSNull.null ? nil : entry[1]];
    [stack removeLastObject];
}
// Into the current graphics context: the whole image or a part of it, into a rectangle.
- (void)drawInRect:(CGRect)rect fromRect:(CGRect)from operation:(NSUInteger)operation fraction:(CGFloat)fraction {
    (void)operation;
    CGContextRef context = NSGraphicsContext.currentContext.CGContext;
    CGImageRef image = [self CGImageForProposedRect:NULL context:nil hints:nil];
    if (!context || !image) return;
    CGImageRef part = NULL;
    if (!CGRectIsEmpty(from) && self.size.width > 0 && self.size.height > 0) {
        CGFloat sx = CGImageGetWidth(image) / self.size.width, sy = CGImageGetHeight(image) / self.size.height;
        // The source rectangle has AppKit's bottom-left origin; image rows run from the top.
        part = CGImageCreateWithImageInRect(image, CGRectMake(from.origin.x * sx, (self.size.height - from.origin.y - from.size.height) * sy,
                                                             from.size.width * sx, from.size.height * sy));
    }
    CGContextSaveGState(context);
    CGContextSetAlpha(context, fraction);
    CGContextDrawImage(context, rect, part ?: image);
    CGContextRestoreGState(context);
    if (part) CGImageRelease(part);
}
- (void)drawInRect:(CGRect)rect { [self drawInRect:rect fromRect:CGRectZero operation:2 fraction:1]; }
@end

// AppKit lets a layer's contents be an NSImage; Core Animation on iOS takes a CGImage.
@implementation CALayer (AKImageContents)
+ (void)load {
    Method method = class_getInstanceMethod(self, @selector(setContents:));
    void (*original)(id, SEL, id) = (void *)method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(CALayer *layer, id contents) {
        if ([contents isKindOfClass:NSImage.class])
            contents = (__bridge id)[(NSImage *)contents CGImageForProposedRect:NULL context:nil hints:nil];
        original(layer, @selector(setContents:), contents);
    }));
}
@end
