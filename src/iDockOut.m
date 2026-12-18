#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UIView *gDebugContainer = nil;
static UITextView *gDebugTextView = nil;
static id gAccessoryRegistration = nil;
static __weak UIWindowScene *gExtSceneFromDelegate = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static __weak UIViewController *gMigratedRootVC = nil;
static BOOL gMovedWholeRootVC = NO;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;
static NSString *gLastStatus = @"Waiting...";
static NSString *gAccessoryStatus = @"Not registered";
static NSInteger gExtSceneConnectCount = 0;

static void TrySetupExternalDisplay(void);
static void RestoreMainDisplay(void);
static void ScheduleProbes(void);
static void Configure16by9Mode(UIScreen *extScreen);
static UIWindowScene *FindExternalWindowScene(void);

// ============================================================================
// 1. 自定义外接屏 SceneDelegate
// ============================================================================
@interface iDockOutExtSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation iDockOutExtSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *ws = (UIWindowScene *)scene;
    gExtSceneFromDelegate = ws;
    gExtSceneConnectCount++;
    gLastStatus = @"ExtSceneDelegate connected!";

    Configure16by9Mode(ws.screen);

    UIWindow *win = [[UIWindow alloc] initWithWindowScene:ws];
    win.backgroundColor = [UIColor blackColor];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];
    vc.view.frame = win.bounds;
    win.rootViewController = vc;
    win.hidden = NO;

    self.window = win;
    gExtWindow = win;

    // 延迟 2.0 秒再迁移视图，确保 DmIOS 完成 Metal 管线与首帧初始化
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        TrySetupExternalDisplay();
    });
}

- (void)sceneDidDisconnect:(UIScene *)scene {
    if (scene == gExtSceneFromDelegate) gExtSceneFromDelegate = nil;
    self.window = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        RestoreMainDisplay();
    });
}

@end

// ============================================================================
// 2. iOS 27 动态注册 SceneAccessory（若 App 自身已有外接屏则跳过，不干扰 KYNS/NX2Apple）
// ============================================================================
static void RegisterExternalSceneAccessoryIfNeeded(UIWindow *mainWin) {
    if (gAccessoryRegistration != nil) return;

    // 如果 App 自己已经接管了外接屏（如 NX2Apple / KYNS），直接跳过
    if (FindExternalWindowScene() != nil && gExtSceneFromDelegate == nil) {
        gAccessoryStatus = @"Skipped (App native ext display)";
        return;
    }

    if (!mainWin || !mainWin.rootViewController) {
        gAccessoryStatus = @"Waiting for rootVC";
        return;
    }

    UIViewController *rootVC = mainWin.rootViewController;
    Class accessoryCls = NSClassFromString(@"UISceneAccessory");
    if (!accessoryCls) {
        gAccessoryStatus = @"UISceneAccessory class missing";
        return;
    }

    SEL factorySel = NSSelectorFromString(@"externalNonInteractiveSceneAccessoryWithConfiguration:");
    SEL regSel = NSSelectorFromString(@"registerSceneAccessory:");
    SEL setEnabledSel = NSSelectorFromString(@"setEnabled:");

    if (![accessoryCls respondsToSelector:factorySel] || ![rootVC respondsToSelector:regSel]) {
        gAccessoryStatus = @"iOS 27 selectors missing";
        return;
    }

    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:nil
                                                                  sessionRole:@"UIWindowSceneSessionRoleExternalDisplayNonInteractive"];
    config.delegateClass = [iDockOutExtSceneDelegate class];

    id accessory = ((id (*)(id, SEL, id))objc_msgSend)(accessoryCls, factorySel, config);
    if (!accessory) {
        gAccessoryStatus = @"Accessory creation nil";
        return;
    }

    id registration = ((id (*)(id, SEL, id))objc_msgSend)(rootVC, regSel, accessory);
    if (!registration) {
        gAccessoryStatus = @"registerSceneAccessory nil";
        return;
    }

    gAccessoryRegistration = registration;

    if ([registration respondsToSelector:setEnabledSel]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(registration, setEnabledSel, YES);
        gAccessoryStatus = @"Registered & Enabled (YES)";
    } else {
        gAccessoryStatus = @"Registered (no setEnabled:)";
    }
}

// ============================================================================
// 3. 视图与 Scene 查找
// ============================================================================
static UIView *FindRenderView(UIView *root) {
    if (!root) return nil;
    NSString *className = NSStringFromClass([root class]);
    if ([root.layer isKindOfClass:[CAMetalLayer class]] ||
        [root.layer isKindOfClass:[CAEAGLLayer class]] ||
        [className containsString:@"MTKView"] ||
        [className containsString:@"Metal"]) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        UIView *found = FindRenderView(sub);
        if (found) return found;
    }
    return nil;
}

static UIWindow *GetMainWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            NSString *role = ws.session.role ?: @"";
            if (![role containsString:@"ExternalDisplay"] && ws.screen == UIScreen.mainScreen) {
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) return w;
                }
                if (ws.windows.firstObject) return ws.windows.firstObject;
            }
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

static UIWindowScene *FindExternalWindowScene(void) {
    if (gExtSceneFromDelegate) return gExtSceneFromDelegate;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            NSString *role = ws.session.role ?: @"";
            if ([role containsString:@"ExternalDisplay"] || ws.screen != UIScreen.mainScreen) {
                return ws;
            }
        }
    }
    return nil;
}

// ============================================================================
// 4. 精简诊断浮窗（带 Hide 按钮）
// ============================================================================
@interface iDockOutHideAction : NSObject
@end
@implementation iDockOutHideAction
+ (void)hide:(UIButton *)sender {
    [gDebugContainer removeFromSuperview];
}
@end

static void ShowDebugBanner(void) {
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    UIView *rv = gMigratedView;
    NSString *layerInfo = @"N/A";
    if (rv && [rv.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *ml = (CAMetalLayer *)rv.layer;
        layerInfo = [NSString stringWithFormat:@"%.0fx%.0f (scale=%.1f)",
                     ml.drawableSize.width, ml.drawableSize.height, ml.contentsScale];
    }

    UIWindowScene *extScene = FindExternalWindowScene();
    UIScreen *extScreen = extScene ? extScene.screen : nil;

    NSString *summary = [NSString stringWithFormat:
        @"[iDockOut v7 FixBlackScreen]\n"
        @"Accessory: %@\n"
        @"ExtBounds: %@ | WholeVC: %@\n"
        @"MetalLayer: %@\n"
        @"Migrated: %@ | Status: %@",
        gAccessoryStatus,
        extScreen ? NSStringFromCGRect(extScreen.bounds) : @"N/A",
        gMovedWholeRootVC ? @"YES" : @"NO",
        layerInfo,
        gMigrated ? @"YES" : @"NO",
        gLastStatus
    ];

    CGFloat width = MIN(mainWin.bounds.size.width - 24, 460);
    CGFloat height = 112;

    if (!gDebugContainer) {
        gDebugContainer = [[UIView alloc] initWithFrame:CGRectMake(12, 32, width, height)];
        gDebugContainer.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.86];
        gDebugContainer.layer.borderColor = [UIColor greenColor].CGColor;
        gDebugContainer.layer.borderWidth = 1.0;
        gDebugContainer.layer.cornerRadius = 8.0;
        gDebugContainer.clipsToBounds = YES;
        gDebugContainer.layer.zPosition = 99999;

        gDebugTextView = [[UITextView alloc] initWithFrame:CGRectMake(6, 4, width - 76, height - 8)];
        gDebugTextView.backgroundColor = [UIColor clearColor];
        gDebugTextView.textColor = [UIColor greenColor];
        gDebugTextView.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
        gDebugTextView.editable = NO;
        [gDebugContainer addSubview:gDebugTextView];

        UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        hideBtn.frame = CGRectMake(width - 66, 8, 58, 28);
        hideBtn.backgroundColor = [UIColor colorWithWhite:0.25 alpha:1.0];
        [hideBtn setTitle:@"Hide" forState:UIControlStateNormal];
        [hideBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        hideBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        hideBtn.layer.cornerRadius = 5.0;
        [hideBtn addTarget:[iDockOutHideAction class] action:@selector(hide:) forControlEvents:UIControlEventTouchUpInside];
        [gDebugContainer addSubview:hideBtn];
    }

    gDebugTextView.text = summary;
    if (gDebugContainer.superview != mainWin) {
        [mainWin addSubview:gDebugContainer];
    }
    [mainWin bringSubviewToFront:gDebugContainer];
}

// ============================================================================
// 5. 外接屏 16:9 适配与画面迁移（防黑屏核心修复）
// ============================================================================
static void Configure16by9Mode(UIScreen *extScreen) {
    if (!extScreen) return;
    extScreen.overscanCompensation = UIScreenOverscanCompensationNone;
    UIScreenMode *bestMode = nil;
    for (UIScreenMode *mode in extScreen.availableModes) {
        CGFloat w = mode.size.width;
        CGFloat h = mode.size.height;
        if (h <= 0) continue;
        CGFloat ratio = w / h;
        if (fabs(ratio - (16.0 / 9.0)) < 0.02) {
            if ((int)w == 1920 && (int)h == 1080) {
                bestMode = mode;
                break;
            }
            if (!bestMode || (w * h > bestMode.size.width * bestMode.size.height)) {
                bestMode = mode;
            }
        }
    }
    if (bestMode) extScreen.currentMode = bestMode;
}

static void SyncMetalLayerToScreen(UIView *renderView, UIScreen *targetScreen, CGRect targetBounds) {
    CGFloat scale = targetScreen ? targetScreen.scale : 1.0;
    renderView.contentScaleFactor = scale;
    if ([renderView.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *mLayer = (CAMetalLayer *)renderView.layer;
        mLayer.contentsScale = scale;
        mLayer.drawableSize = CGSizeMake(targetBounds.size.width * scale,
                                         targetBounds.size.height * scale);
    }
    [renderView setNeedsLayout];
    [renderView layoutIfNeeded];
}

static void TrySetupExternalDisplay(void) {
    UIWindow *mainWin = GetMainWindow();
    if (mainWin) {
        RegisterExternalSceneAccessoryIfNeeded(mainWin);
    }

    // 如果不是我们自己接管的外接屏（如 NX2Apple / KYNS），不要插手
    if (gExtSceneFromDelegate == nil) {
        if (FindExternalWindowScene() != nil) {
            gLastStatus = @"Native ext display active";
        }
        ShowDebugBanner();
        return;
    }

    if (gMigrated) {
        ShowDebugBanner();
        return;
    }

    UIWindowScene *extScene = gExtSceneFromDelegate;
    UIScreen *extScreen = extScene.screen;
    if (!mainWin || !extScreen) return;

    UIView *renderView = FindRenderView(mainWin);
    if (!renderView) {
        gLastStatus = @"RenderView not found";
        ShowDebugBanner();
        return;
    }

    Configure16by9Mode(extScreen);

    if (!gExtWindow) {
        gExtWindow = [[UIWindow alloc] initWithWindowScene:extScene];
        gExtWindow.backgroundColor = [UIColor blackColor];
        UIViewController *extVC = [[UIViewController alloc] init];
        extVC.view.backgroundColor = [UIColor blackColor];
        extVC.view.frame = gExtWindow.bounds;
        gExtWindow.rootViewController = extVC;
    }

    gMigratedView = renderView;
    gOriginalFrame = renderView.frame;

    // 核心修复 1：如果 renderView 就是 rootViewController.view，直接迁移整个 rootViewController，避免破坏 VC 生命周期
    if (mainWin.rootViewController && renderView == mainWin.rootViewController.view) {
        gMovedWholeRootVC = YES;
        gMigratedRootVC = mainWin.rootViewController;

        UIViewController *blackVC = [[UIViewController alloc] init];
        blackVC.view.backgroundColor = [UIColor blackColor];
        mainWin.rootViewController = blackVC;

        gExtWindow.rootViewController = gMigratedRootVC;
        gMigratedRootVC.view.frame = gExtWindow.bounds;
        SyncMetalLayerToScreen(renderView, extScreen, gExtWindow.bounds);
        gLastStatus = @"Migrated whole RootVC";
    } else {
        // 核心修复 2：不先调用 removeFromSuperview，直接原子 addSubview 到目标视图，避免触发 didMoveToWindow(nil) 导致渲染循环暂停
        gMovedWholeRootVC = NO;
        gOriginalSuperview = renderView.superview;

        UIView *extRootView = gExtWindow.rootViewController.view;
        extRootView.frame = gExtWindow.bounds;

        renderView.translatesAutoresizingMaskIntoConstraints = YES;
        renderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        renderView.frame = extRootView.bounds;
        [extRootView addSubview:renderView];

        SyncMetalLayerToScreen(renderView, extScreen, extRootView.bounds);
        gLastStatus = @"Atomic reparented RenderView";

        if (!gBlackOverlay) {
            gBlackOverlay = [[UIView alloc] initWithFrame:mainWin.bounds];
            gBlackOverlay.backgroundColor = [UIColor blackColor];
            gBlackOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            gBlackOverlay.userInteractionEnabled = NO;
            [mainWin addSubview:gBlackOverlay];
        }
    }

    gExtWindow.hidden = NO;
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    gMigrated = YES;
    ShowDebugBanner();
}

static void RestoreMainDisplay(void) {
    if (!gMigrated) return;
    UIWindow *mainWin = GetMainWindow();
    UIView *renderView = gMigratedView;

    if (gMovedWholeRootVC && gMigratedRootVC && mainWin) {
        gExtWindow.rootViewController = nil;
        mainWin.rootViewController = gMigratedRootVC;
        gMigratedRootVC.view.frame = mainWin.bounds;
        if (renderView) {
            SyncMetalLayerToScreen(renderView, UIScreen.mainScreen, mainWin.bounds);
        }
    } else if (renderView && gOriginalSuperview) {
        renderView.frame = gOriginalFrame;
        [gOriginalSuperview addSubview:renderView];
        SyncMetalLayerToScreen(renderView, UIScreen.mainScreen, gOriginalFrame);
    }

    if (gBlackOverlay) {
        [gBlackOverlay removeFromSuperview];
        gBlackOverlay = nil;
    }
    if (gExtWindow) {
        gExtWindow.hidden = YES;
        gExtWindow = nil;
    }

    [UIApplication sharedApplication].idleTimerDisabled = NO;
    gMigrated = NO;
    gMovedWholeRootVC = NO;
    gLastStatus = @"Disconnected & restored";
    ShowDebugBanner();
}

static void ScheduleProbes(void) {
    NSArray<NSNumber *> *delays = @[@2.0, @4.0, @6.0];
    for (NSNumber *sec in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            TrySetupExternalDisplay();
        });
    }
}

__attribute__((constructor))
static void iDockOutInit(void) {
    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];
    [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];
    [nc addObserverForName:UISceneDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) RestoreMainDisplay();
    }];
}
