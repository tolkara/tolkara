// NSTask on iPadOS: an app cannot start another program, and Foundation's own
// NSTask (the class is there) raises an exception when asked to. A macOS
// application expects a task that could not be started to fail like a tool
// that is missing: no exception, a nonzero exit status, its termination
// handler called.
//
// One tool is carried out here instead: `/usr/bin/ditto -x -k archive folder`,
// which unpacks a ZIP archive. Path of Exile 2's updater unpacks the new
// application that way and reports "an unknown problem" when it fails. The
// task then behaves as a started one: it runs while the archive is unpacked
// (Unpack.c) and ends with ditto's status, 0 or 1.
#import "AKSupport.h"
#import "Unpack.h"
#import <objc/message.h>
#import <objc/runtime.h>

// What a task that went through here reports instead of Foundation's own state.
@interface AKTaskRun : NSObject
@property int status;
@property BOOL running;
@property NSCondition *ended;
@end
@implementation AKTaskRun
@end

static const char runKey;

static AKTaskRun *run_of(id task) { return objc_getAssociatedObject(task, &runKey); }

static id value(id task, NSString *key) {
    @try { return [task valueForKey:key]; } @catch (NSException *exception) { (void)exception; }
    return nil;
}

static void call_handler(id task) {
    void (^handler)(id) = value(task, @"terminationHandler");
    if (handler) dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{ handler(task); });
}

// The archive and the folder of `ditto -x -k archive folder`, as full paths
// (a relative one is below the task's working directory), or nil for anything else.
static NSArray<NSString *> *unpack_request(NSString *path, NSArray *arguments, NSString *directory) {
    if (![path isEqual:@"/usr/bin/ditto"] || arguments.count != 4) return nil;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    BOOL extract = NO, zip = NO;
    for (id argument in arguments) {
        if (![argument isKindOfClass:[NSString class]]) return nil;
        if ([argument isEqual:@"-x"] && !paths.count) extract = YES;
        else if ([argument isEqual:@"-k"] && !paths.count) zip = YES;
        else if ([argument hasPrefix:@"-"] || ![argument length]) return nil;
        else [paths addObject:[argument isAbsolutePath] ? argument : [directory stringByAppendingPathComponent:argument]];
    }
    return extract && zip && paths.count == 2 ? paths : nil;
}

// A started task's ends of its pipes are closed in the parent once the child
// has them; whoever reads the other end then sees the end of the output.
static void close_pipes(id task) {
    for (NSString *key in @[@"standardOutput", @"standardError"]) {
        id pipe = value(task, key);
        if ([pipe isKindOfClass:[NSPipe class]]) @try { [[pipe fileHandleForWriting] closeFile]; } @catch (NSException *exception) { (void)exception; }
    }
}

// Starts the task here: the one tool that is carried out, or the refusal.
static void start(id task) {
    NSString *path = value(task, @"launchPath");
    NSArray *arguments = value(task, @"arguments");
    NSString *directory = value(task, @"currentDirectoryPath");
    if (![directory isKindOfClass:[NSString class]] || !directory.length) directory = NSFileManager.defaultManager.currentDirectoryPath;
    NSString *command = [NSString stringWithFormat:@"%@ %@", path, arguments.count ? [arguments componentsJoinedByString:@" "] : @""];
    AKTaskRun *run = [AKTaskRun new];
    run.ended = [NSCondition new];
    NSArray<NSString *> *unpack = [path isKindOfClass:[NSString class]] && directory ? unpack_request(path, arguments, directory) : nil;
    if (!unpack) {
        AKLog(@"NSTask: %@ not started (an iPad app cannot start programs); it reports exit status 127", command);
        run.status = 127;
        objc_setAssociatedObject(task, &runKey, run, OBJC_ASSOCIATION_RETAIN);
        call_handler(task);
        return;
    }
    AKLog(@"NSTask: %@ carried out in this process: unpacking %@ into %@", command, unpack[0], unpack[1]);
    run.running = YES;
    objc_setAssociatedObject(task, &runKey, run, OBJC_ASSOCIATION_RETAIN);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        char reason[1024];
        int status = AKUnpackZip(unpack[0].fileSystemRepresentation, unpack[1].fileSystemRepresentation, reason, sizeof reason);
        if (status) AKLog(@"NSTask: unpacking %@ failed (%s); it reports exit status %d", unpack[0], reason, status);
        else AKLog(@"NSTask: unpacked %@; it reports exit status 0", unpack[0]);
        close_pipes(task);
        [run.ended lock];
        run.status = status; run.running = NO;
        [run.ended broadcast];
        [run.ended unlock];
        call_handler(task);
    });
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
    replace(cls, NSSelectorFromString(@"launch"), ^(id task) { start(task); });
    replace(cls, NSSelectorFromString(@"launchAndReturnError:"), ^BOOL(id task, NSError **error) {
        start(task);
        if (run_of(task).running || !run_of(task).status) return YES;
        if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:ENOTSUP userInfo:nil];
        return NO;
    });
    __block int (*status)(id, SEL) = NULL; SEL statusSelector = NSSelectorFromString(@"terminationStatus");
    status = (void *)replace(cls, statusSelector, ^int(id task) { AKTaskRun *run = run_of(task); return run ? run.status : status(task, statusSelector); });
    __block NSInteger (*reason)(id, SEL) = NULL; SEL reasonSelector = NSSelectorFromString(@"terminationReason");
    reason = (void *)replace(cls, reasonSelector, ^NSInteger(id task) { return run_of(task) ? 1 : reason(task, reasonSelector); });
    __block BOOL (*running)(id, SEL) = NULL; SEL runningSelector = NSSelectorFromString(@"isRunning");
    running = (void *)replace(cls, runningSelector, ^BOOL(id task) { AKTaskRun *run = run_of(task); return run ? run.running : running(task, runningSelector); });
    __block void (*wait)(id, SEL) = NULL; SEL waitSelector = NSSelectorFromString(@"waitUntilExit");
    wait = (void *)replace(cls, waitSelector, ^(id task) {
        AKTaskRun *run = run_of(task);
        if (!run) { wait(task, waitSelector); return; }
        [run.ended lock];
        while (run.running) [run.ended wait];
        [run.ended unlock];
    });
    __block int (*pid)(id, SEL) = NULL; SEL pidSelector = NSSelectorFromString(@"processIdentifier");
    pid = (void *)replace(cls, pidSelector, ^int(id task) { return run_of(task) ? 0 : pid(task, pidSelector); });
}

__attribute__((constructor)) static void install(void) {
    for (NSString *name in @[@"NSTask", @"NSConcreteTask"]) {
        Class cls = NSClassFromString(name);
        if (cls) install_on(cls);
    }
}
