#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UILabel *gDebugLabel = nil;
static __weak UIWindowScene *gExtSceneFromDelegate = nil;
static __weak UIView *gMigratedView = nil;
static __weak UIView *gOriginalSuperview = nil;
static CGRect gOriginalFrame;
static BOOL gMigrated = NO;
static BOOL gManifestPatched = NO;
static NSString *gLastStatus = @"Waiting...";
static NSString *gAppDelegateName = @"None";
static NSInteger gHookTriggeredCount = 0;
static NSInteger gManifestReadCount = 0;

static void TrySetupExternalDisplay(void);
static void RestoreMainDisplay(void);
static void ScheduleProbes(void);
static void HookAppDelegateClass(Class cls);
static void Configure16by9Mode(UIScreen *extScreen);

// ============================================================================
// 动态补丁：在内存中为 Info.plist 的 UIApplicationSceneManifest 注入外接屏声明
// ============================================================================
typedef NSDictionary *(*InfoDictIMP)(id, SEL);
typedef id (*ObjForInfoKeyIMP)(id, SEL, NSString *);

static InfoDictIMP gOrigInfoDictionary = NULL;
static ObjForInfoKeyIMP gOrigObjectForInfoKey = NULL;

static NSDictionary *PatchSceneManifest(NSDictionary *origManifest) {
    if (![origManifest isKindOfClass:[NSDictionary class]]) {
        return origManifest;
    }

    NSMutableDictionary *manifest = [origManifest mutableCopy];
	manifest[@"UIApplicationSupportsMultipleScenes"] = @YES;
    NSDictionary *origConfigs = manifest[@"UISceneConfigurations"];
    NSMutableDictionary *configs = [origConfigs isKindOfClass:[NSDictionary class]]
        ? [origConfigs mutableCopy]
        : [NSMutableDictionary dictionary];

    NSString *extRole = @"UIWindowSceneSessionRoleExternalDisplayNonInteractive";
    if (!configs[extRole]) {
        configs[extRole] = @[
            @{
                @"UISceneConfigurationName": @"iDockOutExternalConfig",
                @"UISceneDelegateClassName": @"iDockOutExtSceneDelegate"
            }
        ];
        gManifestPatched = YES;
    }

    manifest[@"UISceneConfigurations"] = [configs copy];
    return [manifest copy];
}

static NSDictionary *SwizzledInfoDictionary(id self, SEL _cmd) {
    if (!gOrigInfoDictionary) return nil;
    NSDictionary *orig = gOrigInfoDictionary(self, _cmd);

    static __thread BOOL inHook = NO;
    if (inHook || !orig) return orig;

    inHook = YES;
    NSDictionary *result = orig;
    if (self == [NSBundle mainBundle]) {
        NSDictionary *origManifest = orig[@"UIApplicationSceneManifest"];
        if ([origManifest isKindOfClass:[NSDictionary class]]) {
            gManifestReadCount++;
            NSMutableDictionary *mutableInfo = [orig mutableCopy];
            mutableInfo[@"UIApplicationSceneManifest"] = PatchSceneManifest(origManifest);
            result = [mutableInfo copy];
        }
    }
    inHook = NO;
    return result;
}

static id SwizzledObjectForInfoDictionaryKey(id self, SEL _cmd, NSString *key) {
    if (!gOrigObjectForInfoKey) return nil;
    id origVal = gOrigObjectForInfoKey(self, _cmd, key);

    static __thread BOOL inHook = NO;
    if (inHook || !origVal) return origVal;

    inHook = YES;
    id result = origVal;
    if (self == [NSBundle mainBundle] && [key isEqualToString:@"UIApplicationSceneManifest"]) {
        if ([origVal isKindOfClass:[NSDictionary class]]) {
            gManifestReadCount++;
            result = PatchSceneManifest((NSDictionary *)origVal);
        }
    }
    inHook = NO;
    return result;
}

static void HookNSBundleInfoDictionary(void) {
    Class bundleCls = [NSBundle class];

    Method mInfo = class_getInstanceMethod(bundleCls, @selector(infoDictionary));
    if (mInfo) {
        gOrigInfoDictionary = (InfoDictIMP)method_getImplementation(mInfo);
        method_setImplementation(mInfo, (IMP)SwizzledInfoDictionary);
    }

    Method mObj = class_getInstanceMethod(bundleCls, @selector(objectForInfoDictionaryKey:));
    if (mObj) {
        gOrigObjectForInfoKey = (ObjForInfoKeyIMP)method_getImplementation(mObj);
        method_setImplementation(mObj, (IMP)SwizzledObjectForInfoDictionaryKey);
    }
}

// ============================================================================
// 自定义外接屏 SceneDelegate：同步建窗接住外接屏 UIWindowScene，防止回退镜像
// ============================================================================
@interface iDockOutExtSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (strong, nonatomic) UIWindow *window;
@end

@implementation iDockOutExtSceneDelegate

- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *ws = (UIWindowScene *)scene;
    gExtSceneFromDelegate = ws;
    gLastStatus = @"ExtSceneDelegate connected!";

    Configure16by9Mode(ws.screen);

    // 必须在回调中同步创建并显示 UIWindow，否则 iOS 会判定未接管并回退系统镜像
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
    if (scene == gExtSceneFromDelegate) {
        gExtSceneFromDelegate = nil;
    }
    self.window = nil;
    dispatch_async(dispatch_get_main_queue(), ^{
        RestoreMainDisplay();
    });
}

@end

// ============================================================================
// Runtime Hook：拦截 AppDelegate 接管外接屏 Scene 请求（双保险）
// ============================================================================
static NSMutableDictionary<NSString *, NSValue *> *gOrigConfigIMPs = nil;
static void (*gOrigSetDelegate)(id, SEL, id<UIApplicationDelegate>) = NULL;

typedef UISceneConfiguration *(*ConfigForSceneIMP)(id, SEL, UIApplication *, UISceneSession *, UISceneConnectionOptions *);

static UISceneConfiguration *HookedConfigForScene(id self, SEL _cmd, UIApplication *application, UISceneSession *connectingSceneSession, UISceneConnectionOptions *options) {
    NSString *role = connectingSceneSession.role ?: @"";
    if ([role containsString:@"ExternalDisplay"]) {
        gHookTriggeredCount++;
        UISceneConfiguration *config = [[UISceneConfiguration alloc] initWithName:@"iDockOutExternalConfig" sessionRole:role];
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
    return [[UISceneConfiguration alloc] initWithName:@"Default Configuration" sessionRole:role];
}

static void HookAppDelegateClass(Class cls) {
    if (!cls) return;
    if (!gOrigConfigIMPs) gOrigConfigIMPs = [NSMutableDictionary dictionary];

    NSString *clsName = NSStringFromClass(cls);
    gAppDelegateName = clsName;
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
}

static void SwizzledSetDelegate(id self, SEL _cmd, id<UIApplicationDelegate> delegate) {
    if (delegate) {
        HookAppDelegateClass([delegate class]);
    }
    if (gOrigSetDelegate) {
        gOrigSetDelegate(self, _cmd, delegate);
    }
}

// ============================================================================
// 视图与 Scene 查找逻辑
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
// 诊断浮窗（黑底绿字，点击可关闭）
// ============================================================================
static void ShowDebugBanner(void) {
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    NSSet<UIScene *> *scenes = UIApplication.sharedApplication.connectedScenes;
    NSMutableArray<NSString *> *roleList = [NSMutableArray array];
    for (UIScene *s in scenes) {
        NSString *r = s.session.role ?: @"Unknown";
        r = [r stringByReplacingOccurrencesOfString:@"UIWindowSceneSessionRole" withString:@""];
        [roleList addObject:r];
    }
    NSString *rolesStr = roleList.count > 0 ? [roleList componentsJoinedByString:@", "] : @"NONE";

    NSDictionary *manifest = [NSBundle.mainBundle objectForInfoDictionaryKey:@"UIApplicationSceneManifest"];
    BOOL hasExtRole = (manifest[@"UISceneConfigurations"][@"UIWindowSceneSessionRoleExternalDisplayNonInteractive"] != nil);

    UIWindowScene *extScene = FindExternalWindowScene();
    UIScreen *extScreen = extScene ? extScene.screen : (UIScreen.screens.count >= 2 ? UIScreen.screens[1] : nil);
    UIView *renderView = gMigrated ? gMigratedView : FindRenderView(mainWin);

    NSString *renderInfo = renderView
        ? [NSString stringWithFormat:@"%@ (%@)", NSStringFromClass([renderView class]), NSStringFromClass([renderView.layer class])]
        : @"NONE";

    NSString *extBoundsStr = extScreen ? NSStringFromCGRect(extScreen.bounds) : @"N/A";

    NSString *text = [NSString stringWithFormat:
        @"[iDockOut Debug v3]\n"
        @"AppDel: %@ | HookHits: %ld\n"
        @"PlistPatched: %@ | ExtRole: %@ | Reads: %ld\n"
        @"Scenes(%lu): %@\n"
        @"UIScreens: %lu | ExtScene: %@ | ExtBounds: %@\n"
        @"Migrated: %@ | Render: %@\n"
        @"Status: %@ (Tap to hide)",
        gAppDelegateName,
        (long)gHookTriggeredCount,
        gManifestPatched ? @"YES" : @"NO",
        hasExtRole ? @"YES" : @"NO",
        (long)gManifestReadCount,
        (unsigned long)scenes.count,
        rolesStr,
        (unsigned long)UIScreen.screens.count,
        extScene ? @"YES" : @"NO",
        extBoundsStr,
        gMigrated ? @"YES" : @"NO",
        renderInfo,
        gLastStatus
    ];

    if (!gDebugLabel) {
        gDebugLabel = [[UILabel alloc] init];
        gDebugLabel.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.85];
        gDebugLabel.textColor = [UIColor greenColor];
        gDebugLabel.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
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
    CGFloat width = MIN(mainWin.bounds.size.width - 24, 460);
    CGSize fit = [gDebugLabel sizeThatFits:CGSizeMake(width - 16, CGFLOAT_MAX)];
    gDebugLabel.frame = CGRectMake(12, 36, width, fit.height + 16);

    if (gDebugLabel.superview != mainWin) {
        [mainWin addSubview:gDebugLabel];
    }
    [mainWin bringSubviewToFront:gDebugLabel];
}

// ============================================================================
// 外接屏 16:9 适配与画面迁移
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
    if (bestMode) {
        extScreen.currentMode = bestMode;
    }
}

static void TrySetupExternalDisplay(void) {
    if (UIApplication.sharedApplication.delegate) {
        HookAppDelegateClass([UIApplication.sharedApplication.delegate class]);
    }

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

    // 如果 SceneDelegate 已经建好外接窗口则直接复用，避免重叠建窗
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
    // 1. 最早时机 Hook NSBundle，在 UIKit 读取前动态注入外接屏 SceneManifest
    HookNSBundleInfoDictionary();

    // 2. Hook -[UIApplication setDelegate:] 以捕获游戏真正的 AppDelegate
    Method m = class_getInstanceMethod([UIApplication class], @selector(setDelegate:));
    if (m) {
        gOrigSetDelegate = (void (*)(id, SEL, id<UIApplicationDelegate>))method_getImplementation(m);
        method_setImplementation(m, (IMP)SwizzledSetDelegate);
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];

    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (UIApplication.sharedApplication.delegate) {
            HookAppDelegateClass([UIApplication.sharedApplication.delegate class]);
        }
        ScheduleProbes();
    }];

    [nc addObserverForName:UISceneWillConnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];

    [nc addObserverForName:UISceneDidActivateNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        ScheduleProbes();
    }];

    [nc addObserverForName:UISceneDidDisconnectNotification
                    object:nil
                     queue:[NSOperationQueue mainQueue]
                usingBlock:^(NSNotification *note) {
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) {
            RestoreMainDisplay();
        }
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
        if (!FindExternalWindowScene() && UIScreen.screens.count < 2) {
            RestoreMainDisplay();
        }
    }];
}
