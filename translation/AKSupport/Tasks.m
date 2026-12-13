// NSTask on iPadOS: an app cannot start another program, and Foundation's own
// NSTask (the class is there) raises an exception when asked to. A macOS
// application expects a task that could not be started to fail like a tool
// that is missing: no exception, a nonzero exit status, its termination
// handler called. Path of Exile 2's updater unpacks an archive with
// /usr/bin/ditto and goes on without the update when that fails.
#import "AKSupport.h"
#import <objc/message.h>
#import <objc/runtime.h>

static const char refusedKey;

static BOOL refused(id task) { return objc_getAssociatedObject(task, &refusedKey) != nil; }

static void refuse(id task) {
    NSString *path = nil; NSArray *arguments = nil;
    @try { path = [task valueForKey:@"launchPath"]; arguments = [task valueForKey:@"arguments"]; } @catch (NSException *exception) { (void)exception; }
    AKLog(@"NSTask: %@ %@ not started (an iPad app cannot start programs); it reports exit status 127", path,
          arguments.count ? [arguments componentsJoinedByString:@" "] : @"");
    objc_setAssociatedObject(task, &refusedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    void (^handler)(id) = nil;
    @try { handler = [task valueForKey:@"terminationHandler"]; } @catch (NSException *exception) { (void)exception; }
    if (handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(task); });
}

// Replaces the method where this class implements it itself: NSTask is a class
// cluster, and its concrete class has its own launch.
static IMP replace(Class cls, SEL selector, id block) {
    unsigned count = 0; Method *methods = class_copyMethodList(cls, &count); Method found = NULL;
    for (unsigned i = 0; i < count; i++) if (method_getName(methods[i]) == selector) found = methods[i];
    free(methods);
    return found ? method_setImplementation(found, imp_implementationWithBlock(block)) : NULL;
}

static void install_on(Class cls) {
    replace(cls, NSSelectorFromString(@"launch"), ^(id task) { refuse(task); });
    replace(cls, NSSelectorFromString(@"launchAndReturnError:"), ^BOOL(id task, NSError **error) {
        refuse(task);
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
        return NO;
    });
    __block int (*status)(id, SEL) = NULL; SEL statusSelector = NSSelectorFromString(@"terminationStatus");
    status = (void *)replace(cls, statusSelector, ^int(id task) { return refused(task) ? 127 : status(task, statusSelector); });
    __block NSInteger (*reason)(id, SEL) = NULL; SEL reasonSelector = NSSelectorFromString(@"terminationReason");
    reason = (void *)replace(cls, reasonSelector, ^NSInteger(id task) { return refused(task) ? 1 : reason(task, reasonSelector); });
    __block BOOL (*running)(id, SEL) = NULL; SEL runningSelector = NSSelectorFromString(@"isRunning");
    running = (void *)replace(cls, runningSelector, ^BOOL(id task) { return refused(task) ? NO : running(task, runningSelector); });
    __block void (*wait)(id, SEL) = NULL; SEL waitSelector = NSSelectorFromString(@"waitUntilExit");
    wait = (void *)replace(cls, waitSelector, ^(id task) { if (!refused(task)) wait(task, waitSelector); });
    __block int (*pid)(id, SEL) = NULL; SEL pidSelector = NSSelectorFromString(@"processIdentifier");
    pid = (void *)replace(cls, pidSelector, ^int(id task) { return refused(task) ? 0 : pid(task, pidSelector); });
}

__attribute__((constructor)) static void install(void) {
    for (NSString *name in @[@"NSTask", @"NSConcreteTask"]) {
        Class cls = NSClassFromString(name);
        if (cls) install_on(cls);
    }
}
