#import "LCOrbitSwitcherAdapter.h"
#import "../LCOrbit/Core/LCOrbitGuestService.h"
#import "../LCOrbit/Core/LCOrbitHost.h"
#import "../LCOrbit/Core/LCOrbitMultitask.h"
#import <objc/message.h>
#import <stdlib.h>

@implementation LCOrbitSwitcherAppInfo
@end

static NSString *FMAdapterString(id value) {
    return [value isKindOfClass:NSString.class] ? value : @"";
}
static BOOL FMAdapterFlag(id value) {
    return [value respondsToSelector:@selector(boolValue)] && [value boolValue];
}
static NSString *FMAdapterCanonicalPath(NSString *path) {
    return path.length ? [[path stringByStandardizingPath] stringByResolvingSymlinksInPath] : @"";
}
static void FMAdapterComplete(void (^completion)(BOOL), BOOL result) {
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{ completion(result); });
}
static Class FMLCSwitcherClass(void) {
    return NSClassFromString(@"LCSwitcher");
}
static Class FMLCSwitcherAppInfoClass(void) {
    return NSClassFromString(@"LCSwitcherAppInfo");
}
static NSError *FMAdapterError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"LCOrbit.SwitcherAdapter" code:code
        userInfo:@{NSLocalizedDescriptionKey:message ?: @"LCSwitcher 接口调用失败。"}];
}
static BOOL FMAdapterFail(NSError **error, NSInteger code, NSString *message) {
    if (error) *error = FMAdapterError(code, message);
    return NO;
}
static Class FMGnoixBridgeClass(void) {
    Class cls=NSClassFromString(@"GnoixMultitaskBridge");
    if(!cls) cls=NSClassFromString(@"GnoixHostUI.GnoixMultitaskBridge");
    if(!cls) cls=NSClassFromString(@"Gnoix.GnoixMultitaskBridge");
    return cls;
}
static id FMGnoixBridge(void) {
    Class cls=FMGnoixBridgeClass();
    SEL shared=NSSelectorFromString(@"shared");
    return [cls respondsToSelector:shared]?((id(*)(id,SEL))objc_msgSend)(cls,shared):nil;
}
static NSDictionary *FMFreshGnoixGuest(NSDictionary *target,NSError **error) {
    if(![target isKindOfClass:NSDictionary.class] || FMAdapterFlag(target[@"builtin"]))
        return (FMAdapterFail(error,3,@"目标不是可启动的独立宿主 App。"),nil);
    NSString *identity=FMAdapterString(target[@"identity"]);
    NSString *folder=FMAdapterCanonicalPath(FMAdapterString(target[@"folder"]));
    NSString *path=FMAdapterString(target[@"path"]);
    NSString *uuid=FMAdapterString(target[@"uuid"]);
    if(!identity.length || !folder.length || !path.length || !uuid.length)
        return (FMAdapterFail(error,4,@"应用身份或容器信息不完整，请刷新应用列表。"),nil);
    NSMutableArray<NSDictionary *> *matches=[NSMutableArray array];
    for(NSDictionary *candidate in [LCOrbitGuestService installedApps]) {
        if([FMAdapterString(candidate[@"identity"]) isEqualToString:identity] &&
           [FMAdapterCanonicalPath(FMAdapterString(candidate[@"folder"])) isEqualToString:folder] &&
           [FMAdapterString(candidate[@"path"]) isEqualToString:path] &&
           [FMAdapterString(candidate[@"uuid"]) isEqualToString:uuid])
            [matches addObject:candidate];
    }
    if(matches.count!=1)
        return (FMAdapterFail(error,5,@"应用记录已变化或存在同名容器冲突，请刷新应用列表。"),nil);
    NSDictionary *fresh=matches.firstObject;
    if(FMAdapterFlag(fresh[@"shared"]))
        return (FMAdapterFail(error,6,@"独立宿主公开的会话接口只接受私有 Applications 目录；共享安装暂不能安全切换。"),nil);
    if(!FMAdapterFlag(fresh[@"launchable"]))
        return (FMAdapterFail(error,7,FMAdapterString(fresh[@"status"]).length?
            FMAdapterString(fresh[@"status"]):@"目标 App 当前不可启动。"),nil);
    return fresh;
}
static id FMReadProperty(id object, NSString *key) {
    if (!object || !key.length) return nil;
    @try { return [object valueForKey:key]; }
    @catch (__unused NSException *exception) { return nil; }
}
static NSString *FMModelString(id object, NSString *key) {
    return FMAdapterString(FMReadProperty(object, key));
}
static BOOL FMModelFlag(id object, NSString *key) {
    return FMAdapterFlag(FMReadProperty(object, key));
}

@implementation LCOrbitSwitcherAdapter

+ (BOOL)isAvailable {
    Class cls = FMLCSwitcherClass();
    Class model = FMLCSwitcherAppInfoClass();
    return cls && model &&
        [cls respondsToSelector:NSSelectorFromString(@"scanInstalledApps")] &&
        [cls respondsToSelector:NSSelectorFromString(@"presentTransitionAndSwitchToApp:completion:")] &&
        [cls respondsToSelector:NSSelectorFromString(@"presentTransitionAndReturnHomeWithCompletion:")];
}

+ (void)setupIfNeeded {
    // LCSwitcher's setupIfNeeded installs its own bead, drawer and hooks.
    // FloatingMenu owns the visible UI, so it must not install a second overlay.
    // The public scan/switch/return APIs below are called directly instead.
}

+ (NSArray<LCOrbitSwitcherAppInfo *> *)scanInstalledApps {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"scanInstalledApps");
    if (!cls || ![cls respondsToSelector:selector]) {
        NSLog(@"[LCFloatingMenu][LCSwitcher] API unavailable: scanInstalledApps");
        return @[];
    }
    NSArray *upstream = ((id (*)(id, SEL))objc_msgSend)(cls, selector);
    if (![upstream isKindOfClass:NSArray.class]) return @[];

    NSMutableArray *result = [NSMutableArray arrayWithCapacity:upstream.count];
    for (id item in upstream) {
        if (![item isKindOfClass:FMLCSwitcherAppInfoClass()]) continue;
        LCOrbitSwitcherAppInfo *app = [LCOrbitSwitcherAppInfo new];
        app.name = FMModelString(item, @"name");
        app.folderName = FMModelString(item, @"folderName");
        app.bundleId = FMModelString(item, @"bundleId");
        app.version = FMModelString(item, @"version");
        app.dataUUID = FMModelString(item, @"dataUUID");
        app.appPath = FMModelString(item, @"appPath");
        id icon = FMReadProperty(item, @"icon");
        app.icon = [icon isKindOfClass:UIImage.class] ? icon : nil;
        app.isJITEnabled = FMModelFlag(item, @"isJITEnabled");
        [result addObject:app];
    }
    return [result copy];
}

+ (id)freshUpstreamAppForDictionary:(NSDictionary *)target {
    if (![target isKindOfClass:NSDictionary.class] || FMAdapterFlag(target[@"builtin"])) return nil;

    // Re-read the authoritative LC inventory immediately before crossing into
    // the upstream API. Never trust a stale drawer dictionary for a launch.
    NSString *identity = FMAdapterString(target[@"identity"]);
    NSString *folderPath = FMAdapterCanonicalPath(FMAdapterString(target[@"folder"]));
    NSString *uuid = FMAdapterString(target[@"uuid"]);
    NSMutableArray<NSDictionary *> *freshMatches = [NSMutableArray array];
    for (NSDictionary *candidate in [LCOrbitGuestService installedApps]) {
        if ((!identity.length || [FMAdapterString(candidate[@"identity"]) isEqualToString:identity]) &&
            [FMAdapterCanonicalPath(FMAdapterString(candidate[@"folder"])) isEqualToString:folderPath] &&
            [FMAdapterString(candidate[@"uuid"]) isEqualToString:uuid]) {
            [freshMatches addObject:candidate];
        }
    }
    if (freshMatches.count != 1 || !FMAdapterFlag(freshMatches.firstObject[@"launchable"])) {
        NSLog(@"[LCFloatingMenu][LCSwitcher] launch target rejected during inventory revalidation identity=%@ matches=%lu",
            identity, (unsigned long)freshMatches.count);
        return nil;
    }
    target = freshMatches.firstObject;

    Class switcherClass = FMLCSwitcherClass();
    Class modelClass = FMLCSwitcherAppInfoClass();
    SEL scanSelector = NSSelectorFromString(@"scanInstalledApps");
    NSString *folder = FMAdapterString(target[@"path"]);
    NSString *targetUUID = FMAdapterString(target[@"uuid"]);
    NSString *path = FMAdapterString(target[@"folder"]);
    NSString *bundle = FMAdapterString(target[@"bundle"]);
    if (!folder.length || !targetUUID.length || !path.length || !bundle.length) return nil;

    // Prefer the actual model instance returned by LCSwitcher's own scanner.
    // This keeps the public launch API on its native model object whenever the
    // upstream scanner sees the same private installation.
    if (switcherClass && modelClass && [switcherClass respondsToSelector:scanSelector]) {
        NSArray *scanned = ((id (*)(id, SEL))objc_msgSend)(switcherClass, scanSelector);
        NSMutableArray *nativeMatches = [NSMutableArray array];
        if ([scanned isKindOfClass:NSArray.class]) for (id item in scanned) {
            if (![item isKindOfClass:modelClass]) continue;
            if ([FMModelString(item, @"folderName") isEqualToString:folder] &&
                [FMModelString(item, @"dataUUID") isEqualToString:targetUUID] &&
                [FMModelString(item, @"bundleId") isEqualToString:bundle] &&
                [FMAdapterCanonicalPath(FMModelString(item, @"appPath")) isEqualToString:folderPath]) {
                [nativeMatches addObject:item];
            }
        }
        if (nativeMatches.count == 1) return nativeMatches.firstObject;
        if (nativeMatches.count > 1) {
            NSLog(@"[LCFloatingMenu][LCSwitcher] ambiguous upstream models identity=%@ matches=%lu",
                identity, (unsigned long)nativeMatches.count);
            return nil;
        }
        NSLog(@"[LCFloatingMenu][LCSwitcher] upstream scan has no exact match; constructing public model identity=%@ folder=%@ bundle=%@ uuid=%@",
            identity, folder, bundle, targetUUID);
    }

    SEL initializer = NSSelectorFromString(@"initWithName:folderName:bundleId:version:dataUUID:appPath:icon:isJITEnabled:");
    if (!modelClass || ![modelClass instancesRespondToSelector:initializer]) {
        NSLog(@"[LCFloatingMenu][LCSwitcher] public app model initializer unavailable");
        return nil;
    }

    // Shared installations are routed through LCOrbitGuestService by the caller.
    // For private installations, construct the documented upstream model from
    // the freshly revalidated inventory record.
    NSString *name = FMAdapterString(target[@"title"]);
    NSString *version = @"";
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
        [path stringByAppendingPathComponent:@"Info.plist"]];
    if ([info isKindOfClass:NSDictionary.class])
        version = FMAdapterString(info[@"CFBundleShortVersionString"]);
    BOOL jit = NO;
    NSDictionary *lcInfo = [NSDictionary dictionaryWithContentsOfFile:
        [path stringByAppendingPathComponent:@"LCAppInfo.plist"]];
    if ([lcInfo isKindOfClass:NSDictionary.class])
        jit = FMAdapterFlag(lcInfo[@"isJITNeeded"]) || FMAdapterFlag(lcInfo[@"isJITEnabled"]);

    id allocated = ((id (*)(id, SEL))objc_msgSend)(modelClass, @selector(alloc));
    id (*initCall)(id, SEL, id, id, id, id, id, id, id, BOOL) =
        (id (*)(id, SEL, id, id, id, id, id, id, id, BOOL))objc_msgSend;
    return initCall(allocated, initializer, name, folder, bundle, version, targetUUID, path, nil, jit);
}

+ (void)presentTransitionAndSwitchToApp:(LCOrbitSwitcherAppInfo *)app
                            completion:(void (^)(BOOL))completion {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"presentTransitionAndSwitchToApp:completion:");
    if (![self isAvailable] || ![cls respondsToSelector:selector] ||
        ![app isKindOfClass:LCOrbitSwitcherAppInfo.class]) {
        FMAdapterComplete(completion, NO);
        return;
    }
    // This public convenience API accepts the real upstream model, not our projection.
    NSDictionary *target = @{@"folder":app.appPath ?: @"", @"path":app.folderName ?: @"",
        @"uuid":app.dataUUID ?: @"", @"bundle":app.bundleId ?: @""};
    id upstream = [self freshUpstreamAppForDictionary:target];
    if (!upstream) { FMAdapterComplete(completion, NO); return; }
    ((void (*)(id, SEL, id, id))objc_msgSend)(cls, selector, upstream, completion);
}

+ (void)presentTransitionAndReturnHomeWithCompletion:(void (^)(BOOL))completion {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"presentTransitionAndReturnHomeWithCompletion:");
    if (![self isAvailable] || ![cls respondsToSelector:selector]) {
        FMAdapterComplete(completion, NO);
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(cls, selector, completion);
}

+ (NSString *)realHostDocumentsDirectory {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"realHostDocumentsDirectory");
    if (cls && [cls respondsToSelector:selector]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(cls, selector);
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    const char *realDocs = getenv("GNOIX_REAL_DOCUMENTS");
    if (realDocs && realDocs[0]) return [NSString stringWithUTF8String:realDocs];
    const char *home = getenv("LC_HOME_PATH");
    if (home && home[0]) return [[NSString stringWithUTF8String:home] stringByAppendingPathComponent:@"Documents"];
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
}

+ (NSString *)currentGuestFolderName {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"currentGuestFolderName");
    if (cls && [cls respondsToSelector:selector]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(cls, selector);
        if ([value isKindOfClass:NSString.class]) return value;
    }
    const char *appID = getenv("LC_APP_ID");
    return (appID && appID[0]) ? [NSString stringWithUTF8String:appID] : @"";
}

+ (NSString *)hostBundleIdentifier {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"hostBundleIdentifier");
    if (cls && [cls respondsToSelector:selector]) {
        id value = ((id (*)(id, SEL))objc_msgSend)(cls, selector);
        if ([value isKindOfClass:NSString.class] && [value length]) return value;
    }
    SEL hostSelector = NSSelectorFromString(@"lcMainBundle");
    if ([NSUserDefaults respondsToSelector:hostSelector]) {
        NSBundle *(*call)(id, SEL) = (NSBundle *(*)(id, SEL))objc_msgSend;
        NSBundle *host = call(NSUserDefaults.class, hostSelector);
        if (host.bundleIdentifier.length) return host.bundleIdentifier;
    }
    return NSBundle.mainBundle.bundleIdentifier ?: @"";
}

+ (BOOL)isContainerGuestRunning {
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"isContainerGuestRunning");
    if (cls && [cls respondsToSelector:selector])
        return ((BOOL (*)(id, SEL))objc_msgSend)(cls, selector);
    return ![LCOrbitHost isHostUI] && [LCOrbitHost guestInfo] != nil;
}

+ (BOOL)launchGuestDictionary:(NSDictionary *)app error:(NSError **)error {
    // The independent host is not a Guest inside LiveContainer. Its public
    // Gnoix bridge is the launch backend; do not call LCSwitcher's convenience
    // method here because that method installs LCSwitcher's own overlay UI.
    Class gnoixClass=FMGnoixBridgeClass();
    if(gnoixClass) {
        id bridge=FMGnoixBridge();
        if(!bridge) return FMAdapterFail(error,8,@"检测到独立宿主多任务类，但无法取得会话管理实例。");
        SEL launch=NSSelectorFromString(@"launchOrToggleAppWithFolderName:dataUUID:");
        if(![bridge respondsToSelector:launch])
            return FMAdapterFail(error,9,@"独立宿主没有提供应用启动/切换接口。");
        if(!NSThread.isMainThread)
            return FMAdapterFail(error,10,@"独立宿主会话切换必须在主线程执行。");
        NSDictionary *fresh=FMFreshGnoixGuest(app,error);
        if(!fresh) return NO;
        ((void(*)(id,SEL,id,id))objc_msgSend)(bridge,launch,fresh[@"path"],fresh[@"uuid"]);
        NSLog(@"[LCFloatingMenu][Gnoix] launchOrToggle accepted identity=%@",fresh[@"identity"]);
        return YES;
    }
    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"presentTransitionAndSwitchToApp:completion:");
    if (![self isAvailable] || ![cls respondsToSelector:selector])
        return FMAdapterFail(error, 1, @"没有检测到 LCSwitcher。请确认 LCSwitcher 已安装并注入当前进程。");
    if (FMAdapterFlag(app[@"shared"])) {
        // LCSwitcher's current public launcher resolves private Documents/Applications
        // paths only. Keep shared-app launches on FloatingMenu's scope-aware service.
        return [LCOrbitGuestService launchGuest:app error:error];
    }
    id upstream = [self freshUpstreamAppForDictionary:app];
    if (!upstream)
        return FMAdapterFail(error, 2, @"无法构造 LCSwitcher 应用记录，请刷新应用列表。");

    // The upstream method invokes setupIfNeeded internally and performs the
    // handoff asynchronously. Do not block the main thread waiting for completion.
    ((void (*)(id, SEL, id, id))objc_msgSend)(cls, selector, upstream, ^(BOOL finished) {
        if (!finished) NSLog(@"[LCFloatingMenu][LCSwitcher] app handoff did not finish: %@",
            FMAdapterString(app[@"identity"]));
    });
    return YES;
}

+ (BOOL)launchGuestPath:(NSString *)path uuid:(NSString *)uuid error:(NSError **)error {
    if (![path isEqualToString:@"ui"])
        return [LCOrbitGuestService launchGuestPath:path uuid:uuid error:error];

    Class gnoixClass=FMGnoixBridgeClass();
    if(gnoixClass) {
        id bridge=FMGnoixBridge();
        SEL minimize=NSSelectorFromString(@"minimizeAllSessions");
        if(!bridge || ![bridge respondsToSelector:minimize])
            return FMAdapterFail(error,11,@"独立宿主没有提供返回主页/最小化会话接口。");
        if(!NSThread.isMainThread)
            return FMAdapterFail(error,12,@"独立宿主返回主页必须在主线程执行。");
        ((void(*)(id,SEL))objc_msgSend)(bridge,minimize);
        return YES;
    }

    Class cls = FMLCSwitcherClass();
    SEL selector = NSSelectorFromString(@"presentTransitionAndReturnHomeWithCompletion:");
    if (![self isAvailable] || ![cls respondsToSelector:selector])
        return FMAdapterFail(error, 1, @"没有检测到 LCSwitcher，无法调用返回主页接口。");
    ((void (*)(id, SEL, id))objc_msgSend)(cls, selector, ^(BOOL finished) {
        if (!finished) NSLog(@"[LCFloatingMenu][LCSwitcher] return-home handoff did not finish");
    });
    return YES;
}

@end
