#import "LCOrbitHost.h"
#import <objc/message.h>

@implementation LCOrbitHost
+ (id)callHostSelector:(NSString *)name {
    SEL sel=NSSelectorFromString(name);
    if(![NSUserDefaults respondsToSelector:sel]) return nil;
    return ((id(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,sel);
}
+ (NSUserDefaults *)hostDefaults {
    id defaults=[self callHostSelector:@"lcUserDefaults"];
    return [defaults isKindOfClass:NSUserDefaults.class]?defaults:NSUserDefaults.standardUserDefaults;
}
+ (NSString *)appGroupPath {
    id path=[self callHostSelector:@"lcAppGroupPath"];
    if([path isKindOfClass:NSString.class] && [path length]) return path;
    if([path isKindOfClass:NSURL.class] && [path path].length) return [path path];
    // Current LiveContainer exposes the app-group container through
    // LCSharedUtils, not necessarily through the older NSUserDefaults shim.
    Class utils=NSClassFromString(@"LCSharedUtils");
    SEL selector=NSSelectorFromString(@"appGroupPath");
    if([utils respondsToSelector:selector]) {
        id value=((id(*)(id,SEL))objc_msgSend)(utils,selector);
        if([value isKindOfClass:NSURL.class]) return [value path];
        if([value isKindOfClass:NSString.class]) return value;
    }
    return nil;
}
+ (NSDictionary *)guestInfo {
    id value=[self callHostSelector:@"guestAppInfo"];
    return [value isKindOfClass:NSDictionary.class]?value:nil;
}
+ (NSString *)guestIdentifier {
    return [self callHostSelector:@"lcGuestAppId"] ?: NSBundle.mainBundle.bundleIdentifier ?: @"unknown";
}
+ (UIWindowScene *)activeScene {
    if(@available(iOS 13.0,*)) {
        for(UIScene *scene in UIApplication.sharedApplication.connectedScenes)
            if([scene isKindOfClass:UIWindowScene.class] &&
               scene.activationState==UISceneActivationStateForegroundActive)
                return (UIWindowScene *)scene;
    }
    return nil;
}
+ (BOOL)isLiveProcess {
    SEL selector=NSSelectorFromString(@"isLiveProcess");
    if([NSUserDefaults respondsToSelector:selector] &&
       ((BOOL(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,selector)) return YES;
    NSString *process=NSProcessInfo.processInfo.processName ?: @"";
    NSString *bundlePath=NSBundle.mainBundle.bundlePath ?: @"";
    return [process containsString:@"LiveProcess"] ||
           [process containsString:@"Multitask"] ||
           [bundlePath hasSuffix:@".appex"] ||
           [bundlePath containsString:@"/LiveProcess/"];
}
+ (BOOL)isSideStore {
    SEL selector=NSSelectorFromString(@"isSideStore");
    return [NSUserDefaults respondsToSelector:selector] &&
           ((BOOL(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,selector);
}
+ (BOOL)isHostUI {
    NSString *bundlePath=NSBundle.mainBundle.bundlePath ?: @"";
    // A real Guest/extension must never be promoted to the host merely because
    // its process can see a framework class from the independent host.
    if([bundlePath containsString:@"/Documents/Applications/"] ||
       [bundlePath hasSuffix:@".appex"]) return NO;

    // Gnoix is an independent host. Its bridge is authoritative and must be
    // checked before LC-only guestAppInfo/isLiveProcess heuristics, which may
    // also be exported by the host compatibility layer.
    NSArray<NSString *> *gnoixClasses=@[
        @"GnoixMultitaskBridge",
        @"GnoixHostUI.GnoixMultitaskBridge",
        @"Gnoix.GnoixMultitaskBridge"
    ];
    for(NSString *name in gnoixClasses) {
        Class bridge=NSClassFromString(name);
        SEL shared=NSSelectorFromString(@"shared");
        if([bridge respondsToSelector:shared] &&
           ((id(*)(id,SEL))objc_msgSend)(bridge,shared)!=nil) return YES;
    }

    // LiveContainer Guest processes are identified by these private selectors.
    if([self guestInfo] || [self isLiveProcess]) return NO;

    // Match LCSwitcher's LiveContainer host-process detection. Some LC builds
    // expose host classes but omit NSUserDefaults convenience selectors.
    NSArray<NSString *> *hostClasses=@[
        @"DecoratedAppSceneViewController",
        @"LiveContainer.DecoratedAppSceneViewController",
        @"LiveContainerSwiftUI.DecoratedAppSceneViewController",
        @"PiPManager",
        @"LiveContainer.PiPManager",
        @"LiveContainerSwiftUI.PiPManager",
        @"LCMultitaskSceneViewController",
        @"LiveContainer.LCMultitaskSceneViewController",
        @"LiveContainerSwiftUI.LCMultitaskSceneViewController"
    ];
    for(NSString *name in hostClasses) if(NSClassFromString(name)) return YES;

    NSBundle *hostBundle=[self callHostSelector:@"lcMainBundle"];
    if([hostBundle isKindOfClass:NSBundle.class] &&
       [hostBundle.bundlePath isEqualToString:NSBundle.mainBundle.bundlePath]) {
        // Preserve the legacy opt-in preference as a diagnostic setting only;
        // injection itself is authoritative once this is the real LC host.
        (void)[[self hostDefaults] boolForKey:@"LCLoadTweaksToSelf"];
        return YES;
    }
    // The class-based path above is the normal LCSwitcher-compatible host route.
    (void)[[self hostDefaults] boolForKey:@"LCLoadTweaksToSelf"];
    return NO;
}
+ (BOOL)isSupportedGuest {
    // A Gnoix host may expose compatibility guest metadata as well; host
    // detection takes precedence so its UI is never initialized as a Guest.
    if([self isHostUI]) return NO;
    if(![self activeScene] || ![self guestInfo] || [self isSideStore] || [self isLiveProcess]) return NO;
    return YES;
}
@end
