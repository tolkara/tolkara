// CAMetalLayer and screen properties that only macOS has.
#import <QuartzCore/CAMetalLayer.h>

// On macOS a layer can present without waiting for the display; on iPadOS
// presentation always follows the display, so the property reads as on.
@interface CAMetalLayer (AKDisplaySync)
@property BOOL displaySyncEnabled;
@end
@implementation CAMetalLayer (AKDisplaySync)
- (BOOL)displaySyncEnabled { return YES; }
- (void)setDisplaySyncEnabled:(BOOL)enabled { (void)enabled; }
@end
