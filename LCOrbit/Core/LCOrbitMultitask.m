#import "LCOrbitMultitask.h"
#import "LCOrbitHost.h"
#import "LCOrbitStorage.h"
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <stdlib.h>
#import <string.h>
#import <TargetConditionals.h>

NSString *const LCOrbitMultitaskLaunchFailedNotification=@"LCOrbitMultitaskLaunchFailed";
NSString *const LCOrbitMultitaskMenuRequestedNotification=@"LCOrbitMultitaskMenuRequested";
NSString *const LCOrbitMultitaskConfigurationChangedNotification=@"LCOrbitMultitaskConfigurationChanged";
static NSString *const EnabledKey=@"LCFloatingMenu.fullscreenMultitask";
static NSString *const SystemMenuKey=@"LCFloatingMenu.systemMultitaskMenu";
// One atomic preference chooses the new mode; absent values retain legacy behavior.
static NSString *const SwitcherModeKey=@"LCFloatingMenu.taskSwitcherMode";
static NSString *const SwitcherPresentationKey=@"LCFloatingMenu.taskSwitcherPresentation";
static NSString *const PreviousModeKey=@"LCFloatingMenu.previousMultitaskMode";
static NSString *const AutoPiPKey=@"LCFloatingMenu.autoPiPApps";

@interface LCOrbitTaskWindow : NSObject
@property(nonatomic,weak) id window;
@property(nonatomic,copy) NSString *bundle, *container;
@property(nonatomic,copy) NSString *folder;
@property(nonatomic,copy) NSString *token;
@property(nonatomic) BOOL closing;
@end
@implementation LCOrbitTaskWindow @end

static NSMutableArray<LCOrbitTaskWindow *> *TaskWindows;
static __weak id ActiveWindow;
static NSUUID *PendingLaunch;
static NSDictionary *PendingGuest;

static id Call(id object,NSString *name) {
    SEL selector=NSSelectorFromString(name);
    return [object respondsToSelector:selector]?((id(*)(id,SEL))objc_msgSend)(object,selector):nil;
}
static id GnoixBridge(void) {
    Class bridge=NSClassFromString(@"GnoixMultitaskBridge");
    if(!bridge) bridge=NSClassFromString(@"GnoixHostUI.GnoixMultitaskBridge");
    if(!bridge) bridge=NSClassFromString(@"Gnoix.GnoixMultitaskBridge");
    return Call(bridge,@"shared");
}
static Class LiveContainerWindowClass(NSString *name) {
    if(!name.length) return Nil;
    NSArray<NSString *> *names=@[name,[@"LiveContainer." stringByAppendingString:name],
        [@"LiveContainerSwiftUI." stringByAppendingString:name]];
    for(NSString *candidate in names) {
        Class cls=NSClassFromString(candidate);
        if(cls) return cls;
    }
    return Nil;
}
static BOOL HasLiveContainerWindowBackend(void) {
    // Some combined/plugin hosts expose the Gnoix compatibility bridge too.
    // Prefer LC's real decorated-window backend whenever its two core classes
    // are present; bridge presence alone must never reclassify LiveContainer.
    return LiveContainerWindowClass(@"DecoratedAppSceneViewController")!=Nil &&
        LiveContainerWindowClass(@"MultitaskDockManager")!=Nil;
}
static BOOL UsesGnoixBackend(void) {
    if(HasLiveContainerWindowBackend()) return NO;
    id bridge=GnoixBridge();
    return bridge && [bridge respondsToSelector:NSSelectorFromString(@"launchOrToggleAppWithFolderName:dataUUID:")] &&
        [bridge respondsToSelector:NSSelectorFromString(@"minimizeAllSessions")];
}
static id GnoixValue(id bridge,NSString *key) {
    if(!bridge || !key.length) return nil;
    @try { return [bridge valueForKey:key]; }
    @catch(__unused NSException *exception) { return nil; }
}
static id GnoixReadObject(id object,NSString *key) {
    if(!object||!key.length)return nil;
    if([object isKindOfClass:NSDictionary.class])return object[key];
    @try { id value=[object valueForKey:key];if(value)return value; }
    @catch(__unused NSException *exception) {}
    SEL selector=NSSelectorFromString(key);
    Method method=class_getInstanceMethod([object class],selector);
    if(!method||method_getNumberOfArguments(method)!=2)return nil;
    char returnType[8]={0};method_getReturnType(method,returnType,sizeof(returnType));
    if(returnType[0]!='@')return nil;
    @try { return ((id(*)(id,SEL))objc_msgSend)(object,selector); }
    @catch(__unused NSException *exception) { return nil; }
}
static BOOL GnoixSessionMatchesUUID(id session,NSString *uuid);
static id GnoixSessionForUUID(id bridge,NSString *uuid,NSArray **allSessions) {
    for(NSString *key in @[@"runningSessions",@"sessions",@"sessionObjects",@"activeSessions",@"taskSessions"]) {
        id value=GnoixReadObject(bridge,key);
        if([value isKindOfClass:NSDictionary.class]&&[value objectForKey:uuid]) {
            if(allSessions)*allSessions=[[value allValues] copy];
            return value[uuid];
        }
        NSArray *objects=[value isKindOfClass:NSArray.class]?value:
            ([value isKindOfClass:NSDictionary.class]?[value allValues]:nil);
        if(!objects)continue;
        if(allSessions)*allSessions=objects;
        for(id session in objects)if(GnoixSessionMatchesUUID(session,uuid))return session;
    }
    return nil;
}
static NSArray<NSString *> *GnoixRuntimeMemberNames(Class cls);
static BOOL GnoixSelectorHasObjectReturn(Method method);
static id GnoixFindSessionObject(id bridge,NSString *uuid,NSArray **sessionsOut) {
    id found=GnoixSessionForUUID(bridge,uuid,sessionsOut);
    if(found)return found;
    NSArray *members=GnoixRuntimeMemberNames(bridge?[bridge class]:Nil);
    for(NSString *name in members) {
        NSString *lower=name.lowercaseString;
        if(![lower containsString:@"session"]||[name componentsSeparatedByString:@":"].count!=2)continue;
        SEL selector=NSSelectorFromString(name);
        Method method=class_getInstanceMethod([bridge class],selector);
        if(!method||method_getNumberOfArguments(method)!=3||!GnoixSelectorHasObjectReturn(method))continue;
        char *argument=method_copyArgumentType(method,2);
        BOOL objectArgument=argument&&(argument[0]=='@'||argument[0]=='#');
        free(argument);
        if(!objectArgument)continue;
        @try {
            id candidate=((id(*)(id,SEL,id))objc_msgSend)(bridge,selector,uuid);
            if(candidate){if(sessionsOut)*sessionsOut=@[candidate];return candidate;}
        } @catch(__unused NSException *exception) {}
    }
    return nil;
}
static NSArray<NSString *> *GnoixRuntimeMemberNames(Class cls) {
    NSMutableOrderedSet<NSString *> *names=[NSMutableOrderedSet orderedSet];
    for(Class current=cls;current&&current!=NSObject.class;current=class_getSuperclass(current)) {
        unsigned int count=0;
        objc_property_t *properties=class_copyPropertyList(current,&count);
        for(unsigned int i=0;i<count;i++) {
            const char *name=property_getName(properties[i]);
            if(!name)continue;
            NSString *value=[NSString stringWithUTF8String:name].lowercaseString;
            if([value containsString:@"session"]||[value containsString:@"preview"]||
               [value containsString:@"snapshot"]||[value containsString:@"image"]||
               [value containsString:@"window"]||[value containsString:@"scene"]||
               [value containsString:@"surface"]||[value containsString:@"uuid"])
                [names addObject:[NSString stringWithUTF8String:name]];
        }
        free(properties);
        Method *methods=class_copyMethodList(current,&count);
        for(unsigned int i=0;i<count;i++) {
            NSString *name=NSStringFromSelector(method_getName(methods[i]));
            NSString *value=name.lowercaseString;
            if([value containsString:@"session"]||[value containsString:@"preview"]||
               [value containsString:@"snapshot"]||[value containsString:@"image"]||
               [value containsString:@"window"]||[value containsString:@"scene"]||
               [value containsString:@"surface"]||[value containsString:@"uuid"])
                [names addObject:name];
        }
        free(methods);
        if(names.count>=80)break;
    }
    return [[names.array subarrayWithRange:NSMakeRange(0,MIN((NSUInteger)80,names.count))] copy];
}
static NSArray *GnoixPreviewRuntimeInventory(void) {
    // Gnoix's public bridge currently exposes UUIDs but no documented frame API.
    // Inspect related runtime classes without invoking unknown methods so the
    // next adapter can target the actual session/window/surface owner safely.
    int count=objc_getClassList(NULL,0);
    if(count<=0)return @[];
    Class *classes=(Class *)calloc((size_t)count,sizeof(Class));
    if(!classes)return @[];
    count=objc_getClassList(classes,count);
    NSMutableArray *inventory=[NSMutableArray array];
    NSArray *classTerms=@[@"gnoix",@"session",@"window",@"scene",@"snapshot",@"preview",
        @"surface",@"display",@"render",@"capture",@"task",@"process",@"appscene",
        @"decorated",@"hosting",@"presenter",@"liveprocess",@"remoteview",@"hostview"];
    NSArray *memberTerms=@[@"preview",@"snapshot",@"image",@"surface",@"layer",@"window",
        @"scene",@"session",@"display",@"frame",@"buffer",@"texture",@"render",@"capture",@"view",
        @"presenter",@"hosting",@"content",@"datauuid",@"bundleid",@"processidentity",@"identifier"];
    for(int index=0;index<count&&inventory.count<48;index++) {
        Class cls=classes[index];
        NSString *className=NSStringFromClass(cls);
        NSString *lower=className.lowercaseString;
        BOOL relevant=NO;
        for(NSString *term in classTerms)if([lower containsString:term]){relevant=YES;break;}
        if(!relevant)continue;
        NSMutableOrderedSet *members=[NSMutableOrderedSet orderedSet];
        for(Class current=cls;current&&current!=NSObject.class;current=class_getSuperclass(current)) {
            unsigned int methodCount=0;
            Method *methods=class_copyMethodList(current,&methodCount);
            for(unsigned int m=0;m<methodCount&&members.count<16;m++) {
                NSString *name=NSStringFromSelector(method_getName(methods[m]));
                NSString *candidate=name.lowercaseString;
                for(NSString *term in memberTerms)if([candidate containsString:term]) {
                    [members addObject:name];break;
                }
            }
            free(methods);
            Class meta=object_getClass(current);
            methods=class_copyMethodList(meta,&methodCount);
            for(unsigned int m=0;m<methodCount&&members.count<16;m++) {
                NSString *name=[NSString stringWithFormat:@"+%@",NSStringFromSelector(method_getName(methods[m]))];
                NSString *candidate=name.lowercaseString;
                for(NSString *term in memberTerms)if([candidate containsString:term]) {
                    [members addObject:name];break;
                }
            }
            free(methods);
            if(members.count>=16)break;
        }
        if(members.count)[inventory addObject:@{@"class":className,@"members":members.array}];
    }
    free(classes);
    return inventory;
}
static BOOL GnoixSessionMatchesUUID(id session,NSString *uuid) {
    NSArray *keys=@[@"dataUUID",@"sessionUUID",@"uuid",@"dataUuid",@"identifier",@"id"];
    if([session isKindOfClass:NSDictionary.class]) {
        for(NSString *key in keys)if([session[key] isKindOfClass:NSString.class]&&[session[key] isEqualToString:uuid])return YES;
    }
    for(NSString *key in keys) {
        id value=GnoixReadObject(session,key);
        if([value isKindOfClass:NSString.class]&&[value isEqualToString:uuid])return YES;
    }
    return NO;
}
static id GnoixImageValue(id value) {
    Class imageClass=NSClassFromString(@"UIImage");
    if(imageClass&&[value isKindOfClass:imageClass])return value;
    if([value isKindOfClass:NSData.class]) {
        SEL imageWithData=NSSelectorFromString(@"imageWithData:");
        return [imageClass respondsToSelector:imageWithData]?
            ((id(*)(id,SEL,id))objc_msgSend)(imageClass,imageWithData,value):nil;
    }
    if([value isKindOfClass:NSDictionary.class]||[value isKindOfClass:NSArray.class]) {
        NSArray *keys=@[@"image",@"data",@"contents",@"snapshotImage",@"previewImage",@"snapshot",@"preview",@"layer",@"window",@"view"];
        for(id key in keys) {
            id child=[value isKindOfClass:NSDictionary.class]?value[key]:nil;
            id image=GnoixImageValue(child);if(image)return image;
        }
        if([value isKindOfClass:NSArray.class])
            for(id child in value){id image=GnoixImageValue(child);if(image)return image;}
    }
    Class layerClass=NSClassFromString(@"CALayer");
    if(layerClass&&[value isKindOfClass:layerClass]) {
        id contents=((id(*)(id,SEL))objc_msgSend)(value,NSSelectorFromString(@"contents"));
        if(imageClass&&[contents isKindOfClass:imageClass])return contents;
        CGRect bounds=((CGRect(*)(id,SEL))objc_msgSend)(value,NSSelectorFromString(@"bounds"));
        if(bounds.size.width>1&&bounds.size.height>1&&bounds.size.width<4096&&bounds.size.height<4096) {
            Class rendererClass=NSClassFromString(@"UIGraphicsImageRenderer");
            SEL allocate=NSSelectorFromString(@"alloc");
            SEL initialize=NSSelectorFromString(@"initWithBounds:");
            SEL makeImage=NSSelectorFromString(@"imageWithActions:");
            if(rendererClass&&[rendererClass respondsToSelector:allocate]&&[rendererClass instancesRespondToSelector:initialize]) {
                id renderer=((id(*)(id,SEL))objc_msgSend)(rendererClass,allocate);
                renderer=((id(*)(id,SEL,CGRect))objc_msgSend)(renderer,initialize,bounds);
                void (^drawLayer)(id)=^(id rendererContext) {
                    CGContextRef context=((CGContextRef(*)(id,SEL))objc_msgSend)(rendererContext,NSSelectorFromString(@"CGContext"));
                    SEL render=NSSelectorFromString(@"renderInContext:");
                    if(context&&[value respondsToSelector:render])
                        ((void(*)(id,SEL,CGContextRef))objc_msgSend)(value,render,context);
                };
                if([renderer respondsToSelector:makeImage]) {
                    id rendered=((id(*)(id,SEL,id))objc_msgSend)(renderer,makeImage,drawLayer);
                    if(rendered)return rendered;
                }
            }
        }
    }
    Class viewClass=NSClassFromString(@"UIView");
    if(viewClass&&[value isKindOfClass:viewClass]) {
        id layer=((id(*)(id,SEL))objc_msgSend)(value,NSSelectorFromString(@"layer"));
        id image=GnoixImageValue(layer);if(image)return image;
    }
    return nil;
}
static BOOL GnoixSelectorHasObjectReturn(Method method) {
    if(!method)return NO;
    char type[8]={0};method_getReturnType(method,type,sizeof(type));
    return type[0]=='@';
}
static id GnoixTryImageGetters(id object,NSArray<NSString *> *members,NSUInteger depth) {
    if(!object||depth>2)return nil;
    NSUInteger attempted=0;
    for(NSString *name in members) {
        NSString *lower=name.lowercaseString;
        if(!([lower containsString:@"preview"]||[lower containsString:@"snapshot"]||
             [lower containsString:@"image"]||[lower containsString:@"thumbnail"]||
             [lower containsString:@"layer"]||[lower containsString:@"window"]||
             [lower containsString:@"view"]||[lower containsString:@"surface"]||
             [lower containsString:@"content"]))continue;
        if([name containsString:@":"])continue;
        SEL selector=NSSelectorFromString(name);
        Method method=class_getInstanceMethod([object class],selector);
        if(!method||method_getNumberOfArguments(method)!=2||!GnoixSelectorHasObjectReturn(method))continue;
        @try {
            id value=((id(*)(id,SEL))objc_msgSend)(object,selector);
            id image=GnoixImageValue(value);if(image)return image;
            if(value&&value!=object) {
                NSArray *nested=GnoixRuntimeMemberNames([value class]);
                image=GnoixTryImageGetters(value,nested,depth+1);if(image)return image;
            }
        } @catch(__unused NSException *exception) {}
        if(++attempted>=32)break;
    }
    return nil;
}

#if TARGET_OS_IOS || TARGET_OS_IPHONE
static void GnoixAppendLayerInventory(CALayer *layer,NSString *path,NSMutableArray *items,NSUInteger *budget,NSUInteger depth) {
    if(!layer||!*budget||depth>10)return;
    (*budget)--;
    Class host=NSClassFromString(@"CALayerHost");
    BOOL isHost=host&&[layer isKindOfClass:host];
    if(isHost||depth==0) {
        [items addObject:@{@"path":path?:@"",@"class":NSStringFromClass([layer class])?:@"",
            @"bounds":NSStringFromCGRect(layer.bounds),@"position":NSStringFromCGPoint(layer.position),
            @"host":@(isHost)}];
    }
    NSUInteger index=0;
    for(CALayer *child in layer.sublayers) {
        if(!*budget)break;
        GnoixAppendLayerInventory(child,[NSString stringWithFormat:@"%@/L%lu",path?:@"",(unsigned long)index++],items,budget,depth+1);
    }
}
static void GnoixAppendViewInventory(UIView *view,NSString *path,NSMutableArray *items,NSUInteger *budget,NSUInteger depth) {
    if(!view||!*budget||depth>8)return;
    (*budget)--;
    NSString *viewClass=NSStringFromClass([view class])?:@"";
    NSString *layerClass=NSStringFromClass([view.layer class])?:@"";
    NSMutableDictionary *entry=[@{@"path":path?:@"",@"class":viewClass,@"layer":layerClass,
        @"frame":NSStringFromCGRect(view.frame),@"bounds":NSStringFromCGRect(view.bounds),
        @"hidden":@(view.hidden),@"alpha":@(view.alpha),@"subviews":@(view.subviews.count)} mutableCopy];
    if(view.accessibilityIdentifier.length)entry[@"accessibilityIdentifier"]=view.accessibilityIdentifier;
    if([layerClass containsString:@"Scene"]||[layerClass containsString:@"Host"])entry[@"specialLayer"]=@YES;
    [items addObject:entry];
    NSUInteger index=0;
    for(UIView *child in view.subviews) {
        if(!*budget)break;
        GnoixAppendViewInventory(child,[NSString stringWithFormat:@"%@/V%lu",path?:@"",(unsigned long)index++],items,budget,depth+1);
    }
}

static id GnoixSafeProperty(id object,NSString *key) {
    if(!object||!key.length)return nil;
    @try { return [object valueForKey:key]; }
    @catch(__unused NSException *exception) { return nil; }
}
static void GnoixAppendControllerInventory(UIViewController *controller,NSString *path,
                                           NSMutableArray *items,NSUInteger *budget,NSUInteger depth) {
    if(!controller||!*budget||depth>12)return;
    (*budget)--;
    NSMutableDictionary *entry=[@{
        @"path":path?:@"",
        @"class":NSStringFromClass([controller class])?:@"",
        @"viewLoaded":@(controller.isViewLoaded),
        @"children":@(controller.childViewControllers.count),
        @"presented":@(controller.presentedViewController!=nil)
    } mutableCopy];
    for(NSString *key in @[@"dataUUID",@"bundleId",@"bundleID",@"sceneID",@"identifier",
                            @"processIdentifier",@"pid",@"bundleIdentifier"]) {
        id value=GnoixSafeProperty(controller,key);
        if([value isKindOfClass:NSString.class]||[value isKindOfClass:NSNumber.class])
            entry[key]=value;
    }
    for(NSString *key in @[@"presenter",@"hostingController",@"appSceneVC"]) {
        id value=GnoixSafeProperty(controller,key);
        if(value&&value!=controller)entry[[key stringByAppendingString:@"Class"]]=NSStringFromClass([value class])?:@"";
        if([key isEqual:@"presenter"]&&value) {
            id identifier=GnoixSafeProperty(value,@"identifier");
            if([identifier isKindOfClass:NSString.class])entry[@"presenterIdentifier"]=identifier;
            id scene=GnoixSafeProperty(value,@"scene");
            if(scene)entry[@"presenterSceneClass"]=NSStringFromClass([scene class])?:@"";
        }
    }
    if(controller.isViewLoaded) {
        UIView *view=controller.view;
        entry[@"viewClass"]=NSStringFromClass([view class])?:@"";
        entry[@"viewFrame"]=NSStringFromCGRect(view.frame);
        entry[@"viewBounds"]=NSStringFromCGRect(view.bounds);
        entry[@"viewLayerClass"]=NSStringFromClass([view.layer class])?:@"";
        id content=GnoixSafeProperty(controller,@"contentView");
        if([content isKindOfClass:UIView.class]) {
            UIView *contentView=(UIView *)content;
            entry[@"contentViewClass"]=NSStringFromClass([contentView class])?:@"";
            entry[@"contentViewFrame"]=NSStringFromCGRect(contentView.frame);
            entry[@"contentViewLayerClass"]=NSStringFromClass([contentView.layer class])?:@"";
            NSMutableArray *contentLayers=[NSMutableArray array];NSUInteger layerBudget=100;
            GnoixAppendLayerInventory(contentView.layer,@"content",contentLayers,&layerBudget,0);
            if(contentLayers.count)entry[@"contentLayerTree"]=contentLayers;
        }
    }
    [items addObject:entry];
    NSUInteger index=0;
    for(UIViewController *child in controller.childViewControllers) {
        if(!*budget)break;
        GnoixAppendControllerInventory(child,[NSString stringWithFormat:@"%@/C%lu",path?:@"",(unsigned long)index++],items,budget,depth+1);
    }
    UIViewController *presented=controller.presentedViewController;
    if(presented&&*budget)GnoixAppendControllerInventory(presented,[NSString stringWithFormat:@"%@/P",path?:@""],items,budget,depth+1);
}

static NSArray *GnoixSceneRenderInventory(NSString *targetUUID) {
    NSMutableArray *inventory=[NSMutableArray array];
    NSUInteger sceneIndex=0;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class])continue;
        UIWindowScene *windowScene=(UIWindowScene *)scene;
        NSMutableDictionary *sceneEntry=[@{
            @"sceneIndex":@(sceneIndex++),
            @"sceneClass":NSStringFromClass([scene class])?:@"",
            @"activationState":@(scene.activationState),
            @"persistentIdentifier":scene.session.persistentIdentifier?:@"",
            @"targetUUIDMatchesPersistentIdentifier":@(targetUUID.length&&[scene.session.persistentIdentifier isEqualToString:targetUUID]),
            @"windows":@(windowScene.windows.count)
        } mutableCopy];
        if(windowScene.title.length)sceneEntry[@"title"]=windowScene.title;
        NSMutableDictionary *userInfo=[NSMutableDictionary dictionary];
        id rawInfo=scene.session.userInfo;
        if([rawInfo isKindOfClass:NSDictionary.class]) {
            [rawInfo enumerateKeysAndObjectsUsingBlock:^(id key,id value,BOOL *stop) {
                NSString *name=[key isKindOfClass:NSString.class]?key:@"";
                NSString *lower=name.lowercaseString;
                if([lower containsString:@"uuid"]||[lower containsString:@"session"]||
                   [lower containsString:@"task"]||[lower containsString:@"data"]||
                   [lower containsString:@"identifier"]) {
                    if([value isKindOfClass:NSString.class]||[value isKindOfClass:NSNumber.class])
                        userInfo[name]=value;
                }
            }];
        }
        if(userInfo.count)sceneEntry[@"sessionUserInfo"]=userInfo;
        NSMutableArray *windowEntries=[NSMutableArray array];
        NSUInteger windowIndex=0;
        for(UIWindow *window in windowScene.windows) {
            NSMutableDictionary *windowEntry=[@{
                @"windowIndex":@(windowIndex++),
                @"class":NSStringFromClass([window class])?:@"",
                @"frame":NSStringFromCGRect(window.frame),
                @"bounds":NSStringFromCGRect(window.bounds),
                @"hidden":@(window.hidden),@"alpha":@(window.alpha),
                @"level":@(window.windowLevel),
                @"rootController":window.rootViewController?NSStringFromClass([window.rootViewController class]):@"none"
            } mutableCopy];
            if(window.accessibilityIdentifier.length)windowEntry[@"accessibilityIdentifier"]=window.accessibilityIdentifier;
            NSMutableArray *views=[NSMutableArray array];NSUInteger viewBudget=90;
            GnoixAppendViewInventory(window.rootViewController.isViewLoaded?window.rootViewController.view:nil,@"root",views,&viewBudget,0);
            windowEntry[@"viewTree"]=views;
            NSMutableArray *controllers=[NSMutableArray array];NSUInteger controllerBudget=60;
            GnoixAppendControllerInventory(window.rootViewController,@"rootVC",controllers,&controllerBudget,0);
            windowEntry[@"controllerTree"]=controllers;
            NSMutableArray *layers=[NSMutableArray array];NSUInteger layerBudget=160;
            GnoixAppendLayerInventory(window.rootViewController.isViewLoaded?window.rootViewController.view.layer:nil,@"root",layers,&layerBudget,0);
            if(layers.count)windowEntry[@"layerTree"]=layers;
            [windowEntries addObject:windowEntry];
        }
        sceneEntry[@"windowDetails"]=windowEntries;
        [inventory addObject:sceneEntry];
    }
    return inventory;
}
static BOOL GnoixLayerContainsRemoteHost(CALayer *layer) {
    if(!layer)return NO;
    Class host=NSClassFromString(@"CALayerHost");
    if(host&&[layer isKindOfClass:host])return YES;
    for(CALayer *child in layer.sublayers)if(GnoixLayerContainsRemoteHost(child))return YES;
    return NO;
}
static UIViewController *GnoixFindPreviewControllerInTree(UIViewController *controller,NSString *uuid,NSUInteger *budget) {
    if(!controller||!*budget||!uuid.length)return nil;
    (*budget)--;
    NSString *className=NSStringFromClass([controller class])?:@"";
    if([className containsString:@"LCMultitaskSceneViewController"]) {
        id rawUUID=GnoixSafeProperty(controller,@"dataUUID");
        NSString *candidate=[rawUUID isKindOfClass:NSString.class]?rawUUID:
            ([rawUUID respondsToSelector:@selector(UUIDString)]?[rawUUID UUIDString]:nil);
        UIView *content=GnoixSafeProperty(controller,@"contentView");
        UIView *root=controller.isViewLoaded?controller.view:nil;
        if(candidate.length && [candidate caseInsensitiveCompare:uuid]==NSOrderedSame &&
           [content isKindOfClass:UIView.class] && content.window && !CGRectIsEmpty(content.bounds) &&
           root.window && !CGRectIsEmpty(root.bounds) && GnoixLayerContainsRemoteHost(content.layer))
            return controller;
    }
    for(UIViewController *child in controller.childViewControllers) {
        UIViewController *match=GnoixFindPreviewControllerInTree(child,uuid,budget);
        if(match)return match;
    }
    UIViewController *presented=controller.presentedViewController;
    if(presented)return GnoixFindPreviewControllerInTree(presented,uuid,budget);
    return nil;
}
static UIViewController *GnoixFindPreviewController(NSString *uuid) {
    if(!NSThread.isMainThread||!uuid.length)return nil;
    for(UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if(![scene isKindOfClass:UIWindowScene.class])continue;
        for(UIWindow *window in ((UIWindowScene *)scene).windows) {
            if(window.hidden||window.alpha<=.01||!window.rootViewController)continue;
            NSUInteger budget=120;
            UIViewController *match=GnoixFindPreviewControllerInTree(window.rootViewController,uuid,&budget);
            if(match)return match;
        }
    }
    return nil;
}

#else
static NSArray *GnoixSceneRenderInventory(NSString *targetUUID) { return @[]; }
static id GnoixFindPreviewController(NSString *uuid) { return nil; }
#endif

static BOOL GnoixAppendProbeEvent(NSString *event,NSDictionary *details) {
    Class logger=NSClassFromString(@"LCOrbitLog");
    SEL append=NSSelectorFromString(@"appendEvent:details:kind:");
    if(logger&&[logger respondsToSelector:append]) {
        BOOL written=((BOOL(*)(id,SEL,id,id,id))objc_msgSend)(logger,append,event,details,@"runtime");
        if(written)return YES;
        NSLog(@"[LCFloatingMenu] Gnoix diagnostic event %@ could not be persisted; logPath=%@",
              event,((id(*)(id,SEL,id))objc_msgSend)(logger,NSSelectorFromString(@"pathForKind:"),@"runtime"));
        return NO;
    }
    NSLog(@"[LCFloatingMenu] Gnoix diagnostic event %@: %@",event,details);
    return NO;
}
static BOOL GnoixPreviewProbeLogged=NO;
static BOOL GnoixTaskInventoryProbeLogged=NO;
static id GnoixPreviewImage(NSString *uuid) {
    if(!uuid.length)return nil;
    id bridge=GnoixBridge();
    NSArray *sessions=nil;
    id matched=GnoixFindSessionObject(bridge,uuid,&sessions);
    NSMutableArray *direct=[NSMutableArray array];
    NSArray *directNames=@[@"previewImageForSessionUUID:",@"snapshotForSessionUUID:",@"sessionPreviewForUUID:"];
    for(NSString *name in directNames)if([bridge respondsToSelector:NSSelectorFromString(name)])[direct addObject:name];
    if(!GnoixPreviewProbeLogged) {
        NSDictionary *probe=@{
            @"probeVersion":@2,
            @"probeTrigger":@"task-list-preview-resolution",
            @"bridgeClass":bridge?NSStringFromClass([bridge class]):@"none",
            @"sessionCollection":@(sessions!=nil),@"sessionCount":@(sessions.count),
            @"sessionCollectionClass":sessions.count?NSStringFromClass([sessions.firstObject class]):@"none",
            @"matchedSession":@(matched!=nil),
            @"sessionClass":matched?NSStringFromClass([matched class]):@"none",
            @"bridgeRuntimeMembers":GnoixRuntimeMemberNames(bridge?[bridge class]:Nil),
            @"sessionRuntimeMembers":GnoixRuntimeMemberNames(matched?[matched class]:Nil),
            @"runtimePreviewInventory":GnoixPreviewRuntimeInventory(),
            @"sceneRenderInventory":GnoixSceneRenderInventory(uuid),
            @"directImageSelectors":direct
        };
        GnoixPreviewProbeLogged=GnoixAppendProbeEvent(@"gnoix-preview-probe",probe);
    }
    if(matched) {
        for(NSString *key in @[@"livePreviewImage",@"previewImage",@"snapshotImage",@"screenshot",@"snapshot",@"thumbnail",@"preview",@"appSnapshot",@"windowSnapshot",@"taskSnapshot",@"image",@"contents",@"layer",@"window",@"view",@"surface",@"contentView"]) {
            id image=GnoixImageValue(GnoixReadObject(matched,key));if(image)return image;
        }
        id image=GnoixTryImageGetters(matched,GnoixRuntimeMemberNames([matched class]),0);
        if(image)return image;
    }
    NSArray *bridgeMembers=GnoixRuntimeMemberNames(bridge?[bridge class]:Nil);
    for(NSString *name in bridgeMembers) {
        NSString *lower=name.lowercaseString;
        if(!([lower containsString:@"preview"]||[lower containsString:@"snapshot"]||
             [lower containsString:@"image"]||[lower containsString:@"thumbnail"]))continue;
        if([name componentsSeparatedByString:@":"].count!=2)continue;
        SEL selector=NSSelectorFromString(name);
        Method method=class_getInstanceMethod([bridge class],selector);
        if(!method||method_getNumberOfArguments(method)!=3||!GnoixSelectorHasObjectReturn(method))continue;
        char *argument=method_copyArgumentType(method,2);
        BOOL objectArgument=argument&&(argument[0]=='@'||argument[0]=='#');
        free(argument);
        if(!objectArgument)continue;
        @try {
            id value=((id(*)(id,SEL,id))objc_msgSend)(bridge,selector,uuid);
            id image=GnoixImageValue(value);if(image)return image;
        } @catch(__unused NSException *exception) {}
    }
    for(NSString *name in direct) {
        SEL selector=NSSelectorFromString(name);
        Method method=class_getInstanceMethod([bridge class],selector);
        if(!method||method_getNumberOfArguments(method)!=3)continue;
        char returnType[8]={0};method_getReturnType(method,returnType,sizeof(returnType));
        if(returnType[0]!='@')continue;
        @try {
            id value=((id(*)(id,SEL,id))objc_msgSend)(bridge,selector,uuid);
            id image=GnoixImageValue(value);if(image)return image;
        } @catch(__unused NSException *exception) {}
    }
    return nil;
}
static NSString *GnoixSessionUUIDValue(id value) {
    if([value isKindOfClass:NSString.class] && [value length])return value;
    if([value isKindOfClass:NSUUID.class])return [value UUIDString];
    for(NSString *key in @[@"dataUUID",@"sessionUUID",@"uuid",@"dataUuid",@"identifier",@"id"]) {
        id candidate=GnoixReadObject(value,key);
        if([candidate isKindOfClass:NSString.class] && [candidate length])return candidate;
        if([candidate isKindOfClass:NSUUID.class])return [candidate UUIDString];
    }
    return nil;
}
static BOOL GnoixSessionSourceProbeLogged=NO;
static NSArray<NSString *> *GnoixRunningUUIDs(NSString **focusedUUID) {
    id bridge=GnoixBridge();
    // Support both the UUID-array API and the confirmed runningSessions API.
    id raw=GnoixValue(bridge,@"runningSessionUUIDs");
    NSString *source=@"runningSessionUUIDs";
    if(!raw) { raw=GnoixReadObject(bridge,@"runningSessions");source=@"runningSessions"; }
    id focused=GnoixValue(bridge,@"focusedSessionUUID");
    if(!focused)focused=GnoixReadObject(bridge,@"focusedSession");
    NSString *focusedValue=GnoixSessionUUIDValue(focused);
    if(focusedUUID)*focusedUUID=focusedValue;
    NSArray *items=nil;
    if([raw isKindOfClass:NSArray.class])items=raw;
    else if([raw isKindOfClass:NSSet.class])items=[raw allObjects];
    else if([raw isKindOfClass:NSOrderedSet.class])items=[raw array];
    else if([raw isKindOfClass:NSDictionary.class])items=[raw allValues];
    NSMutableOrderedSet<NSString *> *valid=[NSMutableOrderedSet orderedSet];
    if([raw isKindOfClass:NSDictionary.class]) {
        for(id key in [raw allKeys]) {
            NSString *uuid=GnoixSessionUUIDValue(key);
            if(uuid)[valid addObject:uuid];
        }
    }
    for(id item in items) {
        NSString *uuid=GnoixSessionUUIDValue(item);
        if(uuid)[valid addObject:uuid];
    }
    if(!GnoixSessionSourceProbeLogged) {
        NSDictionary *probe=@{
            @"probeVersion":@2,
            @"probeTrigger":@"running-task-enumeration",
            @"source":source,
            @"bridgeClass":bridge?NSStringFromClass([bridge class]):@"none",
            @"collectionClass":raw?NSStringFromClass([raw class]):@"none",
            @"collectionCount":@(items.count?:([raw isKindOfClass:NSDictionary.class]?[raw count]:0)),
            @"uuidCount":@(valid.count),
            @"focusedClass":focused?NSStringFromClass([focused class]):@"none",
            @"focusedUUIDAvailable":@(focusedValue.length>0),
            @"bridgeRuntimeMembers":GnoixRuntimeMemberNames(bridge?[bridge class]:Nil)
        };
        GnoixSessionSourceProbeLogged=GnoixAppendProbeEvent(@"gnoix-session-source-probe",probe);
    }
    return valid.array;
}
static NSUserDefaults *SharedDefaults(void) {
    // Match LiveContainer's LCUtils.appGroupUserDefault behavior: use the
    // app-group suite when available, otherwise fall back to standard defaults.
    // lcSharedDefaults may return nil when the suite cannot be resolved even
    // though the host's multitask UI classes are present.
    id defaults=Call(NSUserDefaults.class,@"lcSharedDefaults");
    if([defaults isKindOfClass:NSUserDefaults.class]) return defaults;
    Class sharedUtils=NSClassFromString(@"LCSharedUtils");
    id groupID=Call(sharedUtils,@"appGroupID");
    if([groupID isKindOfClass:NSString.class] && [groupID length]) {
        NSUserDefaults *suite=[[NSUserDefaults alloc] initWithSuiteName:groupID];
        if(suite) return suite;
    }
    return NSUserDefaults.standardUserDefaults;
}
static BOOL Fail(NSError **error,NSString *message) {
    if(error) *error=[NSError errorWithDomain:@"LCOrbitMultitask" code:1
        userInfo:@{NSLocalizedDescriptionKey:message}];
    return NO;
}
static Class LCResolveClass(NSString *name) {
    if(!name.length) return Nil;
    NSArray<NSString *> *names=@[name,[@"LiveContainer." stringByAppendingString:name],
        [@"LiveContainerSwiftUI." stringByAppendingString:name],[@"Gnoix." stringByAppendingString:name]];
    for(NSString *candidate in names) {
        Class cls=NSClassFromString(candidate);
        if(cls) return cls;
    }
    return Nil;
}
static Class NativeManager(void) { return LCResolveClass(@"MultitaskWindowManager"); }
static Class NativeMultitaskManager(void) { return LCResolveClass(@"MultitaskManager"); }
static void DismissTaskOverview(void) {
    Class switcher=NSClassFromString(@"LCOrbitTaskSwitcher");SEL dismiss=NSSelectorFromString(@"dismiss");
    if([switcher respondsToSelector:dismiss]) ((void(*)(id,SEL))objc_msgSend)(switcher,dismiss);
}
static NSString *CanonicalFolder(id path);
static NSDictionary *NativeTask(NSDictionary *guest) {
    if(![guest isKindOfClass:NSDictionary.class] ||
       ![guest[@"bundle"] isKindOfClass:NSString.class] ||
       ![guest[@"uuid"] isKindOfClass:NSString.class] ||
       ![guest[@"folder"] isKindOfClass:NSString.class]) return nil;
    Class manager=NativeManager();
    SEL descriptor=NSSelectorFromString(@"orbitTaskForBundleId:dataUUID:");
    if([manager respondsToSelector:descriptor]) {
        id value=((id(*)(id,SEL,id,id))objc_msgSend)(manager,descriptor,guest[@"bundle"],guest[@"uuid"]);
        if(![value isKindOfClass:NSDictionary.class] || ![value[@"running"] boolValue] ||
           ![value[@"bundle"] isEqual:guest[@"bundle"]] ||
           ![value[@"container"] isEqual:guest[@"uuid"]] ||
           ![CanonicalFolder(value[@"folder"]) isEqual:CanonicalFolder(guest[@"folder"])]) return nil;
        NSMutableDictionary *task=[value mutableCopy];
        task[@"backend"]=@"lc-native";
        task[@"active"]=@([value[@"active"] boolValue]);
        task[@"token"]=[value[@"token"] isKindOfClass:NSString.class] && [value[@"token"] length]?
            value[@"token"]:[NSString stringWithFormat:@"lc-native:%@:%@",guest[@"uuid"],value[@"sceneIdentifier"]?:@""];
        return task;
    }
    // Compatibility for stock LC native windows that predate the Orbit task
    // descriptor bridge. They can still be activated, but have no focus token.
    if([SharedDefaults() integerForKey:@"LCMultitaskMode"]!=1) return nil;
    SEL query=NSSelectorFromString(@"isUsingWithContainer:");
    Class legacy=NativeMultitaskManager();
    if(![legacy respondsToSelector:query] ||
       !((BOOL(*)(id,SEL,id))objc_msgSend)(legacy,query,guest[@"uuid"])) return nil;
    return @{@"running":@YES,@"bundle":guest[@"bundle"],@"container":guest[@"uuid"],
        @"folder":guest[@"folder"],@"active":@NO,@"backend":@"lc-native",
        @"token":[NSString stringWithFormat:@"lc-native:%@",guest[@"uuid"]]};
}
static BOOL TaskPathComponent(id value) {
    return [value isKindOfClass:NSString.class] && [value length] &&
        ![value isEqualToString:@"."] && ![value isEqualToString:@".."] &&
        [value rangeOfString:@"/"].location==NSNotFound && [value rangeOfString:@"\\"].location==NSNotFound;
}
static NSString *CanonicalFolder(id path) {
    if(![path isKindOfClass:NSString.class] || ![path length]) return nil;
    return [[path stringByStandardizingPath] stringByResolvingSymlinksInPath];
}
static BOOL MatchingNativeTask(NSDictionary *guest,NSDictionary *task) {
    NSString *folder=CanonicalFolder(guest[@"folder"]);
    return folder.length && [task[@"running"] boolValue] && [task[@"bundle"] isEqual:guest[@"bundle"]] &&
        [task[@"container"] isEqual:guest[@"uuid"]] && [folder isEqual:CanonicalFolder(task[@"folder"])];
}
static NSString *AutomaticPiPIdentity(NSDictionary *guest) {
    if(![guest isKindOfClass:NSDictionary.class] || [guest[@"builtin"] boolValue]) return nil;
    id identity=guest[@"identity"];
    if(![identity isKindOfClass:NSString.class]) return nil;
    NSArray *parts=[identity componentsSeparatedByString:@"/"];
    if(parts.count!=2 || ![@[@"private",@"shared"] containsObject:parts[0]] ||
       !TaskPathComponent(parts[1]) || ![parts[1] isEqual:guest[@"path"]]) return nil;
    return identity;
}
static void RefreshAutomaticPiP(void) {
    Class automatic=NSClassFromString(@"LCOrbitAutomaticPiP");
    SEL refresh=NSSelectorFromString(@"refresh");
    if([automatic respondsToSelector:refresh]) ((void(*)(id,SEL))objc_msgSend)(automatic,refresh);
}
static void SetVisible(id window,BOOL visible) {
    id scene=Call(window,@"appSceneVC");
    SEL pip=NSSelectorFromString(@"shouldIgnoreSceneUpdates");
    if([scene respondsToSelector:pip] && ((BOOL(*)(id,SEL))objc_msgSend)(scene,pip)) return;
    SEL selector=NSSelectorFromString(@"orbit_setVisible:");
    if([window respondsToSelector:selector]) ((void(*)(id,SEL,BOOL))objc_msgSend)(window,selector,visible);
}
static void FinishLaunch(NSUUID *token,NSNumber *pid,NSError *error) {
    if(PendingLaunch!=token) return;
    PendingLaunch=nil;
    PendingGuest=nil;
    if(!error && pid.intValue>0) { RefreshAutomaticPiP();return; }
    if(!error) Fail(&error,@"LC 未返回有效的多任务进程，请从 LC 检查应用。 ");
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskLaunchFailedNotification
        object:LCOrbitMultitask.class userInfo:@{@"error":error}];
}
@implementation LCOrbitMultitask
+ (BOOL)isEnabled {
    LCOrbitPreferences *defaults=[LCOrbitStorage preferences];
    id module=[defaults objectForKey:@"LCOrbit.module.FloatingMenu.enabled"];
    return [LCOrbitHost isHostUI] && (!module || [module boolValue]) && [defaults boolForKey:EnabledKey];
}
+ (BOOL)isManagingWindows {
    // Gnoix owns its native session windows; FloatingMenu only routes commands
    // through its public bridge and must never apply LC virtual-window hooks.
    if(UsesGnoixBackend()) return NO;
    return [self isEnabled] && ![self usesSystemMenu] && SharedDefaults() &&
        ([self usesAdaptiveSwitcher]?![self usesNativeTaskWindows]:[SharedDefaults() integerForKey:@"LCMultitaskMode"]==0);
}
+ (BOOL)usesAdaptiveSwitcher { return [[LCOrbitStorage preferences] integerForKey:SwitcherModeKey]==2; }
+ (BOOL)usesNativeTaskBackend {
    // Gnoix sessions are native tasks too, but deliberately do not use LC's
    // decorated-window manager and therefore never satisfy isManagingWindows.
    return UsesGnoixBackend() || [self usesNativeTaskWindows];
}
+ (BOOL)usesNativeTaskWindows {
    if(![self usesAdaptiveSwitcher]||[self taskSwitcherPresentation]!=1) return NO;
    Class manager=NativeManager();
    SEL supports=NSSelectorFromString(@"orbitSupportsNativeTaskWindows");
    SEL open=NSSelectorFromString(@"orbitOpenAppWindowWithDisplayName:bundleId:dataUUID:completionHandler:");
    SEL tasks=NSSelectorFromString(@"orbitRunningTasks");
    SEL descriptor=NSSelectorFromString(@"orbitTaskForBundleId:dataUUID:");
    SEL activate=NSSelectorFromString(@"orbitActivateTaskWithBundleId:dataUUID:");
    SEL home=NSSelectorFromString(@"orbitShowHome");
    if(![manager respondsToSelector:supports] ||
       !((BOOL(*)(id,SEL))objc_msgSend)(manager,supports)) return NO;
    return [manager respondsToSelector:open] && [manager respondsToSelector:tasks] &&
        [manager respondsToSelector:descriptor] && [manager respondsToSelector:activate] &&
        [manager respondsToSelector:home];
}
+ (NSInteger)taskSwitcherPresentation {
    id presentation=[[LCOrbitStorage preferences] objectForKey:SwitcherPresentationKey];
    if(presentation) return [presentation integerValue]==1?1:0;
    // Existing installs keep device-based behavior until the user chooses.
    Class device=NSClassFromString(@"UIDevice");
    id current=[device respondsToSelector:@selector(currentDevice)]?((id(*)(id,SEL))objc_msgSend)(device,@selector(currentDevice)):nil;
    NSInteger idiom=[current respondsToSelector:@selector(userInterfaceIdiom)]?
        ((NSInteger(*)(id,SEL))objc_msgSend)(current,@selector(userInterfaceIdiom)):0;
    return idiom==1?1:0;
}
+ (BOOL)setTaskSwitcherPresentation:(NSInteger)presentation error:(NSError **)error {
    if(presentation!=0&&presentation!=1) return Fail(error,@"未知的任务切换呈现方式。");
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return Fail(error,@"请在 LC 主界面选择任务切换呈现方式。");
    [[LCOrbitStorage preferences] setInteger:presentation forKey:SwitcherPresentationKey];
    NSError *writeError=[LCOrbitStorage lastError];
    if(writeError) { if(error) *error=writeError;return NO; }
    DismissTaskOverview();
    if([self respondsToSelector:@selector(refreshPresentation)]) [self refreshPresentation];
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification object:self];
    return YES;
}
+ (BOOL)usesSystemMenu {
    id mode=[[LCOrbitStorage preferences] objectForKey:SwitcherModeKey];
    return mode?[mode integerValue]==0:[[LCOrbitStorage preferences] boolForKey:SystemMenuKey];
}
+ (BOOL)shouldShowFloatingMenu {
    id module=[[LCOrbitStorage preferences] objectForKey:@"LCOrbit.module.FloatingMenu.enabled"];
    return (!module || [module boolValue]) && !([self isEnabled] && [self usesSystemMenu]);
}
+ (BOOL)setUseSystemMenu:(BOOL)system error:(NSError **)error {
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return Fail(error,@"请在 LC 主界面选择多任务菜单。");
    if(PendingLaunch) return Fail(error,@"应用正在启动，请稍后再选择多任务模式。");
    [[LCOrbitStorage preferences] setInteger:system?0:1 forKey:SwitcherModeKey];
    NSError *writeError=[LCOrbitStorage lastError];
    if(writeError) { if(error) *error=writeError;return NO; }
    DismissTaskOverview();
    if([self respondsToSelector:@selector(refreshPresentation)]) [self refreshPresentation];
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification object:self];
    RefreshAutomaticPiP();
    return YES;
}
+ (BOOL)setUseAdaptiveSwitcher:(BOOL)enabled error:(NSError **)error {
    if(!enabled) return [self setUseSystemMenu:NO error:error];
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return Fail(error,@"请在 LC 主界面选择多任务菜单。");
    if(PendingLaunch) return Fail(error,@"应用正在启动，请稍后再选择多任务模式。");
    [[LCOrbitStorage preferences] setInteger:2 forKey:SwitcherModeKey];
    NSError *writeError=[LCOrbitStorage lastError];
    if(writeError) { if(error) *error=writeError;return NO; }
    DismissTaskOverview();
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification object:self];
    if([self respondsToSelector:@selector(refreshPresentation)]) [self refreshPresentation];
    RefreshAutomaticPiP();
    return YES;
}
+ (BOOL)setEnabled:(BOOL)enabled error:(NSError **)error {
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return Fail(error,@"请在 LC 主界面调整全屏多任务。");
    if(PendingLaunch) return Fail(error,@"应用正在启动，请稍后再调整多任务模式。");
    DismissTaskOverview();
    LCOrbitPreferences *defaults=[LCOrbitStorage preferences];
    if(enabled) {
        // The independent host exposes GnoixMultitaskBridge instead of LC's
        // DecoratedAppSceneViewController / MultitaskDockManager classes.
        // Its native session manager is the backend; do not require LC hooks.
        if(UsesGnoixBackend()) {
            if(![self respondsToSelector:@selector(installHooksWithError:)] ||
               ![self installHooksWithError:error]) return NO;
        } else {
            if(!SharedDefaults() || ![self respondsToSelector:@selector(installHooksWithError:)])
                return Fail(error,@"当前宿主未提供可用的多任务接口。");
            if(![self installHooksWithError:error]) return NO;
        }
        [defaults setBool:YES forKey:EnabledKey];
        NSError *writeError=[LCOrbitStorage lastError];
        if(writeError) { if(error) *error=writeError;return NO; }
    } else {
        [defaults setBool:NO forKey:EnabledKey];
        NSError *writeError=[LCOrbitStorage lastError];
        if(writeError) { if(error) *error=writeError;return NO; }
        // Restore window presentation without changing user-owned LC preferences.
        if([self respondsToSelector:@selector(refreshPresentation)]) [self refreshPresentation];
    }
    // Old releases forced LC's backend and saved a snapshot. Its provenance is
    // ambiguous after manual edits; never replay it over the user's current value.
    [[LCOrbitHost hostDefaults] removeObjectForKey:PreviousModeKey];
    if(enabled && [self respondsToSelector:@selector(refreshPresentation)]) [self refreshPresentation];
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification object:self];
    RefreshAutomaticPiP();
    return YES;
}
+ (BOOL)automaticPiPEnabledForGuest:(NSDictionary *)guest {
    NSString *identity=AutomaticPiPIdentity(guest);
    id apps=[[LCOrbitStorage preferences] objectForKey:AutoPiPKey];
    return identity && [apps isKindOfClass:NSArray.class] && [apps containsObject:identity];
}
+ (BOOL)setAutomaticPiPEnabled:(BOOL)enabled forGuest:(NSDictionary *)guest error:(NSError **)error {
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return Fail(error,@"请在 LC 应用管理中设置自动画中画。");
    NSString *identity=AutomaticPiPIdentity(guest);
    if(!identity) return Fail(error,@"该项目不是可设置的 App。");
    id stored=[[LCOrbitStorage preferences] objectForKey:AutoPiPKey];
    NSMutableArray *apps=[stored isKindOfClass:NSArray.class]?[stored mutableCopy]:[NSMutableArray array];
    [apps removeObject:identity];
    if(enabled) [apps addObject:identity];
    [[LCOrbitStorage preferences] setObject:apps forKey:AutoPiPKey];
    NSError *writeError=[LCOrbitStorage lastError];
    if(writeError) { if(error) *error=writeError;return NO; }
    RefreshAutomaticPiP();
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification object:self];
    return YES;
}
+ (NSDictionary *)activeGuestForAutomaticPiP {
    if(!NSThread.isMainThread || ![self isEnabled]) return nil;
    id window=[self activeWindow],scene=Call(window,@"appSceneVC");
    SEL running=NSSelectorFromString(@"isAppRunning");
    if(![scene respondsToSelector:running] || !((BOOL(*)(id,SEL))objc_msgSend)(scene,running)) return nil;
    NSArray *inventory=Call(NSClassFromString(@"LCOrbitGuestService"),@"installedApps");
    for(LCOrbitTaskWindow *entry in TaskWindows) if(entry.window==window && entry.folder.length) {
        for(NSDictionary *guest in inventory) {
            if(AutomaticPiPIdentity(guest) && [entry.bundle isEqual:guest[@"path"]] &&
               [entry.folder isEqual:CanonicalFolder(guest[@"folder"])]) {
                // Settings belong to the App; the selected live window may use
                // a different container from the inventory's configured default.
                NSMutableDictionary *active=[guest mutableCopy];
                active[@"uuid"]=entry.container;
                return active;
            }
        }
    }
    return nil;
}
+ (NSArray *)windows {
    NSMutableArray *windows=[NSMutableArray array];
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        id window=entry.window;
        if(window) [windows addObject:window]; else [TaskWindows removeObject:entry];
    }
    return windows;
}
+ (NSArray<NSDictionary *> *)runningTasks {
    if(!NSThread.isMainThread || ![self isEnabled]) return @[];
    NSArray *inventory=Call(NSClassFromString(@"LCOrbitGuestService"),@"installedApps");
    return [self runningTasksForApps:inventory?:@[]];
}
+ (NSArray<NSDictionary *> *)runningTasksForApps:(NSArray<NSDictionary *> *)inventory {
    if(!NSThread.isMainThread || ![self isEnabled]) return @[];
    NSMutableArray *tasks=[NSMutableArray array];
    if(UsesGnoixBackend()) {
        NSString *focused=nil;
        NSArray<NSString *> *running=GnoixRunningUUIDs(&focused);
        // Probe the first real running session even when the app inventory does
        // not contain a matching UUID. The scene/presenter tree is independent
        // of the app-list projection and must not be gated by a card match.
        id firstRunningPreview=running.count?GnoixPreviewImage(running.firstObject):nil;
        // Keep the host's running-session order. The installed-app inventory
        // is catalog order, not the native multitasking recency/stack order.
        NSMutableDictionary<NSString *,NSDictionary *> *guestByUUID=[NSMutableDictionary dictionary];
        for(NSDictionary *guest in inventory) {
            NSString *uuid=[guest[@"uuid"] isKindOfClass:NSString.class]?guest[@"uuid"]:@"";
            if(uuid.length && ![guest[@"builtin"] boolValue] && ![guest[@"shared"] boolValue])
                guestByUUID[uuid]=guest;
        }
        NSUInteger matchedGuestCount=0;
        for(NSString *uuid in running) {
            NSDictionary *guest=guestByUUID[uuid];
            if(!guest)continue;
            NSMutableDictionary *task=[guest mutableCopy];
            task[@"native"]=@YES;
            task[@"backend"]=@"gnoix";
            task[@"active"]=@([uuid isEqualToString:focused]);
            matchedGuestCount++;
            id liveController=GnoixFindPreviewController(uuid);
            if(liveController)task[@"gnoixPreviewController"]=liveController;
            id preview=[uuid isEqualToString:running.firstObject]?firstRunningPreview:GnoixPreviewImage(uuid);
            if(preview)task[@"nativePreviewImage"]=preview;
            task[@"token"]=[NSString stringWithFormat:@"gnoix-native:%@:%@",uuid,guest[@"identity"]?:guest[@"path"]?:@""];
            [tasks addObject:task];
        }
        if(!GnoixTaskInventoryProbeLogged) {
            GnoixTaskInventoryProbeLogged=GnoixAppendProbeEvent(@"gnoix-task-inventory-probe",@{
                @"probeVersion":@2,
                @"inventoryCount":@(inventory.count),
                @"runningUUIDCount":@(running.count),
                @"matchedGuestCount":@(matchedGuestCount),
                @"taskCount":@(tasks.count),
                @"previewResolvedForFirstRunningSession":@(firstRunningPreview!=nil),
                @"liveSceneControllerMatched":@(tasks.count>0 &&
                    tasks.firstObject[@"gnoixPreviewController"]!=nil),
                @"activeUUIDAvailable":@(focused.length>0),
                @"hostBundleIdentifier":NSBundle.mainBundle.bundleIdentifier?:@""
            });
        }
        return tasks;
    }
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        id window=entry.window,scene=Call(window,@"appSceneVC");
        SEL running=NSSelectorFromString(@"isAppRunning");
        if(entry.closing || !window || ![scene respondsToSelector:running] || !((BOOL(*)(id,SEL))objc_msgSend)(scene,running)) continue;
        for(NSDictionary *guest in inventory) {
            if([guest[@"builtin"] boolValue] || ![entry.bundle isEqual:guest[@"path"]] ||
               ![entry.folder isEqual:CanonicalFolder(guest[@"folder"])]) continue;
            NSMutableDictionary *task=[guest mutableCopy];
            task[@"uuid"]=entry.container;task[@"window"]=window;task[@"token"]=entry.token;
            task[@"active"]=@(window==ActiveWindow);task[@"native"]=@NO;
            [tasks addObject:task];
            break;
        }
    }
    for(NSDictionary *guest in inventory) {
        if([guest[@"builtin"] boolValue]) continue;
        NSDictionary *native=NativeTask(guest);
        if(!MatchingNativeTask(guest,native)) continue;
        NSMutableDictionary *task=[guest mutableCopy];
        task[@"native"]=@YES;
        task[@"backend"]=native[@"backend"]?:@"lc-native";
        task[@"active"]=native[@"active"]?:@NO;
        task[@"token"]=native[@"token"]?:[NSString stringWithFormat:@"lc-native:%@",guest[@"uuid"]];
        task[@"sceneIdentifier"]=native[@"sceneIdentifier"]?:@"";
        [tasks addObject:task];
    }
    return tasks;
}
+ (id)nativePreviewForTask:(NSDictionary *)task {
    if(!NSThread.isMainThread||![task[@"backend"] isEqual:@"gnoix"]||![task[@"native"] boolValue])return nil;
    return GnoixPreviewImage([task[@"uuid"] isKindOfClass:NSString.class]?task[@"uuid"]:nil);
}
+ (NSDictionary *)currentTaskMatchingHandle:(NSDictionary *)handle {
    if(![handle isKindOfClass:NSDictionary.class] || ![handle[@"token"] isKindOfClass:NSString.class]) return nil;
    for(NSDictionary *task in [self runningTasks]) {
        if([task[@"token"] isEqual:handle[@"token"]] && [task[@"path"] isEqual:handle[@"path"]] &&
           [task[@"uuid"] isEqual:handle[@"uuid"]] && [CanonicalFolder(task[@"folder"]) isEqual:CanonicalFolder(handle[@"folder"])] &&
           [task[@"native"] isEqual:handle[@"native"]] && task[@"window"]==handle[@"window"]) return task;
    }
    return nil;
}
+ (BOOL)activateTask:(NSDictionary *)handle error:(NSError **)error {
    NSDictionary *task=[self currentTaskMatchingHandle:handle];
    if(!task) return Fail(error,@"这个任务已退出或重新启动，请重新打开任务切换。");
    BOOL isGnoix=[task[@"native"] boolValue] && [task[@"backend"] isEqual:@"gnoix"];
    BOOL alreadyActive=isGnoix && [task[@"active"] boolValue];
    if(isGnoix) {
        GnoixAppendProbeEvent(@"gnoix-task-activation",@{
            @"targetUUID":task[@"uuid"]?:@"",
            @"targetPath":task[@"path"]?:@"",
            @"taskActive":@(alreadyActive),
            @"action":alreadyActive?@"dismiss-overview-only":@"launch-or-toggle"
        });
    }
    DismissTaskOverview();
    if(alreadyActive)return YES;
    if([task[@"native"] boolValue]) {
        if([task[@"backend"] isEqual:@"gnoix"]) {
            id bridge=GnoixBridge();
            SEL launch=NSSelectorFromString(@"launchOrToggleAppWithFolderName:dataUUID:");
            if([bridge respondsToSelector:launch]) {
                ((void(*)(id,SEL,id,id))objc_msgSend)(bridge,launch,task[@"path"],task[@"uuid"]);
                return YES;
            }
        } else {
            Class manager=NativeManager();
            SEL activate=NSSelectorFromString(@"orbitActivateTaskWithBundleId:dataUUID:");
            if([manager respondsToSelector:activate] &&
               ((BOOL(*)(id,SEL,id,id))objc_msgSend)(manager,activate,task[@"bundle"],task[@"uuid"])) return YES;
            SEL legacy=NSSelectorFromString(@"openExistingAppWindowWithDataUUID:");
            if([manager respondsToSelector:legacy] &&
               ((BOOL(*)(id,SEL,id))objc_msgSend)(manager,legacy,task[@"uuid"])) return YES;
        }
    } else {
        id window=task[@"window"];SEL activate=NSSelectorFromString(@"orbit_activate");
        if([window respondsToSelector:activate]) { ((void(*)(id,SEL))objc_msgSend)(window,activate);return YES; }
    }
    return Fail(error,@"应用窗口暂不可激活，请稍后重试。");
}
+ (BOOL)closeTask:(NSDictionary *)handle error:(NSError **)error {
    NSDictionary *task=[self currentTaskMatchingHandle:handle];
    return task?[self closeGuest:task error:error]:Fail(error,@"这个任务已退出或重新启动，没有关闭其他任务。");
}
+ (BOOL)closeTaskFromOverview:(NSDictionary *)handle error:(NSError **)error {
    NSDictionary *task=[self currentTaskMatchingHandle:handle];
    if(!task || ([task[@"native"] boolValue] &&
        ![task[@"backend"] isEqual:@"gnoix"] && ![task[@"backend"] isEqual:@"lc-native"]))
        return Fail(error,@"这个任务已退出或发生变化。");
    return [self closeGuest:task dismissOverview:NO error:error];
}
+ (id)activeWindow { return [self isEnabled]?ActiveWindow:nil; }
+ (void)recordWindow:(id)window bundle:(NSString *)bundle container:(NSString *)container {
    if(!window || !TaskPathComponent(bundle) || !TaskPathComponent(container)) return;
    if(!TaskWindows) TaskWindows=[NSMutableArray array];
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        if(!entry.window) [TaskWindows removeObject:entry];
        else if(entry.window==window) return;
    }
    LCOrbitTaskWindow *entry=[LCOrbitTaskWindow new];entry.window=window;entry.token=NSUUID.UUID.UUIDString;
    if([PendingGuest[@"path"] isEqual:bundle] && [PendingGuest[@"uuid"] isEqual:container])
        entry.folder=CanonicalFolder(PendingGuest[@"folder"]);
    if(!entry.folder) {
        Class utils=NSClassFromString(@"LCSharedUtils");
        SEL find=NSSelectorFromString(@"findBundleWithBundleId:isSharedAppOut:");
        if([utils respondsToSelector:find]) {
            bool shared=false;
            NSBundle *bundleInfo=((id(*)(id,SEL,id,bool*))objc_msgSend)(utils,find,bundle,&shared);
            entry.folder=CanonicalFolder(bundleInfo.bundlePath);
        }
    }
    entry.bundle=bundle;entry.container=container;[TaskWindows addObject:entry];
}
+ (void)forgetWindow:(id)window {
    BOOL changed=NO;
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        if(!entry.window || entry.window==window) {
            [TaskWindows removeObject:entry];
            changed=YES;
        }
    }
    if(ActiveWindow==window) { ActiveWindow=nil;changed=YES; }
    // Module shutdown calls forgetWindow:nil even if no weak entry expired.
    // Reconcile the auto-PiP opt-in immediately in that case as well.
    RefreshAutomaticPiP();
    if(changed) {
        // Scene cleanup may still be running. Redraw after LC finishes it.
        dispatch_async(dispatch_get_main_queue(), ^{
            NSDictionary *info=window?@{@"exitedWindow":window}:nil;
            [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskConfigurationChangedNotification
                object:self userInfo:info];
        });
    }
}
+ (void)didActivateWindow:(id)window {
    if(![self isEnabled]) return;
    if([self isManagingWindows]) for(id other in [self windows]) if(other!=window) SetVisible(other,NO);
    ActiveWindow=window;
    RefreshAutomaticPiP();
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskMenuRequestedNotification
        object:self userInfo:@{@"expanded":@NO}];
}
+ (void)didHideWindow:(id)window {
    if(ActiveWindow!=window) return;
    ActiveWindow=nil;
    RefreshAutomaticPiP();
    if([self isEnabled]) [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskMenuRequestedNotification
        object:self userInfo:@{@"expanded":@NO}];
}
+ (void)requestMenu {
    if(!NSThread.isMainThread || ![self isEnabled] || [self usesSystemMenu]) return;
    [NSNotificationCenter.defaultCenter postNotificationName:LCOrbitMultitaskMenuRequestedNotification
        object:self userInfo:@{@"expanded":@YES}];
}
+ (BOOL)isCurrentGuest:(NSDictionary *)guest {
    if(![self isEnabled] || [guest[@"builtin"] boolValue]) return NO;
    if(UsesGnoixBackend()) {
        if([guest[@"shared"] boolValue]) return NO;
        NSString *focused=nil;
        GnoixRunningUUIDs(&focused);
        return focused.length && [focused isEqualToString:guest[@"uuid"]];
    }
    NSDictionary *native=NativeTask(guest);
    if(MatchingNativeTask(guest,native)) return [native[@"active"] boolValue];
    for(LCOrbitTaskWindow *entry in TaskWindows)
        if(entry.window && entry.window==ActiveWindow && [entry.bundle isEqual:guest[@"path"]] &&
           [entry.container isEqual:guest[@"uuid"]] && [entry.folder isEqual:CanonicalFolder(guest[@"folder"])]) return YES;
    return NO;
}
// Use LC's own PiPManager rather than creating another AVKit controller.
// Only explicit user taps request PiP; switching apps never starts it silently.
+ (BOOL)togglePiPForActiveWindow:(NSError **)error {
    if(!NSThread.isMainThread || ![self isEnabled] || ![LCOrbitHost isHostUI])
        return Fail(error,@"请在 LC 多任务界面使用画中画。");
    if(@available(iOS 16.0,*)) {} else return Fail(error,@"此系统不支持 LC 画中画。");
    DismissTaskOverview();
    id window=[self activeWindow];
    id scene=Call(window,@"appSceneVC");
    SEL running=NSSelectorFromString(@"isAppRunning");
    if(!window || ![scene respondsToSelector:running] ||
       !((BOOL(*)(id,SEL))objc_msgSend)(scene,running))
        return Fail(error,@"没有正在播放的前台任务，请先打开目标 App。");
    Class manager=NSClassFromString(@"PiPManager");
    id pip=Call(manager,@"shared");
    SEL inspect=NSSelectorFromString(@"isPiPWithDecoratedVC:");
    SEL begin=NSSelectorFromString(@"startPiPWithVC:");
    SEL stop=NSSelectorFromString(@"stopPiP");
    if(!pip || ![pip respondsToSelector:inspect] ||
       ![pip respondsToSelector:begin] || ![pip respondsToSelector:stop])
        return Fail(error,@"当前 LC 未提供兼容的画中画管理器。");
    if(((BOOL(*)(id,SEL,id))objc_msgSend)(pip,inspect,window))
        ((void(*)(id,SEL))objc_msgSend)(pip,stop);
    else ((void(*)(id,SEL,id))objc_msgSend)(pip,begin,scene);
    return YES;
}
+ (BOOL)isPiPActive {
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI]) return NO;
    id manager=Call(NSClassFromString(@"PiPManager"),@"shared");
    SEL active=NSSelectorFromString(@"isPiP");
    return [manager respondsToSelector:active] &&
        ((BOOL(*)(id,SEL))objc_msgSend)(manager,active);
}
+ (BOOL)stopPiPIfActive:(NSError **)error {
    if(!NSThread.isMainThread || ![LCOrbitHost isHostUI])
        return Fail(error,@"请从 LC 主界面关闭画中画。");
    id manager=Call(NSClassFromString(@"PiPManager"),@"shared");
    SEL stop=NSSelectorFromString(@"stopPiP");
    if(!manager || ![manager respondsToSelector:stop])
        return Fail(error,@"当前 LC 未提供画中画关闭接口。");
    if(![self isPiPActive]) return Fail(error,@"画中画已经关闭。");
    ((void(*)(id,SEL))objc_msgSend)(manager,stop);
    return YES;
}
+ (void)showHome {
    if(![self isEnabled]) return;
    DismissTaskOverview();
    if(UsesGnoixBackend()) {
        id bridge=GnoixBridge();
        SEL minimize=NSSelectorFromString(@"minimizeAllSessions");
        if([bridge respondsToSelector:minimize])
            ((void(*)(id,SEL))objc_msgSend)(bridge,minimize);
        return;
    }
    if([self usesNativeTaskWindows]) {
        Class manager=NativeManager();
        SEL home=NSSelectorFromString(@"orbitShowHome");
        if([manager respondsToSelector:home] &&
           ((BOOL(*)(id,SEL))objc_msgSend)(manager,home)) return;
    }
    if([SharedDefaults() integerForKey:@"LCMultitaskMode"]==1) {
        Class service=NSClassFromString(@"LCOrbitGuestService");
        SEL home=NSSelectorFromString(@"launchGuestPath:uuid:error:");
        if([service respondsToSelector:home])
            ((BOOL(*)(id,SEL,id,id,NSError **))objc_msgSend)(service,home,@"ui",nil,NULL);
    }
    for(id window in [self windows]) SetVisible(window,NO);
    ActiveWindow=nil;
    RefreshAutomaticPiP();
}
+ (BOOL)isRunningGuest:(NSDictionary *)guest {
    if(!NSThread.isMainThread || ![self isEnabled] || ![guest isKindOfClass:NSDictionary.class] ||
       !TaskPathComponent(guest[@"path"]) || !TaskPathComponent(guest[@"uuid"])) return NO;
    NSString *folder=CanonicalFolder(guest[@"folder"]);
    if(!folder.length) return NO;
    if(UsesGnoixBackend()) {
        return ![guest[@"shared"] boolValue] &&
            [GnoixRunningUUIDs(NULL) containsObject:guest[@"uuid"]];
    }
    if(MatchingNativeTask(guest,NativeTask(guest))) return YES;
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        id window=entry.window;
        if(!window || ![entry.bundle isEqual:guest[@"path"]] ||
           ![entry.container isEqual:guest[@"uuid"]] || ![entry.folder isEqual:folder]) continue;
        id scene=Call(window,@"appSceneVC");
        SEL isRunning=NSSelectorFromString(@"isAppRunning");
        if([scene respondsToSelector:isRunning] &&
           ((BOOL(*)(id,SEL))objc_msgSend)(scene,isRunning) &&
           [window respondsToSelector:NSSelectorFromString(@"closeWindow")]) return YES;
    }
    return NO;
}
+ (BOOL)closeGuest:(NSDictionary *)guest error:(NSError **)error {
    return [self closeGuest:guest dismissOverview:YES error:error];
}
+ (BOOL)closeGuest:(NSDictionary *)guest dismissOverview:(BOOL)dismissOverview error:(NSError **)error {
    if(![self isRunningGuest:guest]) return Fail(error,@"目标任务未运行或身份已变化，未关闭其他任务。");
    if(dismissOverview) DismissTaskOverview();
    if(UsesGnoixBackend()) {
        id bridge=GnoixBridge();
        SEL terminate=NSSelectorFromString(@"terminateSessionWithDataUUID:");
        if(![bridge respondsToSelector:terminate])
            return Fail(error,@"独立宿主没有提供结束指定会话的接口。");
        ((void(*)(id,SEL,id))objc_msgSend)(bridge,terminate,guest[@"uuid"]);
        return YES;
    }
    if(MatchingNativeTask(guest,NativeTask(guest))) {
        Class manager=NativeManager();
        SEL close=NSSelectorFromString(@"orbitCloseTaskWithBundleId:dataUUID:");
        if([manager respondsToSelector:close] &&
           ((BOOL(*)(id,SEL,id,id))objc_msgSend)(manager,close,guest[@"bundle"],guest[@"uuid"])) return YES;
        return Fail(error,@"当前 LC 未能关闭指定的原生任务窗口。");
    }
    NSString *folder=CanonicalFolder(guest[@"folder"]);
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        id window=entry.window;
        if(!window || ![entry.bundle isEqual:guest[@"path"]] ||
           ![entry.container isEqual:guest[@"uuid"]] || ![entry.folder isEqual:folder]) continue;
        // Never substitute the active task if this target has already exited.
        id scene=Call(window,@"appSceneVC");
        SEL isRunning=NSSelectorFromString(@"isAppRunning"), close=NSSelectorFromString(@"closeWindow");
        if(entry.closing) return Fail(error,@"应用正在关闭，请稍后重试。");
        if(![scene respondsToSelector:isRunning] ||
           !((BOOL(*)(id,SEL))objc_msgSend)(scene,isRunning) ||
           ![window respondsToSelector:close]) break;
        entry.closing=YES;
        ((void(*)(id,SEL))objc_msgSend)(window,close);
        return YES;
    }
    return Fail(error,@"目标任务已退出，未执行关闭操作。");
}
+ (BOOL)closeCurrentGuest {
    id window=[self activeWindow];SEL close=NSSelectorFromString(@"closeWindow");
    if(!window || ![window respondsToSelector:close]) return NO;
    ((void(*)(id,SEL))objc_msgSend)(window,close);
    return YES;
}
+ (BOOL)launchGuest:(NSDictionary *)guest error:(NSError **)error {
    if(!NSThread.isMainThread || ![self isEnabled]) return Fail(error,@"全屏多任务仅在已启用的 LC 宿主中可用。");
    if(![guest isKindOfClass:NSDictionary.class] || !TaskPathComponent(guest[@"path"]) ||
       !TaskPathComponent(guest[@"uuid"]) || !CanonicalFolder(guest[@"folder"]) ||
       ![guest[@"launchable"] boolValue] || [guest[@"builtin"] boolValue])
        return Fail(error,@"应用暂不可多任务启动，请先从 LC 启动。");
    if(PendingLaunch) return Fail(error,@"另一个应用正在启动，请稍后再试。");
    DismissTaskOverview();
    if(UsesGnoixBackend()) {
        // Upstream's Gnoix bridge accepts folderName + dataUUID, not a scope
        // path. Never route a shared install through an ambiguous private path.
        if([guest[@"shared"] boolValue])
            return Fail(error,@"独立宿主公开的会话接口暂不支持共享安装目录，未启动可能同名的私有 App。");
        // Revalidate the exact installed entry immediately before handing its
        // folder/data UUID to the independent host. Never launch by bundle ID.
        NSDictionary *fresh=nil;
        for(NSDictionary *candidate in [NSClassFromString(@"LCOrbitGuestService") respondsToSelector:NSSelectorFromString(@"installedApps")] ?
            ((id(*)(id,SEL))objc_msgSend)(NSClassFromString(@"LCOrbitGuestService"),NSSelectorFromString(@"installedApps")) : @[]) {
            if([candidate[@"identity"] isEqual:guest[@"identity"]] &&
               [candidate[@"folder"] isEqual:guest[@"folder"]] &&
               [candidate[@"path"] isEqual:guest[@"path"]] &&
               [candidate[@"uuid"] isEqual:guest[@"uuid"]]) { fresh=candidate; break; }
        }
        if(!fresh || ![fresh[@"launchable"] boolValue])
            return Fail(error,@"目标应用记录已变化或不可启动，请刷新应用列表。");
        id bridge=GnoixBridge();
        SEL launch=NSSelectorFromString(@"launchOrToggleAppWithFolderName:dataUUID:");
        if(![bridge respondsToSelector:launch])
            return Fail(error,@"独立宿主没有提供应用启动/切换接口。");
        ((void(*)(id,SEL,id,id))objc_msgSend)(bridge,launch,fresh[@"path"],fresh[@"uuid"]);
        return YES;
    }
    NSDictionary *native=NativeTask(guest);
    if(native) {
        if(!MatchingNativeTask(guest,native)) return Fail(error,@"系统任务尚未就绪或应用作用域已变化，请稍后重试。");
        Class manager=NativeManager();
        SEL activate=NSSelectorFromString(@"orbitActivateTaskWithBundleId:dataUUID:");
        if([manager respondsToSelector:activate] &&
           ((BOOL(*)(id,SEL,id,id))objc_msgSend)(manager,activate,guest[@"bundle"],guest[@"uuid"])) return YES;
        SEL legacy=NSSelectorFromString(@"openExistingAppWindowWithDataUUID:");
        if([manager respondsToSelector:legacy] &&
           ((BOOL(*)(id,SEL,id))objc_msgSend)(manager,legacy,guest[@"uuid"])) return YES;
        return Fail(error,@"LC 未能重新激活该原生自适应任务窗口。");
    }
    if(![self usesAdaptiveSwitcher] && ![self usesSystemMenu] && [SharedDefaults() integerForKey:@"LCMultitaskMode"]!=0)
        return Fail(error,@"微珠全屏多任务需要虚拟窗口，请在 LC 多任务设置中选择虚拟窗口；系统模式保留 LC 当前设置。");
    for(LCOrbitTaskWindow *entry in [TaskWindows copy]) {
        if(!entry.window || ![entry.bundle isEqual:guest[@"path"]] || ![entry.container isEqual:guest[@"uuid"]]) continue;
        if(![entry.folder isEqual:CanonicalFolder(guest[@"folder"])])
            return Fail(error,@"同名容器已有其他作用域的任务，请从 LC 原入口处理。");
        if(entry.closing) return Fail(error,@"应用正在关闭，请稍后重试。");
        id scene=Call(entry.window,@"appSceneVC");
        SEL running=NSSelectorFromString(@"isAppRunning"), activate=NSSelectorFromString(@"orbit_activate");
        if(![scene respondsToSelector:running] || !((BOOL(*)(id,SEL))objc_msgSend)(scene,running) ||
           ![entry.window respondsToSelector:activate]) return Fail(error,@"应用窗口尚未就绪，请稍后再试。");
        ((void(*)(id,SEL))objc_msgSend)(entry.window,activate);
        return YES;
    }
    Class sharedUtils=NSClassFromString(@"LCSharedUtils");
    SEL owner=NSSelectorFromString(@"getContainerUsingLCSchemeWithFolderName:");
    if(![sharedUtils respondsToSelector:owner]) return Fail(error,@"当前 LC 无法检查容器占用状态，请使用 LC 原入口启动。");
    if([((id(*)(id,SEL,id))objc_msgSend)(sharedUtils,owner,guest[@"uuid"]) length])
        return Fail(error,@"此容器已在其他 LC 或任务中运行，请从 LC 原入口切回。");
    Class utils=NSClassFromString(@"LCUtils");
    SEL launch=NSSelectorFromString(@"launchMultitaskGuestApp:completionHandler:");
    if([self usesNativeTaskWindows]) {
        Class manager=NativeManager();
        SEL open=NSSelectorFromString(@"orbitOpenAppWindowWithDisplayName:bundleId:dataUUID:completionHandler:");
        if(![manager respondsToSelector:open])
            return Fail(error,@"当前 LC 未提供原生自适应多任务窗口接口。");
        Class sharedUtils=NSClassFromString(@"LCSharedUtils");
        SEL resolve=NSSelectorFromString(@"findBundleWithBundleId:isSharedAppOut:");
        bool shared=false;
        id resolved=[sharedUtils respondsToSelector:resolve]?
            ((id(*)(id,SEL,id,bool*))objc_msgSend)(sharedUtils,resolve,guest[@"bundle"],&shared):nil;
        if(![CanonicalFolder(Call(resolved,@"bundlePath")) isEqual:CanonicalFolder(guest[@"folder"])])
            return Fail(error,@"目标 App 的作用域与 LC 解析结果不一致，未启动其他同名应用。");
        NSUUID *token=NSUUID.UUID;PendingLaunch=token;PendingGuest=[guest copy];
        void (^completion)(NSNumber *,NSError *)=^(NSNumber *pid,NSError *failure) {
            if(NSThread.isMainThread) FinishLaunch(token,pid,failure);
            else dispatch_async(dispatch_get_main_queue(),^{FinishLaunch(token,pid,failure);});
        };
        // This LC bridge explicitly marks the scene adaptive. The older
        // openAppWindow... selector creates a non-adaptive native window.
        ((void(*)(id,SEL,id,id,id,id))objc_msgSend)(manager,open,
            guest[@"title"]?:guest[@"path"],guest[@"bundle"],guest[@"uuid"],completion);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
            if(PendingLaunch==token) { NSError *timeout=nil;Fail(&timeout,@"原生自适应窗口启动超时，请从 LC 检查应用状态。");FinishLaunch(token,nil,timeout); }
        });
        return YES;
    }
    if(![utils respondsToSelector:launch] || ![Call(utils,@"liveProcessBundleIdentifier") length])
        return Fail(error,@"未找到 LC 多任务启动接口或 LiveProcess 扩展，请检查 LC 安装。");
    NSUserDefaults *defaults=NSUserDefaults.standardUserDefaults;
    if([defaults objectForKey:@"selected"] || [defaults objectForKey:@"selectedContainer"])
        return Fail(error,@"LC 中已有待处理的启动请求，请稍后再试。");
    [defaults setBool:NO forKey:@"LCOpenSideStore"];
    [defaults removeObjectForKey:@"launchAppUrlScheme"];
    [defaults setObject:guest[@"path"] forKey:@"selected"];
    [defaults setObject:guest[@"uuid"] forKey:@"selectedContainer"];
    NSUUID *token=NSUUID.UUID;PendingLaunch=token;PendingGuest=[guest copy];
    void (^completion)(NSNumber *,NSError *)=^(NSNumber *pid,NSError *failure) {
        if(NSThread.isMainThread) FinishLaunch(token,pid,failure);
        else dispatch_async(dispatch_get_main_queue(),^{FinishLaunch(token,pid,failure);});
    };
    ((void(*)(id,SEL,id,id))objc_msgSend)(utils,launch,guest[@"title"]?:guest[@"path"],completion);
    // LCUtils consumes both keys synchronously. Do not leave restart selections on error.
    if([[defaults stringForKey:@"selected"] isEqual:guest[@"path"]] &&
       [[defaults stringForKey:@"selectedContainer"] isEqual:guest[@"uuid"]]) {
        [defaults removeObjectForKey:@"selected"];[defaults removeObjectForKey:@"selectedContainer"];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        if(PendingLaunch==token) {
            NSError *timeout=nil;Fail(&timeout,@"多任务启动超时，请从 LC 检查应用状态。");
            FinishLaunch(token,nil,timeout);
        }
    });
    return YES;
}
@end
