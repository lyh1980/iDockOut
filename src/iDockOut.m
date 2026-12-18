#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UIView *gDebugContainer = nil;
static UITextView *gDebugTextView = nil;
static id gAccessoryRegistration = nil; // 强引用持有 UISceneAccessoryRegistration，防止被释放后注销
static __weak UIWindowScene *gExtSceneFromDelegate = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;
static NSString *gLastStatus = @"Waiting...";
static NSString *gAccessoryStatus = @"Not registered";
static NSInteger gExtSceneConnectCount = 0;

static void TrySetupExternalDisplay(void);
static void RestoreMainDisplay(void);
static void ScheduleProbes(void);
static void Configure16by9Mode(UIScreen *extScreen);

// ============================================================================
// 1. 自定义外接屏 SceneDelegate：同步建窗接住外接屏 UIWindowScene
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

    // 同步建窗并显示，防止系统回退镜像
    UIWindow *win = [[UIWindow alloc] initWithWindowScene:ws];
    win.backgroundColor = [UIColor blackColor];
    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];
    vc.view.frame = win.bounds;
    win.rootViewController = vc;
    win.hidden = NO;

    self.window = win;
    gExtWindow = win;

    dispatch_async(dispatch_get_main_queue(), ^{
        TrySetupExternalDisplay();
        ScheduleProbes();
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
// 2. iOS 27 核心机制：通过 Runtime 动态调用 registerSceneAccessory:
// ============================================================================
static void RegisterExternalSceneAccessoryIfNeeded(UIWindow *mainWin) {
    if (gAccessoryRegistration != nil) return;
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

    if (![accessoryCls respondsToSelector:factorySel]) {
        gAccessoryStatus = @"Factory selector missing";
        return;
    }
    if (![rootVC respondsToSelector:regSel]) {
        gAccessoryStatus = @"VC registerSceneAccessory: missing";
        return;
    }

    UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:nil
                                                                  sessionRole:@"UIWindowSceneSessionRoleExternalDisplayNonInteractive"];
    config.delegateClass = [iDockOutExtSceneDelegate class];

    id accessory = ((id (*)(id, SEL, id))objc_msgSend)(accessoryCls, factorySel, config);
    if (!accessory) {
        gAccessoryStatus = @"Accessory creation returned nil";
        return;
    }

    id registration = ((id (*)(id, SEL, id))objc_msgSend)(rootVC, regSel, accessory);
    if (!registration) {
        gAccessoryStatus = @"registerSceneAccessory returned nil";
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

    NSSet<UIScene *> *scenes = UIApplication.sharedApplication.connectedScenes;
    NSMutableArray<NSString *> *roles = [NSMutableArray array];
    for (UIScene *s in scenes) {
        NSString *r = s.session.role ?: @"nil";
        [roles addObject:[r stringByReplacingOccurrencesOfString:@"UIWindowSceneSessionRole" withString:@""]];
    }
    UIWindowScene *extScene = FindExternalWindowScene();
    UIScreen *extScreen = extScene ? extScene.screen : (UIScreen.screens.count >= 2 ? UIScreen.screens[1] : nil);

    NSString *summary = [NSString stringWithFormat:
        @"[iDockOut v6 iOS27 SceneAccessory]\n"
        @"Accessory: %@\n"
        @"ExtConn: %ld | Scenes(%lu): %@\n"
        @"UIScreens: %lu | ExtBounds: %@\n"
        @"Migrated: %@ | Status: %@",
        gAccessoryStatus,
        (long)gExtSceneConnectCount,
        (unsigned long)scenes.count,
        roles.count ? [roles componentsJoinedByString:@", "] : @"NONE",
        (unsigned long)UIScreen.screens.count,
        extScreen ? NSStringFromCGRect(extScreen.bounds) : @"N/A",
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
// 5. 外接屏 16:9 适配与画面迁移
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

static void TrySetupExternalDisplay(void) {
    UIWindow *mainWin = GetMainWindow();
    if (mainWin) {
        // 先确保已向 iOS 27 注册外接屏 SceneAccessory
        RegisterExternalSceneAccessoryIfNeeded(mainWin);
    }

    if (gMigrated) {
        ShowDebugBanner();
        return;
    }

    UIWindowScene *extScene = FindExternalWindowScene();
    UIScreen *extScreen = extScene ? extScene.screen : (UIScreen.screens.count >= 2 ? UIScreen.screens[1] : nil);

    if (!extScene && !extScreen) {
        gLastStatus = @"Waiting for external scene...";
        ShowDebugBanner();
        return;
    }

    if (!mainWin) {
        gLastStatus = @"MainWindow is nil";
        return;
    }

    UIView *renderView = FindRenderView(mainWin);
    if (!renderView) {
        gLastStatus = @"RenderView not found";
        ShowDebugBanner();
        return;
    }

    Configure16by9Mode(extScreen);

    if (!gExtWindow) {
        if (extScene) {
            gExtWindow = [[UIWindow alloc] initWithWindowScene:extScene];
            gLastStatus = @"Migrated via UIWindowScene";
        } else {
            gExtWindow = [[UIWindow alloc] initWithFrame:extScreen.bounds];
            gExtWindow.screen = extScreen;
            gLastStatus = @"Migrated via legacy UIScreen";
        }
        gExtWindow.backgroundColor = [UIColor blackColor];
        UIViewController *extVC = [[UIViewController alloc] init];
        extVC.view.backgroundColor = [UIColor blackColor];
        extVC.view.frame = gExtWindow.bounds;
        gExtWindow.rootViewController = extVC;
    } else {
        gLastStatus = @"Migrated into ExtSceneDelegate window";
    }

    UIView *extRootView = gExtWindow.rootViewController.view;
    extRootView.frame = gExtWindow.bounds;

    gMigratedView = renderView;
    gOriginalSuperview = renderView.superview;
    gOriginalFrame = renderView.frame;

    [renderView removeFromSuperview];
    renderView.translatesAutoresizingMaskIntoConstraints = YES;
    renderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    renderView.frame = extRootView.bounds;
    [extRootView addSubview:renderView];

    if ([renderView.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *mLayer = (CAMetalLayer *)renderView.layer;
        CGFloat scale = extScreen ? extScreen.scale : 1.0;
        mLayer.drawableSize = CGSizeMake(gExtWindow.bounds.size.width * scale,
                                         gExtWindow.bounds.size.height * scale);
    }

    gExtWindow.hidden = NO;
    [UIApplication sharedApplication].idleTimerDisabled = YES;

    if (!gBlackOverlay) {
        gBlackOverlay = [[UIView alloc] initWithFrame:mainWin.bounds];
        gBlackOverlay.backgroundColor = [UIColor blackColor];
        gBlackOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        gBlackOverlay.userInteractionEnabled = NO;
        [mainWin addSubview:gBlackOverlay];
    }

    gMigrated = YES;
    ShowDebugBanner();
}

static void RestoreMainDisplay(void) {
    if (!gMigrated) return;
    UIView *renderView = gMigratedView;
    UIView *origSuper = gOriginalSuperview;

    if (renderView && origSuper) {
        [renderView removeFromSuperview];
        renderView.frame = gOriginalFrame;
        [origSuper addSubview:renderView];
        if ([renderView.layer isKindOfClass:[CAMetalLayer class]]) {
            CAMetalLayer *mLayer = (CAMetalLayer *)renderView.layer;
            CGFloat scale = UIScreen.mainScreen.scale;
            mLayer.drawableSize = CGSizeMake(gOriginalFrame.size.width * scale,
                                             gOriginalFrame.size.height * scale);
        }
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
    gLastStatus = @"Disconnected & restored";
    ShowDebugBanner();
}

static void ScheduleProbes(void) {
    NSArray<NSNumber *> *delays = @[@0.5, @1.5, @3.0, @5.0];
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
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];
    [nc addObserverForName:UISceneDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) RestoreMainDisplay();
    }];
    [nc addObserverForName:UIScreenDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];
    [nc addObserverForName:UIScreenDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) RestoreMainDisplay();
    }];
}
