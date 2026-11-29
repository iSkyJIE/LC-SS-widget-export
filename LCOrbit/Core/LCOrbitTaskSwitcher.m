#import "LCOrbitTaskSwitcher.h"
#import "LCOrbitMultitask.h"
#import "LCOrbitStorage.h"
#import <objc/message.h>
#import <QuartzCore/QuartzCore.h>
#import <math.h>

static NSString *TaskStringFromCATransform3D(CATransform3D t);

static id TaskObject(id object,SEL selector) {
    return [object respondsToSelector:selector]?((id(*)(id,SEL))objc_msgSend)(object,selector):nil;
}
// 0 means closest to the home-indicator safe area; larger values lift the Dock.
// Read once when the overview opens instead of loading preferences during layout.
// A low-power switcher option. One real scene stays live; other cards render
// static app icons without ever un-hiding or resizing their remote windows.
static BOOL TaskActivePreviewOnly(void) {
    id stored=[[LCOrbitStorage preferences] objectForKey:@"LCFloatingMenu.adaptiveActivePreviewOnly"];
    return stored?[stored boolValue]:NO;
}
static CGFloat TaskDockBottomGap(void) {
    id stored=[[LCOrbitStorage preferences] objectForKey:@"LCFloatingMenu.adaptiveDockBottomGap"];
    CGFloat gap=stored?[stored doubleValue]:4;
    return isfinite(gap)?fmax(0,fmin(80,gap)):4;
}
// The drawer's 弹出动画 setting, read the same way the drawer itself reads it:
// 0 = one after another, 1 = all at once, 2 = no animation at all.
static NSInteger TaskPopMode(void) {
    id stored=[[LCOrbitStorage preferences] objectForKey:@"LCFloatingMenu.popAnimation"];
    CGFloat value=stored?[stored doubleValue]:0;
    if(!isfinite(value))return 0;
    return value<.5?0:(value<1.5?1:2);
}
// One overview element fading in after the others, so the switcher mirrors the
// drawer's staggered pop-in. The model alpha stays at its final value and the
// backwards fill holds the first frame hidden while the delay runs.
static void TaskFadeInLayer(CALayer *layer,CFTimeInterval delay) {
    if(!layer)return;
    CABasicAnimation *fade=[CABasicAnimation animationWithKeyPath:@"opacity"];
    fade.fromValue=@0;fade.toValue=@1;fade.duration=.26;
    fade.timingFunction=[CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    fade.beginTime=[layer convertTime:CACurrentMediaTime() fromLayer:nil]+delay;
    fade.fillMode=kCAFillModeBackwards;
    [layer addAnimation:fade forKey:@"task.stagger.in"];
}
static BOOL TaskUsesPiP(UIViewController *window) {
    id scene=TaskObject(window,NSSelectorFromString(@"appSceneVC"));
    SEL ignoreSelector=NSSelectorFromString(@"shouldIgnoreSceneUpdates");
    return [scene respondsToSelector:ignoreSelector] && ((BOOL(*)(id,SEL))objc_msgSend)(scene,ignoreSelector);
}
static UIView *TaskGeometryViewForController(UIViewController *controller) {
    UIView *view=controller.view;
    if([NSStringFromClass(controller.class) containsString:@"LCMultitaskSceneViewController"]) {
        for(UIView *ancestor=view.superview;ancestor;ancestor=ancestor.superview)
            if([NSStringFromClass(ancestor.class) containsString:@"GnoixFloatingWindowCardView"])
                return ancestor;
    }
    return view;
}
static UIView *TaskFirstResponder(UIView *view) {
    if(view.isFirstResponder) return view;
    for(UIView *child in view.subviews) { UIView *responder=TaskFirstResponder(child);if(responder)return responder; }
    return nil;
}
static CGRect TaskConvertRectBetweenViews(UIView *source,CGRect rect,UIView *destination) {
    UIWindow *sourceWindow=source.window;
    UIWindow *destinationWindow=destination.window;
    if(!source||!destination||!sourceWindow||!destinationWindow||
       sourceWindow.windowScene!=destinationWindow.windowScene)return CGRectNull;
    if(sourceWindow==destinationWindow)
        return [destination convertRect:rect fromView:source];
    // UIView conversion is only defined inside one UIWindow. Convert through
    // UIWindow's screen/window coordinate bridge for Gnoix's separate overlay.
    CGRect sourceWindowRect=[source convertRect:rect toView:nil];
    CGRect destinationWindowRect=[destinationWindow convertRect:sourceWindowRect fromWindow:sourceWindow];
    return [destination convertRect:destinationWindowRect fromView:nil];
}

static BOOL TaskPlacementProbeLogged=NO;
static BOOL TaskGestureHierarchyProbeLogged=NO;
static BOOL TaskAppendPlacementProbe(NSString *event,NSDictionary *details) {
    Class logger=NSClassFromString(@"LCOrbitLog");
    SEL append=NSSelectorFromString(@"appendEvent:details:kind:");
    if(logger&&[logger respondsToSelector:append])
        return ((BOOL(*)(id,SEL,id,id,id))objc_msgSend)(logger,append,event,details,@"runtime");
    return NO;
}

static BOOL SameGuest(NSDictionary *app,NSDictionary *task) {
    return [app[@"path"] isEqual:task[@"path"]]&&[app[@"uuid"] isEqual:task[@"uuid"]]&&[app[@"folder"] isEqual:task[@"folder"]];
}

static void SuppressLayerInput(CALayer *layer,NSMapTable<CALayer *,NSNumber *> *saved) {
    SEL get=NSSelectorFromString(@"allowsHitTesting"),set=NSSelectorFromString(@"setAllowsHitTesting:");
    if([layer respondsToSelector:get]&&[layer respondsToSelector:set]) {
        if(![saved objectForKey:layer])
            [saved setObject:@(((BOOL(*)(id,SEL))objc_msgSend)(layer,get)) forKey:layer];
        ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,set,NO);
    }
}

static void SuppressRemoteLayers(CALayer *layer,Class hostClass,NSMapTable<CALayer *,NSNumber *> *saved) {
    if([layer isKindOfClass:hostClass])SuppressLayerInput(layer,saved);
    for(CALayer *child in layer.sublayers)SuppressRemoteLayers(child,hostClass,saved);
}
static void TaskAppendRemoteLayerProbe(CALayer *layer,NSString *path,NSMutableArray *items,NSUInteger *budget,NSUInteger depth) {
    if(!layer||!*budget||depth>12)return;
    (*budget)--;
    NSString *cls=NSStringFromClass(layer.class)?:@"";
    BOOL supportsHitTesting=[layer respondsToSelector:NSSelectorFromString(@"allowsHitTesting")];
    BOOL remoteLayer=[cls containsString:@"Host"]||[cls containsString:@"Context"]||[cls containsString:@"Scene"];
    NSMutableDictionary *entry=[@{
        @"path":path?:@"",
        @"class":cls,
        @"zPosition":@(layer.zPosition),
        @"bounds":NSStringFromCGRect(layer.bounds),
        @"supportsAllowsHitTesting":@(supportsHitTesting)
    } mutableCopy];
    if(supportsHitTesting)
        entry[@"allowsHitTesting"]=@(((BOOL(*)(id,SEL))objc_msgSend)(layer,NSSelectorFromString(@"allowsHitTesting")));
    if(remoteLayer||depth==0) {
        entry[@"remoteOrSceneLayer"]=@(remoteLayer);
        entry[@"frame"]=NSStringFromCGRect(layer.frame);
        entry[@"position"]=NSStringFromCGPoint(layer.position);
        entry[@"anchorPoint"]=NSStringFromCGPoint(layer.anchorPoint);
        entry[@"transform"]=TaskStringFromCATransform3D(layer.transform);
        entry[@"sublayerTransform"]=TaskStringFromCATransform3D(layer.sublayerTransform);
        entry[@"hidden"]=@(layer.hidden);
        entry[@"opacity"]=@(layer.opacity);
        entry[@"masksToBounds"]=@(layer.masksToBounds);
        CALayer *presentation=(CALayer *)layer.presentationLayer;
        if(presentation) {
            entry[@"presentationBounds"]=NSStringFromCGRect(presentation.bounds);
            entry[@"presentationPosition"]=NSStringFromCGPoint(presentation.position);
            entry[@"presentationTransform"]=TaskStringFromCATransform3D(presentation.transform);
        }
    }
    [items addObject:entry];
    NSUInteger index=0;
    for(CALayer *child in layer.sublayers) {
        if(!*budget)break;
        TaskAppendRemoteLayerProbe(child,[NSString stringWithFormat:@"%@/L%lu",path?:@"",(unsigned long)index++],items,budget,depth+1);
    }
}

@interface LCOrbitTaskPlacement : NSObject
@property(nonatomic,strong) UIViewController *controller;
@property(nonatomic,strong) UIView *view;
@property(nonatomic,strong) UIView *contentView;
@property(nonatomic,strong) UIView *parent;
@property(nonatomic,strong) UIView *shadow;
@property(nonatomic,strong) NSArray<NSLayoutConstraint *> *externalConstraints;
@property(nonatomic) CGRect originalFrame;
@property(nonatomic) CGPoint center;
@property(nonatomic) CGAffineTransform transform;
@property(nonatomic) BOOL clipsToBounds;
@property(nonatomic) CGFloat alpha, cornerRadius, depth;
@property(nonatomic) CGFloat shadowRadius;
@property(nonatomic,copy) CALayerCornerCurve cornerCurve;
@property(nonatomic,strong) UIView *firstResponder;
@property(nonatomic,strong) NSMapTable<CALayer *,NSNumber *> *layerInput;
@property(nonatomic,strong) NSMapTable<UIGestureRecognizer *,NSNumber *> *guestGestures;
@property(nonatomic) BOOL hidden, interactive, accessibilityHidden;
@property(nonatomic) BOOL contentInteractive, contentAccessibilityHidden, contentHidden;
@property(nonatomic,strong) UIView *inactivePreviewOverlay;
- (instancetype)initWithController:(UIViewController *)controller;
- (void)restore;
- (void)restoreConstraints;
- (void)suppressLayerInput;
- (void)suppressGuestGestures;
@end
@implementation LCOrbitTaskPlacement
- (instancetype)initWithController:(UIViewController *)controller {
    if((self=[super init])) {
        _controller=controller;
        UIView *controllerView=controller.view;
        UIView *geometryView=controllerView;
        // Gnoix owns the scene controller inside its floating-card container.
        // Transforming only the child controller view lets Gnoix's parent card
        // continue laying it out, which appears as vertical drift and resizing.
        if([NSStringFromClass(controller.class) containsString:@"LCMultitaskSceneViewController"]) {
            for(UIView *ancestor=controllerView.superview;ancestor;ancestor=ancestor.superview) {
                if([NSStringFromClass(ancestor.class) containsString:@"GnoixFloatingWindowCardView"]) {
                    geometryView=ancestor;
                    break;
                }
            }
        }
        _view=geometryView;_contentView=controllerView;_parent=_view.superview;
        if(!TaskGestureHierarchyProbeLogged &&
           [NSStringFromClass(controller.class) containsString:@"LCMultitaskSceneViewController"]) {
            NSMutableArray<NSDictionary *> *recognizers=[NSMutableArray array];
            NSMutableArray<NSDictionary *> *scrollViews=[NSMutableArray array];
            NSMutableArray<NSDictionary *> *remoteLayers=[NSMutableArray array];
            NSUInteger layerBudget=240;
            TaskAppendRemoteLayerProbe(geometryView.layer,@"root",remoteLayers,&layerBudget,0);
            NSUInteger depth=0;
            for(UIView *ancestor=geometryView.superview;ancestor;ancestor=ancestor.superview,depth++) {
                if([ancestor isKindOfClass:UIScrollView.class]) {
                    UIScrollView *scroll=(UIScrollView *)ancestor;
                    [scrollViews addObject:@{
                        @"relation":@"ancestor", @"depth":@(depth),
                        @"class":NSStringFromClass(ancestor.class)?:@"",
                        @"contentSize":NSStringFromCGSize(scroll.contentSize),
                        @"contentOffset":NSStringFromCGPoint(scroll.contentOffset),
                        @"zoomScale":@(scroll.zoomScale),
                        @"minimumZoomScale":@(scroll.minimumZoomScale),
                        @"maximumZoomScale":@(scroll.maximumZoomScale),
                        @"scrollEnabled":@(scroll.scrollEnabled),
                        @"pinchEnabled":@(scroll.pinchGestureRecognizer.enabled)
                    }];
                }
                for(UIGestureRecognizer *gesture in ancestor.gestureRecognizers) {
                    [recognizers addObject:@{
                        @"relation":@"ancestor", @"depth":@(depth),
                        @"viewClass":NSStringFromClass(ancestor.class)?:@"",
                        @"gestureClass":NSStringFromClass(gesture.class)?:@"",
                        @"enabled":@(gesture.enabled),
                        @"cancelsTouchesInView":@(gesture.cancelsTouchesInView),
                        @"delaysTouchesBegan":@(gesture.delaysTouchesBegan),
                        @"delaysTouchesEnded":@(gesture.delaysTouchesEnded)
                    }];
                }
            }
            NSMutableArray<UIView *> *pending=[NSMutableArray arrayWithObject:geometryView];
            while(pending.count) {
                UIView *view=pending.lastObject;
                [pending removeLastObject];
                if([view isKindOfClass:UIScrollView.class]) {
                    UIScrollView *scroll=(UIScrollView *)view;
                    [scrollViews addObject:@{
                        @"relation":@"subtree",
                        @"class":NSStringFromClass(view.class)?:@"",
                        @"contentSize":NSStringFromCGSize(scroll.contentSize),
                        @"contentOffset":NSStringFromCGPoint(scroll.contentOffset),
                        @"zoomScale":@(scroll.zoomScale),
                        @"minimumZoomScale":@(scroll.minimumZoomScale),
                        @"maximumZoomScale":@(scroll.maximumZoomScale),
                        @"scrollEnabled":@(scroll.scrollEnabled),
                        @"pinchEnabled":@(scroll.pinchGestureRecognizer.enabled)
                    }];
                }
                for(UIGestureRecognizer *gesture in view.gestureRecognizers) {
                    [recognizers addObject:@{
                        @"relation":@"subtree",
                        @"viewClass":NSStringFromClass(view.class)?:@"",
                        @"gestureClass":NSStringFromClass(gesture.class)?:@"",
                        @"enabled":@(gesture.enabled),
                        @"cancelsTouchesInView":@(gesture.cancelsTouchesInView),
                        @"delaysTouchesBegan":@(gesture.delaysTouchesBegan),
                        @"delaysTouchesEnded":@(gesture.delaysTouchesEnded)
                    }];
                }
                [pending addObjectsFromArray:view.subviews];
            }
            TaskGestureHierarchyProbeLogged=TaskAppendPlacementProbe(@"gnoix-gesture-hierarchy-probe",@{
                @"controllerClass":NSStringFromClass(controller.class)?:@"",
                @"geometryViewClass":NSStringFromClass(geometryView.class)?:@"",
                @"parentClass":NSStringFromClass(geometryView.superview.class)?:@"",
                @"windowClass":NSStringFromClass(geometryView.window.class)?:@"",
                @"recognizers":recognizers,
                @"scrollViews":scrollViews,
                @"remoteLayers":remoteLayers
            });
        }
        _hidden=_view.hidden;_interactive=_view.userInteractionEnabled;
        _accessibilityHidden=_view.accessibilityElementsHidden;
        _contentInteractive=_contentView.userInteractionEnabled;
        _contentAccessibilityHidden=_contentView.accessibilityElementsHidden;
        _contentHidden=_contentView.hidden;
        // Only the foreground guest can own the active responder. Searching the
        // full UIKit tree of every background guest stalls large task decks.
        _firstResponder=controller==[LCOrbitMultitask activeWindow]?TaskFirstResponder(controllerView):nil;
        _originalFrame=_view.frame;
        _center=_view.center;_transform=_view.transform;_alpha=_view.alpha;_depth=_view.layer.zPosition;
        _clipsToBounds=_view.clipsToBounds;_cornerRadius=_view.layer.cornerRadius;_cornerCurve=_view.layer.cornerCurve;
        NSMutableArray<NSLayoutConstraint *> *external=[NSMutableArray array];
        for(UIView *container=_parent;container;container=container.superview)for(NSLayoutConstraint *constraint in container.constraints)
            if(constraint.firstItem==_view||constraint.secondItem==_view)[external addObject:constraint];
        _externalConstraints=external;
        [NSLayoutConstraint deactivateConstraints:_externalConstraints];
        _layerInput=[NSMapTable weakToStrongObjectsMapTable];
        _guestGestures=[NSMapTable weakToStrongObjectsMapTable];
        // Preserve the host-owned floating-card container while preventing the
        // remote guest scene itself from consuming gestures meant for the deck.
        if(_contentView!=_view) {
            _contentView.userInteractionEnabled=NO;
            _contentView.accessibilityElementsHidden=YES;
        }
        [self suppressLayerInput];
        [self suppressGuestGestures];
        _view.hidden=NO;_view.alpha=1;_view.clipsToBounds=YES;
        _view.layer.cornerCurve=kCACornerCurveContinuous;

        _shadow=[UIView new];
        _shadow.userInteractionEnabled=NO;
        _shadow.layer.shadowColor=UIColor.blackColor.CGColor;
        _shadow.layer.shadowOpacity=.30;
        _shadow.layer.shadowRadius=16;
        _shadow.layer.shadowOffset=CGSizeMake(0,8);
        [_parent insertSubview:_shadow belowSubview:_view];
    }
    return self;
}
- (void)suppressLayerInput {
    // A hosted scene can receive touches at its Core Animation context
    // even when the enclosing UIKit view has userInteractionEnabled=NO.
    SuppressLayerInput(self.view.layer,self.layerInput);
    Class hostClass=NSClassFromString(@"CALayerHost");
    if(hostClass)SuppressRemoteLayers(self.view.layer,hostClass,self.layerInput);
    static BOOL logged=NO;
    if(!logged && [NSStringFromClass(self.controller.class) containsString:@"LCMultitaskSceneViewController"]) {
        NSMutableArray *layers=[NSMutableArray array];NSUInteger budget=240;
        TaskAppendRemoteLayerProbe(self.view.layer,@"post-suppression",layers,&budget,0);
        logged=TaskAppendPlacementProbe(@"gnoix-remote-input-suppression",@{
            @"controllerClass":NSStringFromClass(self.controller.class)?:@"",
            @"geometryViewClass":NSStringFromClass(self.view.class)?:@"",
            @"geometryInteractionEnabled":@(self.view.userInteractionEnabled),
            @"contentViewClass":NSStringFromClass(self.contentView.class)?:@"",
            @"contentInteractionEnabled":@(self.contentView.userInteractionEnabled),
            @"remoteLayers":layers
        });
    }
}
- (void)suppressGuestGestures {
    // Gnoix attaches pan/pinch recognizers to its floating card and hosted
    // scene descendants. They resize or scroll the guest when a finger moves
    // over a task preview. The overview owns card gestures while it is open.
    if(!self.guestGestures)self.guestGestures=[NSMapTable weakToStrongObjectsMapTable];
    NSMutableArray<UIView *> *pending=[NSMutableArray arrayWithObject:self.view];
    while(pending.count) {
        UIView *view=pending.lastObject;
        [pending removeLastObject];
        for(UIGestureRecognizer *gesture in view.gestureRecognizers) {
            if(![self.guestGestures objectForKey:gesture])
                [self.guestGestures setObject:@(gesture.enabled) forKey:gesture];
            gesture.enabled=NO;
        }
        [pending addObjectsFromArray:view.subviews];
    }
    // The runtime probe also found Gnoix's card-level long-press on the
    // UIDropShadowView wrapper (outside GnoixFloatingWindowCardView). Disable
    // that one card wrapper recognizer too, but leave window/system gates alone.
    for(UIView *ancestor=self.view.superview;ancestor;ancestor=ancestor.superview) {
        NSString *className=NSStringFromClass(ancestor.class)?:@"";
        if([className containsString:@"UIDropShadowView"]) {
            for(UIGestureRecognizer *gesture in ancestor.gestureRecognizers) {
                if(![self.guestGestures objectForKey:gesture])
                    [self.guestGestures setObject:@(gesture.enabled) forKey:gesture];
                gesture.enabled=NO;
            }
            break;
        }
        if([className containsString:@"GnoixPassthroughOverlayWindow"])break;
    }
}
- (void)restore {
    [self.shadow removeFromSuperview];
    for(UIGestureRecognizer *gesture in self.guestGestures)
        gesture.enabled=[[self.guestGestures objectForKey:gesture] boolValue];
    self.view.hidden=self.hidden;self.view.userInteractionEnabled=self.interactive;
    self.view.accessibilityElementsHidden=self.accessibilityHidden;
    [self.inactivePreviewOverlay removeFromSuperview];
    self.inactivePreviewOverlay=nil;
    if(self.contentView && self.contentView!=self.view) {
        self.contentView.hidden=self.contentHidden;
        self.contentView.userInteractionEnabled=self.contentInteractive;
        self.contentView.accessibilityElementsHidden=self.contentAccessibilityHidden;
    }
    self.view.transform=self.transform;self.view.center=self.center;self.view.alpha=self.alpha;self.view.clipsToBounds=self.clipsToBounds;
    self.view.layer.cornerCurve=self.cornerCurve;self.view.layer.cornerRadius=self.cornerRadius;self.view.layer.zPosition=self.depth;
    SEL set=NSSelectorFromString(@"setAllowsHitTesting:");
    for(CALayer *layer in self.layerInput)
        ((void(*)(id,SEL,BOOL))objc_msgSend)(layer,set,[[self.layerInput objectForKey:layer] boolValue]);
}
- (void)restoreConstraints {
    for(NSLayoutConstraint *constraint in self.externalConstraints) {
        id item=constraint.firstItem==self.view?constraint.secondItem:constraint.firstItem;
        UIView *other=[item isKindOfClass:UILayoutGuide.class]?[(UILayoutGuide *)item owningView]:item;
        if([other isKindOfClass:UIView.class]&&self.view.window&&self.view.window==other.window)constraint.active=YES;
    }
}
@end

@interface LCOrbitDockLaunchCover : UIViewController
@property(nonatomic,strong) NSDictionary *app;
@property(nonatomic,strong) NSUUID *token;
@property(nonatomic,strong) UIWindow *launchWindow;
@property(nonatomic,strong) CADisplayLink *displayLink;
@property(nonatomic) CFTimeInterval begunAt, mountedAt;
@property(nonatomic,weak) UIViewController *mountedGuest;
- (void)begin;
- (void)stop;
@end
static LCOrbitDockLaunchCover *ActiveLaunchCover;

@implementation LCOrbitDockLaunchCover
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor=[UIColor colorWithWhite:.13 alpha:1];
    NSNotificationCenter *center=NSNotificationCenter.defaultCenter;
    [center addObserver:self selector:@selector(stopForNotification:) name:UIApplicationWillResignActiveNotification object:nil];
    [center addObserver:self selector:@selector(stopForNotification:) name:UISceneWillDeactivateNotification object:self.launchWindow.windowScene];
    [center addObserver:self selector:@selector(stopForNotification:) name:UISceneDidDisconnectNotification object:self.launchWindow.windowScene];
    [center addObserver:self selector:@selector(launchFailed:) name:LCOrbitMultitaskLaunchFailedNotification object:nil];
    [center addObserver:self selector:@selector(configurationChanged:) name:LCOrbitMultitaskConfigurationChangedNotification object:nil];
}
- (void)stopForNotification:(NSNotification *)notification { [self stop]; }
- (void)configurationChanged:(NSNotification *)notification {
    if(![LCOrbitMultitask usesAdaptiveSwitcher]||[LCOrbitMultitask usesNativeTaskWindows]||![LCOrbitMultitask isManagingWindows])[self stop];
}
- (void)launchFailed:(NSNotification *)notification {
    if(self.begunAt)[self stop];
}
- (void)begin {
    if(self.begunAt)return;
    self.begunAt=CACurrentMediaTime();
    self.displayLink=[CADisplayLink displayLinkWithTarget:self selector:@selector(checkPresentedGuest:)];
    self.displayLink.preferredFramesPerSecond=20;
    [self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)checkPresentedGuest:(CADisplayLink *)link {
    if(link.timestamp-self.begunAt>30) {
        [self stop];
        return;
    }
    UIViewController *guest=[LCOrbitMultitask activeWindow];
    id guestScene=TaskObject(guest,NSSelectorFromString(@"appSceneVC"));
    UIView *content=TaskObject(guestScene,NSSelectorFromString(@"contentView"));
    BOOL ready=content.window.windowScene==self.launchWindow.windowScene
        && !CGRectIsEmpty(content.bounds) && !content.hidden && !guest.view.hidden && guest.view.alpha>.99;
    if(ready && guest!=self.mountedGuest) {
        ready=NO;
        for(NSDictionary *task in [LCOrbitMultitask runningTasksForApps:@[self.app]]) {
            if(task[@"window"]==guest&&SameGuest(self.app,task)){ready=YES;break;}
        }
    }
    if(!ready) {
        self.mountedGuest=nil;
        self.mountedAt=0;
        return;
    }
    if(self.mountedGuest!=guest) {
        self.mountedGuest=guest;
        self.mountedAt=link.timestamp;
        return;
    }
    // Let the mounted remote scene commit across display frames before
    // the cover reveals it. A process ID by itself is not a visual handoff.
    if(link.timestamp-self.mountedAt<.10)return;
    [self.displayLink invalidate];self.displayLink=nil;
    if(UIAccessibilityIsReduceMotionEnabled()) {[self stop];return;}
    [UIView animateWithDuration:.15 animations:^{self.view.alpha=0;} completion:^(BOOL finished){[self stop];}];
}
- (void)stop {
    [self.displayLink invalidate];self.displayLink=nil;
    [NSNotificationCenter.defaultCenter removeObserver:self];
    UIWindow *window=self.launchWindow;
    self.launchWindow=nil;
    window.hidden=YES;window.rootViewController=nil;
    if(ActiveLaunchCover==self)ActiveLaunchCover=nil;
}
@end

static void KeepDockLaunchCover(UIWindowScene *scene,NSDictionary *app,UIView *surface,UIView *icon) {
    [ActiveLaunchCover stop];
    LCOrbitDockLaunchCover *cover=[LCOrbitDockLaunchCover new];
    cover.app=app;
    cover.token=NSUUID.UUID;
    cover.launchWindow=[[UIWindow alloc] initWithWindowScene:scene];
    cover.launchWindow.accessibilityIdentifier=@"orbit.dock.launch-cover";
    // Keep the existing floating menu's alert presenter above the cover.
    cover.launchWindow.windowLevel=UIWindowLevelNormal+74;
    cover.launchWindow.rootViewController=cover;
    cover.view.frame=cover.launchWindow.bounds;
    [cover.view addSubview:surface];
    surface.frame=cover.view.bounds;
    surface.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
    surface.layer.cornerRadius=0;
    icon.center=CGPointMake(CGRectGetMidX(surface.bounds),CGRectGetMidY(surface.bounds));
    icon.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin|
                          UIViewAutoresizingFlexibleTopMargin|UIViewAutoresizingFlexibleBottomMargin;
    ActiveLaunchCover=cover;
    cover.launchWindow.hidden=NO;
}

static UIImage *TaskIcon(NSDictionary *task) {
    NSString *folder=task[@"folder"];if(![folder isKindOfClass:NSString.class]||!folder.length)return nil;
    for(NSString *file in @[@"LCAppIconLight.png",@"LCAppIconDark.png"]) { UIImage *icon=[UIImage imageWithContentsOfFile:[folder stringByAppendingPathComponent:file]];if(icon)return icon; }
    NSDictionary *info=[NSDictionary dictionaryWithContentsOfFile:[folder stringByAppendingPathComponent:@"Info.plist"]];
    id icons=info[@"CFBundleIcons"]?:info[@"CFBundleIcons~ipad"];id primary=[icons isKindOfClass:NSDictionary.class]?icons[@"CFBundlePrimaryIcon"]:nil;if(![primary isKindOfClass:NSDictionary.class])primary=nil;
    NSMutableArray *names=[NSMutableArray array];
    for(id name in @[primary[@"CFBundleIconName"]?:@"",info[@"CFBundleIconFile"]?:@""])if([name isKindOfClass:NSString.class]&&[name length])[names addObject:name];
    for(id files in @[primary[@"CFBundleIconFiles"]?:@[],info[@"CFBundleIconFiles"]?:@[]])if([files isKindOfClass:NSArray.class])for(id name in [files reverseObjectEnumerator])if([name isKindOfClass:NSString.class])[names addObject:name];
    // Do not ask UIKit to resolve image assets from another app's bundle while
    // the overview is being built. On iOS 27 this can re-enter UIImageAsset's
    // configuration lock and abort the host with:
    // "Trying to recursively lock an os_unfair_lock".
    // Resolve only concrete image files from the guest bundle; asset-catalog-only
    // icons are supplied by the host icon provider or use the generic fallback.
    for(NSString *name in names) {
        NSString *base=name.stringByDeletingPathExtension;
        NSMutableOrderedSet<NSString *> *variants=[NSMutableOrderedSet orderedSet];
        [variants addObject:name];
        [variants addObject:base];
        [variants addObject:[base stringByAppendingString:@"@3x.png"]];
        [variants addObject:[base stringByAppendingString:@"@2x.png"]];
        [variants addObject:[base stringByAppendingString:@".png"]];
        for(NSString *variant in variants) {
            UIImage *icon=[UIImage imageWithContentsOfFile:[folder stringByAppendingPathComponent:variant]];
            if(icon)return icon;
        }
    }
    return nil;
}
@class LCOrbitTaskOverviewController;

@interface LCOrbitTaskCard : UIView
@property(nonatomic,weak) LCOrbitTaskOverviewController *owner;
@property(nonatomic) NSUInteger index;
@property(nonatomic,strong) UIView *preview;
@property(nonatomic,strong) UIView *touchShield;
@property(nonatomic,strong) UIImageView *icon;
@property(nonatomic,strong) UIImageView *centerIcon;
@property(nonatomic,strong) UIImageView *sessionPreview;
@property(nonatomic,strong) UIView *staticPoster;
@property(nonatomic,strong) UILabel *name;
@property(nonatomic,strong) LCOrbitTaskPlacement *placement;
@property(nonatomic) CGSize sourceSize;
@property(nonatomic) CGAffineTransform restingTransform;
@end

static NSString *TaskStringFromCATransform3D(CATransform3D t) {
    return [NSString stringWithFormat:@"[%g,%g,%g,%g;%g,%g,%g,%g;%g,%g,%g,%g;%g,%g,%g,%g]",
        t.m11,t.m12,t.m13,t.m14,t.m21,t.m22,t.m23,t.m24,
        t.m31,t.m32,t.m33,t.m34,t.m41,t.m42,t.m43,t.m44];
}
static NSUInteger TaskLivePreviewProbeCount=0;
static CFTimeInterval TaskLivePreviewProbeLastAt=0;
static void TaskAppendLivePreviewProbe(LCOrbitTaskCard *card,NSDictionary *task,UIScrollView *pages,BOOL activeOnly) {
    if(!card||!card.placement||TaskLivePreviewProbeCount>=48)return;
    CFTimeInterval now=CACurrentMediaTime();
    if(now-TaskLivePreviewProbeLastAt<.75)return;
    TaskLivePreviewProbeLastAt=now;
    LCOrbitTaskPlacement *placement=card.placement;
    NSMutableDictionary *details=[@{
        @"probeVersion":@2,@"phase":@"periodic-live-preview",
        @"uuid":task[@"uuid"]?:@"",@"active":@([task[@"active"] boolValue]),
        @"activePreviewOnly":@(activeOnly),@"cardIndex":@(card.index),
        @"cardFrame":NSStringFromCGRect(card.frame),@"cardBounds":NSStringFromCGRect(card.bounds),
        @"cardTransform":NSStringFromCGAffineTransform(card.transform),
        @"previewFrame":NSStringFromCGRect(card.preview.frame),@"previewBounds":NSStringFromCGRect(card.preview.bounds),
        @"previewTransform":NSStringFromCGAffineTransform(card.preview.transform),
        @"previewClipsToBounds":@(card.preview.clipsToBounds),
        @"touchShieldFrame":NSStringFromCGRect(card.touchShield.frame),
        @"touchShieldBounds":NSStringFromCGRect(card.touchShield.bounds),
        @"touchShieldHidden":@(card.touchShield.hidden),
        @"touchShieldInteractionEnabled":@(card.touchShield.userInteractionEnabled),
        @"pagesOffset":NSStringFromCGPoint(pages.contentOffset),@"pagesBounds":NSStringFromCGRect(pages.bounds),
        @"placementClass":NSStringFromClass(placement.view.class)?:@"",
        @"placementFrame":NSStringFromCGRect(placement.view.frame),@"placementBounds":NSStringFromCGRect(placement.view.bounds),
        @"placementCenter":NSStringFromCGPoint(placement.view.center),
        @"placementTransform":NSStringFromCGAffineTransform(placement.view.transform),
        @"placementLayerBounds":NSStringFromCGRect(placement.view.layer.bounds),
        @"placementLayerPosition":NSStringFromCGPoint(placement.view.layer.position),
        @"placementLayerTransform":TaskStringFromCATransform3D(placement.view.layer.transform),
        @"placementInteractionEnabled":@(placement.view.userInteractionEnabled),
        @"contentClass":NSStringFromClass(placement.contentView.class)?:@"",
        @"contentFrame":NSStringFromCGRect(placement.contentView.frame),
        @"contentBounds":NSStringFromCGRect(placement.contentView.bounds),
        @"contentTransform":NSStringFromCGAffineTransform(placement.contentView.transform),
        @"contentInteractionEnabled":@(placement.contentView.userInteractionEnabled),
        @"parentClass":NSStringFromClass(placement.parent.class)?:@"",
        @"parentBounds":NSStringFromCGRect(placement.parent.bounds),
        @"windowClass":NSStringFromClass(placement.view.window.class)?:@"",
        @"windowFrame":NSStringFromCGRect(placement.view.window.frame),
        @"windowBounds":NSStringFromCGRect(placement.view.window.bounds),
        @"windowLevel":@(placement.view.window.windowLevel),
        @"overviewWindowLevel":@(card.window.windowLevel),
        @"screenBounds":NSStringFromCGRect(placement.view.window.screen.bounds),
        @"screenNativeBounds":NSStringFromCGRect(placement.view.window.screen.nativeBounds),
        @"screenScale":@(placement.view.window.screen.scale)
    } mutableCopy];
    UIWindowScene *scene=placement.view.window.windowScene;
    if(scene) {
        details[@"sceneBounds"]=NSStringFromCGRect(scene.coordinateSpace.bounds);
        details[@"sceneOrientation"]=@(scene.interfaceOrientation);
        details[@"sceneActivationState"]=@(scene.activationState);
    }
    CALayer *presentation=(CALayer *)placement.view.layer.presentationLayer;
    if(presentation) {
        details[@"presentationBounds"]=NSStringFromCGRect(presentation.bounds);
        details[@"presentationPosition"]=NSStringFromCGPoint(presentation.position);
        details[@"presentationTransform"]=TaskStringFromCATransform3D(presentation.transform);
    }
    NSMutableArray *scrolls=[NSMutableArray array],*gestures=[NSMutableArray array];
    NSMutableArray<UIView *> *pending=[NSMutableArray arrayWithObject:placement.view];
    NSUInteger budget=120;
    while(pending.count&&budget) {
        UIView *view=pending.lastObject;[pending removeLastObject];budget--;
        if([view isKindOfClass:UIScrollView.class]) {
            UIScrollView *scroll=(UIScrollView *)view;
            [scrolls addObject:@{
                @"class":NSStringFromClass(view.class)?:@"",@"frame":NSStringFromCGRect(view.frame),
                @"bounds":NSStringFromCGRect(view.bounds),@"contentSize":NSStringFromCGSize(scroll.contentSize),
                @"contentOffset":NSStringFromCGPoint(scroll.contentOffset),@"zoomScale":@(scroll.zoomScale),
                @"minimumZoomScale":@(scroll.minimumZoomScale),@"maximumZoomScale":@(scroll.maximumZoomScale),
                @"scrollEnabled":@(scroll.scrollEnabled),@"panEnabled":@(scroll.panGestureRecognizer.enabled),
                @"pinchEnabled":@(scroll.pinchGestureRecognizer.enabled)
            }];
        }
        for(UIGestureRecognizer *gesture in view.gestureRecognizers) {
            [gestures addObject:@{@"relation":@"subtree",@"viewClass":NSStringFromClass(view.class)?:@"",
                @"gestureClass":NSStringFromClass(gesture.class)?:@"",@"enabled":@(gesture.enabled),@"state":@(gesture.state)}];
        }
        [pending addObjectsFromArray:view.subviews];
    }
    NSUInteger ancestorDepth=0;
    for(UIView *ancestor=placement.view.superview;ancestor&&ancestorDepth<8;ancestor=ancestor.superview,ancestorDepth++) {
        if([ancestor isKindOfClass:UIScrollView.class]) {
            UIScrollView *scroll=(UIScrollView *)ancestor;
            [scrolls addObject:@{
                @"relation":@"ancestor",@"depth":@(ancestorDepth),
                @"class":NSStringFromClass(ancestor.class)?:@"",
                @"frame":NSStringFromCGRect(ancestor.frame),@"bounds":NSStringFromCGRect(ancestor.bounds),
                @"contentSize":NSStringFromCGSize(scroll.contentSize),
                @"contentOffset":NSStringFromCGPoint(scroll.contentOffset),
                @"zoomScale":@(scroll.zoomScale),@"minimumZoomScale":@(scroll.minimumZoomScale),
                @"maximumZoomScale":@(scroll.maximumZoomScale),
                @"scrollEnabled":@(scroll.scrollEnabled),
                @"panEnabled":@(scroll.panGestureRecognizer.enabled),
                @"pinchEnabled":@(scroll.pinchGestureRecognizer.enabled)
            }];
        }
        for(UIGestureRecognizer *gesture in ancestor.gestureRecognizers)
            [gestures addObject:@{@"relation":@"ancestor",@"depth":@(ancestorDepth),
                @"viewClass":NSStringFromClass(ancestor.class)?:@"",@"gestureClass":NSStringFromClass(gesture.class)?:@"",
                @"enabled":@(gesture.enabled),@"state":@(gesture.state)}];
    }
    NSMutableArray *remoteLayers=[NSMutableArray array];NSUInteger layerBudget=180;
    TaskAppendRemoteLayerProbe(placement.view.layer,@"placement",remoteLayers,&layerBudget,0);
    details[@"scrollViews"]=scrolls;details[@"gestureRecognizers"]=gestures;details[@"remoteLayers"]=remoteLayers;
    TaskLivePreviewProbeCount++;
    TaskAppendPlacementProbe(@"gnoix-live-preview-state",details);
}
@interface LCOrbitTaskOverviewController : UIViewController <UIScrollViewDelegate,UIGestureRecognizerDelegate>
@property(nonatomic,weak) UIWindowScene *hostScene;
@property(nonatomic,strong) NSArray<NSDictionary *> *tasks;
@property(nonatomic,copy) NSArray<NSDictionary *> *apps;
@property(nonatomic,copy) void (^launchHandler)(NSDictionary *app);
@property(nonatomic,copy) LCOrbitTaskDockIconProvider iconProvider;
@property(nonatomic) CGFloat dockIconSize;
@property(nonatomic) CGFloat dockBottomGap;
@property(nonatomic) BOOL gridPresentation;
@property(nonatomic) BOOL activePreviewOnly;
@property(nonatomic) BOOL initialDockVisible;
@property(nonatomic) NSUInteger cardsPerPage;
@property(nonatomic,strong) UIView *dock;
@property(nonatomic,strong) UIVisualEffectView *dockGlass;
@property(nonatomic,strong) UIVisualEffectView *backdrop;
@property(nonatomic,strong) UILabel *emptyLabel;
@property(nonatomic,strong) UIScrollView *dockScroll;
@property(nonatomic,strong) NSMutableArray<LCOrbitTaskPlacement *> *placements;
@property(nonatomic,strong) NSMutableArray<LCOrbitTaskCard *> *cards;
@property(nonatomic,strong) UIScrollView *pages;
@property(nonatomic,strong) CADisplayLink *displayLink;
@property(nonatomic,strong) UIViewPropertyAnimator *entranceAnimator, *transitionAnimator, *reboundAnimator;
@property(nonatomic) CGRect sceneBounds;
@property(nonatomic) BOOL restoring, transitioning, scrollingDeck;
@property(nonatomic) CGRect laidOutBounds;
@property(nonatomic) UIEdgeInsets laidOutSafeInsets;
@property(nonatomic) CFTimeInterval lastValidation;
@property(nonatomic) CGFloat stride;
@property(nonatomic) CGFloat dragStartPage;
@property(nonatomic) NSUInteger selectedIndex;
@property(nonatomic,weak) LCOrbitTaskCard *draggingCard, *reboundingCard;
@property(nonatomic) CGFloat dragStartOffset;
@property(nonatomic) BOOL closingTaskInPlace;
@property(nonatomic,copy) NSString *lastDockVisibilityReason;
- (void)stopAndRestore;
- (void)animateDismissWithCompletion:(void(^)(void))completion;
- (void)animateReflowFromFrames:(NSDictionary<NSString *,NSValue *> *)frames;
- (void)finishEntrance;
- (void)stopRebound;
- (void)activateCard:(LCOrbitTaskCard *)card;
- (void)closeCard:(LCOrbitTaskCard *)card;
- (void)restorePlacementsForClose;
- (void)removeClosedTaskWithToken:(NSString *)token;
@end
@interface LCOrbitTaskDockButton : UIButton
@property(nonatomic,strong) UIView *artwork;
@end
@implementation LCOrbitTaskDockButton
- (void)layoutSubviews {
    [super layoutSubviews];
    self.artwork.center=CGPointMake(CGRectGetMidX(self.bounds),CGRectGetMidY(self.bounds));
}
@end
@interface LCOrbitTaskSwitcher ()
+ (BOOL)presentInScene:(UIWindowScene *)scene apps:(NSArray *)apps dockIconSize:(CGFloat)size
          iconProvider:(LCOrbitTaskDockIconProvider)provider launchHandler:(void (^)(NSDictionary *))handler
           focusToken:(NSString *)focusToken excludedToken:(NSString *)excludedToken
          restoredDock:(BOOL)restoredDock error:(NSError **)error;
@end
static LCOrbitTaskOverviewController *CurrentOverview;
static UIWindow *OverviewWindow;
@implementation LCOrbitTaskCard
- (BOOL)accessibilityActivate { [self.owner activateCard:self];return YES; }
@end

@implementation LCOrbitTaskOverviewController
- (UIView *)dockArtworkForApp:(NSDictionary *)app size:(CGFloat)size current:(BOOL)current {
    UIView *artwork=self.iconProvider?self.iconProvider(app,size,current):nil;
    if(!artwork) {
        UIImageView *image=[[UIImageView alloc] initWithImage:TaskIcon(app)?:[UIImage systemImageNamed:@"app.fill"]];
        image.contentMode=UIViewContentModeScaleAspectFit;
        image.tintColor=UIColor.whiteColor;
        image.layer.cornerRadius=size*.225;
        image.layer.cornerCurve=kCACornerCurveContinuous;
        image.clipsToBounds=YES;
        artwork=image;
    }
    artwork.frame=CGRectMake(0,0,size,size);
    artwork.userInteractionEnabled=NO;
    artwork.accessibilityElementsHidden=YES;
    return artwork;
}
- (void)viewDidLoad {
    [super viewDidLoad];self.view.backgroundColor=UIColor.clearColor;self.view.accessibilityViewIsModal=YES;
    self.pages=[UIScrollView new];self.pages.accessibilityIdentifier=@"orbit.task.pages";self.pages.delegate=self;self.pages.clipsToBounds=YES;self.pages.showsHorizontalScrollIndicator=NO;self.pages.decelerationRate=UIScrollViewDecelerationRateFast;self.pages.directionalLockEnabled=YES;self.pages.bounces=NO;self.pages.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;self.pages.contentInset=UIEdgeInsetsZero;self.pages.scrollIndicatorInsets=UIEdgeInsetsZero;[self.view addSubview:self.pages];
    if(!self.tasks.count) {
        UILabel *empty=[UILabel new];empty.accessibilityIdentifier=@"orbit.task.empty";empty.text=@"没有正在运行的 App";empty.textAlignment=NSTextAlignmentCenter;empty.font=[UIFont systemFontOfSize:15 weight:UIFontWeightMedium];empty.textColor=[UIColor.whiteColor colorWithAlphaComponent:.82];[self.view addSubview:empty];self.emptyLabel=empty;
    }
    if(self.apps.count) {
        // The icons must not live inside UIVisualEffectView.contentView. On
        // newer UIKit glass implementations its internal content tree can
        // change when the effect is animated to nil, leaving a visible rail
        // with no icon artwork. Keep glass and icons as sibling layers.
        self.dock=[UIView new];self.dock.accessibilityIdentifier=@"orbit.dock";self.dock.layer.cornerRadius=19;self.dock.layer.cornerCurve=kCACornerCurveContinuous;self.dock.clipsToBounds=YES;self.dock.layer.borderWidth=.5;self.dock.layer.borderColor=[UIColor.whiteColor colorWithAlphaComponent:.16].CGColor;[self.view addSubview:self.dock];
        self.dockGlass=[[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]];self.dockGlass.accessibilityIdentifier=@"orbit.dock.glass";self.dockGlass.userInteractionEnabled=NO;self.dockGlass.frame=self.dock.bounds;self.dockGlass.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;[self.dock addSubview:self.dockGlass];
        self.dockScroll=[UIScrollView new];self.dockScroll.accessibilityIdentifier=@"orbit.dock.scroll";self.dockScroll.delegate=self;self.dockScroll.showsHorizontalScrollIndicator=NO;self.dockScroll.showsVerticalScrollIndicator=NO;self.dockScroll.alwaysBounceHorizontal=YES;self.dockScroll.directionalLockEnabled=YES;self.dockScroll.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;[self.dock addSubview:self.dockScroll];
        NSDictionary *active=nil;
        for(NSDictionary *task in self.tasks)if([task[@"active"] boolValue]){active=task;break;}
        for(NSUInteger index=0;index<self.apps.count;index++) {
            NSDictionary *app=self.apps[index];
            LCOrbitTaskDockButton *button=[LCOrbitTaskDockButton buttonWithType:UIButtonTypeCustom];
            button.tag=index;
            button.accessibilityIdentifier=[NSString stringWithFormat:@"orbit.dock.app.%lu",(unsigned long)index];
            button.accessibilityLabel=app[@"title"]?:@"App";
            button.artwork=[self dockArtworkForApp:app size:self.dockIconSize current:SameGuest(app,active)];
            button.accessibilityValue=button.artwork.accessibilityValue;
            [button addSubview:button.artwork];
            [button addTarget:self action:@selector(dockAppTapped:) forControlEvents:UIControlEventTouchUpInside];
            [self.dockScroll addSubview:button];
        }
    }
    [self setDockVisible:self.initialDockVisible];
    UITapGestureRecognizer *background=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(backgroundTapped:)];background.delegate=self;[self.view addGestureRecognizer:background];
    self.cards=[NSMutableArray array];
    for(NSUInteger index=0;index<self.tasks.count;index++) {
        NSDictionary *task=self.tasks[index];UIViewController *controller=task[@"window"];
        if(!controller&&[task[@"backend"] isEqual:@"gnoix"])controller=task[@"gnoixPreviewController"];
        NSString *token=task[@"token"];
        LCOrbitTaskCard *card=[LCOrbitTaskCard new];card.owner=self;card.index=index;
        UIViewController *sourceController=controller;
        if(!sourceController&&[task[@"backend"] isEqual:@"gnoix"])sourceController=task[@"gnoixPreviewController"];
        if(sourceController.isViewLoaded)card.sourceSize=TaskGeometryViewForController(sourceController).bounds.size;
        card.accessibilityIdentifier=[@"orbit.task.card." stringByAppendingString:token];card.isAccessibilityElement=YES;card.accessibilityTraits=UIAccessibilityTraitButton;card.accessibilityLabel=task[@"title"]?:@"App";[self.pages addSubview:card];[self.cards addObject:card];
        card.icon=[[UIImageView alloc] initWithImage:TaskIcon(task)?:[UIImage systemImageNamed:@"app.fill"]];card.icon.accessibilityIdentifier=[@"orbit.task.icon." stringByAppendingString:token];card.icon.contentMode=UIViewContentModeScaleAspectFit;card.icon.layer.cornerRadius=6;card.icon.clipsToBounds=YES;card.icon.tintColor=UIColor.whiteColor;[card addSubview:card.icon];
        card.name=[UILabel new];card.name.text=card.accessibilityLabel;card.name.font=[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];card.name.textColor=UIColor.whiteColor;card.name.numberOfLines=1;card.name.lineBreakMode=NSLineBreakByTruncatingTail;card.name.accessibilityIdentifier=[@"orbit.task.name." stringByAppendingString:token];[card addSubview:card.name];
        card.preview=[UIView new];card.preview.accessibilityIdentifier=[@"orbit.task.preview." stringByAppendingString:token];card.preview.backgroundColor=UIColor.clearColor;card.preview.clipsToBounds=YES;card.preview.layer.cornerRadius=28;card.preview.layer.cornerCurve=kCACornerCurveContinuous;
        // Live App previews are already rounded and shadowed; an extra transparent
        // outline can draw across a neighboring card in the stacked switcher.
        [card addSubview:card.preview];
        LCOrbitTaskPlacement *placement=nil;for(LCOrbitTaskPlacement *candidate in self.placements)if(candidate.controller==controller)placement=candidate;
        if(placement) {
            card.placement=placement;
            // Keep the host-owned Gnoix card for every running task. In
            // active-only mode freeze only the inactive guest scene content;
            // never replace its native card with our overview's icon card.
            if(self.activePreviewOnly&&[task[@"backend"] isEqual:@"gnoix"]&&
               ![task[@"active"] boolValue]&&placement.contentView!=placement.view) {
                placement.contentView.hidden=YES;
                UIView *overlay=[UIView new];
                overlay.backgroundColor=[UIColor colorWithWhite:.10 alpha:1];
                overlay.userInteractionEnabled=NO;
                overlay.accessibilityElementsHidden=YES;
                overlay.frame=placement.view.bounds;
                overlay.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
                overlay.layer.cornerRadius=placement.view.layer.cornerRadius;
                overlay.layer.cornerCurve=kCACornerCurveContinuous;
                UIImageView *iconView=[[UIImageView alloc] initWithImage:card.icon.image];
                iconView.contentMode=UIViewContentModeScaleAspectFit;
                CGFloat iconSide=MIN(placement.view.bounds.size.width,placement.view.bounds.size.height)*.28;
                iconView.bounds=CGRectMake(0,0,iconSide,iconSide);
                iconView.center=CGPointMake(CGRectGetMidX(overlay.bounds),CGRectGetMidY(overlay.bounds));
                iconView.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleRightMargin|
                    UIViewAutoresizingFlexibleTopMargin|UIViewAutoresizingFlexibleBottomMargin;
                [overlay addSubview:iconView];
                [placement.view addSubview:overlay];
                placement.inactivePreviewOverlay=overlay;
            }
            // The overview remains the sole touch surface for card gestures.
            placement.view.userInteractionEnabled=NO;placement.view.accessibilityElementsHidden=YES;
        } else if([task[@"native"] boolValue]) {
            card.preview.backgroundColor=[UIColor colorWithWhite:.16 alpha:1];
            card.preview.layer.borderWidth=.5;
            card.preview.layer.borderColor=[UIColor.whiteColor colorWithAlphaComponent:.20].CGColor;
            UIImage *sessionImage=[task[@"nativePreviewImage"] isKindOfClass:UIImage.class]?task[@"nativePreviewImage"]:nil;
            BOOL previewAllowed=![task[@"backend"] isEqual:@"gnoix"]||!self.activePreviewOnly||[task[@"active"] boolValue];
            card.centerIcon=[[UIImageView alloc] initWithImage:card.icon.image];
            card.centerIcon.accessibilityIdentifier=[@"orbit.task.center-icon." stringByAppendingString:token];
            card.centerIcon.contentMode=UIViewContentModeScaleAspectFit;
            card.centerIcon.tintColor=UIColor.whiteColor;
            card.centerIcon.layer.cornerRadius=18;
            card.centerIcon.layer.cornerCurve=kCACornerCurveContinuous;
            card.centerIcon.clipsToBounds=YES;
            [card.preview addSubview:card.centerIcon];
            if(sessionImage&&previewAllowed) {
                card.sessionPreview=[[UIImageView alloc] initWithImage:sessionImage];
                card.sessionPreview.accessibilityIdentifier=[@"orbit.task.session-preview." stringByAppendingString:token];
                card.sessionPreview.contentMode=UIViewContentModeScaleAspectFill;
                card.sessionPreview.clipsToBounds=YES;
                [card.preview insertSubview:card.sessionPreview atIndex:0];
                card.centerIcon.hidden=YES;
                card.accessibilityHint=[task[@"active"] boolValue]?@"当前任务画面预览，轻点返回此 App":@"任务画面预览，轻点切换到此 App";
            } else {
                card.accessibilityHint=@"暂无可用画面，轻点切换到此原生自适应窗口";
            }
        } else {
            if(self.activePreviewOnly && !TaskUsesPiP(controller)) {
                // In active-only mode, inactive tasks are represented only by
                // their static card in the overview. Never insert poster siblings
                // into Gnoix's native floating-card hierarchy.
                card.preview.backgroundColor=[UIColor colorWithWhite:.16 alpha:1];
                card.preview.layer.borderWidth=.5;
                card.preview.layer.borderColor=[UIColor.whiteColor colorWithAlphaComponent:.20].CGColor;
                card.centerIcon=[[UIImageView alloc] initWithImage:card.icon.image];
                card.centerIcon.accessibilityIdentifier=[@"orbit.task.center-icon." stringByAppendingString:token];
                card.centerIcon.contentMode=UIViewContentModeScaleAspectFit;
                card.centerIcon.tintColor=UIColor.whiteColor;
                card.centerIcon.layer.cornerRadius=18;
                card.centerIcon.layer.cornerCurve=kCACornerCurveContinuous;
                card.centerIcon.clipsToBounds=YES;
                [card.preview addSubview:card.centerIcon];
                card.accessibilityHint=@"静态图标预览，轻点切换到此 App";
            } else {
                card.preview.backgroundColor=[UIColor colorWithWhite:.16 alpha:1];
                card.preview.layer.borderWidth=.5;
                card.preview.layer.borderColor=[UIColor.whiteColor colorWithAlphaComponent:.20].CGColor;
                UIImageView *pip=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"pip.fill"]];
                pip.contentMode=UIViewContentModeScaleAspectFit;
                pip.tintColor=UIColor.whiteColor;
                pip.tag=12;
                pip.accessibilityIdentifier=[@"orbit.task.pip." stringByAppendingString:token];
                [card.preview addSubview:pip];card.accessibilityHint=@"此 App 的画面保留在画中画中";
            }
        }
        // The entire App-content rectangle belongs to task gestures, including
        // areas that depict buttons, lists, web views or a playing video.
        card.touchShield=[UIView new];card.touchShield.backgroundColor=UIColor.clearColor;card.touchShield.accessibilityIdentifier=[@"orbit.task.shield." stringByAppendingString:token];[card addSubview:card.touchShield];
        SEL opaqueHitTest=NSSelectorFromString(@"setHitTestsAsOpaque:");
        if([card.touchShield.layer respondsToSelector:opaqueHitTest])
            ((void(*)(id,SEL,BOOL))objc_msgSend)(card.touchShield.layer,opaqueHitTest,YES);
        UITapGestureRecognizer *tap=[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cardTapped:)];tap.delegate=self;[card addGestureRecognizer:tap];
        UIPanGestureRecognizer *pan=[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(cardPanned:)];pan.delegate=self;[card addGestureRecognizer:pan];[tap requireGestureRecognizerToFail:pan];[self.pages.panGestureRecognizer requireGestureRecognizerToFail:pan];
        __weak LCOrbitTaskCard *weakCard=card;
        card.accessibilityCustomActions=@[[[UIAccessibilityCustomAction alloc] initWithName:@"打开 App" actionHandler:^BOOL(UIAccessibilityCustomAction *action){[weakCard.owner activateCard:weakCard];return YES;}],[[UIAccessibilityCustomAction alloc] initWithName:@"关闭 App" actionHandler:^BOOL(UIAccessibilityCustomAction *action){[weakCard.owner closeCard:weakCard];return YES;}]];
    }
    NSNotificationCenter *notifications=NSNotificationCenter.defaultCenter;
    for(NSString *name in @[UIApplicationWillResignActiveNotification,UIApplicationDidEnterBackgroundNotification,LCOrbitMultitaskConfigurationChangedNotification]) [notifications addObserver:self selector:@selector(applicationChanged:) name:name object:nil];
    for(NSString *name in @[UISceneWillDeactivateNotification,UISceneDidEnterBackgroundNotification,UISceneDidDisconnectNotification]) [notifications addObserver:self selector:@selector(applicationChanged:) name:name object:self.hostScene];
    self.displayLink=[CADisplayLink displayLinkWithTarget:self selector:@selector(validateTasks:)];self.displayLink.preferredFramesPerSecond=1;[self.displayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)installBackdrop {
    // Native task backends (notably Gnoix) expose session identities, not
    // UIKit view controllers that can be safely used as backdrop anchors.
    // Falling back to the host root view here inserted a blur above the host
    // content itself; its effect was then toggled during entrance/dismissal,
    // producing an intermittently transparent or unexpectedly dark canvas.
    // Keep native-only overviews self-contained with a deterministic surface.
    if(!self.placements.count) {
        self.view.backgroundColor=[UIColor colorWithWhite:.055 alpha:.82];
        return;
    }
    self.view.backgroundColor=UIColor.clearColor;
    UIView *host=self.placements.firstObject.parent;
    if(host) {
        for(LCOrbitTaskPlacement *placement in self.placements)
            while(host&&![placement.view isDescendantOfView:host])host=host.superview;
    } else {
        for(UIWindow *window in self.hostScene.windows) {
            if(window.windowLevel==UIWindowLevelNormal&&!window.hidden&&window.rootViewController.view) {
                host=window.rootViewController.view;
                break;
            }
        }
    }
    if(!host)return;
    UIVisualEffectView *backdrop=[[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark]];
    backdrop.accessibilityIdentifier=@"orbit.task.backdrop";
    backdrop.userInteractionEnabled=NO;
    backdrop.frame=host.bounds;
    backdrop.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;
    // Keep the system material in the host hierarchy below every live surface.
    // A blur in the overlay window would also sample the guest pixels.
    NSMutableSet<UIView *> *taskBranches=[NSMutableSet set];
    for(LCOrbitTaskPlacement *placement in self.placements) {
        UIView *branch=placement.view;
        while(branch&&branch.superview!=host)branch=branch.superview;
        if(branch)[taskBranches addObject:branch];
    }
    UIView *firstTask=nil;
    for(UIView *subview in host.subviews)if([taskBranches containsObject:subview]){firstTask=subview;break;}
    if(firstTask)[host insertSubview:backdrop belowSubview:firstTask];
    else [host addSubview:backdrop];
    self.backdrop=backdrop;
}
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];if(self.restoring||self.transitioning||self.draggingCard||self.scrollingDeck||self.pages.dragging||self.pages.decelerating)return;
    CGRect bounds=self.view.bounds;
    // UIKit can request layout while the scroll view follows a finger. Do not
    // reassign its frame/offset for unchanged geometry.
    UIEdgeInsets safe=self.view.safeAreaInsets;
    if(CGRectEqualToRect(bounds,self.laidOutBounds)&&UIEdgeInsetsEqualToEdgeInsets(safe,self.laidOutSafeInsets))return;self.laidOutBounds=bounds;self.laidOutSafeInsets=safe;
    CGFloat width=bounds.size.width,height=bounds.size.height;
    // Keep an actual 8pt inset around the artwork, even at maximum size.
    // A fixed 56pt cap previously made larger icons hug the glass border.
    CGFloat dockHeight=MAX(54,ceil(self.dockIconSize)+16);
    CGFloat dockTop=MAX(safe.top+12,height-safe.bottom-dockHeight-self.dockBottomGap);
    if(self.dock) {
        CGFloat x=14,buttonWidth=MAX(44,self.dockIconSize);
        for(LCOrbitTaskDockButton *button in self.dockScroll.subviews) {
            if(![button isKindOfClass:LCOrbitTaskDockButton.class])continue;
            button.frame=CGRectMake(x,8,buttonWidth,dockHeight-16);
            x+=buttonWidth+10;
        }
        CGFloat dockContentWidth=x+4;
        CGFloat dockWidth=MIN(width-safe.left-safe.right-28,dockContentWidth);
        // The entrance animation initially translates the Dock by 32pt. Setting
        // frame while transformed bakes that translation into its base position;
        // clearing the transform then lifts the visible Dock above its target.
        // bounds + center describe the untransformed geometry in both states.
        self.dock.bounds=CGRectMake(0,0,dockWidth,dockHeight);
        self.dock.center=CGPointMake(width*.5,dockTop+dockHeight*.5);
        self.dockScroll.frame=self.dock.bounds;
        self.dockScroll.contentSize=CGSizeMake(dockContentWidth,dockHeight);
    }
    // Reserve a visible 28pt gutter above the Dock, even in a dense deck.
    CGFloat cardBottom=self.dock?dockTop-28:height-safe.bottom-16;
    CGFloat availableHeight=MAX(35,cardBottom-safe.top);
    self.emptyLabel.frame=CGRectMake(0,safe.top,width,availableHeight);
    NSUInteger columns=self.gridPresentation?(width>height?3:2):1;
    self.cardsPerPage=self.gridPresentation?columns*2:1;
    CGFloat gridInset=MAX(safe.left,safe.right)+16;
    CGFloat cellWidth=(width-2*gridInset)/columns;
    CGFloat cellHeight=availableHeight/2;
    CGFloat previewHeight=self.gridPresentation?MAX(1,cellHeight-46):MAX(1,MIN(height*.70,availableHeight-60));
    CGFloat maxCardWidth=self.gridPresentation?MAX(1,cellWidth-12):(width>height?previewHeight*.78:width*.72);
    CGFloat deckCenterX=width/2+(self.cards.count>1?maxCardWidth*.125:0);
    NSUInteger selectedIndex=self.selectedIndex;
    NSUInteger lastPage=self.cards.count?(self.cards.count-1)/self.cardsPerPage:0;
    self.pages.frame=bounds;
    self.stride=self.gridPresentation?width:maxCardWidth*.77;
    self.pages.contentSize=CGSizeMake(width+self.stride*lastPage,height);
    for(NSUInteger index=0;index<self.cards.count;index++) {
        LCOrbitTaskCard *card=self.cards[index];
        CGSize source=card.sourceSize;
        if(card.placement&&card.placement.view.bounds.size.width>0&&card.placement.view.bounds.size.height>0)
            source=card.placement.view.bounds.size;
        CGFloat aspect=source.height>0&&source.width>0?source.width/source.height:
            (self.gridPresentation?1.15:maxCardWidth/previewHeight);
        CGFloat cardWidth=MIN(maxCardWidth,previewHeight*aspect),cardHeight=MIN(previewHeight,maxCardWidth/aspect);
        NSUInteger slot=index%self.cardsPerPage;
        CGFloat centerX=self.gridPresentation?gridInset+(slot%columns+.5)*cellWidth:deckCenterX;
        CGFloat centerY=safe.top+(self.gridPresentation?(slot/columns+.5)*cellHeight:availableHeight*.52);
        // The preview begins 34pt below the card top, so its bottom is
        // centerY + 17 + cardHeight/2. Account for the deck's 1.018x
        // scale to keep even a non-focused card clear of the Dock.
        CGFloat maxDeckScale=self.gridPresentation?1:1.018;
        centerY=MIN(centerY,cardBottom-maxDeckScale*(17+cardHeight*.5));
        card.transform=CGAffineTransformIdentity;
        card.bounds=CGRectMake(0,0,cardWidth,cardHeight+34);
        card.center=CGPointMake(centerX+(index/self.cardsPerPage)*self.stride,centerY);
        card.preview.frame=CGRectMake(0,34,cardWidth,cardHeight);card.touchShield.frame=card.preview.frame;
        card.sessionPreview.frame=card.preview.bounds;
        [card.preview viewWithTag:12].frame=CGRectMake((cardWidth-54)/2,(cardHeight-54)/2,54,54);
        if(card.centerIcon && !card.staticPoster) {
            CGFloat iconSize=MIN(94,MAX(44,MIN(cardWidth,cardHeight)*.30));
            card.centerIcon.frame=CGRectMake((cardWidth-iconSize)*.5,(cardHeight-iconSize)*.5,iconSize,iconSize);
            card.centerIcon.layer.cornerRadius=iconSize*.225;
        }
    }
    self.selectedIndex=selectedIndex;
    self.pages.contentOffset=CGPointMake((selectedIndex/self.cardsPerPage)*self.stride,0);
    [self updateDeck];
    [self updateLiveGeometry];
}
- (void)updateLiveGeometry {
    if(self.restoring)return;
    // During a swipe, update only the currently visible cards and one
    // neighboring stride on either side. Every task has already received its
    // initial offscreen placement before dragging begins. This avoids
    // reconfiguring every remote app layer at each scroll callback.
    BOOL scrolling=self.scrollingDeck||self.pages.dragging||self.pages.decelerating;
    CGFloat preload=MAX(1,self.stride);
    CGRect nearby=CGRectMake(self.pages.contentOffset.x-preload,-1,
                             self.pages.bounds.size.width+preload*2,
                             self.pages.bounds.size.height+2);
    for(LCOrbitTaskCard *card in self.cards) {
        if(scrolling&&!CGRectIntersectsRect(card.frame,nearby))continue;
        if(card.staticPoster) {
            UIView *poster=card.staticPoster;
            CGRect frame=[card.preview convertRect:card.preview.bounds toView:poster.superview];
            if(!CGRectIsEmpty(frame) && isfinite(frame.origin.x) && isfinite(frame.origin.y)
               && isfinite(frame.size.width) && isfinite(frame.size.height)) {
                poster.frame=frame;
                poster.layer.cornerRadius=card.preview.layer.cornerRadius*fabs(card.transform.a);
                CGFloat iconSize=MIN(94,MAX(44,MIN(frame.size.width,frame.size.height)*.30));
                card.centerIcon.frame=CGRectMake((frame.size.width-iconSize)*.5,
                                                 (frame.size.height-iconSize)*.5,
                                                 iconSize,iconSize);
                card.centerIcon.layer.cornerRadius=iconSize*.225;
            }
            poster.alpha=card.alpha*card.preview.alpha;
            poster.hidden=card.hidden||card.preview.hidden;
        }
        LCOrbitTaskPlacement *placement=card.placement;
        if(!placement)continue;
        CGRect frame=TaskConvertRectBetweenViews(card.preview,card.preview.bounds,placement.parent);
        if(CGRectIsNull(frame)||CGRectIsEmpty(frame))continue;
        CGSize source=placement.view.bounds.size;
        if(source.width<=0||source.height<=0||CGRectIsEmpty(frame))continue;
        // Keep the hosted live content fitted to the preview's own bounds.
        // The task card's transform belongs to the overview UI and must not
        // become an additional scale/rotation applied to the guest live scene.
        CGSize previewSize=card.preview.bounds.size;
        CGFloat scale=MIN(previewSize.width/source.width,previewSize.height/source.height);
        if(!isfinite(scale)||scale<=0)continue;
        placement.view.transform=CGAffineTransformMakeScale(scale,scale);
        placement.view.center=CGPointMake(CGRectGetMidX(frame),CGRectGetMidY(frame));
        CGFloat radius=card.preview.layer.cornerRadius/MAX(.01,scale);
        placement.view.layer.cornerRadius=radius;
        CGRect shadowBounds=(CGRect){CGPointZero,source};
        if(!CGRectEqualToRect(placement.shadow.bounds,shadowBounds)||fabs(placement.shadowRadius-radius)>.5) {
            placement.shadow.bounds=shadowBounds;
            placement.shadowRadius=radius;
            placement.shadow.layer.shadowPath=[UIBezierPath bezierPathWithRoundedRect:shadowBounds cornerRadius:radius].CGPath;
        }
        placement.shadow.transform=placement.view.transform;
        placement.shadow.center=placement.view.center;
        placement.shadow.layer.zPosition=placement.view.layer.zPosition-.01;
        placement.shadow.alpha=placement.view.alpha;
        if(!TaskPlacementProbeLogged) {
            NSMutableArray<NSDictionary *> *taskStates=[NSMutableArray array];
            for(NSUInteger taskIndex=0;taskIndex<self.tasks.count && taskIndex<self.cards.count;taskIndex++) {
                NSDictionary *task=self.tasks[taskIndex];
                LCOrbitTaskCard *taskCard=self.cards[taskIndex];
                LCOrbitTaskPlacement *taskPlacement=taskCard.placement;
                UIView *taskParent=taskPlacement.parent;
                NSUInteger siblingIndex=taskParent?[taskParent.subviews indexOfObjectIdenticalTo:taskPlacement.view]:NSNotFound;
                [taskStates addObject:@{
                    @"index":@(taskIndex),
                    @"uuid":task[@"uuid"]?:@"",
                    @"active":@([task[@"active"] boolValue]),
                    @"cardLayerZ":@(taskCard.layer.zPosition),
                    @"liveLayerZ":@(taskPlacement.view.layer.zPosition),
                    @"liveWindowLevel":@(taskPlacement.view.window.windowLevel),
                    @"liveWindowAddress":[NSString stringWithFormat:@"%p",taskPlacement.view.window],
                    @"parentClass":NSStringFromClass(taskParent.class)?:@"",
                    @"parentAddress":[NSString stringWithFormat:@"%p",taskParent],
                    @"parentSubviewIndex":@(siblingIndex),
                    @"frame":NSStringFromCGRect(taskPlacement.view.frame),
                    @"transform":NSStringFromCGAffineTransform(taskPlacement.view.transform)
                }];
            }
            TaskPlacementProbeLogged=TaskAppendPlacementProbe(@"gnoix-overview-placement",@{
                @"controllerClass":NSStringFromClass(placement.controller.class)?:@"",
                @"geometryViewClass":NSStringFromClass(placement.view.class)?:@"",
                @"parentClass":NSStringFromClass(placement.parent.class)?:@"",
                @"liveWindowLevel":@(placement.view.window.windowLevel),
                @"overviewWindowLevel":@(OverviewWindow.windowLevel),
                @"geometryFrame":NSStringFromCGRect(placement.view.frame),
                @"targetFrame":NSStringFromCGRect(frame),
                @"scale":@(scale),
                @"layerZ":@(placement.view.layer.zPosition),
                @"selectedIndex":@(self.selectedIndex),
                @"cardIndex":@(card.index),
                @"cardLayerZ":@(card.layer.zPosition),
                @"taskStates":taskStates
            });
        }
    }
}
- (void)updateDeck {
    if(self.restoring||self.transitioning||!self.stride||!self.cards.count)return;
    CGFloat pagePosition=self.pages.contentOffset.x/self.stride;
    // During scrolling, skip visual updates for cards beyond the visible
    // page and its immediate neighbors. They catch up on entering the range.
    BOOL scrolling=self.scrollingDeck||self.pages.dragging||self.pages.decelerating;
    CGFloat preload=MAX(1,self.stride);
    CGRect nearby=CGRectMake(self.pages.contentOffset.x-preload,-1,
                             self.pages.bounds.size.width+preload*2,
                             self.pages.bounds.size.height+2);
    for(LCOrbitTaskCard *card in self.cards) {
        if(scrolling&&!CGRectIntersectsRect(card.frame,nearby))continue;
        card.restingTransform=CGAffineTransformIdentity;
        if(!self.gridPresentation) {
            CGFloat distance=(CGFloat)card.index-pagePosition;
            CGFloat pageX=distance*self.stride;
            // Earlier cards compress behind the focal card, with matching scroll speed at the focal point.
            CGFloat deckX=distance<0?pageX/(1-2.25*distance):pageX;
            CGFloat scale=1+.018*MAX(-3,MIN(1,distance));
            card.restingTransform=CGAffineTransformMake(scale,0,0,scale,deckX-pageX,0);
        }
        if(card!=self.draggingCard&&card!=self.reboundingCard &&
           !CGAffineTransformEqualToTransform(card.transform,card.restingTransform))
            card.transform=card.restingTransform;
        // Preserve the native task-list stack order. Focus state must not
        // promote a task card above the other sessions.
        CGFloat z=2+card.index;
        if(card.layer.zPosition!=z)card.layer.zPosition=z;
        if(card.placement) {
            // For Gnoix this is the actual floating-card ancestor in its
            // passthrough window, not merely the nested scene controller view.
            if(card.placement.view.layer.zPosition!=z)
                card.placement.view.layer.zPosition=z;
            card.placement.view.layer.masksToBounds=YES;
        }
        if(card.staticPoster && card.staticPoster.layer.zPosition!=z)
            card.staticPoster.layer.zPosition=z;
        if(card.alpha!=1)card.alpha=1;
    }
    CGFloat leftEdge=self.pages.contentOffset.x,rightEdge=leftEdge+self.pages.bounds.size.width;
    for(LCOrbitTaskCard *card in self.cards) {
        CGRect cardFrame=card.frame;
        CGFloat left=MAX(leftEdge+12,CGRectGetMinX(cardFrame));
        CGFloat right=MIN(rightEdge-12,CGRectGetMaxX(cardFrame));
        if(!self.gridPresentation&&card.index+1<self.cards.count)
            right=MIN(right,CGRectGetMinX(self.cards[card.index+1].frame)-5);
        CGFloat iconX=[card convertPoint:CGPointMake(left,0) fromView:self.pages].x;
        card.icon.alpha=MAX(0,MIN(1,(right-left-16)/9));
        card.icon.frame=CGRectMake(iconX,0,25,25);
        CGFloat titleWidth=MAX(0,(right-left)/card.transform.a-33);
        card.name.frame=CGRectMake(iconX+33,1,titleWidth,24);
        CGFloat titleVisibility=self.gridPresentation?(titleWidth>=26):MAX(0,MIN(1,(titleWidth-48)/20));
        card.name.alpha=titleVisibility*card.icon.alpha;
    }
}
- (void)selectPage:(NSUInteger)page {
    if(self.selectedIndex/self.cardsPerPage!=page)
        self.selectedIndex=MIN(self.cards.count-1,page*self.cardsPerPage);
}
- (void)scrollViewDidScroll:(UIScrollView *)scrollView {
    if(scrollView!=self.pages)return;
    if(self.stride>0&&self.cards.count) {
        NSUInteger lastPage=(self.cards.count-1)/self.cardsPerPage;
        [self selectPage:MIN(lastPage,(NSUInteger)MAX(0,llround(scrollView.contentOffset.x/self.stride)))];
    }
    // UIKit scroll delegates run every frame. Disable Core Animation's
    // implicit actions for the geometry updates, without disabling the
    // explicit spring animations used by entry, exit, and task selection.
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self updateDeck];
    [self updateLiveGeometry];
    [CATransaction commit];
}
- (void)scrollViewWillBeginDragging:(UIScrollView *)scrollView {
    if(scrollView!=self.pages)return;
    [self finishEntrance];
    self.dragStartPage=round(scrollView.contentOffset.x/MAX(1,self.stride));
    self.scrollingDeck=YES;
}
- (void)scrollViewWillEndDragging:(UIScrollView *)scrollView withVelocity:(CGPoint)velocity targetContentOffset:(inout CGPoint *)offset {
    if(scrollView!=self.pages||!self.stride||!self.cards.count)return;
    CGFloat current=scrollView.contentOffset.x/self.stride;
    CGFloat page=round(current);
    if(fabs(velocity.x)>.25) {
        // The finger can cross multiple cards. Release momentum can only
        // advance within one page of the drag start or settle the page reached.
        CGFloat start=self.scrollingDeck?self.dragStartPage:page;
        CGFloat directional=velocity.x>0?floor(current+.05)+1:ceil(current-.05)-1;
        page=MIN(MAX(directional,MIN(page,start-1)),MAX(page,start+1));
    }
    page=MIN(MAX(0,page),(self.cards.count-1)/self.cardsPerPage);
    offset->x=page*self.stride;offset->y=0;
}
- (void)scrollViewDidEndDragging:(UIScrollView *)scrollView willDecelerate:(BOOL)decelerate {
    if(scrollView!=self.pages||decelerate)return;
    if(self.stride&&self.cards.count) {
        CGFloat target=(self.selectedIndex/self.cardsPerPage)*self.stride;
        if(fabs(scrollView.contentOffset.x-target)>=.5) {
            BOOL animated=!UIAccessibilityIsReduceMotionEnabled();
            [scrollView setContentOffset:CGPointMake(target,0) animated:animated];
            if(animated)return;
        }
    }
    self.scrollingDeck=NO;
}
- (void)scrollViewDidEndDecelerating:(UIScrollView *)scrollView { if(scrollView==self.pages)self.scrollingDeck=NO; }
- (void)scrollViewDidEndScrollingAnimation:(UIScrollView *)scrollView { if(scrollView==self.pages)self.scrollingDeck=NO; }
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gesture {
    if(self.restoring||self.transitioning)return NO;
    if([gesture isKindOfClass:UIPanGestureRecognizer.class]) { CGPoint velocity=[(UIPanGestureRecognizer *)gesture velocityInView:self.view];return fabs(velocity.y)>fabs(velocity.x)*1.2; }
    return YES;
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gesture shouldReceiveTouch:(UITouch *)touch {
    if(gesture.view==self.view) { if([touch.view isDescendantOfView:self.dock])return NO;for(LCOrbitTaskCard *card in self.cards)if([touch.view isDescendantOfView:card])return NO; }
    return YES;
}
- (void)cardTapped:(UITapGestureRecognizer *)tap { if(tap.state==UIGestureRecognizerStateEnded)[self activateCard:(id)tap.view]; }
- (void)backgroundTapped:(UITapGestureRecognizer *)tap { if(tap.state==UIGestureRecognizerStateEnded)[LCOrbitTaskSwitcher dismissAnimatedWithHome]; }
- (void)setDockVisible:(BOOL)visible {
    self.lastDockVisibilityReason=visible?@"visible":@"hidden";
    self.dock.transform=visible?CGAffineTransformIdentity:CGAffineTransformMakeTranslation(0,32);
    self.dockGlass.effect=visible?[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark]:nil;
    self.dockScroll.alpha=visible?1:0;
    self.emptyLabel.alpha=visible?1:0;
}
- (void)alignPreviewOfCard:(LCOrbitTaskCard *)card toFrame:(CGRect)frame {
    if(CGRectIsEmpty(frame)||CGRectIsEmpty(card.preview.bounds))return;
    CGRect target=[self.pages convertRect:frame fromView:self.view];
    CGFloat sx=target.size.width/card.preview.bounds.size.width;
    CGFloat sy=target.size.height/card.preview.bounds.size.height;
    CGFloat x=CGRectGetMidX(target)-card.center.x;
    CGFloat y=CGRectGetMidY(target)-card.center.y-sy*(CGRectGetMidY(card.preview.frame)-CGRectGetMidY(card.bounds));
    card.transform=CGAffineTransformMake(sx,0,0,sy,x,y);
}
- (CGRect)expandedFrameForCard:(LCOrbitTaskCard *)card {
    LCOrbitTaskPlacement *placement=card.placement;
    if(!placement)return self.view.bounds;
    CGRect frame=TaskConvertRectBetweenViews(placement.parent,placement.originalFrame,self.view);
    return CGRectIsNull(frame)||CGRectIsEmpty(frame)?self.view.bounds:frame;
}
- (void)runTransitionWithDuration:(NSTimeInterval)duration damping:(CGFloat)damping velocity:(CGFloat)velocity
                      animations:(void (^)(void))animations completion:(void (^)(void))completion {
    self.transitioning=YES;
    self.pages.scrollEnabled=NO;
    if(UIAccessibilityIsReduceMotionEnabled()){completion();return;}
    UISpringTimingParameters *timing=[[UISpringTimingParameters alloc] initWithDampingRatio:damping
                                                                         initialVelocity:CGVectorMake(0,velocity)];
    self.transitionAnimator=[[UIViewPropertyAnimator alloc] initWithDuration:duration timingParameters:timing];
    [self.transitionAnimator addAnimations:animations];
    __weak typeof(self) weakSelf=self;
    [self.transitionAnimator addCompletion:^(UIViewAnimatingPosition position){
        LCOrbitTaskOverviewController *owner=weakSelf;
        if(!owner||CurrentOverview!=owner||owner.restoring)return;
        owner.transitionAnimator=nil;
        if(position==UIViewAnimatingPositionEnd)completion();
    }];
    [self.transitionAnimator startAnimation];
}
- (void)closeCard:(LCOrbitTaskCard *)card velocity:(CGFloat)velocity closeInPlace:(BOOL)closeInPlace {
    if(!card||self.restoring||self.transitioning||card.index>=self.tasks.count)return;
    [self finishEntrance];
    [self stopRebound];
    NSUInteger index=card.index;
    CGRect frame=[card.preview convertRect:card.preview.bounds toView:self.view];
    CGFloat travel=MAX(30,CGRectGetMaxY(frame)+60);
    CGFloat speed=MAX(0,MIN(5,-velocity/travel));
    __weak typeof(self) weakSelf=self;
    [self runTransitionWithDuration:.30 damping:1 velocity:speed animations:^{
        card.transform=CGAffineTransformConcat(card.transform,CGAffineTransformMakeTranslation(0,-travel));
        card.alpha=0;
        if(card.placement)card.placement.view.alpha=0;
        [weakSelf updateLiveGeometry];
    } completion:^{[weakSelf performTaskAtIndex:index close:YES];}];
}
- (void)expandCard:(LCOrbitTaskCard *)card completion:(void (^)(void))completion {
    [self finishEntrance];
    [self stopRebound];
    [self runTransitionWithDuration:.34 damping:.92 velocity:0 animations:^{
        self.backdrop.effect=nil;
        [self setDockVisible:NO];
        for(LCOrbitTaskCard *other in self.cards) {
            other.icon.alpha=0;
            other.name.alpha=0;
            if(other==card)continue;
            other.alpha=0;
            if(other.placement)other.placement.view.alpha=0;
        }
        card.alpha=1;
        card.preview.alpha=card.placement?0:1;
        [self alignPreviewOfCard:card toFrame:[self expandedFrameForCard:card]];
        [self updateLiveGeometry];
        // Icon-only posters live in the host layer and must expand with the
        // card instead of remaining a rounded tile during task activation.
        if(card.staticPoster)card.staticPoster.layer.cornerRadius=0;
        if(card.placement)card.placement.view.layer.cornerRadius=card.placement.cornerRadius;
    } completion:completion];
}
- (void)dockAppTapped:(LCOrbitTaskDockButton *)button {
    if(self.restoring||self.transitioning||button.tag<0||(NSUInteger)button.tag>=self.apps.count)return;
    NSDictionary *app=self.apps[button.tag];
    void(^handler)(NSDictionary *)=self.launchHandler;
    void (^complete)(void)=^{
        [LCOrbitTaskSwitcher dismiss];
        if(handler)handler(app);
    };
    [self finishEntrance];
    [self stopRebound];
    [button layoutIfNeeded];
    CGRect sourceFrame=[button.artwork convertRect:button.artwork.bounds toView:self.view];
    for(LCOrbitTaskCard *card in self.cards) {
        NSDictionary *task=self.tasks[card.index];
        if(SameGuest(app,task)) {
            CGRect preview=[card.preview convertRect:card.preview.bounds toView:self.view];
            if(!CGRectIntersectsRect(preview,self.view.bounds)){
                [self alignPreviewOfCard:card toFrame:sourceFrame];
                [self updateLiveGeometry];
            }
            [self expandCard:card completion:complete];
            return;
        }
    }
    BOOL needsCover=handler&&[app[@"launchable"] boolValue]&&![app[@"builtin"] boolValue]&&![app[@"classicOnly"] boolValue]&&![LCOrbitMultitask usesNativeTaskBackend];
    if(UIAccessibilityIsReduceMotionEnabled()&&!needsCover){complete();return;}
    UIView *surface=[[UIView alloc] initWithFrame:sourceFrame];
    surface.accessibilityIdentifier=@"orbit.dock.launch";
    surface.userInteractionEnabled=NO;
    surface.backgroundColor=[UIColor colorWithWhite:.13 alpha:1];
    surface.layer.cornerCurve=kCACornerCurveContinuous;
    surface.layer.cornerRadius=self.dockIconSize*.225;
    surface.clipsToBounds=YES;
    UIView *icon=[self dockArtworkForApp:app size:self.dockIconSize current:NO];
    [surface addSubview:icon];
    [self.view addSubview:surface];
    [self runTransitionWithDuration:.32 damping:.93 velocity:0 animations:^{
        self.pages.alpha=0;
        for(LCOrbitTaskPlacement *placement in self.placements) {
            placement.view.alpha=0;
            placement.shadow.alpha=0;
        }
        // The icon-only cards live outside the overview's pages/window.
        // Hide those host-layer posters alongside the live task views.
        for(LCOrbitTaskCard *card in self.cards)
            if(card.staticPoster)card.staticPoster.alpha=0;
        [self setDockVisible:NO];
        surface.frame=self.view.bounds;
        surface.layer.cornerRadius=0;
        icon.center=CGPointMake(CGRectGetMidX(surface.bounds),CGRectGetMidY(surface.bounds));
        icon.transform=CGAffineTransformMakeScale(1.3,1.3);
    } completion:^{
        if(needsCover)KeepDockLaunchCover(self.hostScene,app,surface,icon);
        complete();
    }];
}
- (BOOL)accessibilityPerformEscape { [LCOrbitTaskSwitcher dismiss];return YES; }
- (void)stopRebound {
    if(!self.reboundAnimator)return;
    [self.reboundAnimator stopAnimation:YES];
    self.reboundAnimator=nil;
    LCOrbitTaskCard *card=self.reboundingCard;
    self.reboundingCard=nil;
    card.transform=card.restingTransform;
    [self updateLiveGeometry];
}
- (void)cardPanned:(UIPanGestureRecognizer *)pan {
    LCOrbitTaskCard *card=(id)pan.view;
    if(![card isKindOfClass:LCOrbitTaskCard.class]||self.restoring||self.transitioning)return;
    CGPoint translation=[pan translationInView:self.view],velocity=[pan velocityInView:self.view];
    if(pan.state==UIGestureRecognizerStateBegan) {
        if(fabs(velocity.y)<=fabs(velocity.x)*1.2)return;
        [self finishEntrance];
        CALayer *visible=self.reboundingCard==card?card.layer.presentationLayer:nil;
        CGFloat offset=visible?visible.affineTransform.ty-card.restingTransform.ty:0;
        [self stopRebound];
        self.draggingCard=card;
        self.dragStartOffset=offset;
        [self updateDeck];
    }
    if(self.draggingCard!=card)return;
    if(pan.state==UIGestureRecognizerStateBegan||pan.state==UIGestureRecognizerStateChanged||pan.state==UIGestureRecognizerStateEnded) {
        CGFloat y=translation.y+self.dragStartOffset;
        if(y>0)y=.25*y/(1+y/MAX(1,card.preview.bounds.size.height));
        card.transform=CGAffineTransformConcat(card.restingTransform,CGAffineTransformMakeTranslation(0,y));
        [self updateLiveGeometry];
    }
    if(pan.state!=UIGestureRecognizerStateEnded&&pan.state!=UIGestureRecognizerStateCancelled&&pan.state!=UIGestureRecognizerStateFailed)return;
    self.draggingCard=nil;
    CGFloat projected=translation.y+self.dragStartOffset+.12*MAX(-2200,MIN(1400,velocity.y));
    BOOL upward=translation.y< -8&&fabs(translation.y)>fabs(translation.x)*1.12;
    if(pan.state==UIGestureRecognizerStateEnded&&upward&&projected< -card.preview.bounds.size.height*.23) {
        [self closeCard:card velocity:velocity.y];
        return;
    }

    CGFloat offset=card.transform.ty-card.restingTransform.ty;
    if(UIAccessibilityIsReduceMotionEnabled()||fabs(offset)<.5) {
        card.transform=card.restingTransform;
        [self updateDeck];[self updateLiveGeometry];
        return;
    }
    CGFloat springVelocity=pan.state==UIGestureRecognizerStateEnded?MAX(-4,MIN(4,velocity.y/-offset)):0;
    UISpringTimingParameters *timing=[[UISpringTimingParameters alloc] initWithDampingRatio:.84
                                                                         initialVelocity:CGVectorMake(0,springVelocity)];
    self.reboundingCard=card;
    self.reboundAnimator=[[UIViewPropertyAnimator alloc] initWithDuration:.32 timingParameters:timing];
    __weak typeof(self) weakSelf=self;
    [self.reboundAnimator addAnimations:^{ card.transform=card.restingTransform;[weakSelf updateLiveGeometry]; }];
    [self.reboundAnimator addCompletion:^(UIViewAnimatingPosition position){
        LCOrbitTaskOverviewController *owner=weakSelf;
        owner.reboundAnimator=nil;owner.reboundingCard=nil;
        [owner updateDeck];[owner updateLiveGeometry];
    }];
    [self.reboundAnimator startAnimation];
}
- (void)activateCard:(LCOrbitTaskCard *)card {
    if(!card||self.restoring||self.transitioning||card.index>=self.tasks.count)return;
    NSUInteger index=card.index;
    __weak typeof(self) weakSelf=self;
    [self expandCard:card completion:^{[weakSelf performTaskAtIndex:index close:NO];}];
}
- (void)closeCard:(LCOrbitTaskCard *)card { [self closeCard:card velocity:0]; }
- (void)closeCard:(LCOrbitTaskCard *)card velocity:(CGFloat)velocity {
    [self closeCard:card velocity:velocity closeInPlace:YES];
}
- (void)performTaskAtIndex:(NSUInteger)index close:(BOOL)close {
    NSDictionary *task=self.tasks[index];
    UIWindowScene *scene=self.hostScene;
    NSError *error=nil;
    if(close) {
        LCOrbitTaskCard *card=self.cards[index];
        LCOrbitTaskPlacement *placement=card.placement;
        NSMutableDictionary *frames=[NSMutableDictionary dictionary];
        for(LCOrbitTaskCard *other in self.cards) if(other!=card)
            frames[self.tasks[other.index][@"token"]]=[NSValue valueWithCGRect:
                [other.preview convertRect:other.preview.bounds toView:self.view]];

        // Exit callbacks can run synchronously. Release only this preview
        // before closing so a callback cannot dismiss the surviving deck.
        if(placement) [self.placements removeObjectIdenticalTo:placement];
        BOOL success=[LCOrbitMultitask closeTaskFromOverview:task error:&error];
        self.transitioning=NO;
        self.pages.scrollEnabled=YES;
        if(success) {
            if(placement) {
                placement.hidden=YES;
                [placement restore];
                [placement restoreConstraints];
            }
            [self removeClosedTaskWithToken:task[@"token"]];
            if(!self.cards.count && !self.apps.count) {
                [LCOrbitTaskSwitcher dismissAnimatedWithHome];
                return;
            }
            if(!UIAccessibilityIsReduceMotionEnabled()) [self animateReflowFromFrames:frames];
            return;
        }
        if(placement) [self.placements addObject:placement];
        card.alpha=1;
        if(placement)placement.view.alpha=1;
        [self updateDeck];
        [self updateLiveGeometry];
        NSString *message=error.localizedDescription?:@"此任务已结束或发生变化。";
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,message);
        UIViewController *presenter=CurrentOverview?:scene.keyWindow.rootViewController;
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"无法操作此 App" message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:NO completion:nil];
        return;
    } else {
        BOOL success=[LCOrbitMultitask activateTask:task error:&error];
        if(success)return;
        [LCOrbitTaskSwitcher dismiss];
        NSString *message=error.localizedDescription?:@"此任务已结束或发生变化。";
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,message);
        UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"无法操作此 App" message:message preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    }
    NSString *message=error.localizedDescription?:@"此任务已结束或发生变化。";
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,message);
    UIViewController *presenter=CurrentOverview?:scene.keyWindow.rootViewController;
    UIAlertController *alert=[UIAlertController alertControllerWithTitle:@"无法操作此 App" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:NO completion:nil];
}

- (void)restorePlacementsForClose {
    NSArray *ordered=[self.placements copy];
    for(LCOrbitTaskPlacement *placement in ordered) [placement restore];
    for(LCOrbitTaskPlacement *placement in ordered) [placement restoreConstraints];
}

- (void)removeClosedTaskWithToken:(NSString *)token {
    NSUInteger index=NSNotFound;
    for(NSUInteger candidate=0;candidate<self.tasks.count;candidate++)
        if([self.tasks[candidate][@"token"] isEqual:token]){index=candidate;break;}
    if(index==NSNotFound)return;

    UIViewController *retiring=self.tasks[index][@"window"];
    if(!retiring.view.hidden)retiring.view.hidden=YES;
    for(LCOrbitTaskCard *card in self.cards)if(card.placement.controller==retiring)card.placement.view.alpha=0;

    NSMutableArray *tasks=[self.tasks mutableCopy];
    [tasks removeObjectAtIndex:index];
    NSMutableArray *cards=[self.cards mutableCopy];
    LCOrbitTaskCard *closed=cards[index];
    [cards removeObjectAtIndex:index];
    [closed.staticPoster removeFromSuperview];
    [closed removeFromSuperview];

    self.tasks=tasks;
    self.cards=cards;
    for(NSUInteger cardIndex=0;cardIndex<cards.count;cardIndex++)((LCOrbitTaskCard *)cards[cardIndex]).index=cardIndex;
    if(index<self.selectedIndex) self.selectedIndex--;
    if(self.selectedIndex>=cards.count)self.selectedIndex=cards.count?cards.count-1:0;

    if(!cards.count) {
        if(!self.emptyLabel) {
            UILabel *empty=[UILabel new];empty.accessibilityIdentifier=@"orbit.task.empty";empty.text=@"没有正在运行的 App";empty.textAlignment=NSTextAlignmentCenter;empty.font=[UIFont systemFontOfSize:15 weight:UIFontWeightMedium];empty.textColor=[UIColor.whiteColor colorWithAlphaComponent:.82];[self.view addSubview:empty];self.emptyLabel=empty;
        }
        self.laidOutBounds=CGRectNull;
        self.pages.alpha=0;
        [self.view setNeedsLayout];
        [self.view layoutIfNeeded];
        return;
    }

    self.laidOutBounds=CGRectNull;
    self.selectedIndex=MIN(self.selectedIndex,cards.count-1);
    self.pages.alpha=1;
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self updateDeck];
    [self updateLiveGeometry];
}

- (void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator { [LCOrbitTaskSwitcher dismiss];[super viewWillTransitionToSize:size withTransitionCoordinator:coordinator]; }
- (void)applicationChanged:(NSNotification *)notification {
    UIViewController *exitedWindow=notification.userInfo[@"exitedWindow"];
    if(exitedWindow&&![LCOrbitTaskSwitcher isPresentingWindow:exitedWindow])return;
    [LCOrbitTaskSwitcher dismiss];
}
- (void)animateEntrance {
    if(UIAccessibilityIsReduceMotionEnabled())return;
    NSInteger popMode=TaskPopMode();
    BOOL staged=popMode==0;
    LCOrbitTaskCard *card=self.cards.count?self.cards[self.selectedIndex]:nil;
    BOOL fromApp=card.placement&&!card.placement.hidden&&[self.tasks[self.selectedIndex][@"active"] boolValue];
    self.backdrop.effect=nil;
    [self setDockVisible:NO];
    for(LCOrbitTaskCard *other in self.cards) {
        other.alpha=0;
        other.placement.view.alpha=other==card&&fromApp?1:0;
    }
    if(fromApp) {
        [self alignPreviewOfCard:card toFrame:[self expandedFrameForCard:card]];
    } else {
        for(LCOrbitTaskCard *other in self.cards)
            other.transform=CGAffineTransformConcat(CGAffineTransformScale(other.restingTransform,.91,.91),CGAffineTransformMakeTranslation(0,32));
    }
    [self updateLiveGeometry];
    if(fromApp)card.placement.view.layer.cornerRadius=card.placement.cornerRadius;
    __weak typeof(self) weakSelf=self;
    UISpringTimingParameters *timing=[[UISpringTimingParameters alloc] initWithDampingRatio:.91];
    // The "off" setting still has to put the switcher on screen, it just does it
    // without a visible transition.
    self.entranceAnimator=[[UIViewPropertyAnimator alloc] initWithDuration:popMode==2?.01:.38 timingParameters:timing];
    [self.entranceAnimator addAnimations:^{
        LCOrbitTaskOverviewController *owner=weakSelf;
        owner.backdrop.effect=[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemMaterialDark];
        [owner setDockVisible:YES];
        [owner updateDeck];
        for(LCOrbitTaskPlacement *placement in owner.placements)placement.view.alpha=1;
        [owner updateLiveGeometry];
        if(staged) {
            // Stagger the visible cards only; the rest of the live scenes
            // should not receive three offscreen CA animations each.
            NSUInteger step=0;
            NSUInteger currentPage=owner.selectedIndex/MAX((NSUInteger)1,owner.cardsPerPage);
            for(LCOrbitTaskCard *other in owner.cards) {
                NSUInteger page=other.index/MAX((NSUInteger)1,owner.cardsPerPage);
                if(page>currentPage+1 || (currentPage>0 && page+1<currentPage))continue;
                TaskFadeInLayer(other.layer,.045*step);
                TaskFadeInLayer(other.placement.view.layer,.045*step);
                TaskFadeInLayer(other.placement.shadow.layer,.045*step);
                TaskFadeInLayer(other.staticPoster.layer,.045*step);
                step++;
            }
            NSUInteger buttonStep=0;
            CGRect visibleDock=CGRectMake(owner.dockScroll.contentOffset.x,0,
                                          owner.dockScroll.bounds.size.width,
                                          owner.dockScroll.bounds.size.height);
            for(UIView *button in owner.dockScroll.subviews)
                if(CGRectIntersectsRect(button.frame,visibleDock))
                    TaskFadeInLayer(button.layer,.03*buttonStep++);
        }
    }];
    [self.entranceAnimator addCompletion:^(UIViewAnimatingPosition position){weakSelf.entranceAnimator=nil;}];
    [self.entranceAnimator startAnimation];
}
- (void)animateReflowFromFrames:(NSDictionary<NSString *,NSValue *> *)frames {
    if(!frames.count||!self.cards.count)return;
    BOOL moved=NO;
    for(LCOrbitTaskCard *card in self.cards) {
        NSValue *previous=frames[self.tasks[card.index][@"token"]];
        if(!previous)continue;
        CGRect current=[card.preview convertRect:card.preview.bounds toView:self.view];
        if(CGRectEqualToRect(current,previous.CGRectValue))continue;
        [self alignPreviewOfCard:card toFrame:previous.CGRectValue];
        moved=YES;
    }
    if(!moved)return;
    [self updateLiveGeometry];
    UISpringTimingParameters *timing=[[UISpringTimingParameters alloc] initWithDampingRatio:.88];
    self.entranceAnimator=[[UIViewPropertyAnimator alloc] initWithDuration:.28 timingParameters:timing];
    __weak typeof(self) weakSelf=self;
    [self.entranceAnimator addAnimations:^{[weakSelf updateDeck];[weakSelf updateLiveGeometry];}];
    [self.entranceAnimator addCompletion:^(UIViewAnimatingPosition position){weakSelf.entranceAnimator=nil;}];
    [self.entranceAnimator startAnimation];
}
- (void)finishEntrance {
    UIViewPropertyAnimator *animator=self.entranceAnimator;
    if(animator.state==UIViewAnimatingStateActive) {
        [animator stopAnimation:NO];
        [animator finishAnimationAtPosition:UIViewAnimatingPositionEnd];
    }
}
- (void)animateDismissWithCompletion:(void (^)(void))completion {
    if(self.restoring||self.transitioning)return;
    [self finishEntrance];
    [self stopRebound];
    [self runTransitionWithDuration:.28 damping:1 velocity:0 animations:^{
        self.backdrop.effect=nil;
        [self setDockVisible:NO];
        self.pages.alpha=0;
        for(LCOrbitTaskCard *card in self.cards) {
            [card.layer removeAnimationForKey:@"task.stagger.in"];
            [card.staticPoster.layer removeAnimationForKey:@"task.stagger.in"];
            card.transform=CGAffineTransformConcat(CGAffineTransformScale(card.restingTransform,.86,.86),CGAffineTransformMakeTranslation(0,46));
            card.placement.view.alpha=0;
            // pages.alpha alone cannot fade sibling views in the host.
            // UpdateLiveGeometry derives their opacity from preview.alpha.
            if(card.staticPoster)card.preview.alpha=0;
        }
        [self updateLiveGeometry];
    } completion:completion];
}
- (void)validateTasks:(CADisplayLink *)link {
    if(self.restoring||link.timestamp-self.lastValidation<.8)return;self.lastValidation=link.timestamp;
    BOOL native=[LCOrbitMultitask usesNativeTaskBackend];
    if(![LCOrbitMultitask usesAdaptiveSwitcher]||[LCOrbitMultitask usesSystemMenu]||
       (!native&&![LCOrbitMultitask isManagingWindows])||
       !CGRectEqualToRect(self.hostScene.coordinateSpace.bounds,self.sceneBounds)){[LCOrbitTaskSwitcher dismiss];return;}
    NSArray *running=self.apps?[LCOrbitMultitask runningTasksForApps:self.apps]:[LCOrbitMultitask runningTasks];
    for(NSDictionary *task in self.tasks) {
        BOOL exists=NO;
        for(NSDictionary *current in running)
            if([current[@"token"] isEqual:task[@"token"]]&&current[@"window"]==task[@"window"]&&
               current[@"gnoixPreviewController"]==task[@"gnoixPreviewController"])exists=YES;
        if(!exists){[LCOrbitTaskSwitcher dismiss];return;}
    }
    for(LCOrbitTaskPlacement *placement in self.placements) {
        if(TaskUsesPiP(placement.controller)||placement.view.superview!=placement.parent){[LCOrbitTaskSwitcher dismiss];return;}
        [placement suppressLayerInput];
        [placement suppressGuestGestures];
    }
    // Read-only sampling after input suppression; card order and geometry remain untouched.
    LCOrbitTaskCard *probeCard=nil;
    if(self.cards.count) {
        NSUInteger preferred=MIN(self.selectedIndex,self.cards.count-1);
        LCOrbitTaskCard *candidate=self.cards[preferred];
        if(candidate.placement&&[self.tasks[candidate.index][@"backend"] isEqual:@"gnoix"])probeCard=candidate;
        if(!probeCard)for(LCOrbitTaskCard *candidate in self.cards)
            if(candidate.placement&&[self.tasks[candidate.index][@"backend"] isEqual:@"gnoix"]) {
                probeCard=candidate;
                if([self.tasks[candidate.index][@"active"] boolValue])break;
            }
    }
    if(probeCard)TaskAppendLivePreviewProbe(probeCard,self.tasks[probeCard.index],self.pages,self.activePreviewOnly);
    if(native) {
        for(LCOrbitTaskCard *card in self.cards) {
            NSDictionary *task=self.tasks[card.index];
            if(![task[@"backend"] isEqual:@"gnoix"]||card.placement)continue;
            BOOL allowed=!self.activePreviewOnly||[task[@"active"] boolValue];
            UIImage *image=allowed?[LCOrbitMultitask nativePreviewForTask:task]:nil;
            if(image) {
                if(!card.sessionPreview) {
                    card.sessionPreview=[[UIImageView alloc] initWithImage:image];
                    card.sessionPreview.contentMode=UIViewContentModeScaleAspectFill;
                    card.sessionPreview.clipsToBounds=YES;
                    [card.preview insertSubview:card.sessionPreview atIndex:0];
                } else card.sessionPreview.image=image;
                card.sessionPreview.frame=card.preview.bounds;
                card.sessionPreview.hidden=NO;
                card.centerIcon.hidden=YES;
            } else {
                card.sessionPreview.hidden=YES;
                card.centerIcon.hidden=NO;
            }
        }
    }
}
- (void)stopAndRestore {
    if(self.restoring)return;self.restoring=YES;[self.displayLink invalidate];self.displayLink=nil;[NSNotificationCenter.defaultCenter removeObserver:self];
    [self.entranceAnimator stopAnimation:YES];self.entranceAnimator=nil;
    [self.transitionAnimator stopAnimation:YES];self.transitionAnimator=nil;
    [self.reboundAnimator stopAnimation:YES];self.reboundAnimator=nil;
    [self.backdrop removeFromSuperview];self.backdrop=nil;
    // The static posters are temporary host-surface siblings, not Guest views.
    // Remove them before restoring any real windows or their constraints.
    for(LCOrbitTaskCard *card in self.cards) {
        [card.staticPoster removeFromSuperview];
        card.staticPoster=nil;
    }
    NSArray *ordered=[self.placements copy];
    for(LCOrbitTaskPlacement *placement in ordered) [placement restore];
    for(LCOrbitTaskPlacement *placement in ordered) [placement restoreConstraints];
    for(LCOrbitTaskPlacement *placement in ordered)if(placement.firstResponder && !placement.hidden) [placement.firstResponder becomeFirstResponder];
    // Keep every task guarded until visibility and input have been restored.
    [self.placements removeAllObjects];
}
- (void)dealloc { [self.displayLink invalidate];[NSNotificationCenter.defaultCenter removeObserver:self]; }
@end

@implementation LCOrbitTaskSwitcher
+ (BOOL)presentInScene:(UIWindowScene *)scene error:(NSError **)error {
    return [self presentInScene:scene apps:nil launchHandler:nil error:error];
}
+ (BOOL)presentInScene:(UIWindowScene *)scene apps:(NSArray<NSDictionary *> * _Nullable)apps launchHandler:(void (^ _Nullable)(NSDictionary *))handler error:(NSError **)error {
    return [self presentInScene:scene apps:apps dockIconSize:48 iconProvider:nil launchHandler:handler error:error];
}
+ (BOOL)presentInScene:(UIWindowScene *)scene apps:(NSArray<NSDictionary *> *)apps dockIconSize:(CGFloat)size
          iconProvider:(LCOrbitTaskDockIconProvider)provider launchHandler:(void (^)(NSDictionary *))handler error:(NSError **)error {
    return [self presentInScene:scene apps:apps dockIconSize:size iconProvider:provider launchHandler:handler
                     focusToken:nil excludedToken:nil restoredDock:NO error:error];
}
+ (BOOL)presentInScene:(UIWindowScene *)scene apps:(NSArray *)apps dockIconSize:(CGFloat)size
          iconProvider:(LCOrbitTaskDockIconProvider)provider launchHandler:(void (^)(NSDictionary *))handler
           focusToken:(NSString *)focusToken excludedToken:(NSString *)excludedToken
          restoredDock:(BOOL)restoredDock error:(NSError **)error {
    BOOL native=[LCOrbitMultitask usesNativeTaskBackend];
    // A scene can remain visible while UIKit temporarily marks it
    // foreground-inactive (for example during an overlay/scene transition).
    // It is still a valid presentation target; only a background/disconnected
    // scene must be rejected here.
    BOOL sceneForeground=scene &&
        (scene.activationState==UISceneActivationStateForegroundActive ||
         scene.activationState==UISceneActivationStateForegroundInactive);
    NSString *rejection=nil;
    if(!NSThread.isMainThread) rejection=@"任务切换必须在主线程打开。";
    else if(!scene) rejection=@"未找到当前 LC 窗口场景，请回到 LC 主窗口后重试。";
    else if(!sceneForeground) rejection=[NSString stringWithFormat:@"当前 LC 窗口尚未处于前台（场景状态：%ld），请回到 LC 主窗口后重试。",(long)scene.activationState];
    else if(![LCOrbitMultitask usesAdaptiveSwitcher]) rejection=@"请先在当前 LC 窗口选择“自适应”多任务切换模式。";
    else if([LCOrbitMultitask usesSystemMenu]) rejection=@"当前仍选择 LC 系统多任务菜单，请切换为“自适应”后重试。";
    else if(!native&&![LCOrbitMultitask isManagingWindows]) rejection=@"LC 多任务尚未启用或窗口管理接口未就绪，请先开启“多任务”并确认微珠已加载到 LC 主程序。";
    if(rejection) {
        if(error)*error=[NSError errorWithDomain:@"LCOrbitTaskSwitcher" code:1 userInfo:@{NSLocalizedDescriptionKey:rejection}];
        return NO;
    }
    if(ActiveLaunchCover.launchWindow.windowScene==scene)return YES;
    [self dismiss];NSMutableArray *tasks=[NSMutableArray array];
    for(NSDictionary *task in (apps?[LCOrbitMultitask runningTasksForApps:apps]:[LCOrbitMultitask runningTasks])) {
        UIViewController *controller=task[@"window"];
        if(![task[@"token"] isKindOfClass:NSString.class]||![task[@"token"] length]||
           [task[@"token"] isEqual:excludedToken])continue;
        if([task[@"native"] boolValue]) {
            [tasks addObject:task];
            continue;
        }
        if(![controller isKindOfClass:UIViewController.class])continue;
        if(controller.isViewLoaded&&controller.view.superview&&controller.view.window.windowScene==scene)[tasks addObject:task];
    }
    if(!tasks.count&&!apps.count){[LCOrbitMultitask showHome];return YES;}
    BOOL activePreviewOnly=TaskActivePreviewOnly();
    UIViewController *liveWindow=[LCOrbitMultitask activeWindow];
    BOOL isTracked=NO;
    for(NSDictionary *task in tasks)if(task[@"window"]==liveWindow){isTracked=YES;break;}
    if(!isTracked) {
        liveWindow=nil;
        for(NSDictionary *task in tasks)if([task[@"active"] boolValue]){liveWindow=task[@"window"];break;}
    }
    NSMutableArray *placements=[NSMutableArray array];
    for(NSDictionary *task in tasks) {
        BOOL gnoix=[task[@"backend"] isEqual:@"gnoix"];
        UIViewController *window=gnoix?task[@"gnoixPreviewController"]:task[@"window"];
        // Active-only preview must not remove inactive Gnoix windows from the
        // native card pipeline. Keep every host-owned card; change content only.
        BOOL eligible=gnoix ? (window!=nil) :
            (![task[@"native"] boolValue] && window && !TaskUsesPiP(window) &&
             (!activePreviewOnly || window==liveWindow));
        if(!eligible||![window isKindOfClass:UIViewController.class]||
           !window.isViewLoaded||!window.view.superview||window.view.window.windowScene!=scene)continue;
        LCOrbitTaskPlacement *placement=[[LCOrbitTaskPlacement alloc] initWithController:window];
        if(placement)[placements addObject:placement];
    }
    LCOrbitTaskOverviewController *controller=[LCOrbitTaskOverviewController new];controller.hostScene=scene;controller.tasks=tasks;controller.apps=[apps copy];controller.launchHandler=handler;controller.placements=placements;controller.sceneBounds=scene.coordinateSpace.bounds;
    // Preview mode must never select a different layout. Keep the exact same
    // native task presentation preference whether live previews are limited or not.
    controller.gridPresentation=([LCOrbitMultitask taskSwitcherPresentation]==1);
    controller.activePreviewOnly=activePreviewOnly;
    controller.initialDockVisible=restoredDock;
    controller.dockIconSize=MIN(50,MAX(24,size));
    controller.dockBottomGap=TaskDockBottomGap();
    controller.iconProvider=provider;
    // Keep selection and focal-card placement identical to the normal mode.
    // The active-only option changes preview content, never card ordering.
    for(NSUInteger index=0;index<tasks.count;index++)if([tasks[index][@"active"] boolValue]){
        controller.selectedIndex=index;
        break;
    }
    if(focusToken)for(NSUInteger index=0;index<tasks.count;index++)
        if([tasks[index][@"token"] isEqual:focusToken]){controller.selectedIndex=index;break;}
    CurrentOverview=controller;OverviewWindow=[[UIWindow alloc] initWithWindowScene:scene];OverviewWindow.accessibilityIdentifier=@"orbit.task.overview";OverviewWindow.backgroundColor=UIColor.clearColor;OverviewWindow.opaque=NO;OverviewWindow.windowLevel=UIWindowLevelNormal+80;OverviewWindow.rootViewController=controller;
    [controller installBackdrop];
    OverviewWindow.hidden=NO;[controller.view setNeedsLayout];[controller.view layoutIfNeeded];
    if(!restoredDock&&!focusToken)[controller animateEntrance];
    UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification,controller.cards.count?controller.cards[controller.selectedIndex]:controller.dock);return YES;
}
+ (void)dismiss {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self dismiss];});return;}
    LCOrbitTaskOverviewController *controller=CurrentOverview;if(!controller||controller.restoring)return;
    [controller dismissViewControllerAnimated:NO completion:nil];OverviewWindow.hidden=YES;[controller stopAndRestore];OverviewWindow.rootViewController=nil;OverviewWindow=nil;CurrentOverview=nil;
}
+ (void)dismissAnimated {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self dismissAnimated];});return;}
    [CurrentOverview animateDismissWithCompletion:^{[self dismiss];}];
}
+ (void)dismissAnimatedWithHome {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self dismissAnimatedWithHome];});return;}
    LCOrbitTaskOverviewController *controller=CurrentOverview;if(!controller){[LCOrbitMultitask showHome];return;}
    [controller animateDismissWithCompletion:^{
        [self dismiss];[LCOrbitMultitask showHome];
    }];
}
+ (NSUUID *)dockLaunchTokenForApp:(NSDictionary *)app {
    return SameGuest(ActiveLaunchCover.app,app)?ActiveLaunchCover.token:nil;
}
+ (void)beginDockLaunch:(NSUUID *)token {
    if(token&&[ActiveLaunchCover.token isEqual:token])[ActiveLaunchCover begin];
}
+ (void)cancelDockLaunch:(NSUUID *)token {
    if(token&&[ActiveLaunchCover.token isEqual:token])[ActiveLaunchCover stop];
}
+ (BOOL)isPresentingWindow:(UIViewController *)window {
    if(!window)return NO;
    // Icon-only cards are still part of the overview even though they don't
    // borrow the live scene. Preserve task-exit ownership and notifications.
    for(NSDictionary *task in CurrentOverview.tasks)
        if(task[@"window"]==window||task[@"gnoixPreviewController"]==window)return YES;
    return NO;
}
@end
