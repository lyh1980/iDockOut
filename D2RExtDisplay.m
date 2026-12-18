#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UILabel *gDebugLabel = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;
static NSString *gLastStatus = @"Waiting...";

// 递归查找 Metal / OpenGL ES 渲染视图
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

// 获取主屏活跃 UIWindow
static UIWindow *GetMainWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]] &&
            scene.activationState == UISceneActivationStateForegroundActive) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.screen == UIScreen.mainScreen) {
                for (UIWindow *w in ws.windows) {
                    if (w.isKeyWindow) return w;
                }
                if (ws.windows.firstObject) return ws.windows.firstObject;
            }
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

// 查找外接屏对应的 UIWindowScene
static UIWindowScene *FindExtScene(UIScreen *extScreen) {
    if (!extScreen) return nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.screen == extScreen) {
                return ws;
            }
        }
    }
    return nil;
}

// 在主屏顶层显示/刷新诊断浮窗
static void ShowDebugBanner(void) {
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    NSUInteger screenCount = UIScreen.screens.count;
    UIScreen *extScreen = (screenCount >= 2) ? UIScreen.screens[1] : nil;
    UIWindowScene *extScene = FindExtScene(extScreen);
    UIView *renderView = gMigrated ? gMigratedView : FindRenderView(mainWin);

    NSString *renderInfo = renderView
        ? [NSString stringWithFormat:@"%@ (%@)",
           NSStringFromClass([renderView class]),
           NSStringFromClass([renderView.layer class])]
        : @"NONE";

    NSString *extBoundsStr = extScreen ? NSStringFromCGRect(extScreen.bounds) : @"N/A";

    NSString *text = [NSString stringWithFormat:
        @"[iDockOut Debug]\n"
        @"Dylib Loaded: YES\n"
        @"Screens: %lu | ExtBounds: %@\n"
        @"ExtScene: %@ | Migrated: %@\n"
        @"RenderView: %@\n"
        @"Status: %@\n"
        @"(Tap to hide)",
        (unsigned long)screenCount,
        extBoundsStr,
        extScene ? @"YES" : @"NO",
        gMigrated ? @"YES" : @"NO",
        renderInfo,
        gLastStatus
    ];

    if (!gDebugLabel) {
        gDebugLabel = [[UILabel alloc] init];
        gDebugLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.85];
        gDebugLabel.textColor = [UIColor greenColor];
        gDebugLabel.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightMedium];
        gDebugLabel.numberOfLines = 0;
        gDebugLabel.layer.borderColor = [UIColor greenColor].CGColor;
        gDebugLabel.layer.borderWidth = 1.0;
        gDebugLabel.layer.cornerRadius = 8.0;
        gDebugLabel.clipsToBounds = YES;
        gDebugLabel.layer.zPosition = 99999;
        gDebugLabel.userInteractionEnabled = YES;

        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:gDebugLabel action:@selector(removeFromSuperview)];
        [gDebugLabel addGestureRecognizer:tap];
    }

    gDebugLabel.text = text;
    CGFloat width = MIN(mainWin.bounds.size.width - 24, 380);
    CGSize fit = [gDebugLabel sizeThatFits:CGSizeMake(width - 16, CGFLOAT_MAX)];
    gDebugLabel.frame = CGRectMake(12, 48, width, fit.height + 16);

    if (gDebugLabel.superview != mainWin) {
        [mainWin addSubview:gDebugLabel];
    }
    [mainWin bringSubviewToFront:gDebugLabel];
}

// 为外接屏选择 16:9 分辨率（优先 1080p）
static void Configure16by9Mode(UIScreen *extScreen) {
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
    if (bestMode) {
        extScreen.currentMode = bestMode;
    }
}

// 执行外接屏迁移
static void TrySetupExternalDisplay(void) {
    if (gMigrated) {
        ShowDebugBanner();
        return;
    }
    if (UIScreen.screens.count < 2) {
        gLastStatus = @"No external screen detected";
        ShowDebugBanner();
        return;
    }

    UIScreen *extScreen = UIScreen.screens[1];
    UIWindow *mainWin = GetMainWindow();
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

    UIWindowScene *extScene = FindExtScene(extScreen);
    if (extScene) {
        gExtWindow = [[UIWindow alloc] initWithWindowScene:extScene];
        gLastStatus = @"Migrated via UIWindowScene";
    } else {
        gExtWindow = [[UIWindow alloc] initWithFrame:extScreen.bounds];
        gExtWindow.screen = extScreen;
        gLastStatus = @"Migrated via legacy UIScreen (No ExtScene)";
    }

    gExtWindow.backgroundColor = [UIColor blackColor];
    UIViewController *extVC = [[UIViewController alloc] init];
    extVC.view.backgroundColor = [UIColor blackColor];
    extVC.view.frame = gExtWindow.bounds;
    gExtWindow.rootViewController = extVC;

    gMigratedView = renderView;
    gOriginalSuperview = renderView.superview;
    gOriginalFrame = renderView.frame;

    [renderView removeFromSuperview];
    renderView.translatesAutoresizingMaskIntoConstraints = YES;
    renderView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    renderView.frame = extVC.view.bounds;
    [extVC.view addSubview:renderView];

    if ([renderView.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *mLayer = (CAMetalLayer *)renderView.layer;
        CGFloat scale = extScreen.scale;
        mLayer.drawableSize = CGSizeMake(extScreen.bounds.size.width * scale,
                                         extScreen.bounds.size.height * scale);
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

// 拔线恢复主屏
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
    NSArray<NSNumber *> *delays = @[@1.0, @2.5, @5.0];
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

    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];

    [nc addObserverForName:UIScreenDidConnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];

    [nc addObserverForName:UIScreenDidDisconnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        RestoreMainDisplay();
    }];
}
