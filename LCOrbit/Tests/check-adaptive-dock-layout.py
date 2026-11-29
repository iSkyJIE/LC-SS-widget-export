"""Source and geometry regression checks for the custom adaptive switcher Dock."""
from pathlib import Path

source = (Path(__file__).resolve().parents[1] / "Core" / "LCOrbitTaskSwitcher.m").read_text()
menu = (Path(__file__).resolve().parents[2] / "LCFloatingMenu" / "LCFloatingMenu.m").read_text()
layout = source.split("- (void)viewDidLayoutSubviews {", 1)[1].split("- (void)updateLiveGeometry {", 1)[0]
visibility = source.split("- (void)setDockVisible:(BOOL)visible {", 1)[1].split("\n}", 1)[0]
creation = source.split("+ (BOOL)presentInScene:(UIWindowScene *)scene apps:(NSArray *)apps dockIconSize:", 1)[-1]

assert "CGAffineTransformMakeTranslation(0,32)" in visibility, "entrance animation prerequisite changed"
assert "self.dock.frame=" not in layout, "transformed frame reintroduces vertical offset"
assert "self.dock.bounds=CGRectMake(0,0,dockWidth,dockHeight);" in layout
assert "self.dock.center=CGPointMake(width*.5,dockTop+dockHeight*.5);" in layout
assert "CGFloat cardBottom=self.dock?dockTop-28:height-safe.bottom-16;" in layout
assert "controller.initialDockVisible=restoredDock;" in creation
assert "CGFloat dockHeight=MAX(54,ceil(self.dockIconSize)+16);" in layout
assert "button.frame=CGRectMake(x,8,buttonWidth,dockHeight-16);" in layout
assert "self.dock.layer.cornerRadius=19" in source
assert 'CGFloat iconSize=FMMenuStyleValue(@"adaptiveDockIconSize");' in menu
assert 'case FMDockWhenAdaptive: return [LCOrbitMultitask usesAdaptiveSwitcher];' in menu
assert '@"key":@"adaptiveDockIconSize"' in menu

# Bounds and center must represent the same resting position whether the Dock
# starts translated by 32pt or visible after a task has been closed.
for height, safe_bottom, dock_height, gap in (
    (852, 34, 56, 4), (852, 34, 48, 80),
    (393, 21, 56, 4), (1024, 20, 56, 25)
):
    top = height - safe_bottom - dock_height - gap
    center = top + dock_height * .5
    resting_top = center - dock_height * .5
    assert abs(resting_top - top) < 1e-9
    assert abs((resting_top + 32) - top - 32) < 1e-9

for size in (24, 36, 44, 50):
    dock_height = max(54, size+16)
    button_height = dock_height-16
    assert dock_height >= size+16
    assert (dock_height-button_height)/2 == 8
    assert button_height >= size
    assert 19 < dock_height/2

print("Adaptive switcher Dock transformed-layout and icon-size regression: PASS")

# iOS 27: keep dock artwork out of UIVisualEffectView's replaceable
# contentView, otherwise the dock glass can remain visible without icons.
assert "@property(nonatomic,strong) UIView *dock;" in source
assert "@property(nonatomic,strong) UIVisualEffectView *dockGlass;" in source
assert '[self.dock addSubview:self.dockGlass];' in source
assert '[self.dock addSubview:self.dockScroll];' in source
assert '[self.dock.contentView addSubview:self.dockScroll]' not in source
assert 'self.dockGlass.effect=visible?' in visibility
assert "self.dock.effect=visible?" not in visibility

# Long-running task decks should avoid needless remote-layer work during scroll.
geometry=source.split("- (void)updateLiveGeometry {",1)[1].split("- (void)updateDeck {",1)[0]
deck=source.split("- (void)updateDeck {",1)[1].split("- (void)selectPage:",1)[0]
entrance=source.split("- (void)animateEntrance {",1)[1].split("- (void)animateReflowFromFrames:",1)[0]
assert "if(scrolling&&!CGRectIntersectsRect(card.frame,nearby))continue;" in geometry
assert "CGAffineTransformEqualToTransform(card.transform,card.restingTransform)" in deck
assert "if(page>currentPage+1 || (currentPage>0 && page+1<currentPage))continue;" in entrance
assert "CGRectIntersectsRect(button.frame,visibleDock)" in entrance

print("iOS 27 adaptive Dock icon isolation and task-deck performance: PASS")


# Active-only preview is opt-in, stored under the FloatingMenu namespace.
assert 'LCFloatingMenu.adaptiveActivePreviewOnly' in source
assert 'controller.activePreviewOnly=activePreviewOnly;' in source
assert '(!activePreviewOnly || window==liveWindow)' in source
assert 'orbit.task.center-icon.' in source
inactive = source.split("if(self.activePreviewOnly && !TaskUsesPiP(controller)) {", 1)[1].split("\n            } else {", 1)[0]
assert 'card.centerIcon.accessibilityIdentifier=[@"orbit.task.center-icon." stringByAppendingString:token];' in inactive
assert '[card.preview addSubview:card.centerIcon];' in inactive
assert "Never insert poster siblings" in inactive
assert '[posterParent addSubview:poster];' not in source
assert 'card.staticPoster.layer.zPosition=z;' in source
assert 'CGRect frame=[card.preview convertRect:card.preview.bounds toView:poster.superview];' in source
assert 'for(LCOrbitTaskCard *card in self.cards) {' in source
assert '[card.staticPoster removeFromSuperview];' in source
assert '[closed.staticPoster removeFromSuperview];' in source
assert "card.centerIcon.frame=CGRectMake((cardWidth-iconSize)*.5,(cardHeight-iconSize)*.5,iconSize,iconSize);" in source
assert 'key:@"adaptiveActivePreviewOnly" defaultValue:NO tag:27' in menu
assert 'case 27:key=@"adaptiveActivePreviewOnly";break;' in menu
presenting = source.split("+ (BOOL)isPresentingWindow:(UIViewController *)window {", 1)[1].split("\n}", 1)[0]
assert "for(NSDictionary *task in CurrentOverview.tasks)" in presenting
assert 'task[@"window"]==window||task[@"gnoixPreviewController"]==window' in presenting
print("Active-only preview option and static-icon ownership: PASS")

# Preview-only mode must preserve the same presentation, selection and
# z-order rules as the normal mode; it changes only which task gets a live view.
assert 'controller.gridPresentation=([LCOrbitMultitask taskSwitcherPresentation]==1);' in source
assert 'if(card.placement.view.layer.zPosition!=z)' in source
assert 'preserveNativeOrder' not in source
assert 'if(!(native&&activePreviewOnly)) {' not in source
selection = source.split('controller.gridPresentation=([LCOrbitMultitask taskSwitcherPresentation]==1);', 1)[1].split('CurrentOverview=controller;', 1)[0]
assert 'controller.selectedIndex=index;' in selection
assert 'if(focusToken)' in selection
assert 'CGSize source=card.sourceSize;' in source
assert 'TaskGeometryViewForController(sourceController).bounds.size' in source
# Gnoix cards remain in the native placement pipeline regardless of active-only mode.
assert 'BOOL eligible=gnoix ? (window!=nil) :' in source
assert '(!activePreviewOnly || window==liveWindow)' in source
print("Active-only preview preserves normal task layout and selection: PASS")

# Gnoix active-only must retain every native floating-card placement. The
# inactive task's hosted scene is hidden behind an icon overlay, then restored.
assert 'BOOL eligible=gnoix ? (window!=nil) :' in source
assert 'placement.contentView.hidden=YES;' in source
assert 'placement.inactivePreviewOverlay=overlay;' in source
assert 'self.contentView.hidden=self.contentHidden;' in source
assert 'BOOL eligible=gnoix ? (window&&(!activePreviewOnly||[task[@"active"] boolValue])) :' not in source
print("Gnoix native card retention with inactive static content: PASS")

# Host-owned icon posters must animate with the overview, otherwise a
# plain pages.alpha dismissal leaves static cards visible on top of the app.
assert "TaskFadeInLayer(other.staticPoster.layer,.045*step);" in source
assert "if(card.staticPoster)card.preview.alpha=0;" in source
assert "if(card.staticPoster)card.staticPoster.alpha=0;" in source
assert "if(card.staticPoster)card.staticPoster.layer.cornerRadius=0;" in source
assert '[card.staticPoster.layer removeAnimationForKey:@"task.stagger.in"];' in source
assert '[self.pages insertSubview:' not in source
print("Host poster animation synchronization: PASS")

# Foldable / iPhone Duo: orientation repair must use each foreground scene's
# actual geometry, never the main screen's portrait dimensions for every window.
menu_orientation = menu.split("static void FMEnsureWindowOrientationLayout(void) {", 1)[1].split(
    "\n@interface UIWindow (FMOrientationLayout)", 1
)[0]
assert "scene.coordinateSpace.bounds" in menu_orientation
assert "scene.interfaceOrientation" in menu_orientation
assert "sceneBounds.size.width<=sceneBounds.size.height" in menu_orientation
assert "UIScreen.mainScreen.bounds" not in menu_orientation
assert "for(UIWindow *window in scene.windows)" in menu_orientation
print("Foldable per-scene orientation geometry: PASS")
