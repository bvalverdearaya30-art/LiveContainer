//
//  AppSceneView.m
//  LiveContainer
//
//  Created by s s on 2025/5/17.
//
#import <notify.h>
#import <errno.h>
#import "../../LiveContainer/LCFullscreenInsets.h"
#import "AppSceneViewController.h"
#import "../Utilities/LCUtils.h"
#import "Localization.h"
#import "LCSharedUtils.h"
#import "utils.h"
#import "UIKitPrivate+MultitaskSupport.h"

@interface FBScene (LCVolumeHUD)
- (UIApplicationSceneClientSettings *)uiClientSettings;
- (UIApplicationSceneClientSettings *)clientSettings;
- (void)addObserver:(id)observer;
- (void)removeObserver:(id)observer;
@end

@interface UIApplicationSceneClientSettings (LCVolumeHUD)
@property(nonatomic, readonly) NSArray<NSString *> *audioCategoriesDisablingVolumeHUD;
@end

@interface UIWindowScene (LCVolumeHUD)
- (void)_setSystemVolumeHUDEnabled:(BOOL)enabled forAudioCategory:(NSString *)category;
@end

static NSArray<NSString *> *LCVolumeHUDCategories(FBScene *scene) {
    UIApplicationSceneClientSettings *settings = nil;
    if ([scene respondsToSelector:@selector(uiClientSettings)]) {
        settings = [scene uiClientSettings];
    }
    if (![settings respondsToSelector:@selector(audioCategoriesDisablingVolumeHUD)] &&
        [scene respondsToSelector:@selector(clientSettings)]) {
        settings = [scene clientSettings];
    }
    return [settings respondsToSelector:@selector(audioCategoriesDisablingVolumeHUD)]
        ? (settings.audioCategoriesDisablingVolumeHUD ?: @[]) : nil;
}

@interface AppSceneViewController()
@property int resizeDebounceToken;
@property CFTimeInterval lastResizeRequestTime;
@property CGPoint normalizedOrigin;
@property(nonatomic) BOOL sessionForeground;
@property(nonatomic) BOOL pauseMediaOnLock;
@property(nonatomic) BOOL followsHostForeground;
@property(nonatomic) BOOL usesHostSceneLifecycleNotifications;
@property(nonatomic) BOOL hostSceneForeground;
@property(nonatomic) NSUInteger hostDeactivationReasons;
@property(nonatomic, copy) NSString *pictureInPictureNotification;
@property(nonatomic) BOOL didNotifyPictureInPicture;
@property(nonatomic) BOOL needsPictureInPictureHandoff;
@property(nonatomic) NSUInteger hostForegroundRevision;
@property(nonatomic) BOOL awaitingPictureInPictureHandoff;
@property NSUUID* identifier;
@end

@interface AppSceneViewController()
@property(nonatomic, weak) UIWindowScene *hostScene;
@property(nonatomic) NSString *sceneID;
@property(nonatomic) NSExtension* extension;
@property(nonatomic) BOOL waitingForExtensionRequest;
@property(nonatomic, strong) dispatch_source_t guestExitSource;
@property(nonatomic) BOOL terminateAfterExtensionRequest;
@property(nonatomic) bool isAppTerminationCleanUpCalled;
@property(nonatomic) CGSize fullscreenLayoutSize;
@property(nonatomic) int returnToLauncherToken;
@property(nonatomic) int showSessionMenuToken;
@property(nonatomic) int fullscreenInsetsToken;
@property(nonatomic) int orientationRequestToken;
@property(nonatomic, copy) NSString *fullscreenInsetsNotification;
@property(nonatomic) uint64_t publishedFullscreenInsets;
@property(nonatomic, weak) FBScene *volumeHUDGuestScene;
@property(nonatomic, weak) UIWindowScene *volumeHUDHostScene;
@property(nonatomic, copy) NSSet<NSString *> *mirroredVolumeHUDCategories;
@end

@implementation AppSceneViewController


- (instancetype)initWithBundleId:(NSString*)bundleId dataUUID:(NSString*)dataUUID delegate:(id<AppSceneViewControllerDelegate>)delegate {
    self = [super initWithNibName:nil bundle:nil];
    self.delegate = delegate;
    self.dataUUID = dataUUID;
    self.bundleId = bundleId;
    self.scaleRatio = 1.0;
    self.hostSceneForeground = YES;
    self.isAppTerminationCleanUpCalled = false;
    _returnToLauncherToken = -1;
    _showSessionMenuToken = -1;
    _fullscreenInsetsToken = -1;
    _orientationRequestToken = -1;
    
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        UIKitFixesInit();
    });
    
    return self;
}

- (void)startWithLaunchURL:(NSString *)launchAppUrlScheme {
    NSError* error = nil;
    _extension = [NSExtension extensionWithIdentifier:LCUtils.liveProcessBundleIdentifier error:&error];
    if (!_extension) {
        [self failLaunch:error];
        return;
    }
    _extension.preferredLanguages = @[];
    
    NSExtensionItem *item = [NSExtensionItem new];
    NSMutableArray* bookmarks = [NSMutableArray array];
    NSMutableDictionary *userInfo = @{
        @"hostUrlScheme": NSUserDefaults.lcAppUrlScheme,
        @"selected": _bundleId,
        @"selectedContainer": _dataUUID,
        @"bookmarks": bookmarks,
        @"lcHomePath": NSHomeDirectory(),
    }.mutableCopy;
    
    if(launchAppUrlScheme) {
        [userInfo setValue:launchAppUrlScheme forKey:@"launchAppUrlScheme"];
    }
    
    bool isSharedApp = false;
    NSBundle *bundle = [LCSharedUtils findBundleWithBundleId:self.bundleId isSharedAppOut:&isSharedApp];
    NSString *bundleIdentifier = bundle.bundleIdentifier.lowercaseString;
    NSSet<NSString *> *musicPlayers = [NSSet setWithArray:@[
        @"com.rixxmusic.app", @"com.spotify.client", @"com.apple.music",
        @"com.google.ios.youtubemusic", @"com.soundcloud.touchapp", @"com.aspiro.tidal",
        @"com.deezer.deezer", @"com.pandora", @"com.amazon.mp3"
    ]];
    self.usesHostSceneLifecycleNotifications = [bundleIdentifier isEqualToString:@"net.whatsapp.whatsapp"] ||
        [bundleIdentifier isEqualToString:@"net.whatsapp.whatsappsmba"];
    BOOL isYouTube = [bundleIdentifier isEqualToString:@"com.google.ios.youtube"];
    self.needsPictureInPictureHandoff = isYouTube;
    BOOL keepsLockScreenAudio = isYouTube || [musicPlayers containsObject:bundleIdentifier ?: @""]
        || [bundle.infoDictionary[@"LSApplicationCategoryType"] isEqual:@"public.app-category.music"];
    self.pauseMediaOnLock = !keepsLockScreenAudio;
    // Preserve the selected scene while LiveContainer is suspended. The
    // lock-screen media policy is applied separately in the guest process.
    // A guest using YouTube's PiP handoff still needs the host transition.
    self.followsHostForeground = isYouTube;
    userInfo[@"pauseMediaOnLock"] = @(self.pauseMediaOnLock);
    NSSet<NSString *> *socialVideoApps = [NSSet setWithArray:@[
        @"com.burbn.instagram", @"com.facebook.facebook", @"com.atebits.tweetie2"
    ]];
    userInfo[@"allowPictureInPictureOnLock"] = @(![socialVideoApps containsObject:bundleIdentifier ?: @""]);

    NSURL *docURL = [NSFileManager.defaultManager URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].lastObject;
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"LCSharePrivateDataWithLiveProcess"]) {
        NSData* bookmarkData = [docURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
        if (bookmarkData) [bookmarks addObject:bookmarkData];
    } else {
        // when mutlitask with private app, we can restrict its sandbox to only its own container
        if (!isSharedApp) {
            NSURL *dataURL = [docURL URLByAppendingPathComponent:[NSString stringWithFormat:@"Data/Application/%@", self.dataUUID]];
            NSURL *tweaksURL = [docURL URLByAppendingPathComponent:@"Tweaks"];
            NSData *bundleBookmark = [bundle.bundleURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
            if (bundleBookmark) [bookmarks addObject:bundleBookmark];
            NSData* containerBookmark = [dataURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
            if(containerBookmark) {
                [bookmarks addObject:containerBookmark];
            }
            NSData *tweaksBookmark = [tweaksURL bookmarkDataWithOptions:(1<<11) includingResourceValuesForKeys:0 relativeToURL:0 error:0];
            if (tweaksBookmark) [bookmarks addObject:tweaksBookmark];
        }
    }
    __weak typeof(self) weakSelf = self;
    NSString *notificationName = [@"com.kdt.livecontainer.return-to-launcher." stringByAppendingString:NSUUID.UUID.UUIDString];
    int token;
    if (notify_register_dispatch(notificationName.UTF8String, &token, dispatch_get_main_queue(), ^(int notificationToken) {
        AppSceneViewController *controller = weakSelf;
        UIWindowScene *scene = controller.viewIfLoaded.window.windowScene;
        if (!scene || scene.activationState != UISceneActivationStateForegroundActive ||
            controller.isAppTerminationCleanUpCalled || !controller.isAppRunning) {
            return;
        }
        id<AppSceneViewControllerDelegate> delegate = controller.delegate;
        if ([delegate respondsToSelector:@selector(appSceneVCDidRequestLauncher:)]) {
            [delegate appSceneVCDidRequestLauncher:controller];
        }
    }) == NOTIFY_STATUS_OK) {
        _returnToLauncherToken = token;
        userInfo[@"returnToLauncherNotification"] = notificationName;
    }
    NSString *menuNotification = [notificationName stringByAppendingString:@".session-menu"];
    int menuToken;
    if (notify_register_dispatch(menuNotification.UTF8String, &menuToken, dispatch_get_main_queue(), ^(int notificationToken) {
        AppSceneViewController *controller = weakSelf;
        if (controller.viewIfLoaded.window.windowScene.activationState != UISceneActivationStateForegroundActive ||
            !controller.sessionForeground || controller.isAppTerminationCleanUpCalled || !controller.isAppRunning) return;
        id<AppSceneViewControllerDelegate> delegate = controller.delegate;
        if ([delegate respondsToSelector:@selector(appSceneVCDidRequestSessionMenu:)]) {
            [delegate appSceneVCDidRequestSessionMenu:controller];
        }
    }) == NOTIFY_STATUS_OK) {
        _showSessionMenuToken = menuToken;
        userInfo[@"showSessionMenuNotification"] = menuNotification;
    }
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPhone) {
        NSString *orientationName = [notificationName stringByAppendingString:@".orientation"];
        int orientationToken;
        if (notify_register_dispatch(orientationName.UTF8String, &orientationToken, dispatch_get_main_queue(),
                                     ^(int registeredToken) {
            AppSceneViewController *controller = weakSelf;
            uint64_t state;
            if (!controller || controller.isAppTerminationCleanUpCalled ||
                notify_get_state(registeredToken, &state) != NOTIFY_STATUS_OK) return;
            UIInterfaceOrientationMask allowed = UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskLandscape;
            UIInterfaceOrientationMask mask = (UIInterfaceOrientationMask)state & allowed;
            id<AppSceneViewControllerDelegate> delegate = controller.delegate;
            if (mask && [delegate respondsToSelector:@selector(appSceneVC:didRequestOrientations:)]) {
                [delegate appSceneVC:controller didRequestOrientations:mask];
            }
        }) == NOTIFY_STATUS_OK) {
            self.orientationRequestToken = orientationToken;
            userInfo[@"orientationRequestNotification"] = orientationName;
        }
        NSString *name = [notificationName stringByAppendingString:@".fullscreen-insets"];
        int insetsToken;
        if (notify_register_check(name.UTF8String, &insetsToken) == NOTIFY_STATUS_OK) {
            self.fullscreenInsetsToken = insetsToken;
            self.fullscreenInsetsNotification = name;
            userInfo[@"fullscreenInsetsNotification"] = name;
            [self publishFullscreenInsets];
            userInfo[@"initialFullscreenInsets"] = @(self.publishedFullscreenInsets);
        }
    }
    self.pictureInPictureNotification = [notificationName stringByAppendingString:@".picture-in-picture"];
    userInfo[@"pictureInPictureNotification"] = self.pictureInPictureNotification;
    item.userInfo = userInfo;

    [_extension setRequestCancellationBlock:^(NSUUID *uuid, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AppSceneViewController *controller = weakSelf;
            // Backgrounding can cancel an extension request before the guest
            // process exits. Keep the scene until the process actually dies.
            if (controller.presenter && controller.isAppRunning && !controller.hostSceneForeground &&
                ![error.domain isEqualToString:@"LiveProcess"]) return;
            [controller failLaunch:error];
        });
    }];
    [_extension setRequestInterruptionBlock:^(NSUUID *uuid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            AppSceneViewController *controller = weakSelf;
            // An interrupted extension connection is not proof of process exit.
            if (!controller.isAppRunning) [controller appTerminationCleanUp];
        });
    }];
    self.waitingForExtensionRequest = YES;
    [_extension beginExtensionRequestWithInputItems:@[item] completion:^(NSUUID *identifier) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.waitingForExtensionRequest = NO;
            if (self.isAppTerminationCleanUpCalled) {
                if (identifier) [self.extension _kill:SIGTERM];
                return;
            }
            self.identifier = identifier;
            self.pid = identifier ? [self.extension pidForRequestIdentifier:identifier] : 0;
            if (self.pid <= 0) {
                [self failLaunch:nil];
                return;
            }
            [self observeGuestProcessExit];
            if (self.terminateAfterExtensionRequest) {
                [self terminate];
                return;
            }
            [self.delegate appSceneVC:self didInitializeWithError:nil];
            [self setUpAppPresenter];
        });
    }];
}

- (void)observeGuestProcessExit {
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, (uintptr_t)self.pid,
                                                      DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    if (!source) return;
    self.guestExitSource = source;
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(source, ^{
        [weakSelf appTerminationCleanUp];
    });
    dispatch_activate(source);
}

- (void)refreshForegroundGuest {
    if (self.isAppTerminationCleanUpCalled || !self.sessionForeground) return;
    if (!self.isAppRunning) {
        [self appTerminationCleanUp];
        return;
    }
    self.hostSceneForeground = YES;
    self.hostForegroundRevision++;
    self.awaitingPictureInPictureHandoff = NO;
    self.didNotifyPictureInPicture = NO;
    self.hostDeactivationReasons = 0;
    [self setSessionForeground:YES];
}

- (void)failLaunch:(NSError *)error {
    if (self.isAppTerminationCleanUpCalled) return;
    if (self.pid <= 0) {
        NSError *failure = error ?: [NSError errorWithDomain:@"LiveProcess" code:2 userInfo:@{
            NSLocalizedDescriptionKey: @"LiveProcess could not start the app."
        }];
        [self.delegate appSceneVC:self didInitializeWithError:failure];
    }
    [self appTerminationCleanUp];
}

- (UIWindow *)fullscreenGeometryWindow {
    return self.shouldIgnoreSceneUpdates ? nil : self.viewIfLoaded.window;
}

- (void)setSessionForeground:(BOOL)foreground {
    _sessionForeground = foreground;
    [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
        settings.foreground = self.sessionForeground && (!self.followsHostForeground || self.hostSceneForeground);
        if (self.sessionForeground && !self.usesHostSceneLifecycleNotifications &&
            [settings respondsToSelector:@selector(setDeactivationReasons:)]) {
            settings.deactivationReasons = self.hostDeactivationReasons;
        }
    }];
    [self syncVolumeHUDPreferences];
}

- (void)restoreVolumeHUDPreferences {
    UIWindowScene *host = self.volumeHUDHostScene;
    NSSet<NSString *> *categories = self.mirroredVolumeHUDCategories;
    self.mirroredVolumeHUDCategories = nil;
    self.volumeHUDHostScene = nil;
    for (NSString *category in categories) {
        [host _setSystemVolumeHUDEnabled:YES forAudioCategory:category];
    }
}

- (void)syncVolumeHUDPreferences {
    UIWindowScene *host = self.viewIfLoaded.window.windowScene;
    if (!self.sessionForeground || self.isAppTerminationCleanUpCalled ||
        ![host respondsToSelector:@selector(_FBSScene)] ||
        ![host respondsToSelector:@selector(_setSystemVolumeHUDEnabled:forAudioCategory:)]) {
        [self restoreVolumeHUDPreferences];
        return;
    }
    if (self.volumeHUDHostScene != host) {
        [self restoreVolumeHUDPreferences];
        self.volumeHUDHostScene = host;
    }

    // MediaPlayer advertises a visible volume control on the guest scene.
    // Carry that preference to the actual foreground scene, per category.
    NSSet<NSString *> *applied = self.mirroredVolumeHUDCategories ?: [NSSet set];
    NSArray<NSString *> *hostCategories = LCVolumeHUDCategories([host _FBSScene]);
    if (!hostCategories) return;
    NSSet<NSString *> *hostDisabled = [NSSet setWithArray:hostCategories];
    NSMutableSet<NSString *> *desired = [NSMutableSet set];
    for (NSString *category in LCVolumeHUDCategories(self.volumeHUDGuestScene)) {
        if (![category isKindOfClass:NSString.class] || !category.length) continue;
        if ([applied containsObject:category] || ![hostDisabled containsObject:category]) {
            [desired addObject:category];
        }
    }

    // Do not restore a category that the launcher itself had disabled.
    self.mirroredVolumeHUDCategories = desired;
    for (NSString *category in applied) {
        if (![desired containsObject:category]) {
            [host _setSystemVolumeHUDEnabled:YES forAudioCategory:category];
        }
    }
    for (NSString *category in desired) {
        if (![hostDisabled containsObject:category]) {
            [host _setSystemVolumeHUDEnabled:NO forAudioCategory:category];
        }
    }
}

- (void)scene:(FBScene *)scene didUpdateClientSettingsWithDiff:(id)diff oldClientSettings:(id)oldSettings transitionContext:(id)context {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        AppSceneViewController *controller = weakSelf;
        if (controller.volumeHUDGuestScene == scene) [controller syncVolumeHUDPreferences];
    });
}

- (void)setShouldIgnoreSceneUpdates:(BOOL)shouldIgnoreSceneUpdates {
    _shouldIgnoreSceneUpdates = shouldIgnoreSceneUpdates;
    [self publishFullscreenInsets];
}

- (void)publishFullscreenInsets {
    if (self.fullscreenInsetsToken < 0) return;
    UIWindow *window = [self fullscreenGeometryWindow];
    UIInterfaceOrientation orientation = window.windowScene.interfaceOrientation;
    uint64_t state = orientation == UIInterfaceOrientationUnknown
        ? 0 : LCPackFullscreenInsets(LCNativeWindowInsets(window, NULL), orientation);
    if (self.publishedFullscreenInsets != state &&
        notify_set_state(self.fullscreenInsetsToken, state) == NOTIFY_STATUS_OK) {
        self.publishedFullscreenInsets = state;
        notify_post(self.fullscreenInsetsNotification.UTF8String);
    }
}

- (void)setUpAppPresenter {
    RBSProcessPredicate* predicate = [PrivClass(RBSProcessPredicate) predicateMatchingIdentifier:@(self.pid)];
    FBProcessManager *manager = [PrivClass(FBProcessManager) sharedInstance];
    // At this point, the process is spawned and we're ready to create a scene to render in our app
    RBSProcessHandle* processHandle = [PrivClass(RBSProcessHandle) handleForPredicate:predicate error:nil];
    [manager registerProcessForAuditToken:processHandle.auditToken];
    UIApplicationSceneSpecification *specification = [UIApplicationSceneSpecification specification];
    
    __weak typeof(self) weakSelf = self;
    UIWindow *(^fullscreenWindow)(void) = ^UIWindow *{
        return [weakSelf fullscreenGeometryWindow];
    };
    void (^updateSceneSettings)(id) = ^void(UIMutableApplicationSceneSettings *settings) {
        settings.canShowAlerts = YES;
        settings.cornerRadiusConfiguration = [[PrivClass(BSCornerRadiusConfiguration) alloc] initWithTopLeft:self.view.layer.cornerRadius bottomLeft:self.view.layer.cornerRadius bottomRight:self.view.layer.cornerRadius topRight:self.view.layer.cornerRadius];
        settings.displayConfiguration = UIScreen.mainScreen.displayConfiguration;
        settings.foreground = self.sessionForeground && (!self.followsHostForeground || self.hostSceneForeground);
        if (self.sessionForeground && !self.usesHostSceneLifecycleNotifications &&
            [settings respondsToSelector:@selector(setDeactivationReasons:)]) {
            settings.deactivationReasons = self.hostDeactivationReasons;
        }
        //settings.interruptionPolicy = 2; // reconnect
        settings.level = 1;
        settings.persistenceIdentifier = self.dataUUID;
        settings.statusBarDisabled = YES;
        //settings.previewMaximumSize =
        //settings.deviceOrientationEventsEnabled = YES;
        UIWindow *window = fullscreenWindow();
        if (window) {
            LCApplyFullscreenSceneGeometry(settings, window);
        } else if (!self.usesHostingControllerAPI) {
            settings.safeAreaInsetsPortrait = self.view.safeAreaInsets;
        }
    };
    void (^updateSceneClientSettings)(id) = ^void(UIMutableApplicationSceneClientSettings *clientSettings) {
        UIWindow *window = fullscreenWindow();
        clientSettings.interfaceOrientation = window ? window.windowScene.interfaceOrientation : UIInterfaceOrientationPortrait;
        clientSettings.statusBarStyle = 0;
    };

    if (@available(iOS 18.0, *)) {
        // Use new API for iOS 18+. While some of these APIs are available since 17.0, we're only interested in fixing event deferring issue
        _UISceneHostingControllerAdvancedConfiguration *config = [[_UISceneHostingControllerAdvancedConfiguration alloc] initWithProcessIdentity:processHandle.identity];
        config.sceneSpecification = specification;
        if (@available(iOS 27.0, *)) {} else {
            // on 27 manually adding this is not need, also setAdditionalExtensions: doesn't exist for some reason
            config.additionalExtensions = [NSOrderedSet orderedSetWithArray:@[
                PrivClass(_UISceneHostingEventDeferringExtension),
            ]];
        }
        self.hostingController = [[_UISceneHostingController alloc] initWithAdvancedConfiguration:config];
        /// !! do NOT use self.hostingController.sceneView here as it breaks keyboard focus on iOS 26 below. I have no idea why this happens even though both return the same object. Maybe sceneView didn't initialize its ViewController properly?
        self.contentView = self.hostingController.sceneViewController.view;
        self.contentView.clipsToBounds = NO;
        // _scenePresenter was a property in 26, but made only ivar in 27
        self.presenter = [self.contentView valueForKey:@"_scenePresenter"];
        self.sceneID = self.presenter.identifier;
        FBScene *scene = self.presenter.scene;
        LCSetFullscreenSceneWindowProvider(scene, fullscreenWindow);
        [scene configureParameters:^(FBSMutableSceneParameters *parameters) {
            [parameters updateSettingsWithBlock:updateSceneSettings];
            [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        }];
        
        /// Fix keyboard focus by setting up event deferring extension. Previously we worked around it by changing identifier, but that broke other things
        _UISceneEventDeferringHostComponent *deferringComponent = self.hostingController._eventDeferringComponent;
        NSAssert(deferringComponent, @"Unexpectedly nil _UISceneEventDeferringHostComponent");
        if (@available(iOS 27.0, *)) { // _UIKeyboardArbiterUsesDeferringGraph()
            /// UIKitCore`__85-[_UIRemoteViewControllerSceneHostingImpl _viewServiceHostSessionDidConnectToClient:]_block_invoke
            /// iOS 27 requires setting up _UISceneEventDeferringHostComponent for keyboard focus to work
            
            /// Replicate these methods since they are made private
            /// -[_UISceneEventDeferringHostComponent setFirstResponderTrackingSelectionPath:]:
            [deferringComponent setValue:self forKey:@"_firstResponderTrackingSelectionPath"];
            // if (!deferringComponent->_flags.clientIsInChain) return;
            /// -[_UISceneEventDeferringHostComponent becomeFirstResponderIfNecessary]:
            // if (deferringComponent->_flags.maintainHostFirstResponderWhenClientWantsKeyboard)
            
            deferringComponent.grantBehavior = 2;
            deferringComponent.selectionRequestBehavior = 2;
        }
        /// UIKitCore`-[_UISceneHostingController createSceneWithConfiguration:]
        /// Lower iOS uses _UISceneHostingEventDeferringExtension, no further setup needed
        
        [self addChildViewController:self.hostingController.sceneViewController];
        
        // For new API, let FBSSceneObserver send host scene events instead of NSExtensionContext
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center removeObserver:self.extension name:UIApplicationDidBecomeActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillResignActiveNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationDidEnterBackgroundNotification object:UIApp];
        [center removeObserver:self.extension name:UIApplicationWillEnterForegroundNotification object:UIApp];
    } else {
        self.sceneID = [NSString stringWithFormat:@"sceneID:%@-%@", @"LiveProcess", self.dataUUID];
        FBSMutableSceneDefinition *definition = [PrivClass(FBSMutableSceneDefinition) definition];
        definition.identity = [PrivClass(FBSSceneIdentity) identityForIdentifier:self.sceneID];
        definition.clientIdentity = [PrivClass(FBSSceneClientIdentity) identityForProcessIdentity:processHandle.identity];
        definition.specification = specification;
        
        FBSMutableSceneParameters *parameters = [PrivClass(FBSMutableSceneParameters) parametersForSpecification:specification];
        [parameters updateSettingsWithBlock:updateSceneSettings];
        [parameters updateClientSettingsWithBlock:updateSceneClientSettings];
        FBScene *scene = [[PrivClass(FBSceneManager) sharedInstance] createSceneWithDefinition:definition initialParameters:parameters];
        LCSetFullscreenSceneWindowProvider(scene, fullscreenWindow);
        self.presenter = [scene.uiPresentationManager createPresenterWithIdentifier:self.sceneID];
        [self.presenter modifyPresentationContext:^(UIMutableScenePresentationContext *context) {
            context.appearanceStyle = 2;
        }];
        [self.presenter activate];
        
        self.contentView = [[UIView alloc] init];
        [self.contentView addSubview:self.presenter.presentationView];
    }
    [self.view addSubview:_contentView];
    if (self.usesHostingControllerAPI) {
        [self.hostingController.sceneViewController didMoveToParentViewController:self];
    }

    self.contentView.layer.anchorPoint = CGPointMake(0, 0);
    self.contentView.layer.position = CGPointMake(0, 0);
    [self layoutFullscreenContent];
    
    self.hostScene = self.view.window.windowScene;
    if (self.hostScene) {
        NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
        [center addObserver:self selector:@selector(hostDidEnterBackground:) name:UISceneDidEnterBackgroundNotification object:self.hostScene];
        [center addObserver:self selector:@selector(hostWillEnterForeground:) name:UISceneWillEnterForegroundNotification object:self.hostScene];
    }
    if (self.sceneID && self.contentView) {
        [self.hostScene _registerSettingsDiffActionArray:@[self] forKey:self.sceneID];
        FBScene *guestScene = self.presenter.scene;
        if ([guestScene respondsToSelector:@selector(addObserver:)] &&
            [guestScene respondsToSelector:@selector(removeObserver:)]) {
            self.volumeHUDGuestScene = guestScene;
            [guestScene addObserver:self];
        }
        if ([self.delegate respondsToSelector:@selector(appSceneVCDidAttachPresenter:)]) {
            [self.delegate appSceneVCDidAttachPresenter:self];
        }
    } else {
        [self terminate];
        [self appTerminationCleanUp];
    }
}

- (void)terminate {
    if (self.waitingForExtensionRequest) {
        self.terminateAfterExtensionRequest = YES;
        return;
    }
    if (!self.isAppRunning) {
        [self appTerminationCleanUp];
        return;
    }
    [self.extension _kill:SIGTERM];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self.isAppTerminationCleanUpCalled) return;
        if (!self.isAppRunning) {
            [self appTerminationCleanUp];
            return;
        }
        [self.extension _kill:SIGKILL];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
            if (!self.isAppRunning) [self appTerminationCleanUp];
        });
    });
}

- (void)notifyGuestOfBackgroundForPictureInPicture {
    if (self.didNotifyPictureInPicture || !self.sessionForeground ||
        self.isAppTerminationCleanUpCalled || !self.pictureInPictureNotification.length) return;
    if (notify_post(self.pictureInPictureNotification.UTF8String) == NOTIFY_STATUS_OK) {
        self.didNotifyPictureInPicture = YES;
    }
}

- (void)hostDidEnterBackground:(NSNotification *)notification {
    [self notifyGuestOfBackgroundForPictureInPicture];
    [self updateNotificationDrivenHostForeground:NO];
}

- (void)hostWillEnterForeground:(NSNotification *)notification {
    self.didNotifyPictureInPicture = NO;
    [self updateNotificationDrivenHostForeground:YES];
}

- (void)updateNotificationDrivenHostForeground:(BOOL)foreground {
    if (!self.usesHostSceneLifecycleNotifications || self.isAppTerminationCleanUpCalled) return;
    self.hostSceneForeground = foreground;
    [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *guestSettings) {
        [self applyHostSceneLifecycleToSettings:guestSettings];
    }];
}

- (void)_performActionsForUIScene:(UIScene *)scene withUpdatedFBSScene:(id)fbsScene settingsDiff:(FBSSceneSettingsDiff *)diff fromSettings:(UIApplicationSceneSettings *)settings transitionContext:(id)context lifecycleActionType:(uint32_t)actionType {
    if(!self.isAppRunning) {
        [self appTerminationCleanUp];
        return;
    }
    if(!diff || self.isAppTerminationCleanUpCalled) return;
    
    UIMutableApplicationSceneSettings *baseSettings = [diff settingsByApplyingToMutableCopyOfSettings:settings];
    BOOL wasForeground = self.hostSceneForeground;
    // WhatsApp presents and dismisses media and permission UI in the
    // hosted scene. Only actual background transitions change its visibility.
    BOOL requestedForeground = self.usesHostSceneLifecycleNotifications
        ? wasForeground : baseSettings.isForeground;
    if (wasForeground != requestedForeground) {
        self.hostForegroundRevision++;
        self.awaitingPictureInPictureHandoff = NO;
    }
    self.hostSceneForeground = requestedForeground;
    if ([baseSettings respondsToSelector:@selector(deactivationReasons)]) {
        self.hostDeactivationReasons = baseSettings.deactivationReasons;
    }
    if (wasForeground && !self.hostSceneForeground) {
        [self notifyGuestOfBackgroundForPictureInPicture];
    } else if (!wasForeground && self.hostSceneForeground) {
        self.didNotifyPictureInPicture = NO;
    }
    if (self.needsPictureInPictureHandoff && wasForeground && !requestedForeground &&
        self.sessionForeground && self.didNotifyPictureInPicture) {
        self.awaitingPictureInPictureHandoff = YES;
        NSUInteger revision = self.hostForegroundRevision;
        __weak typeof(self) weakSelf = self;
        // Darwin notifications are asynchronous. Let AVKit see the live
        // guest scene before forwarding deactivation to the same process.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 300 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
            AppSceneViewController *controller = weakSelf;
            if (!controller || controller.isAppTerminationCleanUpCalled ||
                controller.hostForegroundRevision != revision) return;
            controller.awaitingPictureInPictureHandoff = NO;
            [controller updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *guestSettings) {
                [controller applyHostSceneLifecycleToSettings:guestSettings];
            }];
        });
    }
    [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *guestSettings) {
        guestSettings.userInterfaceStyle = baseSettings.userInterfaceStyle;
        guestSettings.deviceOrientation = baseSettings.deviceOrientation;
        if (!self.awaitingPictureInPictureHandoff) [self applyHostSceneLifecycleToSettings:guestSettings];
    }];
}

- (void)applyHostSceneLifecycleToSettings:(UIMutableApplicationSceneSettings *)guestSettings {
    if (self.sessionForeground && !self.usesHostSceneLifecycleNotifications &&
        [guestSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
        guestSettings.deactivationReasons = self.hostDeactivationReasons;
    }
    guestSettings.foreground = self.sessionForeground && (!self.followsHostForeground || self.hostSceneForeground);
}

- (void)layoutFullscreenContent {
    if (![self fullscreenGeometryWindow] || !self.contentView) {
        return;
    }
    // The remote scene has its own coordinate space. Size its backing view
    // in host points without reinterpreting its frame through a transform.
    CGRect contentBounds = (CGRect){CGPointZero, self.view.bounds.size};
    if (!CGRectEqualToRect(self.contentView.bounds, contentBounds)) {
        self.contentView.bounds = contentBounds;
    }
    UIView *presentationView = self.usesHostingControllerAPI ? nil : self.presenter.presentationView;
    if (presentationView && !CGRectEqualToRect(presentationView.frame, self.contentView.bounds)) {
        presentationView.frame = self.contentView.bounds;
    }
}

- (void)viewSafeAreaInsetsDidChange {
    [super viewSafeAreaInsetsDidChange];
    [self publishFullscreenInsets];
    if ([self fullscreenGeometryWindow]) {
        [self updateFrameWithSettingsBlock:nil];
    }
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    [self publishFullscreenInsets];
    if ([self fullscreenGeometryWindow]) {
        [self layoutFullscreenContent];
        CGSize size = self.view.bounds.size;
        if (!CGSizeEqualToSize(self.fullscreenLayoutSize, size)) {
            self.fullscreenLayoutSize = size;
            [self updateFrameWithSettingsBlock:nil];
        }
        return;
    }
    if(_contentView.autoresizingMask != (UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight)) {
        [self updateFrameWithSettingsBlock:nil];
    }
}
- (void)updateFrameWithSettingsBlock:(void (^)(UIMutableApplicationSceneSettings *settings))block {
    __block int currentDebounceToken = ++_resizeDebounceToken;
    dispatch_block_t queueBlock = ^{
        if(currentDebounceToken != self.resizeDebounceToken) {
            return;
        }
        [self updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            settings.deviceOrientation = UIDevice.currentDevice.orientation;
            settings.interfaceOrientation = self.view.window.windowScene.interfaceOrientation;
            CGRect frame = self.view.frame;
            if(!self.usesHostingControllerAPI) {
                frame.size.width /= self.scaleRatio;
                frame.size.height /= self.scaleRatio;
            }
            if(UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
                CGSize size = frame.size;
                frame.size.width = size.height;
                frame.size.height = size.width;
            }
            settings.frame = frame;
            if(block) {
                block(settings);
            }
        }];
    };
    if(_shouldSkipDebounceOnce) {
        _shouldSkipDebounceOnce = NO;
        queueBlock();
    } else {
        dispatch_time_t delay = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC));
        dispatch_after(delay, dispatch_get_main_queue(), queueBlock);
    }
}
- (void)updateSettingsWithBlock:(void(^)(UIMutableApplicationSceneSettings *settings))updateSettingsBlock {
    [self publishFullscreenInsets];
    if(_shouldIgnoreSceneUpdates) {
        // Ignore all updates when in PiP mode
        return;
    }
    
    UIWindow *window = [self fullscreenGeometryWindow];
    if (window) {
        [self.presenter.scene updateSettingsWithBlock:^(UIMutableApplicationSceneSettings *settings) {
            updateSettingsBlock(settings);
            LCApplyFullscreenSceneGeometry(settings, window);
        }];
        [self layoutFullscreenContent];
        return;
    }

    if(!_hostingController && self.contentView) {
        // Legacy path
        [self.presenter.scene updateSettingsWithBlock:updateSettingsBlock];
        return;
    }
    
    /// iOS 18.0 path, most are automatically handled by setting values to _UISceneHostingViewController
    /// This is also reachable on legacy path when contentView is nil during early setup
    UIMutableApplicationSceneSettings *tempSettings = [self.presenter.scene.settings mutableCopy];
    if(!tempSettings) {
        tempSettings = [UIMutableApplicationSceneSettings new];
    }
    updateSettingsBlock(tempSettings);
    CGRect frame = tempSettings.frame;
    if(UIInterfaceOrientationIsLandscape(tempSettings.interfaceOrientation)) {
        frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.height, frame.size.width);
    }
    
    if (self.contentView) {
        BOOL isiOS26 = NO;
        if(@available(iOS 19.0, *)) { if(@available(iOS 27.0, *)) {} else isiOS26 = YES; }
        // Discard position
        frame.origin = CGPointZero;
        self.contentView.frame = frame;
    } else {
        // This method can be called while contentView is nil to set up initial frame
        self.view.frame = frame;
    }
}

- (BOOL)isAppRunning {
    if (_pid <= 0) return NO;
    if (getpgid(_pid) >= 0) return YES;
    // A sandbox denial cannot distinguish a suspended process from an active one.
    return errno == EPERM || errno == EACCES;
}

- (void)releaseGuestNotifications {
    [NSNotificationCenter.defaultCenter removeObserver:self name:UISceneDidEnterBackgroundNotification object:self.hostScene];
    [NSNotificationCenter.defaultCenter removeObserver:self name:UISceneWillEnterForegroundNotification object:self.hostScene];
    if (_orientationRequestToken >= 0) {
        notify_cancel(_orientationRequestToken);
        _orientationRequestToken = -1;
    }
    if (_showSessionMenuToken >= 0) {
        notify_cancel(_showSessionMenuToken);
        _showSessionMenuToken = -1;
    }
    if (_fullscreenInsetsToken >= 0) {
        notify_cancel(_fullscreenInsetsToken);
        _fullscreenInsetsToken = -1;
    }
    if (_returnToLauncherToken >= 0) {
        notify_cancel(_returnToLauncherToken);
        _returnToLauncherToken = -1;
    }
}

- (void)dealloc {
    [self releaseGuestNotifications];
}

- (void)appTerminationCleanUp {
    if(_isAppTerminationCleanUpCalled) {
        return;
    }
    _isAppTerminationCleanUpCalled = true;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.guestExitSource) {
            dispatch_source_cancel(self.guestExitSource);
            self.guestExitSource = nil;
        }
        [self releaseGuestNotifications];
        [self restoreVolumeHUDPreferences];
        [self.volumeHUDGuestScene removeObserver:self];
        self.volumeHUDGuestScene = nil;
        if(self.sceneID) {
            [self.hostScene _unregisterSettingsDiffActionArrayForKey:self.sceneID];
            [[PrivClass(FBSceneManager) sharedInstance] destroyScene:self.sceneID withTransitionContext:nil];
        }
        if(self.usesHostingControllerAPI) {
            if(@available(iOS 17.0, *)) {
                [self.hostingController invalidate];
                [self.hostingController.sceneViewController removeFromParentViewController];
                self.hostingController = nil;
            }
        } else if(self.presenter){
            [self.presenter deactivate];
            [self.presenter invalidate];
        }
        self.presenter = nil;
        
        [self.delegate appSceneVCAppDidExit:self];
        self.delegate = nil;
    });
}

- (void)viewDidMoveToWindow:(UIWindow *)window shouldAppearOrDisappear:(BOOL)appear {
    [super viewDidMoveToWindow:window shouldAppearOrDisappear:appear];
    UIWindowScene *scene = window.windowScene;
    if (!self.sceneID || self.hostScene == scene || self.isAppTerminationCleanUpCalled) return;
    [self.hostScene _unregisterSettingsDiffActionArrayForKey:self.sceneID];
    self.hostScene = scene;
    [scene _registerSettingsDiffActionArray:@[self] forKey:self.sceneID];
    [self publishFullscreenInsets];
    [self syncVolumeHUDPreferences];
    if (scene) [self updateFrameWithSettingsBlock:nil];
}

- (void)openURLScheme:(NSString *)urlString {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return;
    [self.presenter.scene updateSettingsWithTransitionBlock:^(id settings) {
        UIApplicationSceneTransitionContext *context = [UIApplicationSceneTransitionContext new];
        context.payload = @{UIApplicationLaunchOptionsURLKey: urlString};
        context.actions = [NSSet setWithObject:[[UIOpenURLAction alloc] initWithURL:url]];
        return context;
    }];
}

- (void)handleStatusBarTapAction:(UIAction *)action {
    [self.presenter.scene updateSettingsWithTransitionBlock:^(id settings) {
        UIApplicationSceneTransitionContext *context = [UIApplicationSceneTransitionContext new];
        context.actions = [NSSet setWithObject:action];
        return context;
    }];
}

- (BOOL)usesHostingControllerAPI {
    return _hostingController != nil;
}

@end
 
