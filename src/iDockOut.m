#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;

// Recursively find the primary Metal or OpenGL ES rendering view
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

// Get the active main screen UIWindow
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

// Select the best 16:9 display mode (prefers 1920x1080)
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

// Migrate rendering layer to external display and black out main OLED screen
static void TrySetupExternalDisplay(void) {
    if (gMigrated) return;
    if (UIScreen.screens.count < 2) return;

    UIScreen *extScreen = UIScreen.screens[1];
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    UIView *renderView = FindRenderView(mainWin);
    if (!renderView) return;

    Configure16by9Mode(extScreen);

    // 1. Create external UIWindow (prefer UIWindowScene on iOS 13+)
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

    // 2. Save original hierarchy and migrate render view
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

    // 3. Apply OLED black overlay on main screen and disable idle timer
    [UIApplication sharedApplication].idleTimerDisabled = YES;
    if (!gBlackOverlay) {
        gBlackOverlay = [[UIView alloc] initWithFrame:mainWin.bounds];
        gBlackOverlay.backgroundColor = [UIColor blackColor];
        gBlackOverlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        gBlackOverlay.userInteractionEnabled = NO;
        [mainWin addSubview:gBlackOverlay];
    }

    gMigrated = YES;
    NSLog(@"[iDockOut] Migrated render view to external display: %@", NSStringFromCGRect(extScreen.bounds));
}

// Restore rendering view to main screen when external display disconnects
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
    NSLog(@"[iDockOut] External display disconnected, restored to main screen.");
}

// Delayed probes in case the engine initializes its render layer asynchronously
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
