#import "../Rectangle-Bridging-Header.h"

// SkyLight's operation classes aren't in the public SDK. Check every selector
// before moving the window so an unsupported system doesn't strand it.
@protocol RectangleDesktopOperation
- (instancetype)initWithWindows:(NSArray<NSNumber *> *)windows spaceID:(uint64_t)spaceID;
- (instancetype)initWithSpaces:(NSArray<NSNumber *> *)spaces;
- (instancetype)initWithDisplayIdentifier:(NSString *)display spaceID:(uint64_t)spaceID;
- (void)performWithWMBridgeDelegate;
@end

static Class operationClass(NSString *name, SEL initializer) {
    Class cls = NSClassFromString(name);
    return [cls instancesRespondToSelector:initializer] &&
           [cls instancesRespondToSelector:@selector(performWithWMBridgeDelegate)] ? cls : Nil;
}

bool RectangleCanSwitchDesktops(void) {
    return operationClass(@"SLSBridgedShowSpacesOperation", @selector(initWithSpaces:)) &&
           operationClass(@"SLSBridgedManagedDisplaySetCurrentSpaceOperation", @selector(initWithDisplayIdentifier:spaceID:)) &&
           operationClass(@"SLSBridgedHideSpacesOperation", @selector(initWithSpaces:));
}

bool RectangleSendWindowToDesktop(CGWindowID window, uint64_t desktop) {
    Class operation = operationClass(@"SLSBridgedMoveWindowsToManagedSpaceOperation", @selector(initWithWindows:spaceID:));
    if (!operation) return false;
    @try {
        id<RectangleDesktopOperation> move = [(id<RectangleDesktopOperation>)[operation alloc]
            initWithWindows:@[@(window)] spaceID:desktop];
        [move performWithWMBridgeDelegate];
        return move != nil;
    } @catch (NSException *exception) {
        return false;
    }
}

bool RectangleSwitchDesktop(NSString *display, uint64_t source, uint64_t target) {
    // Changing just the current ID can leave both desktops visible. Show the
    // destination first, then retire only this display's previous desktop.
    @try {
        id<RectangleDesktopOperation> show = [(id<RectangleDesktopOperation>)
            [NSClassFromString(@"SLSBridgedShowSpacesOperation") alloc] initWithSpaces:@[@(target)]];
        id<RectangleDesktopOperation> select = [(id<RectangleDesktopOperation>)
            [NSClassFromString(@"SLSBridgedManagedDisplaySetCurrentSpaceOperation") alloc]
                initWithDisplayIdentifier:display spaceID:target];
        id<RectangleDesktopOperation> hide = [(id<RectangleDesktopOperation>)
            [NSClassFromString(@"SLSBridgedHideSpacesOperation") alloc] initWithSpaces:@[@(source)]];
        if (!show || !select || !hide) return false;
        [show performWithWMBridgeDelegate];
        [select performWithWMBridgeDelegate];
        [hide performWithWMBridgeDelegate];
        return true;
    } @catch (NSException *exception) {
        return false;
    }
}
