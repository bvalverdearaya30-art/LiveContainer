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
#import <mach-o/dyld.h>
#import <notify.h>
#import "../LiveContainer/utils.h"
#import "../LiveContainer/LCFullscreenInsets.h"
#import "../LiveContainer/Tweaks/Tweaks.h"
#import "../SideStoreSupport/XPCServer.h"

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
static void LCInstallGuestOrientationRequests(NSString *notificationName) {
    if (@available(iOS 16.0, *)) {
        if (!notificationName.length) return;
        int token;
        if (notify_register_check(notificationName.UTF8String, &token) != NOTIFY_STATUS_OK) return;

        SEL selector = @selector(requestGeometryUpdateWithPreferences:errorHandler:);
        Method method = class_getInstanceMethod(UIWindowScene.class, selector);
        if (!method) {
            notify_cancel(token);
            return;
        }
        void (*original)(UIWindowScene *, SEL, UIWindowSceneGeometryPreferences *, void (^)(NSError *)) =
            (__typeof__(original))method_getImplementation(method);
        method_setImplementation(method, imp_implementationWithBlock(^(UIWindowScene *scene,
            UIWindowSceneGeometryPreferences *preferences, void (^errorHandler)(NSError *)) {
            if (scene.screen == UIScreen.mainScreen &&
                [preferences isKindOfClass:UIWindowSceneGeometryPreferencesIOS.class]) {
                UIInterfaceOrientationMask mask = ((UIWindowSceneGeometryPreferencesIOS *)preferences).interfaceOrientations;
                if (mask && notify_set_state(token, mask) == NOTIFY_STATUS_OK &&
                    notify_post(notificationName.UTF8String) == NOTIFY_STATUS_OK) return;
            }
            original(scene, selector, preferences, errorHandler);
        }));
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
static void LCInstallGuestPictureInPicture(NSString *notificationName, BOOL stopsOnLock) {
    if (!notificationName.length || ![AVPictureInPictureController isPictureInPictureSupported]) return;

    int lockToken;
    if (notify_register_check("com.apple.springboard.lockstate", &lockToken) != NOTIFY_STATUS_OK) return;

    NSHashTable<AVPictureInPictureController *> *controllers = [NSHashTable weakObjectsHashTable];
    int backgroundToken;
    if (notify_register_dispatch(notificationName.UTF8String, &backgroundToken, dispatch_get_main_queue(), ^(int token) {
        uint64_t locked;
        if (notify_get_state(lockToken, &locked) != NOTIFY_STATUS_OK || locked) return;

        NSArray<AVPictureInPictureController *> *candidates;
        @synchronized (controllers) {
            candidates = controllers.allObjects;
        }
        for (AVPictureInPictureController *controller in candidates) {
            if (controller.isPictureInPictureActive) return;
        }
        for (AVPictureInPictureController *controller in candidates) {
            AVPlayer *player = controller.playerLayer.player;
            if (!controller.canStartPictureInPictureAutomaticallyFromInline ||
                !controller.isPictureInPicturePossible || (player && player.rate <= 0)) continue;
            [controller startPictureInPicture];
            break;
        }
    }) != NOTIFY_STATUS_OK) {
        notify_cancel(lockToken);
        return;
    }

    if (stopsOnLock) {
        int lockObserver;
        notify_register_dispatch("com.apple.springboard.lockstate", &lockObserver, dispatch_get_main_queue(), ^(int token) {
            uint64_t locked;
            if (notify_get_state(token, &locked) != NOTIFY_STATUS_OK || !locked) return;
            NSArray<AVPictureInPictureController *> *candidates;
            @synchronized (controllers) {
                candidates = controllers.allObjects;
            }
            for (AVPictureInPictureController *controller in candidates) {
                if (controller.isPictureInPictureActive) [controller stopPictureInPicture];
            }
        });
    }

    SEL setter = @selector(setCanStartPictureInPictureAutomaticallyFromInline:);
    Method method = class_getInstanceMethod(AVPictureInPictureController.class, setter);
    if (!method) return;
    void (*original)(AVPictureInPictureController *, SEL, BOOL) =
        (__typeof__(original))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(AVPictureInPictureController *controller, BOOL enabled) {
        original(controller, setter, enabled);
        @synchronized (controllers) {
            if (enabled) [controllers addObject:controller];
            else [controllers removeObject:controller];
        }
    }));
}

// Track playing media weakly so the lock screen can pause it without retaining
// views, replacing the guest's audio session, or restarting the guest.
static NSHashTable<AVPlayer *> *LCLockScreenPlayers;
static BOOL LCScreenLocked;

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
        NSArray<AVPlayer *> *players;
        @synchronized (LCLockScreenPlayers) {
            LCScreenLocked = state != 0;
            players = LCScreenLocked ? LCLockScreenPlayers.allObjects : nil;
        }
        for (AVPlayer *player in players) {
            [player pause];
        }
    }) != NOTIFY_STATUS_OK) return;

    LCLockScreenPlayers = [NSHashTable weakObjectsHashTable];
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
    LCInstallGuestPictureInPicture(appInfo[@"pictureInPictureNotification"], [appInfo[@"pauseMediaOnLock"] boolValue]);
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

// Extension entry point
int NSExtensionMain(int argc, char *argv[], char *envp[], char *apple[]) {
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
