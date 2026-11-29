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
    // The upstream API explicitly rejects guest processes and extension processes.
    Class switcher=NSClassFromString(@"LCSwitcher");
    SEL guestSelector=NSSelectorFromString(@"isContainerGuestRunning");
    if(!switcher || ![switcher respondsToSelector:guestSelector]) return NO;
    if(((BOOL(*)(id,SEL))objc_msgSend)(switcher,guestSelector)) return NO;

    // Do not mistake LiveProcess/.appex for the host just because guest detection is false.
    NSString *bundlePath=NSBundle.mainBundle.bundlePath ?: @"";
    if([bundlePath hasSuffix:@".appex"]) return NO;
    NSString *hostID=LCOrbitSwitcherHostBundleIdentifier();
    NSString *processID=NSBundle.mainBundle.bundleIdentifier;
    return hostID.length && processID.length && [hostID isEqualToString:processID];
}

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
    // A Guest has guestAppInfo even when its bundle lives in the shared App
    // Group, so its absence is the only reliable "we are the LC host" signal.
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

    // LCSwitcher is the authoritative fallback for Gnoix/LiveContainer host identity.
    // This lets our own UI start in the host process without installing upstream UI.
    return LCOrbitIsLCSwitcherHostProcess();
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
