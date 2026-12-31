//
//  main.m
//  LiveProcess
//
//  Created by Duy Tran on 3/5/25.
//

#import <dlfcn.h>
#import <UIKit/UIKit.h>
@import AVFoundation;
@import AVKit;
@import MediaPlayer;
#import <mach-o/dyld.h>
#import <notify.h>
#import "../LiveContainer/utils.h"
#import "../LiveContainer/LCFullscreenInsets.h"
#import "../LiveContainer/Tweaks/Tweaks.h"
#import "../SideStoreSupport/XPCServer.h"
#import "../LiveContainer/LivePlugInSupport/PrivateXPC.h"
#import "../LiveContainer/LivePlugInSupport/LivePlugInServer.h"
#import "../LiveContainer/LCSharedUtils.h"

// Remote UIKit views receive touches in the guest process.
@interface LCGuestShortcutGesture : UITapGestureRecognizer <UIGestureRecognizerDelegate>
@property(nonatomic, copy) NSString *notificationName;
@end

@implementation LCGuestShortcutGesture
- (void)sendShortcut {
    if (self.state == UIGestureRecognizerStateRecognized) {
        notify_post(self.notificationName.UTF8String);
    }
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
        shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return YES;
}
@end

static void LCInstallGuestShortcutGesture(NSString *notificationName, NSUInteger fingers) {
    if (!notificationName.length) return;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    void (^attachGesture)(NSNotification *) = ^(NSNotification *notification) {
        UIWindow *window = notification.object;
        if (![window isKindOfClass:UIWindow.class]) return;
        for (UIGestureRecognizer *gesture in window.gestureRecognizers) {
            if ([gesture isKindOfClass:LCGuestShortcutGesture.class] &&
                ((LCGuestShortcutGesture *)gesture).numberOfTouchesRequired == fingers) return;
        }

        LCGuestShortcutGesture *gesture = [[LCGuestShortcutGesture alloc] initWithTarget:nil action:NULL];
        gesture.notificationName = notificationName;
        [gesture addTarget:gesture action:@selector(sendShortcut)];
        gesture.numberOfTapsRequired = 2;
        gesture.numberOfTouchesRequired = fingers;
        gesture.cancelsTouchesInView = NO;
        gesture.delaysTouchesBegan = NO;
        gesture.delaysTouchesEnded = NO;
        gesture.delegate = gesture;
        [window addGestureRecognizer:gesture];
    };

    [center addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:attachGesture];
    [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:nil usingBlock:attachGesture];
}

// In multitasking, SpringBoard rotates the host window. Forward a guest's
// explicit geometry request instead of asking its embedded scene to rotate alone.
static BOOL LCPostGuestOrientations(int token, NSString *name, UIInterfaceOrientationMask mask) {
    return mask && notify_set_state(token, mask) == NOTIFY_STATUS_OK &&
        notify_post(name.UTF8String) == NOTIFY_STATUS_OK;
}

static void LCInstallGuestOrientationRequests(NSString *notificationName) {
    if (@available(iOS 16.0, *)) {
        if (!notificationName.length) return;
        int token;
        if (notify_register_check(notificationName.UTF8String, &token) != NOTIFY_STATUS_OK) return;

        SEL geometry = @selector(requestGeometryUpdateWithPreferences:errorHandler:);
        Method geometryMethod = class_getInstanceMethod(UIWindowScene.class, geometry);
        if (geometryMethod) {
            void (*original)(UIWindowScene *, SEL, UIWindowSceneGeometryPreferences *, void (^)(NSError *)) =
                (__typeof__(original))method_getImplementation(geometryMethod);
            method_setImplementation(geometryMethod, imp_implementationWithBlock(^(UIWindowScene *scene,
                UIWindowSceneGeometryPreferences *preferences, void (^errorHandler)(NSError *)) {
                if (scene.screen == UIScreen.mainScreen &&
                    [preferences isKindOfClass:UIWindowSceneGeometryPreferencesIOS.class]) {
                    UIInterfaceOrientationMask mask = ((UIWindowSceneGeometryPreferencesIOS *)preferences).interfaceOrientations;
                    if (LCPostGuestOrientations(token, notificationName, mask)) return;
                }
                original(scene, geometry, preferences, errorHandler);
            }));
        }

        // Some video players change their controller's supported orientations
        // and ask UIKit to reevaluate without a direct scene geometry request.
        SEL invalidate = @selector(setNeedsUpdateOfSupportedInterfaceOrientations);
        Method invalidateMethod = class_getInstanceMethod(UIViewController.class, invalidate);
        if (invalidateMethod) {
            void (*original)(UIViewController *, SEL) =
                (__typeof__(original))method_getImplementation(invalidateMethod);
            method_setImplementation(invalidateMethod, imp_implementationWithBlock(^(UIViewController *controller) {
                original(controller, invalidate);
                dispatch_async(dispatch_get_main_queue(), ^{
                    UIWindow *window = controller.viewIfLoaded.window;
                    UIWindowScene *scene = window.windowScene;
                    if (!window.isKeyWindow || scene.screen != UIScreen.mainScreen ||
                        scene.activationState != UISceneActivationStateForegroundActive) return;
                    UIViewController *visible = window.rootViewController;
                    while (visible.presentedViewController && !visible.presentedViewController.isBeingDismissed) {
                        visible = visible.presentedViewController;
                    }
                    // A contained controller may supply the orientation policy
                    // for the current presentation, but a covered one cannot.
                    UIViewController *ancestor = controller;
                    while (ancestor && ancestor != visible) ancestor = ancestor.parentViewController;
                    if (!ancestor) return;
                    UIInterfaceOrientationMask mask = controller.supportedInterfaceOrientations;
                    UIInterfaceOrientation current = scene.interfaceOrientation;
                    if (current != UIInterfaceOrientationUnknown && !(mask & (1UL << current))) {
                        LCPostGuestOrientations(token, notificationName, mask);
                    }
                });
            }));
        }
    }
}

static uint64_t LCFullscreenInsetsState;

@interface UIWindow (LCFullscreenInsets)
- (UIEdgeInsets)_sceneSafeAreaInsetsIncludingStatusBar:(BOOL)includeStatusBar;
- (void)_sceneSettingsSafeAreaInsetsDidChange;
@end

static UIEdgeInsets (*LCOriginalSceneSafeAreaInsets)(UIWindow *, SEL, BOOL);

static UIEdgeInsets LCSceneSafeAreaInsets(UIWindow *window, SEL selector, BOOL includeStatusBar) {
    UIEdgeInsets insets = LCOriginalSceneSafeAreaInsets(window, selector, includeStatusBar);
    UIWindowScene *scene = window.windowScene;
    uint64_t state = LCFullscreenInsetsState;
    if (!scene || !state || (state & 7) != (uint64_t)scene.interfaceOrientation ||
        window.windowLevel != UIWindowLevelNormal) {
        return insets;
    }
    CGRect frame = [window convertRect:window.bounds toCoordinateSpace:scene.coordinateSpace];
    CGRect bounds = scene.coordinateSpace.bounds;
    CGFloat pixel = 1.0 / MAX(1.0, scene.screen.scale);
    if (!CGRectContainsRect(CGRectInset(bounds, -pixel, -pixel), frame) ||
        !CGRectContainsRect(CGRectInset(frame, -pixel, -pixel), bounds)) {
        return insets;
    }

    // UIKit still propagates the window's safe area to descendants and layout
    // guides. Keep any larger inset that UIKit already applies to the guest.
    UIEdgeInsets host = LCUnpackFullscreenInsets(state);
    return UIEdgeInsetsMake(MAX(insets.top, host.top), MAX(insets.left, host.left),
                            MAX(insets.bottom, host.bottom), MAX(insets.right, host.right));
}

static void LCInstallFullscreenInsets(NSString *notificationName, uint64_t initialState) {
    if (!notificationName.length) return;
    SEL selector = @selector(_sceneSafeAreaInsetsIncludingStatusBar:);
    Method method = class_getInstanceMethod(UIWindow.class, selector);
    if (!method) return;

    NSHashTable<UIWindow *> *windows = [NSHashTable weakObjectsHashTable];
    void (^trackWindow)(NSNotification *) = ^(NSNotification *note) {
        if ([note.object isKindOfClass:UIWindow.class]) [windows addObject:note.object];
    };
    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIWindowDidBecomeVisibleNotification object:nil queue:nil usingBlock:trackWindow];
    [center addObserverForName:UIWindowDidBecomeKeyNotification object:nil queue:nil usingBlock:trackWindow];

    int token;
    uint32_t result = notify_register_dispatch(notificationName.UTF8String, &token, dispatch_get_main_queue(), ^(int registeredToken) {
        uint64_t state;
        if (notify_get_state(registeredToken, &state) != NOTIFY_STATUS_OK || state == LCFullscreenInsetsState) return;
        LCFullscreenInsetsState = state;
        for (UIWindow *window in windows.allObjects) {
            if ([window respondsToSelector:@selector(_sceneSettingsSafeAreaInsetsDidChange)]) {
                [window _sceneSettingsSafeAreaInsetsDidChange];
            }
            [window setNeedsLayout];
        }
    });
    LCFullscreenInsetsState = initialState;
    if (result == NOTIFY_STATUS_OK) {
        uint64_t state;
        if (notify_get_state(token, &state) == NOTIFY_STATUS_OK && state) LCFullscreenInsetsState = state;
    }
    LCOriginalSceneSafeAreaInsets = (__typeof__(LCOriginalSceneSafeAreaInsets))method_getImplementation(method);
    class_replaceMethod(UIWindow.class, selector, (IMP)LCSceneSafeAreaInsets, method_getTypeEncoding(method));
}

// Let AVKit use the guest's existing player and delegate. Only consider
// players that opted into automatic PiP from their inline presentation.
static NSHashTable<AVPictureInPictureController *> *LCPictureInPictureControllers;
static BOOL LCAllowPictureInPictureOnLock;

static NSArray<AVPictureInPictureController *> *LCPictureInPictureCandidates(void) {
    @synchronized (LCPictureInPictureControllers) {
        return LCPictureInPictureControllers.allObjects;
    }
}

static AVPlayer *LCPictureInPicturePlayer(AVPictureInPictureController *controller) {
    return (controller.contentSource.playerLayer ?: controller.playerLayer).player;
}

static BOOL LCHasPlayingPictureInPictureSource(void) {
    if (!LCAllowPictureInPictureOnLock) return NO;
    for (AVPictureInPictureController *controller in LCPictureInPictureCandidates()) {
        if (controller.isPictureInPictureActive) return YES;
        AVPlayer *player = LCPictureInPicturePlayer(controller);
        if (controller.isPictureInPicturePossible &&
            (player ? player.rate > 0 : controller.canStartPictureInPictureAutomaticallyFromInline)) return YES;
    }
    return NO;
}

static void LCInstallGuestPictureInPicture(NSString *notificationName, BOOL allowOnLock) {
    if (!notificationName.length) return;

    int lockToken;
    if (notify_register_check("com.apple.springboard.lockstate", &lockToken) != NOTIFY_STATUS_OK) return;

    LCAllowPictureInPictureOnLock = allowOnLock;
    LCPictureInPictureControllers = [NSHashTable weakObjectsHashTable];
    int backgroundToken;
    if (notify_register_dispatch(notificationName.UTF8String, &backgroundToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t locked;
        if (notify_get_state(lockToken, &locked) != NOTIFY_STATUS_OK || locked) return;

        if (![AVPictureInPictureController isPictureInPictureSupported]) {
            NSLog(@"LiveContainer PiP: AVKit reports unsupported in the running guest");
            return;
        }
        NSArray<AVPictureInPictureController *> *candidates = LCPictureInPictureCandidates();
        for (AVPictureInPictureController *controller in candidates) {
            if (controller.isPictureInPictureActive) return;
        }
        for (AVPictureInPictureController *controller in candidates) {
            AVPlayer *player = LCPictureInPicturePlayer(controller);
            if (!controller.canStartPictureInPictureAutomaticallyFromInline ||
                !controller.isPictureInPicturePossible || (player && player.rate <= 0)) continue;
            NSLog(@"LiveContainer PiP: requesting AVKit presentation for the active player");
            [controller startPictureInPicture];
            return;
        }
        NSLog(@"LiveContainer PiP: no eligible automatic player among %lu observed controllers",
              (unsigned long)candidates.count);
    }) != NOTIFY_STATUS_OK) {
        notify_cancel(lockToken);
        return;
    }

    SEL setter = @selector(setCanStartPictureInPictureAutomaticallyFromInline:);
    Method setterMethod = class_getInstanceMethod(AVPictureInPictureController.class, setter);
    if (setterMethod) {
        void (*original)(AVPictureInPictureController *, SEL, BOOL) =
            (__typeof__(original))method_getImplementation(setterMethod);
        method_setImplementation(setterMethod, imp_implementationWithBlock(^(AVPictureInPictureController *controller, BOOL enabled) {
            original(controller, setter, enabled);
            @synchronized (LCPictureInPictureControllers) {
                [LCPictureInPictureControllers addObject:controller];
            }
        }));
    }

    SEL possible = @selector(isPictureInPicturePossible);
    Method possibleMethod = class_getInstanceMethod(AVPictureInPictureController.class, possible);
    if (possibleMethod) {
        BOOL (*original)(AVPictureInPictureController *, SEL) =
            (__typeof__(original))method_getImplementation(possibleMethod);
        method_setImplementation(possibleMethod, imp_implementationWithBlock(^BOOL(AVPictureInPictureController *controller) {
            BOOL result = original(controller, possible);
            if (result) {
                @synchronized (LCPictureInPictureControllers) {
                    [LCPictureInPictureControllers addObject:controller];
                }
            }
            return result;
        }));
    }
}

// Track playing media weakly so the lock screen can pause it without retaining
// views, replacing the guest's audio session, or restarting the guest.
static NSHashTable<AVPlayer *> *LCLockScreenPlayers;
static NSHashTable<MPNowPlayingInfoCenter *> *LCNowPlayingCenters;
static NSHashTable<MPNowPlayingSession *> *LCAutomaticNowPlayingSessions API_AVAILABLE(ios(16.0));
static BOOL LCScreenLocked;

static void LCClearLockedNowPlaying(void) {
    NSArray<MPNowPlayingInfoCenter *> *centers;
    @synchronized (LCLockScreenPlayers) {
        centers = LCNowPlayingCenters.allObjects;
    }
    for (MPNowPlayingInfoCenter *center in centers) {
        center.nowPlayingInfo = nil;
    }
    MPNowPlayingInfoCenter.defaultCenter.nowPlayingInfo = nil;
}

static void LCInstallNowPlayingLockHandler(void) {
    SEL setInfo = @selector(setNowPlayingInfo:);
    Method infoMethod = class_getInstanceMethod(MPNowPlayingInfoCenter.class, setInfo);
    void (*setOriginalInfo)(MPNowPlayingInfoCenter *, SEL, NSDictionary *) =
        (__typeof__(setOriginalInfo))method_getImplementation(infoMethod);
    method_setImplementation(infoMethod, imp_implementationWithBlock(^(MPNowPlayingInfoCenter *center, NSDictionary *info) {
        BOOL locked;
        @synchronized (LCLockScreenPlayers) {
            [LCNowPlayingCenters addObject:center];
            locked = LCScreenLocked;
        }
        setOriginalInfo(center, setInfo, locked ? nil : info);
    }));

    if (@available(iOS 16.0, *)) {
        SEL setAutomatic = @selector(setAutomaticallyPublishesNowPlayingInfo:);
        Method automaticMethod = class_getInstanceMethod(MPNowPlayingSession.class, setAutomatic);
        if (!automaticMethod) return;
        void (*setOriginalAutomatic)(MPNowPlayingSession *, SEL, BOOL) =
            (__typeof__(setOriginalAutomatic))method_getImplementation(automaticMethod);
        method_setImplementation(automaticMethod, imp_implementationWithBlock(^(MPNowPlayingSession *session, BOOL enabled) {
            BOOL locked;
            @synchronized (LCLockScreenPlayers) {
                if (enabled) [LCAutomaticNowPlayingSessions addObject:session];
                else [LCAutomaticNowPlayingSessions removeObject:session];
                locked = LCScreenLocked;
            }
            setOriginalAutomatic(session, setAutomatic, enabled && !locked);
        }));
    }
}

static void LCRefreshAutomaticNowPlaying(BOOL locked) {
    if (@available(iOS 16.0, *)) {
        NSArray<MPNowPlayingSession *> *sessions;
        @synchronized (LCLockScreenPlayers) {
            sessions = LCAutomaticNowPlayingSessions.allObjects;
        }
        for (MPNowPlayingSession *session in sessions) {
            // Preserve the guest's opt-in for when the screen is unlocked.
            session.automaticallyPublishesNowPlayingInfo = YES;
            if (locked) session.nowPlayingInfoCenter.nowPlayingInfo = nil;
        }
    }
}

static BOOL LCAllowPlayerPlayback(AVPlayer *player) {
    @synchronized (LCLockScreenPlayers) {
        [LCLockScreenPlayers addObject:player];
        return !LCScreenLocked;
    }
}

static void LCInstallLockScreenMediaPause(void) {
    int token;
    if (notify_register_dispatch("com.apple.springboard.lockstate", &token, dispatch_get_main_queue(), ^(int registration) {
        uint64_t state = 0;
        if (notify_get_state(registration, &state) != NOTIFY_STATUS_OK) return;
        BOOL shouldPause = state != 0 && !LCHasPlayingPictureInPictureSource();
        NSArray<AVPlayer *> *players;
        @synchronized (LCLockScreenPlayers) {
            if (LCScreenLocked == shouldPause) return;
            LCScreenLocked = shouldPause;
            players = shouldPause ? LCLockScreenPlayers.allObjects : nil;
        }
        if (shouldPause) {
            for (AVPlayer *player in players) {
                [player pause];
            }
            LCRefreshAutomaticNowPlaying(YES);
            LCClearLockedNowPlaying();
            AVAudioSession *audioSession = AVAudioSession.sharedInstance;
            NSString *category = audioSession.category;
            if (players.count && ([category isEqualToString:AVAudioSessionCategoryPlayback] ||
                                  [category isEqualToString:AVAudioSessionCategoryAmbient] ||
                                  [category isEqualToString:AVAudioSessionCategorySoloAmbient])) {
                [audioSession setActive:NO error:NULL];
            }
        } else {
            LCRefreshAutomaticNowPlaying(NO);
        }
    }) != NOTIFY_STATUS_OK) return;

    LCLockScreenPlayers = [NSHashTable weakObjectsHashTable];
    LCNowPlayingCenters = [NSHashTable weakObjectsHashTable];
    if (@available(iOS 16.0, *)) {
        LCAutomaticNowPlayingSessions = [NSHashTable weakObjectsHashTable];
    }
    LCInstallNowPlayingLockHandler();
    uint64_t initialState = 0;
    if (notify_get_state(token, &initialState) == NOTIFY_STATUS_OK) {
        LCScreenLocked = initialState != 0;
    }

    SEL play = @selector(play);
    Method playMethod = class_getInstanceMethod(AVPlayer.class, play);
    void (*originalPlay)(AVPlayer *, SEL) = (__typeof__(originalPlay))method_getImplementation(playMethod);
    method_setImplementation(playMethod, imp_implementationWithBlock(^(AVPlayer *player) {
        if (LCAllowPlayerPlayback(player)) originalPlay(player, play);
    }));

    for (NSString *name in @[@"setRate:", @"playImmediatelyAtRate:"]) {
        SEL selector = NSSelectorFromString(name);
        Method method = class_getInstanceMethod(AVPlayer.class, selector);
        if (!method) continue;
        void (*original)(AVPlayer *, SEL, float) = (__typeof__(original))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(AVPlayer *player, float rate) {
            if (rate <= 0 || LCAllowPlayerPlayback(player)) original(player, selector, rate);
        }));
    }
}

@interface LiveProcessHandler : NSObject<NSExtensionRequestHandling>
@end
@implementation LiveProcessHandler
static NSExtensionContext *extensionContext;
static NSDictionary *retrievedAppInfo;
+ (NSExtensionContext *)extensionContext {
    return extensionContext;
}

+ (NSDictionary *)retrievedAppInfo {
    return retrievedAppInfo;
}

- (void)beginRequestWithExtensionContext:(NSExtensionContext *)context {
    extensionContext = context;
    retrievedAppInfo = [context.inputItems.firstObject userInfo];
    // Return control to LiveContainerMain
    CFRunLoopStop(CFRunLoopGetMain());
}
@end

extern int LiveContainerMain(int argc, char *argv[]);
static char **_envp, **_apple = NULL;
int LiveProcessMain(int argc, char *argv[]) {
    // Let NSExtensionContext initialize, once it's done it will call CFRunLoopStop
    CFRunLoopRun();
    // Ensure app info is delivered
    NSDictionary *appInfo = LiveProcessHandler.retrievedAppInfo;
    NSCAssert(appInfo, @"Failed to retrieve app info");
    
    // Check if we received a request to execute a custom payload
    NSString *customPayloadDylib = appInfo[@"customPayloadDylib"];
    if(customPayloadDylib) {
        void *handle = dlopen(customPayloadDylib.fileSystemRepresentation, RTLD_LAZY);
        NSCAssert(appInfo, @"Failed to load custom payload dylib at path: %@", customPayloadDylib);
        
        NSString *customPayloadEntry = appInfo[@"customPayloadEntry"];
        NSCAssert(customPayloadEntry, @"Missing customPayloadEntry");
        int (*payloadEntry)(int, char **, char **, char **) = dlsym(handle, customPayloadEntry.UTF8String);
        return payloadEntry(argc, argv, _envp, _apple);
    }
    
    LCInstallGuestShortcutGesture(appInfo[@"returnToLauncherNotification"], 3);
    LCInstallGuestShortcutGesture(appInfo[@"showSessionMenuNotification"], 2);
    LCInstallGuestPictureInPicture(appInfo[@"pictureInPictureNotification"], [appInfo[@"allowPictureInPictureOnLock"] boolValue]);
    LCInstallGuestOrientationRequests(appInfo[@"orientationRequestNotification"]);
    LCInstallFullscreenInsets(appInfo[@"fullscreenInsetsNotification"], [appInfo[@"initialFullscreenInsets"] unsignedLongLongValue]);
    if ([appInfo[@"pauseMediaOnLock"] boolValue]) {
        LCInstallLockScreenMediaPause();
    }

    NSLog(@"Retrieved app info: %@", appInfo);
    // Set LiveContainer's home path
    setenv("LP_HOME_PATH", getenv("HOME"), 1);
    const char *overrideHomePath = [appInfo[@"lcHomePath"] fileSystemRepresentation];
    if(overrideHomePath) setenv("LC_HOME_PATH", overrideHomePath, 1);
    // Pass selected app info to user defaults
    NSUserDefaults *lcUserDefaults = NSUserDefaults.standardUserDefaults;
    [lcUserDefaults setObject:appInfo[@"hostUrlScheme"] forKey:@"hostUrlScheme"];
    [lcUserDefaults setObject:appInfo[@"launchAppUrlScheme"] forKey:@"launchAppUrlScheme"];
    [lcUserDefaults setObject:appInfo[@"selected"] forKey:@"selected"];
    [lcUserDefaults setObject:appInfo[@"selectedContainer"] forKey:@"selectedContainer"];
    
    bool access = false;
    NSArray* bookmarks = appInfo[@"bookmarks"];
    NSMutableArray<NSURL *>* bookmarkedUrls = [NSMutableArray array];
    for(int i = 0; i < bookmarks.count; i++) {
        bool isStale = false;
        NSError* error = nil;
        bookmarkedUrls[i] = [NSURL URLByResolvingBookmarkData:bookmarks[i] options:0 relativeToURL:nil bookmarkDataIsStale:&isStale error:&error];
        access = [bookmarkedUrls[i] startAccessingSecurityScopedResource];
    }
    
    if ([appInfo[@"selected"] isEqualToString:@"builtinSideStore"]) {
        if(access && bookmarkedUrls.count > 0) {
            [lcUserDefaults setObject:bookmarkedUrls.firstObject.path forKey:@"specifiedSideStoreContainerPath"];
        }
        NSXPCListenerEndpoint* endpoint = appInfo[@"endpoint"];

        NSXPCConnection* connection = [[NSXPCConnection alloc] initWithListenerEndpoint:endpoint];
        connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(RefreshServer)];
        connection.interruptionHandler = ^{
            NSLog(@"interrupted!!!");
        };
        
        [connection activate];
        
        NSObject<RefreshServer>* proxy = [connection remoteObjectProxy];
        LiveProcessSideStoreHandler.shared.server = proxy;
        LiveProcessSideStoreHandler.shared.connection = connection;
        
    }

    
    return LiveContainerMain(argc, argv);
}

// this is our fake UIApplicationMain called from _xpc_objc_uimain (xpc_main)
__attribute__((visibility("default")))
int UIApplicationMain(int argc, char * argv[], NSString * principalClassName, NSString * delegateClassName) {
    return LiveProcessMain(argc, argv);
}

// NSExtensionMain will load UIKit and call UIApplicationMain, so we need to redirect it to our fake one
static void* (*orig_dlopen)(void* dyldApiInstancePtr, const char* path, int mode);
static void* hook_dlopen(void* dyldApiInstancePtr, const char* path, int mode) {
    const char *UIKitFrameworkPath = "/System/Library/Frameworks/UIKit.framework/UIKit";
    if(path && !strncmp(path, UIKitFrameworkPath, strlen(UIKitFrameworkPath))) {
        // switch back to original dlopen
        performHookDyldApi("dlopen", 2, (void**)&orig_dlopen, orig_dlopen);
        // FIXME: may be incompatible with jailbreak tweaks?
        return RTLD_MAIN_ONLY;
    } else {
        __attribute__((musttail)) return orig_dlopen(dyldApiInstancePtr, path, mode);
    }
}

extern int LivePlugInMain(int argc, char *argv[], char *envp[], char *apple[]);
// Extension entry point
int NSExtensionMain(int argc, char *argv[], char *envp[], char *apple[]) {
    xpc_object_t properties = launch_copy_extension_properties_for_pid(getpid());
    pid_t expectedHostPID = (pid_t)xpc_dictionary_get_int64(properties, "XPCExtensionHostPID");

    NSString *appGroup = LCSharedUtils.appGroupID;

    NSString *service = LCLivePlugInServiceName(appGroup, expectedHostPID);
    mach_port_t port = MACH_PORT_NULL;
    kern_return_t status = bootstrap_look_up(bootstrap_port, service.UTF8String, &port);
    if (status == KERN_SUCCESS && MACH_PORT_VALID(port)) {
        mach_port_deallocate(mach_task_self(), port);
        return LivePlugInMain(argc, argv, envp, apple);
    }
    
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wundeclared-selector"
    method_setImplementation(class_getInstanceMethod(NSClassFromString(@"NSXPCDecoder"), @selector(_validateAllowedClass:forKey:allowingInvocations:)), (IMP)hook_do_nothing);
#pragma clang diagnostic pop
    // hook dlopen UIKit
    performHookDyldApi("dlopen", 2, (void**)&orig_dlopen, hook_dlopen);
    // call the real one
    _envp = envp;
    _apple = apple;
    int (*orig_NSExtensionMain)(int argc, char * argv[]) = dlsym(RTLD_NEXT, "NSExtensionMain");
    return orig_NSExtensionMain(argc, argv);
}
