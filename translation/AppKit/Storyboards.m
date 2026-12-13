// NSViewController and NSStoryboard: the window, its controller and the view
// controller's view that an application keeps in a compiled storyboard
// (Contents/Resources/<Name>.storyboardc) instead of creating them in code.
//
// What is read from the application's own files: the storyboard's Info.plist
// (its entry scene), the scene's nib (a window controller, its window template
// and the class of its content view controller) and the view controller's view
// nib (the class and size of one view). Other scene kinds, segues, subviews
// and bindings are not instantiated; a scene that needs them is reported.
#import "AppKit.h"
#import "Controls.h"
#import "NibArchive.h"
#import <objc/message.h>
#import <objc/runtime.h>

// The application's bundle: NSBundle.mainBundle is the host's when the adapter asks.
static NSString *AKBundleRoot(NSBundle *bundle) {
    const char *guest = AKGuestBundlePath();
    if (bundle && (!guest || ![bundle.bundlePath isEqual:NSBundle.mainBundle.bundlePath])) return bundle.bundlePath;
    return guest ? @(guest) : NSBundle.mainBundle.bundlePath;
}

#pragma mark - Reading a nib graph

@interface AKNibReader : NSObject
@property NSArray<NSDictionary *> *objects;
+ (instancetype)readerWithFile:(NSString *)path;
- (NSString *)classAt:(NSUInteger)index;
- (id)raw:(NSString *)key at:(NSUInteger)index;
- (NSUInteger)reference:(NSString *)key at:(NSUInteger)index;
- (NSString *)string:(NSString *)key at:(NSUInteger)index;
- (NSNumber *)number:(NSString *)key at:(NSUInteger)index;
- (NSArray<NSNumber *> *)items:(NSUInteger)index;
- (NSUInteger)firstOfClass:(NSString *)name;
@end

@implementation AKNibReader
+ (instancetype)readerWithFile:(NSString *)path {
    BOOL directory = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:path isDirectory:&directory]) return nil;
    if (directory) path = [path stringByAppendingPathComponent:@"keyedobjects.nib"];
    NSData *data = [NSData dataWithContentsOfFile:path];
    NSDictionary *archive = data ? AKReadNibArchive(data) : nil;
    NSArray *objects = archive[@"objects"];
    if (![objects isKindOfClass:NSArray.class] || !objects.count || objects.count > 100000) return nil;
    AKNibReader *reader = [self new]; reader.objects = objects;
    return reader;
}
- (NSString *)classAt:(NSUInteger)index { return index < _objects.count ? _objects[index][@"class"] : nil; }
- (id)raw:(NSString *)key at:(NSUInteger)index {
    if (index >= _objects.count) return nil;
    for (NSArray *pair in _objects[index][@"values"]) if ([pair[0] isEqual:key]) return pair[1];
    return nil;
}
- (NSUInteger)reference:(NSString *)key at:(NSUInteger)index {
    id value = [self raw:key at:index];
    if (![value isKindOfClass:NSDictionary.class] || !value[@"ref"]) return NSNotFound;
    NSUInteger target = [value[@"ref"] unsignedIntegerValue];
    return target < _objects.count ? target : NSNotFound;
}
- (NSString *)stringAt:(NSUInteger)index {
    NSString *type = [self classAt:index];
    if (![type isEqual:@"NSString"] && ![type isEqual:@"NSMutableString"]) return nil;
    id bytes = [self raw:@"NS.bytes" at:index];
    if (![bytes isKindOfClass:NSDictionary.class] || ![bytes[@"data"] isKindOfClass:NSString.class]) return nil;
    NSString *hex = bytes[@"data"];
    NSMutableData *data = [NSMutableData dataWithLength:hex.length / 2];
    unsigned char *out = data.mutableBytes;
    for (NSUInteger i = 0; i < data.length; i++) {
        unsigned value = 0; sscanf([[hex substringWithRange:NSMakeRange(i * 2, 2)] UTF8String], "%2x", &value);
        out[i] = (unsigned char)value;
    }
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
- (NSString *)string:(NSString *)key at:(NSUInteger)index {
    NSUInteger target = [self reference:key at:index];
    return target == NSNotFound ? nil : [self stringAt:target];
}
- (NSNumber *)number:(NSString *)key at:(NSUInteger)index {
    id value = [self raw:key at:index];
    if ([value isKindOfClass:NSNumber.class]) return value;
    NSUInteger target = [self reference:key at:index];
    if (target == NSNotFound || ![[self classAt:target] isEqual:@"NSNumber"]) return nil;
    for (NSArray *pair in _objects[target][@"values"]) if ([pair[1] isKindOfClass:NSNumber.class]) return pair[1];
    return nil;
}
// The members of an array or set object, as object indices.
- (NSArray<NSNumber *> *)items:(NSUInteger)index {
    NSMutableArray *items = [NSMutableArray new];
    if (index >= _objects.count) return items;
    for (NSArray *pair in _objects[index][@"values"])
        if ([pair[0] isEqual:@"UINibEncoderEmptyKey"] && [pair[1] isKindOfClass:NSDictionary.class] && pair[1][@"ref"])
            [items addObject:pair[1][@"ref"]];
    return items;
}
- (NSUInteger)firstOfClass:(NSString *)name {
    for (NSUInteger i = 0; i < _objects.count; i++) if ([_objects[i][@"class"] isEqual:name]) return i;
    return NSNotFound;
}
// The class a nib names: the object's own, or the custom class Interface
// Builder swapped in for it.
- (NSString *)instanceClassAt:(NSUInteger)index {
    return [[self classAt:index] isEqual:@"NSClassSwapper"] ? [self string:@"NSClassName" at:index] : [self classAt:index];
}
@end

// AppKit classes whose iOS namesakes are something else, by the name the
// adapters register them under (the linker aliases the AppKit names to them).
static Class AKNibClass(NSString *name) {
    if (!name.length) return Nil;
    static NSDictionary *renamed;
    if (!renamed) renamed = @{@"MTKView": @"AKMTKView"};
    Class found = NSClassFromString(renamed[name] ?: name);
    // A view class of iOS under an AppKit name is not a view of this window.
    if (found && [name hasSuffix:@"View"] && ![found isSubclassOfClass:NSView.class]) return Nil;
    return found;
}

static NSSize AKNibSize(NSString *text) {
    return text.length ? CGSizeFromString(text) : CGSizeZero;
}

#pragma mark - NSViewController

@class NSStoryboard;
@interface NSViewController : NSResponder
- (instancetype)initWithNibName:(NSString *)name bundle:(NSBundle *)bundle;
@property (nonatomic, strong) NSView *view;
@property (nonatomic, readonly, getter=isViewLoaded) BOOL viewLoaded;
@property (copy) NSString *title, *nibName;
@property (strong) NSBundle *nibBundle;
@property (strong) id representedObject;
@property (strong) NSStoryboard *storyboard;
@property (nonatomic) NSSize preferredContentSize;
@property (weak) NSViewController *parentViewController;
@property (readonly) NSArray<NSViewController *> *childViewControllers;
- (void)loadView;
- (void)viewDidLoad;
- (void)viewWillAppear;
- (void)viewDidAppear;
- (void)viewWillDisappear;
- (void)viewDidDisappear;
- (void)viewWillLayout;
- (void)viewDidLayout;
- (void)updateViewConstraints;
// Shim-internal: the nib that holds the view, and the appearance callbacks.
- (void)ak_setViewNib:(NSString *)path;
- (void)ak_appear;
- (void)ak_disappear;
@end

@interface NSStoryboard : NSObject
+ (instancetype)storyboardWithName:(NSString *)name bundle:(NSBundle *)bundle;
+ (NSStoryboard *)mainStoryboard;
- (id)instantiateInitialController;
- (id)instantiateControllerWithIdentifier:(NSString *)identifier;
@property (copy) NSString *ak_directory;
@end

// One view of a nib with what it holds: its class, frame, resizing and
// hidden flags, what its cell says for a control, and its subviews.
static NSView *AKBuildNibView(AKNibReader *nib, NSUInteger index, NSMutableDictionary<NSNumber *, id> *made) {
    NSString *name = [nib instanceClassAt:index];
    Class cls = AKNibClass(name);
    if (!cls || ![cls isSubclassOfClass:NSView.class]) {
        if (![name isEqual:@"NSView"]) AKLog(@"storyboard view class %@ unavailable; a plain view is used", name);
        cls = NSView.class;
    }
    NSString *frameText = [nib string:@"NSFrame" at:index];
    NSRect frame = frameText.length ? CGRectFromString(frameText) : (NSRect){CGPointZero, AKNibSize([nib string:@"NSFrameSize" at:index])};
    NSView *view = [[cls alloc] initWithFrame:frame];
    made[@(index)] = view;
    long long flags = [nib number:@"NSvFlags" at:index].longLongValue;
    view.autoresizingMask = (NSUInteger)(flags & 0x3f);
    if (flags & 0x80000000LL) view.hidden = YES;
    NSUInteger cell = [nib reference:@"NSCell" at:index];
    NSString *contents = cell == NSNotFound ? nil : [nib string:@"NSContents" at:cell];
    NSNumber *enabled = [nib number:@"NSEnabled" at:index];
    if ([view isKindOfClass:NSTextField.class]) {
        // NSCell's flags: 0x10000000 is "editable".
        ((NSTextField *)view).editable = ([nib number:@"NSCellFlags" at:cell].longLongValue & 0x10000000LL) != 0;
        if (contents) ((NSTextField *)view).stringValue = contents;
    } else if ([view isKindOfClass:NSButton.class]) {
        if (contents) ((NSButton *)view).title = contents;
    } else if ([view isKindOfClass:NSProgressIndicator.class]) {
        NSProgressIndicator *progress = (NSProgressIndicator *)view;
        NSNumber *maximum = [nib number:@"NSMaxValue" at:index], *minimum = [nib number:@"NSMinValue" at:index];
        if (maximum) progress.maxValue = maximum.doubleValue;
        if (minimum) progress.minValue = minimum.doubleValue;
        progress.doubleValue = [nib number:@"NSProgressIndicatorDoubleValue" at:index].doubleValue;
        progress.indeterminate = ([nib number:@"NSpiFlags" at:index].longLongValue & 2) != 0;
    }
    if ([view isKindOfClass:NSControl.class] && enabled && !enabled.boolValue) ((NSControl *)view).enabled = NO;
    if ([view isKindOfClass:NSScrollView.class]) {
        // A scroll view is shown by its document view alone.
        NSUInteger clip = [nib reference:@"NSContentView" at:index];
        NSUInteger document = clip == NSNotFound ? NSNotFound : [nib reference:@"NSDocView" at:clip];
        if (document != NSNotFound) ((NSScrollView *)view).documentView = AKBuildNibView(nib, document, made);
        return view;
    }
    NSUInteger subviews = [nib reference:@"NSSubviews" at:index];
    for (NSNumber *child in subviews == NSNotFound ? @[] : [nib items:subviews])
        [view addSubview:AKBuildNibView(nib, child.unsignedIntegerValue, made)];
    return view;
}

@implementation NSViewController { NSView *_view; NSString *_viewNib; BOOL _appeared; }
- (instancetype)init { return [self initWithNibName:nil bundle:nil]; }
- (instancetype)initWithNibName:(NSString *)name bundle:(NSBundle *)bundle {
    if ((self = [super init])) { _nibName = [name copy]; _nibBundle = bundle; }
    return self;
}
- (void)ak_setViewNib:(NSString *)path { _viewNib = [path copy]; }
- (BOOL)isViewLoaded { return _view != nil; }
- (NSArray<NSViewController *> *)childViewControllers { return @[]; }
- (NSView *)view {
    if (!_view) {
        [self loadView];
        if (_view) [self viewDidLoad];
    }
    return _view;
}
- (void)setView:(NSView *)view {
    _view = view;
    // As AppKit's: the controller follows its view in the responder chain.
    NSResponder *after = view.nextResponder == self ? self.nextResponder : view.nextResponder;
    view.nextResponder = self; self.nextResponder = after;
}
// The view the controller's nib describes, with its subviews and the
// controller's outlets to them. Without a nib, or for one this does not read,
// a plain view.
- (void)loadView {
    NSView *view = nil;
    AKNibReader *nib = _viewNib ? [AKNibReader readerWithFile:_viewNib] : nil;
    if (nib) {
        NSUInteger data = [nib firstOfClass:@"NSIBObjectData"], target = NSNotFound;
        NSUInteger connections = data == NSNotFound ? NSNotFound : [nib reference:@"NSConnections" at:data];
        NSArray<NSNumber *> *list = connections == NSNotFound ? @[] : [nib items:connections];
        for (NSNumber *connection in list)
            if ([[nib string:@"NSLabel" at:connection.unsignedIntegerValue] isEqual:@"view"])
                target = [nib reference:@"NSDestination" at:connection.unsignedIntegerValue];
        if (target != NSNotFound) {
            NSMutableDictionary<NSNumber *, id> *made = [NSMutableDictionary new];
            view = AKBuildNibView(nib, target, made);
            if (view.subviews.count) AKSetDesignSize(view, view.frame.size);
            // The file's owner is the nib's root object or a placeholder for it: both mean this controller.
            for (NSNumber *connection in list) {
                NSUInteger index = connection.unsignedIntegerValue;
                NSString *label = [nib string:@"NSLabel" at:index];
                NSUInteger source = [nib reference:@"NSSource" at:index], destination = [nib reference:@"NSDestination" at:index];
                if (!label.length || [label isEqual:@"view"] || source == NSNotFound || destination == NSNotFound) continue;
                BOOL ownerSource = !made[@(source)], ownerDestination = !made[@(destination)];
                if ([[nib classAt:index] isEqual:@"NSNibOutletConnector"] && ownerSource && made[@(destination)]) {
                    SEL setter = NSSelectorFromString([NSString stringWithFormat:@"set%@%@:", [label substringToIndex:1].uppercaseString, [label substringFromIndex:1]]);
                    if ([self respondsToSelector:setter]) ((void (*)(id, SEL, id))objc_msgSend)(self, setter, made[@(destination)]);
                    else @try { [self setValue:made[@(destination)] forKey:label]; } @catch (NSException *exception) { AKLog(@"storyboard outlet %@ not set: %@", label, exception.reason); }
                } else if ([[nib classAt:index] isEqual:@"NSNibControlConnector"] && [made[@(source)] isKindOfClass:NSControl.class]) {
                    NSControl *control = made[@(source)];
                    control.target = ownerDestination ? self : made[@(destination)]; control.action = NSSelectorFromString(label);
                }
            }
            AKLog(@"storyboard view %@ %.0fx%.0f for %@: %lu views", NSStringFromClass(view.class), view.frame.size.width,
                  view.frame.size.height, NSStringFromClass(self.class), (unsigned long)made.count);
        }
    }
    self.view = view ?: [[NSView alloc] initWithFrame:CGRectZero];
}
- (void)viewDidLoad {}
- (void)viewWillAppear {}
- (void)viewDidAppear {}
- (void)viewWillDisappear {}
- (void)viewDidDisappear {}
- (void)viewWillLayout {}
- (void)viewDidLayout {}
- (void)updateViewConstraints {}
- (void)ak_appear {
    if (_appeared) return;
    _appeared = YES;
    (void)self.view;
    [self viewWillAppear];
    [self viewDidAppear];
}
- (void)ak_disappear {
    if (!_appeared) return;
    _appeared = NO;
    [self viewWillDisappear];
    [self viewDidDisappear];
}
@end

#pragma mark - A window's content view controller

static const char contentControllerKey, windowControllerKey;

@implementation NSWindow (AKContentViewController)
- (NSViewController *)contentViewController { return objc_getAssociatedObject(self, &contentControllerKey); }
- (void)setContentViewController:(NSViewController *)controller {
    NSViewController *old = self.contentViewController;
    if (old == controller) return;
    if (self.visible) [old ak_disappear];
    objc_setAssociatedObject(self, &contentControllerKey, controller, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    NSView *view = controller.view;
    self.contentView = view;
    if (controller) {
        // setContentView: put the window after the view; the controller goes between them.
        view.nextResponder = controller; controller.nextResponder = self;
        if (self.visible) [controller ak_appear];
    }
}
- (NSWindowController *)windowController { return objc_getAssociatedObject(self, &windowControllerKey); }
- (void)setWindowController:(NSWindowController *)controller {
    objc_setAssociatedObject(self, &windowControllerKey, controller, OBJC_ASSOCIATION_ASSIGN);
}
- (void)ak_windowShown { [self.contentViewController ak_appear]; }
@end

#pragma mark - NSStoryboard

@implementation NSStoryboard
+ (instancetype)storyboardWithName:(NSString *)name bundle:(NSBundle *)bundle {
    NSString *root = AKBundleRoot(bundle);
    NSString *directory = nil;
    // A macOS bundle keeps resources in Contents/Resources.
    for (NSString *resources in @[@"Contents/Resources", @""]) {
        NSString *candidate = [[[root stringByAppendingPathComponent:resources] stringByAppendingPathComponent:name.lastPathComponent]
            stringByAppendingPathExtension:@"storyboardc"];
        BOOL isDirectory = NO;
        if ([NSFileManager.defaultManager fileExistsAtPath:candidate isDirectory:&isDirectory] && isDirectory) { directory = candidate; break; }
    }
    AKLog(@"storyboard %@: %@", name, directory ? @"found" : @"not in the application's resources");
    if (!directory) return nil;
    NSStoryboard *storyboard = [self new]; storyboard.ak_directory = directory;
    return storyboard;
}
+ (NSStoryboard *)mainStoryboard {
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:[AKBundleRoot(nil) stringByAppendingPathComponent:@"Contents/Info.plist"]];
    NSString *name = info[@"NSMainStoryboardFile"] ?: [NSBundle.mainBundle objectForInfoDictionaryKey:@"NSMainStoryboardFile"];
    return name ? [self storyboardWithName:name bundle:nil] : nil;
}
- (NSDictionary *)ak_info {
    return [NSDictionary dictionaryWithContentsOfFile:[_ak_directory stringByAppendingPathComponent:@"Info.plist"]];
}
- (id)instantiateInitialController {
    NSString *identifier = [self ak_info][@"NSStoryboardDesignatedEntryPointIdentifier"];
    if (!identifier) { AKLog(@"storyboard has no entry scene"); return nil; }
    return [self instantiateControllerWithIdentifier:identifier];
}
- (NSViewController *)ak_viewController:(NSUInteger)index in:(AKNibReader *)nib {
    NSString *name = [nib instanceClassAt:index];
    Class cls = AKNibClass(name);
    if (!cls || ![cls isSubclassOfClass:NSViewController.class]) {
        AKLog(@"storyboard view controller class %@ unavailable", name); return nil;
    }
    NSViewController *controller = [[cls alloc] initWithNibName:nil bundle:nil];
    controller.storyboard = self;
    NSString *viewNib = [nib string:@"NSNibName" at:index];
    if (viewNib) [controller ak_setViewNib:[[_ak_directory stringByAppendingPathComponent:viewNib] stringByAppendingPathExtension:@"nib"]];
    AKLog(@"storyboard view controller %@ (view nib %@)", name, viewNib);
    return controller;
}
- (id)instantiateControllerWithIdentifier:(NSString *)identifier {
    NSDictionary *names = [self ak_info][@"NSViewControllerIdentifiersToNibNames"];
    NSString *file = [names[identifier] isKindOfClass:NSString.class] ? names[identifier] : nil;
    AKNibReader *nib = file ? [AKNibReader readerWithFile:[[_ak_directory stringByAppendingPathComponent:file] stringByAppendingPathExtension:@"nib"]] : nil;
    if (!nib) { AKLog(@"storyboard scene %@ unreadable", identifier); return nil; }
    NSUInteger scene = [nib firstOfClass:@"NSWindowController"];
    if (scene == NSNotFound) {
        // A scene that is a view controller alone.
        for (NSUInteger i = 0; i < nib.objects.count; i++) {
            if (![[nib string:@"NSOriginalClassName" at:i] isEqual:@"NSViewController"] && ![[nib classAt:i] isEqual:@"NSViewController"]) continue;
            return [self ak_viewController:i in:nib];
        }
        AKLog(@"storyboard scene %@: no window controller or view controller in it", identifier);
        return nil;
    }
    NSUInteger template = [nib reference:@"IBWindowTemplate" at:scene];
    NSWindow *window = nil;
    if (template != NSNotFound) {
        NSString *rectText = [nib string:@"NSWindowRect" at:template];
        NSRect rect = rectText.length ? CGRectFromString(rectText) : CGRectMake(0, 0, 960, 540);
        Class windowClass = AKNibClass([nib string:@"NSWindowClass" at:template]);
        if (![windowClass isSubclassOfClass:NSWindow.class]) windowClass = NSWindow.class;
        window = [[windowClass alloc] initWithContentRect:rect styleMask:[nib number:@"NSWindowStyleMask" at:template].unsignedIntegerValue
                                                  backing:2 defer:YES];
        window.title = [nib string:@"NSWindowTitle" at:template] ?: @"";
        NSString *minimum = [nib string:@"NSWindowContentMinSize" at:template];
        if (minimum.length) window.contentMinSize = AKNibSize(minimum);
    }
    NSString *controllerClass = [nib instanceClassAt:scene];
    Class cls = AKNibClass(controllerClass);
    if (![cls isSubclassOfClass:NSWindowController.class]) cls = NSWindowController.class;
    NSWindowController *controller = [[cls alloc] initWithWindow:window];
    window.windowController = controller;
    // The scene's outlets: the window's delegate is its controller.
    NSUInteger data = [nib firstOfClass:@"NSIBObjectData"];
    NSUInteger connections = data == NSNotFound ? NSNotFound : [nib reference:@"NSConnections" at:data];
    for (NSNumber *connection in connections == NSNotFound ? @[] : [nib items:connections]) {
        NSUInteger index = connection.unsignedIntegerValue;
        if ([[nib string:@"NSLabel" at:index] isEqual:@"delegate"] && [nib reference:@"NSSource" at:index] == template &&
            [nib reference:@"NSDestination" at:index] == scene) window.delegate = controller;
    }
    NSUInteger content = [nib reference:@"IBWindowTemplateContentViewController" at:scene];
    NSViewController *contentController = content == NSNotFound ? nil : [self ak_viewController:content in:nib];
    AKLog(@"storyboard scene %@: %@ window '%@' content %@", identifier, NSStringFromClass(controller.class), window.title,
          contentController ? NSStringFromClass(contentController.class) : @"none");
    if (contentController) window.contentViewController = contentController;
    // Scene objects belong to whoever asked; the controller keeps its window.
    return controller;
}
@end
