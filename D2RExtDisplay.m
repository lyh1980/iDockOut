#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static BOOL gMigrated = NO;

// 递归查找承载游戏画面的 Metal 视图
static UIView *FindMetalView(UIView *root) {
    if (!root) return nil;
    if ([root.layer isKindOfClass:[CAMetalLayer class]] ||
        [NSStringFromClass([root class]) containsString:@"MTKView"] ||
        [NSStringFromClass([root class]) containsString:@"Metal"]) {
        return root;
    }
    for (UIView *sub in root.subviews) {
        UIView *found = FindMetalView(sub);
        if (found) return found;
    }
    return nil;
}

// 获取当前主屏活跃的 UIWindow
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

// 为外接屏挑选最合适的 16:9 分辨率（优先 1080p）
static void Configure16by9Mode(UIScreen *extScreen) {
    extScreen.overscanCompensation = UIScreenOverscanCompensationNone;
    UIScreenMode *bestMode = nil;
    for (UIScreenMode *mode in extScreen.availableModes) {
        CGFloat w = mode.size.width;
        CGFloat h = mode.size.height;
        if (h <= 0) continue;
        CGFloat ratio = w / h;
        // 匹配 16:9 (1.777...)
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

// 执行渲染层迁移 + 主屏纯黑遮罩
static void TrySetupExternalDisplay(void) {
    if (gMigrated) return;
    if (UIScreen.screens.count < 2) return;

    UIScreen *extScreen = UIScreen.screens[1];
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    UIView *metalView = FindMetalView(mainWin);
    if (!metalView) return;

    Configure16by9Mode(extScreen);

    // 1. 创建外接屏 UIWindow（优先绑定对应 UIWindowScene，兼容 iOS 13+）
    UIWindowScene *extScene = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.screen == extScreen) {
                extScene = ws;
                break;
            }
        }
    }

    if (extScene) {
        gExtWindow = [[UIWindow alloc] initWithWindowScene:extScene];
    } else {
        gExtWindow = [[UIWindow alloc] initWithFrame:extScreen.bounds];
        gExtWindow.screen = extScreen;
    }

    gExtWindow.backgroundColor = [UIColor blackColor];
    UIViewController *extVC = [[UIViewController alloc] init];
    extVC.view.backgroundColor = [UIColor blackColor];
    extVC.view.frame = gExtWindow.bounds;
    gExtWindow.rootViewController = extVC;

    // 2. 迁移 Metal 视图到外接屏并更新渲染尺寸
    [metalView removeFromSuperview];
    metalView.translatesAutoresizingMaskIntoConstraints = YES;
    metalView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    metalView.frame = extVC.view.bounds;
    [extVC.view addSubview:metalView];

    if ([metalView.layer isKindOfClass:[CAMetalLayer class]]) {
        CAMetalLayer *mLayer = (CAMetalLayer *)metalView.layer;
        CGFloat scale = extScreen.scale;
        mLayer.drawableSize = CGSizeMake(extScreen.bounds.size.width * scale,
                                         extScreen.bounds.size.height * scale);
    }

    gExtWindow.hidden = NO;

    // 3. iPhone 主屏盖纯黑 View（OLED 不发光）+ 禁止自动息屏
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    if (!gBlackOverlay) {
        gBlackOverlay = [[UIView alloc] initWithFrame:mainWin.bounds];
        gBlackOverlay.backgroundColor = [UIColor blackColor];
        gBlackOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        gBlackOverlay.userInteractionEnabled = NO; // 不拦截底层手势/输入
        [mainWin addSubview:gBlackOverlay];
    }

    gMigrated = YES;
    NSLog(@"[D2RExtDisplay] Migrated Metal view to external display: %@", NSStringFromCGRect(extScreen.bounds));
}

// 启动后多次延迟探测（防止引擎晚于 didFinishLaunching 才创建 MetalLayer）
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
static void D2RExtDisplayInit(void) {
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
}
