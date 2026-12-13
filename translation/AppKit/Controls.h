// AppKit controls backed by UIKit views (Controls.m). Shim-internal header.
#import "AppKit.h"

// An AppKit colour or font as UIKit's, nil if it is neither.
UIColor *AKUIColor(id color);
UIFont *AKUIFont(id font);
NSAttributedString *AKUIAttributedString(NSAttributedString *string);
// The size a nib laid a root view out for: its controls keep that layout,
// centred, when the window gives the view more room.
void AKSetDesignSize(NSView *root, NSSize size);

@interface AKNativeView : NSView
// The UIKit view; created on first use. Main thread.
- (UIView *)ak_createNative;
- (UIView *)ak_native;
- (UIView *)ak_nativeIfLoaded;
- (void)ak_nativeCreated:(UIView *)native;
- (void)ak_discardNative;
- (void)ak_place;
@end

@interface NSControl : AKNativeView
@property (weak) id target;
@property SEL action;
@property NSInteger tag;
@property (nonatomic, getter=isEnabled) BOOL enabled;
@property (nonatomic, copy) NSString *stringValue;
@property (nonatomic, copy) NSAttributedString *attributedStringValue;
@property (nonatomic, strong) id objectValue, font, textColor;
@property (nonatomic) double doubleValue;
@property (nonatomic) float floatValue;
@property (nonatomic) int intValue;
@property (nonatomic) NSInteger integerValue;
@property (nonatomic) NSInteger controlSize, lineBreakMode;
@property (nonatomic) BOOL usesSingleLineMode, continuous, refusesFirstResponder, allowsExpansionToolTips;
- (BOOL)sendAction:(SEL)action to:(id)target;
- (void)performClick:(id)sender;
- (void)sizeToFit;
- (void)ak_apply;
- (void)ak_sendAction;
- (void)ak_setStringSilently:(NSString *)value;
- (NSAttributedString *)ak_attributedOrNil;
@end

@interface NSTextField : NSControl
+ (instancetype)labelWithString:(NSString *)string;
@property (nonatomic, getter=isEditable) BOOL editable;
@property (nonatomic, getter=isSelectable) BOOL selectable;
@property (nonatomic, getter=isBordered) BOOL bordered;
@property (nonatomic, getter=isBezeled) BOOL bezeled;
@property (nonatomic) BOOL drawsBackground;
@property (nonatomic) NSInteger alignment, maximumNumberOfLines, bezelStyle;
@property (nonatomic, strong) id backgroundColor;
@property (nonatomic, copy) NSString *placeholderString;
@property (weak) id delegate;
- (void)ak_textChanged:(NSString *)text;
- (void)ak_editingEnded:(BOOL)byReturn;
@end
@interface NSSecureTextField : NSTextField
@end

@interface NSButton : NSControl
+ (instancetype)buttonWithTitle:(NSString *)title target:(id)target action:(SEL)action;
+ (instancetype)checkboxWithTitle:(NSString *)title target:(id)target action:(SEL)action;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSAttributedString *attributedTitle;
@property (nonatomic) NSInteger state;
- (void)setButtonType:(NSInteger)type;
@end

@interface NSComboBox : NSTextField
@property (readonly) NSInteger numberOfItems, indexOfSelectedItem;
- (void)addItemWithObjectValue:(id)value;
- (void)removeAllItems;
- (void)selectItemAtIndex:(NSInteger)index;
@end

@interface NSProgressIndicator : AKNativeView
@property (nonatomic) double doubleValue, minValue, maxValue;
@property (nonatomic, getter=isIndeterminate) BOOL indeterminate;
@end

@interface NSClipView : NSView
@property (nonatomic, strong) NSView *documentView;
@end
@interface NSScroller : NSView
@end
@interface NSScrollView : NSView
@property (nonatomic, strong) NSClipView *contentView;
@property (nonatomic, strong) NSView *documentView;
@property (nonatomic, readonly) NSRect documentVisibleRect;
@end
@interface NSTextView : AKNativeView
@property (nonatomic, readonly) NSMutableAttributedString *textStorage;
@property (nonatomic, copy) NSString *string;
@property (nonatomic, strong) id textColor, font, backgroundColor;
@property (nonatomic, getter=isEditable) BOOL editable;
- (void)scrollRangeToVisible:(NSRange)range;
- (void)didChangeText;
@end
