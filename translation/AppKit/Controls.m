// AppKit controls on UIKit: labels, text fields, buttons, a combo box, a
// progress bar and a scrolling text view. Each is an NSView of this adapter
// that owns one UIKit view, shown in the window's UIKit view at the place the
// AppKit view has in its window. Enough for a launcher or sign-in window laid
// out in a nib or in code (Path of Exile 2's updater and its login panel);
// cells, bindings, formatters and custom drawing are not provided.
#import "Controls.h"
#import <objc/message.h>
#import <objc/runtime.h>

static void AKOnMain(dispatch_block_t block) {
    if (NSThread.isMainThread) block(); else dispatch_async(dispatch_get_main_queue(), block);
}

UIColor *AKUIColor(id color) {
    if (!color) return nil;
    if ([color isKindOfClass:UIColor.class]) return color;
    if ([color respondsToSelector:@selector(CGColor)]) {
        CGColorRef cg = ((CGColorRef (*)(id, SEL))objc_msgSend)(color, @selector(CGColor));
        if (cg) return [UIColor colorWithCGColor:cg];
    }
    return nil;
}

UIFont *AKUIFont(id font) { return [font isKindOfClass:UIFont.class] ? font : nil; }

// Text for UIKit: an AppKit colour among the attributes becomes UIKit's.
NSAttributedString *AKUIAttributedString(NSAttributedString *string) {
    if (!string.length) return string;
    NSMutableAttributedString *copy = [[NSMutableAttributedString alloc] initWithAttributedString:string];
    [string enumerateAttributesInRange:NSMakeRange(0, string.length) options:0 usingBlock:^(NSDictionary *attributes, NSRange range, BOOL *stop) {
        (void)stop;
        for (NSString *key in attributes) {
            id value = attributes[key];
            if ([value isKindOfClass:UIColor.class] || ![value respondsToSelector:@selector(CGColor)]) continue;
            UIColor *color = AKUIColor(value);
            if (color) [copy addAttribute:key value:color range:range]; else [copy removeAttribute:key range:range];
        }
    }];
    return copy;
}

static const char designSizeKey;
void AKSetDesignSize(NSView *root, NSSize size) {
    // The layout keeps its designed places; only the root follows the window.
    root.autoresizesSubviews = NO;
    objc_setAssociatedObject(root, &designSizeKey, [NSValue valueWithCGSize:size], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

#pragma mark - A view shown by a UIKit view

// Holds a window's UIKit views in the layout's own coordinates; touches
// between them go on to what is under it.
@interface AKDesignContainer : UIView
@end
@implementation AKDesignContainer
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    return hit == self ? nil : hit;
}
@end
static const char designContainerKey;

@implementation AKNativeView { UIView *_native; }
- (UIView *)ak_createNative { return [UIView new]; }
- (UIView *)ak_native {
    if (!_native) { _native = [self ak_createNative]; [self ak_nativeCreated:_native]; }
    return _native;
}
- (UIView *)ak_nativeIfLoaded { return _native; }
- (void)ak_nativeCreated:(UIView *)native { (void)native; }
// A different kind of UIKit view is needed (a label became editable).
- (void)ak_discardNative {
    UIView *old = _native; _native = nil;
    AKOnMain(^{ [old removeFromSuperview]; });
    [self ak_geometryChanged];
}
- (void)ak_place {
    UIView *host = self.ak_inWindow ? self.window.ak_hostView : nil;
    if (!host) { [_native removeFromSuperview]; return; }
    UIView *native = self.ak_native;
    NSView *root = self; while (root.superview) root = root.superview;
    // A layout designed for a fixed window keeps that size: it sits in the
    // middle of a larger window, and in a smaller one (a phone, or a game
    // between touch-control columns) it is drawn smaller, whole.
    NSValue *design = objc_getAssociatedObject(root, &designSizeKey);
    CGSize size = design ? design.CGSizeValue : root.frame.size, room = host.bounds.size;
    AKDesignContainer *container = objc_getAssociatedObject(host, &designContainerKey);
    if (!container) {
        container = [AKDesignContainer new];
        // AppKit windows of games are dark; system colours follow that.
        container.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        objc_setAssociatedObject(host, &designContainerKey, container, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [host addSubview:container];
    }
    CGFloat scale = size.width > 0 && size.height > 0 ? MIN(1, MIN(room.width / size.width, room.height / size.height)) : 1;
    container.transform = CGAffineTransformIdentity;
    container.bounds = CGRectMake(0, 0, size.width, size.height);
    container.center = CGPointMake(floor(room.width / 2), floor(room.height / 2));
    container.transform = CGAffineTransformMakeScale(scale, scale);
    NSPoint origin = self.ak_originInWindow; NSSize own = self.frame.size;
    if (native.superview != container) [container addSubview:native];
    // AppKit's origin is the bottom-left corner, UIKit's the top-left.
    native.frame = CGRectMake(origin.x, size.height - origin.y - own.height, own.width, own.height);
    native.hidden = self.ak_effectivelyHidden;
    native.alpha = self.alphaValue;
}
- (void)ak_geometryChanged {
    [super ak_geometryChanged];
    AKOnMain(^{ [self ak_place]; });
}
- (void)dealloc { UIView *native = _native; if (native) AKOnMain(^{ [native removeFromSuperview]; }); }
@end

#pragma mark - NSControl

@implementation NSControl { NSString *_string; NSAttributedString *_attributed; id _font, _textColor; BOOL _enabled; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { _enabled = YES; _string = @""; }
    return self;
}
- (BOOL)isEnabled { return _enabled; }
- (void)setEnabled:(BOOL)enabled { _enabled = enabled; AKOnMain(^{ [self ak_apply]; }); }
- (NSString *)stringValue { return _string ?: @""; }
- (void)setStringValue:(NSString *)value {
    _string = [value isKindOfClass:NSString.class] ? [value copy] : (value ? [value description] : @""); _attributed = nil;
    AKOnMain(^{ [self ak_apply]; });
}
- (NSAttributedString *)attributedStringValue { return _attributed ?: [[NSAttributedString alloc] initWithString:self.stringValue]; }
- (void)setAttributedStringValue:(NSAttributedString *)value { _attributed = [value copy]; _string = [value.string copy] ?: @""; AKOnMain(^{ [self ak_apply]; }); }
- (id)objectValue { return self.stringValue; }
- (void)setObjectValue:(id)value { self.stringValue = value; }
- (double)doubleValue { return self.stringValue.doubleValue; }
- (void)setDoubleValue:(double)value { self.stringValue = [NSString stringWithFormat:@"%g", value]; }
- (float)floatValue { return self.stringValue.floatValue; }
- (void)setFloatValue:(float)value { self.doubleValue = value; }
- (int)intValue { return self.stringValue.intValue; }
- (void)setIntValue:(int)value { self.stringValue = [NSString stringWithFormat:@"%d", value]; }
- (NSInteger)integerValue { return self.stringValue.integerValue; }
- (void)setIntegerValue:(NSInteger)value { self.stringValue = [NSString stringWithFormat:@"%ld", (long)value]; }
- (id)font { return _font; }
- (void)setFont:(id)font { _font = font; AKOnMain(^{ [self ak_apply]; }); }
- (id)textColor { return _textColor; }
- (void)setTextColor:(id)color { _textColor = color; AKOnMain(^{ [self ak_apply]; }); }
- (id)cell { return self; }
- (NSAttributedString *)ak_attributedOrNil { return _attributed; }
- (void)sizeToFit {
    UIView *native = self.ak_nativeIfLoaded;
    if (!native || !NSThread.isMainThread) return;
    CGSize size = [native sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
    if (size.width > 0 && size.height > 0) [self setFrameSize:CGSizeMake(ceil(size.width), ceil(size.height))];
}
- (void)ak_nativeCreated:(UIView *)native { (void)native; [self ak_apply]; }
// Push the control's values into its UIKit view. Main thread.
- (void)ak_apply {}
// Internal: the UIKit view changed the text.
- (void)ak_setStringSilently:(NSString *)value { _string = [value copy] ?: @""; _attributed = nil; }
- (BOOL)sendAction:(SEL)action to:(id)target {
    if (!action || !target || ![target respondsToSelector:action]) return NO;
    ((void (*)(id, SEL, id))objc_msgSend)(target, action, self);
    return YES;
}
- (void)ak_sendAction { [self sendAction:_action to:_target]; }
- (void)performClick:(id)sender { (void)sender; if (_enabled) [self ak_sendAction]; }
- (void)takeStringValueFrom:(id)sender { if ([sender respondsToSelector:@selector(stringValue)]) self.stringValue = [sender stringValue]; }
@end

#pragma mark - NSTextField

@interface AKTextFieldBridge : NSObject <UITextFieldDelegate>
@property (weak) NSTextField *owner;
@end

@implementation NSTextField { BOOL _editable, _secure; AKTextFieldBridge *_bridge; NSString *_placeholder; id _background; BOOL _drawsBackground; NSInteger _alignment; }
+ (instancetype)labelWithString:(NSString *)string {
    NSTextField *label = [[self alloc] initWithFrame:CGRectZero];
    label.editable = NO; label.stringValue = string ?: @"";
    return label;
}
+ (instancetype)wrappingLabelWithString:(NSString *)string { return [self labelWithString:string]; }
+ (instancetype)labelWithAttributedString:(NSAttributedString *)string {
    NSTextField *label = [self labelWithString:string.string]; label.attributedStringValue = string; return label;
}
+ (instancetype)textFieldWithString:(NSString *)string {
    NSTextField *field = [[self alloc] initWithFrame:CGRectZero]; field.stringValue = string ?: @""; return field;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { _editable = YES; _selectable = YES; _bordered = YES; _bezeled = YES; _alignment = 4; }
    return self;
}
- (BOOL)ak_secure { return NO; }
- (BOOL)isEditable { return _editable; }
- (void)setEditable:(BOOL)editable {
    if (_editable == editable) return;
    _editable = editable;
    if (self.ak_nativeIfLoaded) [self ak_discardNative];
}
- (BOOL)acceptsFirstResponder { return _editable && self.enabled; }
- (BOOL)becomeFirstResponder {
    if (!_editable) return NO;
    AKOnMain(^{ [self.ak_native becomeFirstResponder]; });
    return YES;
}
- (BOOL)resignFirstResponder { AKOnMain(^{ [self.ak_nativeIfLoaded resignFirstResponder]; }); return YES; }
- (void)selectText:(id)sender { (void)sender; [self becomeFirstResponder]; }
- (id)currentEditor { return nil; }
- (NSString *)placeholderString { return _placeholder; }
- (void)setPlaceholderString:(NSString *)placeholder { _placeholder = [placeholder copy]; AKOnMain(^{ [self ak_apply]; }); }
- (void)setPlaceholderAttributedString:(NSAttributedString *)placeholder { self.placeholderString = placeholder.string; }
- (id)backgroundColor { return _background; }
- (void)setBackgroundColor:(id)color { _background = color; AKOnMain(^{ [self ak_apply]; }); }
- (BOOL)drawsBackground { return _drawsBackground; }
- (void)setDrawsBackground:(BOOL)draws { _drawsBackground = draws; AKOnMain(^{ [self ak_apply]; }); }
- (NSInteger)alignment { return _alignment; }
- (void)setAlignment:(NSInteger)alignment { _alignment = alignment; AKOnMain(^{ [self ak_apply]; }); }
- (UIView *)ak_createNative {
    if (!_editable) {
        UILabel *label = [UILabel new];
        label.opaque = NO; label.backgroundColor = UIColor.clearColor;
        label.numberOfLines = 0; label.adjustsFontSizeToFitWidth = YES; label.minimumScaleFactor = 0.6;
        return label;
    }
    UITextField *field = [UITextField new];
    field.borderStyle = UITextBorderStyleRoundedRect;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.spellCheckingType = UITextSpellCheckingTypeNo;
    field.secureTextEntry = self.ak_secure;
    if (!self.ak_secure) field.keyboardType = UIKeyboardTypeEmailAddress;
    field.returnKeyType = UIReturnKeyDone;
    _bridge = [AKTextFieldBridge new]; _bridge.owner = self;
    field.delegate = _bridge;
    [field addTarget:_bridge action:@selector(changed:) forControlEvents:UIControlEventEditingChanged];
    return field;
}
static NSTextAlignment AKAlignment(NSInteger alignment) {
    // NSTextAlignment on macOS: 0 left, 1 right (2 before 10.11 layouts), 2 center, 3 justified, 4 natural.
    switch (alignment) { case 1: return NSTextAlignmentRight; case 2: return NSTextAlignmentCenter; case 3: return NSTextAlignmentJustified; case 0: return NSTextAlignmentLeft; default: return NSTextAlignmentNatural; }
}
- (void)ak_apply {
    UIView *native = self.ak_nativeIfLoaded;
    if (!native) return;
    UIFont *font = AKUIFont(self.font) ?: [UIFont systemFontOfSize:13];
    UIColor *color = AKUIColor(self.textColor);
    if ([native isKindOfClass:UILabel.class]) {
        UILabel *label = (UILabel *)native;
        label.font = font; label.textColor = color ?: UIColor.labelColor; label.textAlignment = AKAlignment(_alignment);
        NSAttributedString *attributed = self.ak_attributedOrNil;
        if (attributed) label.attributedText = AKUIAttributedString(attributed); else label.text = self.stringValue;
        // Not opaque: an opaque view without a background keeps what it drew before.
        label.opaque = NO;
        label.backgroundColor = (_drawsBackground ? AKUIColor(_background) : nil) ?: UIColor.clearColor;
        label.enabled = YES;
    } else if ([native isKindOfClass:UITextField.class]) {
        UITextField *field = (UITextField *)native;
        field.font = font; if (color) field.textColor = color;
        if (![field.text isEqual:self.stringValue]) field.text = self.stringValue;
        field.placeholder = _placeholder; field.enabled = self.enabled; field.textAlignment = AKAlignment(_alignment);
    }
}
- (void)ak_textChanged:(NSString *)text {
    [self ak_setStringSilently:text];
    NSNotification *note = [NSNotification notificationWithName:@"NSControlTextDidChangeNotification" object:self];
    id delegate = _delegate;
    if ([delegate respondsToSelector:@selector(controlTextDidChange:)]) ((void (*)(id, SEL, id))objc_msgSend)(delegate, @selector(controlTextDidChange:), note);
    [NSNotificationCenter.defaultCenter postNotification:note];
}
- (void)ak_editingEnded:(BOOL)byReturn {
    NSNotification *note = [NSNotification notificationWithName:@"NSControlTextDidEndEditingNotification" object:self
        userInfo:@{@"NSTextMovement": @(byReturn ? 0x10 : 0)}];
    id delegate = _delegate;
    if ([delegate respondsToSelector:@selector(controlTextDidEndEditing:)]) ((void (*)(id, SEL, id))objc_msgSend)(delegate, @selector(controlTextDidEndEditing:), note);
    [NSNotificationCenter.defaultCenter postNotification:note];
    if (byReturn) [self ak_sendAction];
}
@end

@implementation AKTextFieldBridge { BOOL _returned; }
- (void)changed:(UITextField *)field { [_owner ak_textChanged:field.text ?: @""]; }
- (BOOL)textFieldShouldReturn:(UITextField *)field { _returned = YES; [field resignFirstResponder]; return NO; }
- (void)textFieldDidBeginEditing:(UITextField *)field {
    (void)field; _returned = NO;
    NSTextField *owner = _owner; id delegate = owner.delegate;
    NSNotification *note = [NSNotification notificationWithName:@"NSControlTextDidBeginEditingNotification" object:owner];
    if ([delegate respondsToSelector:@selector(controlTextDidBeginEditing:)]) ((void (*)(id, SEL, id))objc_msgSend)(delegate, @selector(controlTextDidBeginEditing:), note);
}
- (void)textFieldDidEndEditing:(UITextField *)field { [_owner ak_textChanged:field.text ?: @""]; [_owner ak_editingEnded:_returned]; _returned = NO; }
@end

@implementation NSSecureTextField
- (BOOL)ak_secure { return YES; }
@end

#pragma mark - NSButton

@implementation NSButton { NSString *_title; NSAttributedString *_attributedTitle; NSInteger _state; BOOL _checkbox; }
+ (instancetype)buttonWithTitle:(NSString *)title target:(id)target action:(SEL)action {
    NSButton *button = [[self alloc] initWithFrame:CGRectZero];
    button.title = title; button.target = target; button.action = action;
    return button;
}
+ (instancetype)checkboxWithTitle:(NSString *)title target:(id)target action:(SEL)action {
    NSButton *button = [self buttonWithTitle:title target:target action:action];
    [button setButtonType:3];
    return button;
}
+ (instancetype)radioButtonWithTitle:(NSString *)title target:(id)target action:(SEL)action {
    return [self checkboxWithTitle:title target:target action:action];
}
- (NSString *)title { return _title ?: @""; }
- (void)setTitle:(NSString *)title { _title = [title copy]; _attributedTitle = nil; AKOnMain(^{ [self ak_apply]; }); }
- (NSAttributedString *)attributedTitle { return _attributedTitle ?: [[NSAttributedString alloc] initWithString:self.title]; }
- (void)setAttributedTitle:(NSAttributedString *)title { _attributedTitle = [title copy]; _title = [title.string copy]; AKOnMain(^{ [self ak_apply]; }); }
- (NSString *)stringValue { return self.title; }
- (void)setStringValue:(NSString *)value { self.title = value; }
- (NSInteger)state { return _state; }
- (void)setState:(NSInteger)state { _state = state; AKOnMain(^{ [self ak_apply]; }); }
- (int)intValue { return (int)_state; }
- (void)setIntValue:(int)value { self.state = value; }
// NSButtonTypeSwitch (3) and NSButtonTypeRadio (4) keep a state.
- (void)setButtonType:(NSInteger)type { _checkbox = type == 3 || type == 4 || type == 1 || type == 6; AKOnMain(^{ [self ak_apply]; }); }
- (void)setBezelStyle:(NSInteger)style { (void)style; }
- (void)setKeyEquivalent:(NSString *)key { (void)key; }
- (void)setImage:(id)image { (void)image; }
- (UIView *)ak_createNative {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    [button addTarget:self action:@selector(ak_tapped) forControlEvents:UIControlEventTouchUpInside];
    return button;
}
- (void)ak_tapped {
    if (!self.enabled) return;
    if (_checkbox) { _state = !_state; [self ak_apply]; }
    [self ak_sendAction];
}
- (void)performClick:(id)sender { (void)sender; AKOnMain(^{ [self ak_tapped]; }); }
- (void)ak_apply {
    UIButton *button = (UIButton *)self.ak_nativeIfLoaded;
    if (!button) return;
    UIButtonConfiguration *configuration = _checkbox ? [UIButtonConfiguration plainButtonConfiguration] : [UIButtonConfiguration filledButtonConfiguration];
    NSAttributedString *text = _attributedTitle ? AKUIAttributedString(_attributedTitle) : [[NSAttributedString alloc] initWithString:self.title];
    configuration.attributedTitle = text;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(2, 6, 2, 6);
    if (_checkbox) {
        configuration.image = [UIImage systemImageNamed:_state ? @"checkmark.square.fill" : @"square"];
        configuration.imagePadding = 6;
        button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeading;
    }
    button.configuration = configuration;
    button.enabled = self.enabled;
}
- (void)sizeToFit { [super sizeToFit]; }
@end

#pragma mark - NSComboBox

@implementation NSComboBox { NSMutableArray *_items; NSInteger _selected; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { _items = [NSMutableArray new]; _selected = -1; }
    return self;
}
- (BOOL)isEditable { return NO; }
- (NSInteger)numberOfItems { return (NSInteger)_items.count; }
- (NSArray *)objectValues { return [_items copy]; }
- (void)addItemWithObjectValue:(id)value { if (value) { [_items addObject:value]; AKOnMain(^{ [self ak_apply]; }); } }
- (void)addItemsWithObjectValues:(NSArray *)values { [_items addObjectsFromArray:values ?: @[]]; AKOnMain(^{ [self ak_apply]; }); }
- (void)insertItemWithObjectValue:(id)value atIndex:(NSInteger)index {
    if (value && index >= 0 && index <= (NSInteger)_items.count) { [_items insertObject:value atIndex:(NSUInteger)index]; AKOnMain(^{ [self ak_apply]; }); }
}
- (void)removeAllItems { [_items removeAllObjects]; _selected = -1; AKOnMain(^{ [self ak_apply]; }); }
- (void)removeItemAtIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)_items.count) return;
    [_items removeObjectAtIndex:(NSUInteger)index];
    if (_selected == index) _selected = -1; else if (_selected > index) _selected--;
    AKOnMain(^{ [self ak_apply]; });
}
- (NSInteger)indexOfSelectedItem { return _selected; }
- (id)itemObjectValueAtIndex:(NSInteger)index { return index >= 0 && index < (NSInteger)_items.count ? _items[(NSUInteger)index] : nil; }
- (id)objectValueOfSelectedItem { return [self itemObjectValueAtIndex:_selected]; }
- (NSInteger)indexOfItemWithObjectValue:(id)value { NSUInteger index = [_items indexOfObject:value]; return index == NSNotFound ? -1 : (NSInteger)index; }
- (void)ak_select:(NSInteger)index notify:(BOOL)notify {
    if (index < -1 || index >= (NSInteger)_items.count) return;
    _selected = index;
    [self ak_setStringSilently:index < 0 ? @"" : [_items[(NSUInteger)index] description]];
    AKOnMain(^{ [self ak_apply]; });
    if (!notify) return;
    NSNotification *note = [NSNotification notificationWithName:@"NSComboBoxSelectionDidChangeNotification" object:self];
    id delegate = self.delegate;
    if ([delegate respondsToSelector:@selector(comboBoxSelectionDidChange:)]) ((void (*)(id, SEL, id))objc_msgSend)(delegate, @selector(comboBoxSelectionDidChange:), note);
    [NSNotificationCenter.defaultCenter postNotification:note];
    [self ak_sendAction];
}
// As AppKit's: selecting in code tells the delegate too.
- (void)selectItemAtIndex:(NSInteger)index { [self ak_select:index notify:YES]; }
- (void)selectItemWithObjectValue:(id)value { [self ak_select:[self indexOfItemWithObjectValue:value] notify:YES]; }
- (void)deselectItemAtIndex:(NSInteger)index { if (index == _selected) [self ak_select:-1 notify:NO]; }
- (void)setStringValue:(NSString *)value {
    NSInteger index = value ? [self indexOfItemWithObjectValue:value] : -1;
    _selected = index;
    [super setStringValue:value];
}
- (void)reloadData { AKOnMain(^{ [self ak_apply]; }); }
- (void)noteNumberOfItemsChanged { AKOnMain(^{ [self ak_apply]; }); }
- (UIView *)ak_createNative {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.showsMenuAsPrimaryAction = YES;
    return button;
}
- (void)ak_apply {
    UIButton *button = (UIButton *)self.ak_nativeIfLoaded;
    if (![button isKindOfClass:UIButton.class]) return;
    UIButtonConfiguration *configuration = [UIButtonConfiguration grayButtonConfiguration];
    configuration.title = self.stringValue.length ? self.stringValue : @" ";
    configuration.image = [UIImage systemImageNamed:@"chevron.up.chevron.down"];
    configuration.imagePlacement = NSDirectionalRectEdgeTrailing; configuration.imagePadding = 6;
    configuration.contentInsets = NSDirectionalEdgeInsetsMake(2, 8, 2, 8);
    configuration.preferredSymbolConfigurationForImage = [UIImageSymbolConfiguration configurationWithScale:UIImageSymbolScaleSmall];
    button.configuration = configuration;
    button.enabled = self.enabled;
    NSMutableArray<UIMenuElement *> *actions = [NSMutableArray new];
    __weak NSComboBox *weak = self;
    for (NSUInteger i = 0; i < _items.count; i++) {
        UIAction *action = [UIAction actionWithTitle:[_items[i] description] image:nil identifier:nil handler:^(UIAction *chosen) {
            (void)chosen; [weak ak_select:(NSInteger)i notify:YES];
        }];
        action.state = (NSInteger)i == _selected ? UIMenuElementStateOn : UIMenuElementStateOff;
        [actions addObject:action];
    }
    button.menu = [UIMenu menuWithChildren:actions];
}
@end

#pragma mark - NSProgressIndicator

@implementation NSProgressIndicator { double _value, _min, _max; BOOL _indeterminate; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { _max = 100; }
    return self;
}
- (double)doubleValue { return _value; }
- (void)setDoubleValue:(double)value { _value = value; AKOnMain(^{ [self ak_apply]; }); }
- (double)minValue { return _min; }
- (void)setMinValue:(double)value { _min = value; AKOnMain(^{ [self ak_apply]; }); }
- (double)maxValue { return _max; }
- (void)setMaxValue:(double)value { _max = value; AKOnMain(^{ [self ak_apply]; }); }
- (void)incrementBy:(double)delta { self.doubleValue = _value + delta; }
- (BOOL)isIndeterminate { return _indeterminate; }
- (void)setIndeterminate:(BOOL)flag { _indeterminate = flag; AKOnMain(^{ [self ak_apply]; }); }
- (void)startAnimation:(id)sender { (void)sender; }
- (void)stopAnimation:(id)sender { (void)sender; }
- (void)setStyle:(NSInteger)style { (void)style; }
- (void)setUsesThreadedAnimation:(BOOL)flag { (void)flag; }
- (void)setDisplayedWhenStopped:(BOOL)flag { (void)flag; }
- (void)setControlSize:(NSInteger)size { (void)size; }
- (void)sizeToFit {}
- (UIView *)ak_createNative { return [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault]; }
- (void)ak_nativeCreated:(UIView *)native { (void)native; [self ak_apply]; }
- (void)ak_apply {
    UIProgressView *bar = (UIProgressView *)self.ak_nativeIfLoaded;
    if (!bar) return;
    double span = _max - _min;
    bar.progress = _indeterminate || span <= 0 ? 0 : (float)MAX(0, MIN(1, (_value - _min) / span));
}
- (void)ak_place {
    [super ak_place];
    // A UIProgressView has its own height: keep it in the middle of the control's frame.
    UIView *bar = self.ak_nativeIfLoaded;
    if (bar.superview) { CGRect frame = bar.frame; CGFloat height = 6; frame.origin.y += (frame.size.height - height) / 2; frame.size.height = height; bar.frame = frame; }
}
@end

#pragma mark - NSScrollView and NSTextView

@implementation NSClipView
@end
@implementation NSScroller
@end

@implementation NSScrollView
- (NSRect)documentVisibleRect { return (NSRect){CGPointZero, self.frame.size}; }
- (NSClipView *)contentView { return _contentView; }
- (void)setDocumentView:(NSView *)view {
    [_documentView removeFromSuperview];
    _documentView = view;
    if (view) { view.frame = (NSRect){CGPointZero, self.frame.size}; view.autoresizingMask = 2 | 16; [self addSubview:view]; }
}
- (NSSize)contentSize { return self.frame.size; }
- (void)setHasVerticalScroller:(BOOL)flag { (void)flag; }
- (void)setHasHorizontalScroller:(BOOL)flag { (void)flag; }
- (void)setBorderType:(NSInteger)type { (void)type; }
- (void)setDrawsBackground:(BOOL)flag { (void)flag; }
- (void)reflectScrolledClipView:(id)view { (void)view; }
@end

@implementation NSTextView { NSMutableAttributedString *_storage; BOOL _syncPending; id _textColor, _font, _background; BOOL _editable; }
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) { _storage = [NSMutableAttributedString new]; }
    return self;
}
- (UIView *)ak_createNative {
    UITextView *view = [UITextView new];
    view.editable = NO; view.selectable = YES; view.alwaysBounceVertical = YES;
    view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    view.textColor = UIColor.whiteColor; view.font = [UIFont systemFontOfSize:13];
    view.textContainerInset = UIEdgeInsetsMake(8, 8, 8, 8);
    view.layer.cornerRadius = 6;
    return view;
}
- (void)ak_nativeCreated:(UIView *)native { (void)native; [self ak_sync]; }
// The storage the application edits is its own; UIKit gets a copy after each change.
- (NSMutableAttributedString *)textStorage { [self ak_scheduleSync]; return _storage; }
- (NSString *)string { return _storage.string; }
- (void)setString:(NSString *)string {
    [_storage setAttributedString:[[NSAttributedString alloc] initWithString:string ?: @""]];
    [self ak_scheduleSync];
}
- (NSAttributedString *)attributedString { return _storage; }
- (void)insertText:(id)text {
    if ([text isKindOfClass:NSAttributedString.class]) [_storage appendAttributedString:text];
    else if ([text isKindOfClass:NSString.class]) [_storage appendAttributedString:[[NSAttributedString alloc] initWithString:text]];
    [self ak_scheduleSync];
}
- (void)didChangeText { [self ak_scheduleSync]; }
- (void)ak_scheduleSync {
    if (_syncPending) return;
    _syncPending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ self->_syncPending = NO; [self ak_sync]; });
}
- (void)ak_sync {
    UITextView *view = (UITextView *)self.ak_nativeIfLoaded;
    if (!view) return;
    NSMutableAttributedString *shown = [[NSMutableAttributedString alloc] initWithAttributedString:AKUIAttributedString(_storage) ?: _storage];
    // Runs without a colour or font of their own take the view's.
    UIColor *color = AKUIColor(_textColor) ?: UIColor.whiteColor;
    UIFont *font = AKUIFont(_font) ?: [UIFont systemFontOfSize:13];
    [shown enumerateAttributesInRange:NSMakeRange(0, shown.length) options:0 usingBlock:^(NSDictionary *attributes, NSRange range, BOOL *stop) {
        (void)stop;
        if (!attributes[NSForegroundColorAttributeName]) [shown addAttribute:NSForegroundColorAttributeName value:color range:range];
        if (!attributes[NSFontAttributeName]) [shown addAttribute:NSFontAttributeName value:font range:range];
    }];
    view.attributedText = shown;
    if (_background) view.backgroundColor = AKUIColor(_background);
}
- (void)scrollRangeToVisible:(NSRange)range {
    dispatch_async(dispatch_get_main_queue(), ^{
        UITextView *view = (UITextView *)self.ak_nativeIfLoaded;
        if (!view) return;
        NSUInteger length = view.textStorage.length;
        if (range.location <= length) [view scrollRangeToVisible:NSMakeRange(MIN(range.location, length), MIN(range.length, length - MIN(range.location, length)))];
    });
}
- (id)textColor { return _textColor; }
- (void)setTextColor:(id)color { _textColor = color; [self ak_scheduleSync]; }
- (id)font { return _font; }
- (void)setFont:(id)font { _font = font; [self ak_scheduleSync]; }
- (id)backgroundColor { return _background; }
- (void)setBackgroundColor:(id)color { _background = color; [self ak_scheduleSync]; }
- (BOOL)isEditable { return _editable; }
- (void)setEditable:(BOOL)editable { _editable = editable; }
- (void)setSelectable:(BOOL)flag { (void)flag; }
- (void)setDrawsBackground:(BOOL)flag { (void)flag; }
- (void)setLinkTextAttributes:(NSDictionary *)attributes { (void)attributes; }
- (void)setTextContainerInset:(NSSize)inset { (void)inset; }
- (NSRange)selectedRange { return NSMakeRange(_storage.length, 0); }
- (void)setSelectedRange:(NSRange)range { (void)range; }
@end

#pragma mark - Fonts and rich text

@interface NSFontManager : NSObject
+ (NSFontManager *)sharedFontManager;
- (id)convertFont:(id)font toSize:(CGFloat)size;
@end
@implementation NSFontManager
+ (NSFontManager *)sharedFontManager { static NSFontManager *shared; static dispatch_once_t once; dispatch_once(&once, ^{ shared = [self new]; }); return shared; }
- (id)convertFont:(id)font toSize:(CGFloat)size { return [font isKindOfClass:UIFont.class] ? [(UIFont *)font fontWithSize:size] : font; }
- (id)convertFont:(id)font toHaveTrait:(NSUInteger)trait {
    if (![font isKindOfClass:UIFont.class]) return font;
    UIFontDescriptorSymbolicTraits traits = ((UIFont *)font).fontDescriptor.symbolicTraits;
    if (trait & 2) traits |= UIFontDescriptorTraitBold;     // NSBoldFontMask
    if (trait & 1) traits |= UIFontDescriptorTraitItalic;   // NSItalicFontMask
    UIFontDescriptor *descriptor = [((UIFont *)font).fontDescriptor fontDescriptorWithSymbolicTraits:traits];
    return descriptor ? [UIFont fontWithDescriptor:descriptor size:((UIFont *)font).pointSize] : font;
}
- (id)convertFont:(id)font toNotHaveTrait:(NSUInteger)trait { (void)trait; return font; }
@end

// AppKit's reading of RTF data; UIKit has it under another name.
@interface NSAttributedString (AKAppKitRTF)
- (instancetype)initWithRTF:(NSData *)data documentAttributes:(NSDictionary * __autoreleasing *)attributes;
@end
@implementation NSAttributedString (AKAppKitRTF)
- (instancetype)initWithRTF:(NSData *)data documentAttributes:(NSDictionary * __autoreleasing *)attributes {
    if (!data) return nil;
    return [self initWithData:data options:@{NSDocumentTypeDocumentAttribute: NSRTFTextDocumentType} documentAttributes:attributes error:NULL];
}
@end
