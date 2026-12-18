#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>

static UIWindow *gExtWindow = nil;
static UIView *gBlackOverlay = nil;
static UIView *gDebugContainer = nil;
static UITextView *gDebugTextView = nil;
static UIButton *gCopyBtn = nil;
static NSString *gFullReport = @"";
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
// 1. 内存 Hook NSBundle（保留用于兼容未改 Info.plist 的 App）
// ============================================================================
typedef NSDictionary *(*InfoDictIMP)(id, SEL);
typedef id (*ObjForInfoKeyIMP)(id, SEL, NSString *);

static InfoDictIMP gOrigInfoDictionary = NULL;
static ObjForInfoKeyIMP gOrigObjectForInfoKey = NULL;

static NSDictionary *PatchSceneManifest(NSDictionary *origManifest) {
    if (![origManifest isKindOfClass:[NSDictionary class]]) return origManifest;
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
// 2. 自定义外接屏 SceneDelegate + AppDelegate Hook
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
        if (origIMP) return origIMP(self, _cmd, application, connectingSceneSession, options);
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
    if (delegate) HookAppDelegateClass([delegate class]);
    if (gOrigSetDelegate) gOrigSetDelegate(self, _cmd, delegate);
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
// 4. 全量底层诊断采集（CADisplay / Scene / Bundle / Runtime / Env / Host）
// ============================================================================
static NSString *DumpMethodsForClass(Class cls) {
    if (!cls) return @"  (nil class)\n";
    NSMutableString *out = [NSMutableString string];
    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    [out appendFormat:@"  [%@ methods (%u)]:\n", NSStringFromClass(cls), count];
    for (unsigned int i = 0; i < count; i++) {
        SEL s = method_getName(methods[i]);
        [out appendFormat:@"    - %@\n", NSStringFromSelector(s)];
    }
    if (methods) free(methods);
    return out;
}

static NSString *DumpNonSystemClasses(void) {
    NSMutableString *out = [NSMutableString string];
    int numClasses = objc_getClassList(NULL, 0);
    if (numClasses <= 0) return @"  (none)\n";

    Class *classes = (Class *)malloc(sizeof(Class) * numClasses);
    if (!classes) return @"  (malloc failed)\n";
    numClasses = objc_getClassList(classes, numClasses);

    NSMutableArray<NSString *> *matched = [NSMutableArray array];
    for (int i = 0; i < numClasses; i++) {
        Class cls = classes[i];
        Dl_info info;
        if (dladdr((__bridge const void *)cls, &info) && info.dli_fname) {
            if (strncmp(info.dli_fname, "/System/", 8) == 0 ||
                strncmp(info.dli_fname, "/usr/", 5) == 0) {
                continue;
            }
            NSString *name = NSStringFromClass(cls);
            NSString *img = [[NSString stringWithUTF8String:info.dli_fname] lastPathComponent];
            if ([name containsString:@"Scene"] ||
                [name containsString:@"Screen"] ||
                [name containsString:@"Display"] ||
                [name containsString:@"External"] ||
                [name containsString:@"Window"] ||
                [name containsString:@"App"] ||
                [name containsString:@"Metal"] ||
                [name containsString:@"Dm"] ||
                [name containsString:@"LC"]) {
                [matched addObject:[NSString stringWithFormat:@"%@ (%@)", name, img]];
            }
        }
    }
    free(classes);

    [matched sortUsingSelector:@selector(compare:)];
    [out appendFormat:@"  Matched non-system classes (%lu):\n", (unsigned long)matched.count];
    for (NSString *entry in matched) {
        [out appendFormat:@"    %@\n", entry];
    }
    return out;
}

static NSString *DumpCADisplays(NSUInteger *outCount) {
    NSMutableString *out = [NSMutableString string];
    if (outCount) *outCount = 0;
    @try {
        Class caDisplayCls = NSClassFromString(@"CADisplay");
        if (!caDisplayCls) {
            return @"  CADisplay class not found\n";
        }
        SEL selDisplays = NSSelectorFromString(@"displays");
        if (![caDisplayCls respondsToSelector:selDisplays]) {
            return @"  CADisplay +displays not supported\n";
        }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        NSArray *displays = [caDisplayCls performSelector:selDisplays];
#pragma clang diagnostic pop
        if (outCount) *outCount = displays.count;
        [out appendFormat:@"  CADisplay count: %lu\n", (unsigned long)displays.count];
        for (id d in displays) {
            id name = nil, displayId = nil, isExt = nil, bounds = nil, curMode = nil, availModes = nil;
            @try { name = [d valueForKey:@"name"]; } @catch (id e) {}
            @try { displayId = [d valueForKey:@"displayId"]; } @catch (id e) {}
            @try { isExt = [d valueForKey:@"external"]; } @catch (id e) {}
            @try { bounds = [d valueForKey:@"bounds"]; } @catch (id e) {}
            @try { curMode = [d valueForKey:@"currentMode"]; } @catch (id e) {}
            @try { availModes = [d valueForKey:@"availableModes"]; } @catch (id e) {}
            [out appendFormat:@"    - name=%@ id=%@ ext=%@ bounds=%@ mode=%@ avail=%lu\n",
             name, displayId, isExt, bounds, curMode,
             (unsigned long)([availModes isKindOfClass:[NSArray class]] ? [availModes count] : 0)];
        }
    } @catch (NSException *ex) {
        [out appendFormat:@"  CADisplay exception: %@\n", ex];
    }
    return out;
}

static NSString *BuildFullDiagnosticReport(NSString **outSummary) {
    NSMutableString *rep = [NSMutableString string];
    NSProcessInfo *pi = NSProcessInfo.processInfo;
    NSBundle *mb = NSBundle.mainBundle;
    UIApplication *app = UIApplication.sharedApplication;

    const char *img0 = _dyld_get_image_name(0);
    NSString *hostExecPath = img0 ? [NSString stringWithUTF8String:img0] : @"N/A";
    NSString *hostAppDir = [hostExecPath stringByDeletingLastPathComponent];

    [rep appendString:@"========== iDockOut v4 FULL DIAGNOSTIC ==========\n"];
    [rep appendFormat:@"ProcessName: %@\n", pi.processName];
    [rep appendFormat:@"OSVersion: %@\n", pi.operatingSystemVersionString];
    [rep appendFormat:@"HostExec(dyld[0]): %@\n", hostExecPath];
    [rep appendFormat:@"MainBundle.id: %@\n", mb.bundleIdentifier];
    [rep appendFormat:@"MainBundle.path: %@\n", mb.bundlePath];
    [rep appendFormat:@"MainBundle.exec: %@\n", mb.executablePath];
    [rep appendFormat:@"UIApp.supportsMultipleScenes: %@\n", app.supportsMultipleScenes ? @"YES" : @"NO"];
    [rep appendFormat:@"AppDelegate: %@ | HookHits: %ld | PlistPatched: %@ | Reads: %ld\n",
     gAppDelegateName, (long)gHookTriggeredCount, gManifestPatched ? @"YES" : @"NO", (long)gManifestReadCount];
    [rep appendFormat:@"Status: %@ | Migrated: %@\n", gLastStatus, gMigrated ? @"YES" : @"NO"];

    // 1. CADisplay
    [rep appendString:@"\n--- [1] CADisplay (WindowServer Layer) ---\n"];
    NSUInteger caCount = 0;
    [rep appendString:DumpCADisplays(&caCount)];

    // 2. UIScreen
    [rep appendString:@"\n--- [2] UIScreen.screens ---\n"];
    NSArray<UIScreen *> *screens = UIScreen.screens;
    [rep appendFormat:@"  UIScreen count: %lu\n", (unsigned long)screens.count];
    for (NSUInteger i = 0; i < screens.count; i++) {
        UIScreen *s = screens[i];
        [rep appendFormat:@"    [%lu] bounds=%@ native=%@ scale=%.1f mirrored=%@ modes=%lu\n",
         (unsigned long)i, NSStringFromCGRect(s.bounds), NSStringFromCGRect(s.nativeBounds),
         s.scale, s.mirroredScreen ? @"YES" : @"NO", (unsigned long)s.availableModes.count];
    }

    // 3. Connected Scenes & Open Sessions
    [rep appendString:@"\n--- [3] ConnectedScenes & OpenSessions ---\n"];
    NSSet<UIScene *> *scenes = app.connectedScenes;
    NSMutableArray<NSString *> *shortRoles = [NSMutableArray array];
    NSMutableSet<Class> *sceneDelegateClasses = [NSMutableSet set];
    [rep appendFormat:@"  connectedScenes (%lu):\n", (unsigned long)scenes.count];
    for (UIScene *s in scenes) {
        NSString *role = s.session.role ?: @"nil";
        [shortRoles addObject:[role stringByReplacingOccurrencesOfString:@"UIWindowSceneSessionRole" withString:@""]];
        Class delCls = s.delegate ? [s.delegate class] : Nil;
        if (delCls) [sceneDelegateClasses addObject:delCls];
        NSString *extra = @"";
        if ([s isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)s;
            extra = [NSString stringWithFormat:@" screen=%@ wins=%lu",
                     NSStringFromCGRect(ws.screen.bounds), (unsigned long)ws.windows.count];
        }
        [rep appendFormat:@"    - cls=%@ role=%@ state=%ld cfg=%@ del=%@%@\n",
         NSStringFromClass([s class]), role, (long)s.activationState,
         s.session.configuration.name, delCls ? NSStringFromClass(delCls) : @"nil", extra];
    }
    [rep appendFormat:@"  openSessions (%lu):\n", (unsigned long)app.openSessions.count];
    for (UISceneSession *sess in app.openSessions) {
        [rep appendFormat:@"    - role=%@ cfg=%@ delCls=%@\n",
         sess.role, sess.configuration.name,
         sess.configuration.delegateClass ? NSStringFromClass(sess.configuration.delegateClass) : @"nil"];
    }

    // 4. Host vs Guest Info.plist (Scene/Screen keys)
    [rep appendString:@"\n--- [4] Host & Guest Info.plist (Scene/Screen Keys) ---\n"];
    NSString *hostPlistPath = [hostAppDir stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary *hostPlist = [NSDictionary dictionaryWithContentsOfFile:hostPlistPath];
    [rep appendFormat:@"  Host Info.plist path: %@ (loaded=%@)\n", hostPlistPath, hostPlist ? @"YES" : @"NO"];
    if (hostPlist) {
        [rep appendFormat:@"    Host CFBundleIdentifier: %@\n", hostPlist[@"CFBundleIdentifier"]];
        [rep appendFormat:@"    Host UIRequiresFullScreen: %@\n", hostPlist[@"UIRequiresFullScreen"]];
        [rep appendFormat:@"    Host UIApplicationSceneManifest: %@\n", hostPlist[@"UIApplicationSceneManifest"]];
    }
    NSDictionary *guestInfo = mb.infoDictionary;
    [rep appendFormat:@"  Guest UIRequiresFullScreen: %@\n", guestInfo[@"UIRequiresFullScreen"]];
    [rep appendFormat:@"  Guest UIApplicationSceneManifest: %@\n", guestInfo[@"UIApplicationSceneManifest"]];

    // 5. Environment Variables (LC_* & display related)
    [rep appendString:@"\n--- [5] Relevant Environment Variables ---\n"];
    NSDictionary<NSString *, NSString *> *env = pi.environment;
    NSArray<NSString *> *sortedKeys = [[env allKeys] sortedArrayUsingSelector:@selector(compare:)];
    for (NSString *k in sortedKeys) {
        if ([k hasPrefix:@"LC_"] || [k containsString:@"LIVE"] || [k containsString:@"APP"] ||
            [k containsString:@"SCENE"] || [k containsString:@"SCREEN"] || [k containsString:@"DISPLAY"] ||
            [k containsString:@"MULTITASK"] || [k containsString:@"TWEAK"] || [k containsString:@"DM_"]) {
            [rep appendFormat:@"    %@ = %@\n", k, env[k]];
        }
    }

    // 6. AppDelegate & SceneDelegate Methods
    [rep appendString:@"\n--- [6] AppDelegate & SceneDelegate Methods ---\n"];
    if (app.delegate) {
        [rep appendString:DumpMethodsForClass([app.delegate class])];
    }
    for (Class dc in sceneDelegateClasses) {
        [rep appendString:DumpMethodsForClass(dc)];
    }
    Class sdByName = NSClassFromString(@"SceneDelegate");
    if (sdByName && ![sceneDelegateClasses containsObject:sdByName]) {
        [rep appendString:DumpMethodsForClass(sdByName)];
    }

    // 7. Non-system Relevant Classes
    [rep appendString:@"\n--- [7] Non-System Relevant Classes ---\n"];
    [rep appendString:DumpNonSystemClasses()];

    // 8. Loaded Non-system Dyld Images
    [rep appendString:@"\n--- [8] Loaded Non-System Images ---\n"];
    uint32_t imgCount = _dyld_image_count();
    for (uint32_t i = 0; i < imgCount; i++) {
        const char *n = _dyld_get_image_name(i);
        if (!n) continue;
        if (strncmp(n, "/System/", 8) == 0 || strncmp(n, "/usr/", 5) == 0) continue;
        [rep appendFormat:@"    [%u] %s\n", i, n];
    }

    // Save to Documents/iDockOut_dump.txt
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    NSString *dumpPath = docs.firstObject ? [docs.firstObject stringByAppendingPathComponent:@"iDockOut_dump.txt"] : nil;
    BOOL saved = NO;
    if (dumpPath) {
        saved = [rep writeToFile:dumpPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    if (outSummary) {
        NSString *rolesStr = shortRoles.count > 0 ? [shortRoles componentsJoinedByString:@", "] : @"NONE";
        *outSummary = [NSString stringWithFormat:
            @"[iDockOut v4 Full Diag]\n"
            @"App: %@ | MultiScene: %@\n"
            @"Host: %@\n"
            @"CADisplay: %lu | UIScreen: %lu | Scenes(%lu): %@\n"
            @"AppDel: %@ | HookHits: %ld | Migrated: %@\n"
            @"DumpSaved: %@ (Tap Copy to copy full log)\n"
            @"Status: %@",
            mb.bundleIdentifier ?: @"nil",
            app.supportsMultipleScenes ? @"YES" : @"NO",
            [hostAppDir lastPathComponent] ?: @"nil",
            (unsigned long)caCount,
            (unsigned long)screens.count,
            (unsigned long)scenes.count,
            rolesStr,
            gAppDelegateName,
            (long)gHookTriggeredCount,
            gMigrated ? @"YES" : @"NO",
            saved ? @"YES" : @"NO",
            gLastStatus
        ];
    }
    return [rep copy];
}

// ============================================================================
// 5. 交互式诊断浮窗（带 Copy 一键复制完整日志 + Hide 隐藏按钮）
// ============================================================================
@interface iDockOutBannerActions : NSObject
@end

@implementation iDockOutBannerActions
+ (void)copyFullLog:(UIButton *)sender {
    UIPasteboard.generalPasteboard.string = gFullReport ?: @"Empty";
    [sender setTitle:@"Copied!" forState:UIControlStateNormal];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [sender setTitle:@"Copy Full Log" forState:UIControlStateNormal];
    });
}
+ (void)hideBanner:(UIButton *)sender {
    [gDebugContainer removeFromSuperview];
}
@end

static void ShowDebugBanner(void) {
    UIWindow *mainWin = GetMainWindow();
    if (!mainWin) return;

    NSString *summary = nil;
    gFullReport = BuildFullDiagnosticReport(&summary);

    CGFloat width = MIN(mainWin.bounds.size.width - 24, 480);
    CGFloat height = 168;

    if (!gDebugContainer) {
        gDebugContainer = [[UIView alloc] initWithFrame:CGRectMake(12, 32, width, height)];
        gDebugContainer.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.88];
        gDebugContainer.layer.borderColor = [UIColor greenColor].CGColor;
        gDebugContainer.layer.borderWidth = 1.0;
        gDebugContainer.layer.cornerRadius = 8.0;
        gDebugContainer.clipsToBounds = YES;
        gDebugContainer.layer.zPosition = 99999;

        gDebugTextView = [[UITextView alloc] initWithFrame:CGRectMake(6, 4, width - 12, height - 40)];
        gDebugTextView.backgroundColor = [UIColor clearColor];
        gDebugTextView.textColor = [UIColor greenColor];
        gDebugTextView.font = [UIFont monospacedSystemFontOfSize:10.5 weight:UIFontWeightMedium];
        gDebugTextView.editable = NO;
        gDebugTextView.selectable = YES;
        gDebugTextView.textContainerInset = UIEdgeInsetsMake(2, 2, 2, 2);
        [gDebugContainer addSubview:gDebugTextView];

        gCopyBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        gCopyBtn.frame = CGRectMake(8, height - 32, 130, 26);
        gCopyBtn.backgroundColor = [UIColor colorWithRed:0.0 green:0.45 blue:0.15 alpha:1.0];
        [gCopyBtn setTitle:@"Copy Full Log" forState:UIControlStateNormal];
        [gCopyBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        gCopyBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        gCopyBtn.layer.cornerRadius = 5.0;
        [gCopyBtn addTarget:[iDockOutBannerActions class] action:@selector(copyFullLog:) forControlEvents:UIControlEventTouchUpInside];
        [gDebugContainer addSubview:gCopyBtn];

        UIButton *hideBtn = [UIButton buttonWithType:UIButtonTypeSystem];
        hideBtn.frame = CGRectMake(width - 78, height - 32, 70, 26);
        hideBtn.backgroundColor = [UIColor colorWithWhite:0.25 alpha:1.0];
        [hideBtn setTitle:@"Hide" forState:UIControlStateNormal];
        [hideBtn setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        hideBtn.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        hideBtn.layer.cornerRadius = 5.0;
        [hideBtn addTarget:[iDockOutBannerActions class] action:@selector(hideBanner:) forControlEvents:UIControlEventTouchUpInside];
        [gDebugContainer addSubview:hideBtn];
    }

    gDebugTextView.text = summary;
    if (gDebugContainer.superview != mainWin) {
        [mainWin addSubview:gDebugContainer];
    }
    [mainWin bringSubviewToFront:gDebugContainer];
}

// ============================================================================
// 6. 外接屏 16:9 适配与画面迁移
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
    HookNSBundleInfoDictionary();

    Method m = class_getInstanceMethod([UIApplication class], @selector(setDelegate:));
    if (m) {
        gOrigSetDelegate = (void (*)(id, SEL, id<UIApplicationDelegate>))method_getImplementation(m);
        method_setImplementation(m, (IMP)SwizzledSetDelegate);
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:UIApplicationDidFinishLaunchingNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
        if (UIApplication.sharedApplication.delegate) HookAppDelegateClass([UIApplication.sharedApplication.delegate class]);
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
