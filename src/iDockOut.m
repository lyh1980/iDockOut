#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UIView *gDebugContainer = nil;
static UITextView *gDebugTextView = nil;
static __weak UIWindowScene *gExtSceneFromDelegate = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;
static NSString *gLastStatus = @"Waiting...";
static NSString *gHookedClasses = @"None";
static NSInteger gHookTriggeredCount = 0;
static NSInteger gExtSceneConnectCount = 0;

static void TrySetupExternalDisplay(void);
static void RestoreMainDisplay(void);
static void ScheduleProbes(void);
static void HookAppDelegateClass(Class cls);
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
// 2. Runtime Hook：在 constructor 阶段直接拦截所有 AppDelegate 类（早于 UIApplicationMain）
// ============================================================================
static NSMutableDictionary<NSString *, NSValue *> *gOrigConfigIMPs = nil;
static NSMutableArray<NSString *> *gHookedClassList = nil;
typedef UISceneConfiguration *(*ConfigForSceneIMP)(id, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *);

static UISceneConfiguration *HookedConfigForScene(id self, SEL _cmd, UIApplication *application, UISceneSession *connectingSceneSession, UISceneConnectionOptions *options) {
    NSString *role = connectingSceneSession.role ?: @"";
    if ([role containsString:@"ExternalDisplay"]) {
        gHookTriggeredCount++;
        // 与 NX2Apple 一致：name 传 nil，直接指定 delegateClass
        UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:nil sessionRole:role];
        config.delegateClass = [iDockOutExtSceneDelegate class];
        return config;
    }

    NSString *clsName = NSStringFromClass([self class]);
    NSValue *origVal = gOrigConfigIMPs[clsName];
    if (origVal) {
        ConfigForSceneIMP origIMP = (ConfigForSceneIMP)[origVal pointerValue];
        if (origIMP) {
            return origIMP(self, _cmd, application, connectingSceneSession, options);
        }
    }
    return [[UISceneConfiguration alloc] initWithName:@"Default" sessionRole:role];
}

static void HookAppDelegateClass(Class cls) {
    if (!cls) return;
    if (!gOrigConfigIMPs) gOrigConfigIMPs = [NSMutableDictionary dictionary];
    if (!gHookedClassList) gHookedClassList = [NSMutableArray array];

    NSString *clsName = NSStringFromClass(cls);
    if (gOrigConfigIMPs[clsName] != nil) return;

    SEL sel = @selector(application:configurationForConnectingSceneSession:options:);
    Method origMethod = class_getInstanceMethod(cls, sel);
    if (origMethod) {
        IMP origIMP = method_getImplementation(origMethod);
        gOrigConfigIMPs[clsName] = [NSValue valueWithPointer:(void *)origIMP];
        class_replaceMethod(cls, sel, (IMP)HookedConfigForScene, method_getTypeEncoding(origMethod));
    } else {
        gOrigConfigIMPs[clsName] = [NSValue valueWithPointer:NULL];
        class_addMethod(cls, sel, (IMP)HookedConfigForScene, "@@:@@@");
    }

    [gHookedClassList addObject:clsName];
    gHookedClasses = [gHookedClassList componentsJoinedByString:@", "];
}

// 扫描已加载的非系统类，提前 Hook 所有实现 UIApplicationDelegate 的类（如 App / AppDelegate）
static void HookAllLoadedAppDelegatesEarly(void) {
    Protocol *appDelProto = @protocol(UIApplicationDelegate);
    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return;

    Class *classes = (Class *)malloc(sizeof(Class) * numClasses);
    if (!classes) return;
    numClasses = objc_getClassList(classes, numClasses);

    for (int i = 0; i < numClasses; i++) {
        Class cls = classes[i];
        Dl_info info;
        if (!dladdr((__bridge const void *)cls, &info) || !info.dli_fname) continue;
        if (strncmp(info.dli_fname, "/System/", 8) == 0 ||
            strncmp(info.dli_fname, "/usr/", 5) == 0) {
            continue;
        }
        NSString *name = NSStringFromClass(cls);
        if ([name isEqualToString:@"App"] ||
            [name isEqualToString:@"AppDelegate"] ||
            class_conformsToProtocol(cls, appDelProto)) {
            HookAppDelegateClass(cls);
        }
    }
    free(classes);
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
// 4. 精简诊断浮窗（确认生效后可一键隐藏）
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
        @"[iDockOut v5 EarlyHook]\n"
        @"Hooked: %@ | HookHits: %ld | ExtConn: %ld\n"
        @"Scenes(%lu): %@\n"
        @"UIScreens: %lu | ExtBounds: %@\n"
        @"Migrated: %@ | Status: %@",
        gHookedClasses,
        (long)gHookTriggeredCount,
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
    if (gMigrated) {
        ShowDebugBanner();
        return;
    }

    UIWindowScene *extScene = FindExternalWindowScene();
    UIScreen *extScreen = extScene ? extScene.screen : (UIScreen.screens.count >= 2 ? UIScreen.screens[1] : nil);

    if (!extScene && !extScreen) {
        gLastStatus = @"No extScene or extScreen detected";
        ShowDebugBanner();
        return;
    }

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
    NSArray<NSNumber *> *delays = @[@0.8, @2.0, @4.0];
    for (NSNumber *sec in delays) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            TrySetupExternalDisplay();
        });
    }
}

__attribute__((constructor))
static void iDockOutInit(void) {
    // 核心修复：在 UIApplicationMain 运行前直接扫描并 Hook AppDelegate 类
    HookAllLoadedAppDelegatesEarly();

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (UIApplication.sharedApplication.delegate) {
            HookAppDelegateClass([UIApplication.sharedApplication.delegate class]);
        }
        ScheduleProbes();
    }];
    [nc addObserverForName:UISceneWillConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { ScheduleProbes(); }];
    [nc addObserverForName:UISceneDidActivateNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { ScheduleProbes(); }];
    [nc addObserverForName:UISceneDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) RestoreMainDisplay();
    }];
    [nc addObserverForName:UIScreenDidConnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) { ScheduleProbes(); }];
    [nc addObserverForName:UIScreenDidDisconnectNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) RestoreMainDisplay();
    }];
}
