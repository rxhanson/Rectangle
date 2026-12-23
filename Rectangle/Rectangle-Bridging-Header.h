//
//  Use this file to import your target's public headers that you would like to expose to Swift.
//

#import <AppKit/AppKit.h>

AXError _AXUIElementGetWindow(AXUIElementRef element, uint32_t *identifier);
bool RectangleCanSwitchDesktops(void);
bool RectangleSendWindowToDesktop(CGWindowID window, uint64_t desktop);
bool RectangleSwitchDesktop(NSString *display, uint64_t source, uint64_t target);
