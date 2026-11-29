#import "LCOrbitHost.h"
#import <objc/message.h>

/// Resolve LCSwitcher only when its dylib is present in this process.
/// Do not call setupIfNeeded here: that method installs the upstream bead/sidebar UI.
static NSString *LCOrbitSwitcherHostBundleIdentifier(void) {
    Class switcher=NSClassFromString(@"LCSwitcher");
    SEL selector=NSSelectorFromString(@"hostBundleIdentifier");
    if(!switcher || ![switcher respondsToSelector:selector]) return nil;
    id value=((id(*)(id,SEL))objc_msgSend)(switcher,selector);
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

static BOOL LCOrbitIsLCSwitcherHostProcess(void) {
    Class switcher=NSClassFromString(@"LCSwitcher");
    SEL guestSelector=NSSelectorFromString(@"isContainerGuestRunning");
    if(!switcher || ![switcher respondsToSelector:guestSelector]) return NO;

    // Upstream returns NO for both the host AND .appex extension processes.
    // Therefore this API alone is not a host/guest discriminator.
    if(((BOOL(*)(id,SEL))objc_msgSend)(switcher,guestSelector)) return NO;
    if([NSUserDefaults respondsToSelector:NSSelectorFromString(@"guestAppInfo")] &&
       ((id(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,
           NSSelectorFromString(@"guestAppInfo"))) return NO;

    NSString *hostID=LCOrbitSwitcherHostBundleIdentifier();
    if(!hostID.length) return NO;

    // Gnoix loads its host UI through LiveProcess.appex. In that process,
    // NSBundle.mainBundle identifies the extension, while lcMainBundle is
    // the actual Gnoix/LiveContainer host application.
    SEL mainBundleSelector=NSSelectorFromString(@"lcMainBundle");
    id lcMainBundle=[NSUserDefaults respondsToSelector:mainBundleSelector]?
        ((id(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,mainBundleSelector):nil;
    NSString *lcMainID=[lcMainBundle isKindOfClass:NSBundle.class]?
        [lcMainBundle bundleIdentifier]:nil;
    if(lcMainID.length && [hostID isEqualToString:lcMainID]) return YES;

    // Classic host process fallback (not an extension).
    NSString *bundlePath=NSBundle.mainBundle.bundlePath ?: @"";
    NSString *processID=NSBundle.mainBundle.bundleIdentifier;
    return ![bundlePath hasSuffix:@".appex"] &&
        hostID.length && processID.length && [hostID isEqualToString:processID];
}

@implementation LCOrbitHost
+ (BOOL)isLCSwitcherHostProcess { return LCOrbitIsLCSwitcherHostProcess(); }
+ (id)callHostSelector:(NSString *)name {
    SEL sel=NSSelectorFromString(name);
    if(![NSUserDefaults respondsToSelector:sel]) return nil;
    return ((id(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,sel);
}
+ (NSUserDefaults *)hostDefaults {
    id defaults=[self callHostSelector:@"lcUserDefaults"];
    return [defaults isKindOfClass:NSUserDefaults.class]?defaults:NSUserDefaults.standardUserDefaults;
}
+ (NSString *)appGroupPath { return [self callHostSelector:@"lcAppGroupPath"]; }
+ (NSDictionary *)guestInfo { return [self callHostSelector:@"guestAppInfo"]; }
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
+ (BOOL)isHostUI {
    // Verified LCSwitcher host identity takes precedence for Gnoix host UI in LiveProcess.appex.
    if(LCOrbitIsLCSwitcherHostProcess()) return YES;
    // A Guest has guestAppInfo even when its bundle lives in the shared App Group.
    if([self guestInfo]) return NO;
    NSBundle *hostBundle=[self callHostSelector:@"lcMainBundle"];
    if([hostBundle isKindOfClass:NSBundle.class] &&
       [hostBundle.bundlePath isEqualToString:NSBundle.mainBundle.bundlePath]) {
        // isLiveProcess is the SideStore/LiveProcess guest container; still a guest.
        SEL process=NSSelectorFromString(@"isLiveProcess");
        if([NSUserDefaults respondsToSelector:process] &&
           !((BOOL(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,process)) {
            // Legacy opt-in flag. Kept for diagnostics only: a host that already
            // has the dylib injected must still get host-only settings.
            (void)[[self hostDefaults] boolForKey:@"LCLoadTweaksToSelf"];
            return YES;
        }
    }

    // LCSwitcher is checked before the generic extension/guest fallback because
    // Gnoix's host UI may execute inside LiveProcess.appex.
    if(LCOrbitIsLCSwitcherHostProcess()) return YES;
    return NO;
}
+ (BOOL)isSupportedGuest {
    if(![self activeScene] || ![self guestInfo]) return NO;
    SEL side=NSSelectorFromString(@"isSideStore");
    SEL process=NSSelectorFromString(@"isLiveProcess");
    if(![NSUserDefaults respondsToSelector:side] ||
       ![NSUserDefaults respondsToSelector:process]) return NO;
    return !((BOOL(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,side) &&
           !((BOOL(*)(id,SEL))objc_msgSend)(NSUserDefaults.class,process);
}
@end
