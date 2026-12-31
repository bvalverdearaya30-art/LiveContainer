//
//  UIKitHooks.m
//  LiveContainer
//
//  Created by Duy Tran on 25/6/26.
//
@import ObjectiveC;
#import "utils.h"
#import "UIKitPrivate+MultitaskSupport.h"

static BOOL LCHasRemoteSheetProviderSelector;

UIEdgeInsets LCUIEdgeInsetsRotateToOrientation(UIEdgeInsets insets, UIInterfaceOrientation orientation) {
    switch(orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            return UIEdgeInsetsMake(insets.left, 0, insets.right, insets.bottom);
        case UIInterfaceOrientationLandscapeRight:
            return UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, 0);
        default:
            return insets;
    }
}

static char LCFullscreenWindowProviderKey;

void LCSetFullscreenSceneWindowProvider(FBScene *scene, UIWindow *(^provider)(void)) {
    if (scene) {
        objc_setAssociatedObject(scene, &LCFullscreenWindowProviderKey, provider, OBJC_ASSOCIATION_COPY_NONATOMIC);
    }
}

static UIApplicationSceneSettings *LCNativeSceneSettings(UIWindowScene *scene) {
    if ([scene respondsToSelector:@selector(_effectiveSettings)]) {
        UIApplicationSceneSettings *settings = [scene _effectiveSettings];
        if ([settings respondsToSelector:@selector(safeAreaInsetsPortrait)]) {
            return settings;
        }
    }
    if ([scene respondsToSelector:@selector(_FBSScene)]) {
        UIApplicationSceneSettings *settings = [scene _FBSScene].settings;
        if ([settings respondsToSelector:@selector(safeAreaInsetsPortrait)]) {
            return settings;
        }
    }
    return nil;
}

UIEdgeInsets LCNativeWindowInsets(UIWindow *window, CGRect *statusBarAvoidanceFrame) {
    UIWindowScene *scene = window.windowScene;
    UIStatusBarManager *statusBar = scene.statusBarManager;
    CGRect bounds = window.bounds;
    CGRect avoidance = CGRectZero;
    UIEdgeInsets insets = window.safeAreaInsets;
    if (statusBar && !statusBar.statusBarHidden) {
        CGRect frame = [window convertRect:statusBar.statusBarFrame fromCoordinateSpace:scene.coordinateSpace];
        CGRect overlap = CGRectIntersection(bounds, frame);
        if (!CGRectIsEmpty(overlap) && CGRectGetMinY(overlap) == CGRectGetMinY(bounds)) {
            avoidance = CGRectOffset(overlap, -CGRectGetMinX(bounds), -CGRectGetMinY(bounds));
            insets.top = MAX(insets.top, CGRectGetHeight(overlap));
        }
    }
    if (statusBarAvoidanceFrame) {
        *statusBarAvoidanceFrame = avoidance;
    }
    return insets;
}

void LCApplyFullscreenSceneGeometry(UIMutableApplicationSceneSettings *settings, UIWindow *window) {
    UIWindowScene *windowScene = window.windowScene;
    UIInterfaceOrientation orientation = windowScene.interfaceOrientation;
    CGRect bounds = window.bounds;
    UIApplicationSceneSettings *native = LCNativeSceneSettings(windowScene);
    if (native && native.interfaceOrientation == orientation && !CGRectIsEmpty(native.frame) &&
        [native respondsToSelector:@selector(safeAreaInsetsPortraitUpsideDown)] &&
        [native respondsToSelector:@selector(safeAreaInsetsLandscapeLeft)] &&
        [native respondsToSelector:@selector(safeAreaInsetsLandscapeRight)]) {
        // Copy the geometry UIKit gives its top-level scene. Keep the guest's
        // process identity, foreground state, and presentation settings.
        settings.interfaceOrientation = native.interfaceOrientation;
        settings.frame = native.frame;
        settings.displayConfiguration = [native respondsToSelector:@selector(displayConfiguration)]
            ? (native.displayConfiguration ?: windowScene.screen.displayConfiguration)
            : windowScene.screen.displayConfiguration;
        settings.peripheryInsets = [native respondsToSelector:@selector(peripheryInsets)]
            ? native.peripheryInsets : window.safeAreaInsets;
        settings.safeAreaInsetsPortrait = native.safeAreaInsetsPortrait;
        settings.safeAreaInsetsPortraitUpsideDown = native.safeAreaInsetsPortraitUpsideDown;
        settings.safeAreaInsetsLandscapeLeft = native.safeAreaInsetsLandscapeLeft;
        settings.safeAreaInsetsLandscapeRight = native.safeAreaInsetsLandscapeRight;
        if ([native respondsToSelector:@selector(statusBarDisabled)]) {
            settings.statusBarDisabled = native.statusBarDisabled;
        }
        if ([native respondsToSelector:@selector(statusBarAvoidanceFrame)] &&
            [settings respondsToSelector:@selector(setStatusBarAvoidanceFrame:)]) {
            settings.statusBarAvoidanceFrame = native.statusBarAvoidanceFrame;
        }
        if ([native respondsToSelector:@selector(statusBarHeight)] &&
            [settings respondsToSelector:@selector(setStatusBarHeight:)]) {
            settings.statusBarHeight = native.statusBarHeight;
        }
        if (@available(iOS 19.0, *)) {
            settings.safeAreaEdgeInsets = [native respondsToSelector:@selector(safeAreaEdgeInsets)]
                ? native.safeAreaEdgeInsets : window.safeAreaInsets;
        }
        return;
    }

    CGRect avoidanceFrame;
    UIEdgeInsets insets = LCNativeWindowInsets(window, &avoidanceFrame);
    UIStatusBarManager *statusBar = windowScene.statusBarManager;

    // UIKit's scene frame is expressed in portrait coordinates, while the
    // hosted view and its edge insets use the window's current orientation.
    UIEdgeInsets portrait = insets;
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft:
            portrait = UIEdgeInsetsMake(insets.left, insets.bottom, insets.right, insets.top);
            break;
        case UIInterfaceOrientationLandscapeRight:
            portrait = UIEdgeInsetsMake(insets.right, insets.top, insets.left, insets.bottom);
            break;
        case UIInterfaceOrientationPortraitUpsideDown:
            portrait = UIEdgeInsetsMake(insets.bottom, insets.right, insets.top, insets.left);
            break;
        default:
            break;
    }

    settings.interfaceOrientation = orientation;
    settings.displayConfiguration = windowScene.screen.displayConfiguration;
    settings.frame = [window convertRect:bounds toCoordinateSpace:windowScene.screen.fixedCoordinateSpace];
    settings.statusBarDisabled = statusBar ? statusBar.statusBarHidden : NO;
    settings.peripheryInsets = insets;
    settings.safeAreaInsetsPortrait = portrait;
    settings.safeAreaInsetsPortraitUpsideDown = UIEdgeInsetsMake(portrait.bottom, portrait.right, portrait.top, portrait.left);
    settings.safeAreaInsetsLandscapeLeft = UIEdgeInsetsMake(portrait.right, portrait.top, portrait.left, portrait.bottom);
    settings.safeAreaInsetsLandscapeRight = UIEdgeInsetsMake(portrait.left, portrait.bottom, portrait.right, portrait.top);
    if ([settings respondsToSelector:@selector(setStatusBarAvoidanceFrame:)]) {
        settings.statusBarAvoidanceFrame = avoidanceFrame;
    }
    if ([settings respondsToSelector:@selector(setStatusBarHeight:)]) {
        settings.statusBarHeight = CGRectGetHeight(avoidanceFrame);
    }
    if (@available(iOS 19.0, *)) {
        settings.safeAreaEdgeInsets = insets;
    }
}

// Fix _UIPrototypingMenuSlider not continually updating its value on iOS 17+
API_AVAILABLE(ios(17.0))
@implementation _UIFluidSliderInteraction(Hook)
- (NSInteger)_state {
    return 2;
}
@end

@interface FBScene(hooks)
- (void)hook__performUpdateWithoutActivation:(void (^)(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context))updateBlock;
@end

/// Hook to fix safe area scaling and orientation. We use superview's safeAreaInsets because self one tends to bug out with certain scaling, and also allows us to customize safe area while in PiP mode later on.
/// This hook applies across 18.0-27.0. 17.4+ is uncertain.
API_AVAILABLE(ios(17.0))
void hook_FBScene_performUpdateWithoutActivation(FBScene* self, SEL _cmd, void (^updateBlock)(UIMutableApplicationSceneSettings *, FBSSceneTransitionContext *)) {
    UIWindow *(^windowProvider)(void) = objc_getAssociatedObject(self, &LCFullscreenWindowProviderKey);
    // Keep UIKit's existing geometry for other view services on iOS 26+.
    if (LCHasRemoteSheetProviderSelector && self.ui_viewServiceComponent && !(windowProvider && windowProvider())) {
        [self hook__performUpdateWithoutActivation:updateBlock];
        return;
    }
    
    id wrappedBlock = ^(UIMutableApplicationSceneSettings *settings, FBSSceneTransitionContext *context) {
        updateBlock(settings, context);
        UIWindow *window = windowProvider ? windowProvider() : nil;
        if (window) {
            LCApplyFullscreenSceneGeometry(settings, window);
            return;
        }
        _UISceneHostingController *controller = self.delegate;
        if (![controller respondsToSelector:@selector(sceneView)]) {
            return;
        }
        _UISceneHostingView *view = controller.sceneView;
        if (!view.superview) {
            return;
        }
        CGAffineTransform transform = view.transform;
        if (transform.a == 0 || transform.d == 0) {
            return;
        }
        UIEdgeInsets orig = view.superview.safeAreaInsets;
        if(LCHasRemoteSheetProviderSelector && UIInterfaceOrientationIsLandscape(settings.interfaceOrientation)) {
            // apps with glass has an extra top safe area space, so clear it (will it cause inconsistencies?)
            orig.top = 0;
        }
        UIEdgeInsets insets = UIEdgeInsetsMake(orig.top / transform.d, orig.left / transform.a, orig.bottom / transform.d, orig.right / transform.a);
        if(@available(iOS 19.0, *)) {
            settings.safeAreaEdgeInsets = insets;
            // fix orientation
            settings.safeAreaInsetsPortrait = LCUIEdgeInsetsRotateToOrientation(insets, settings.interfaceOrientation);
        } else {
            settings.safeAreaInsetsPortrait = insets;
        }
    };
    [self hook__performUpdateWithoutActivation:wrappedBlock];
}

void UIKitFixesInit(void) {
    if (@available(iOS 17.0, *)) {
        Class FBSceneClass = PrivClass(FBScene);
        LCHasRemoteSheetProviderSelector = [FBSceneClass instancesRespondToSelector:@selector(ui_viewServiceComponent)];
        class_addMethod(FBSceneClass, @selector(hook__performUpdateWithoutActivation:), (IMP)hook_FBScene_performUpdateWithoutActivation, "v@:@");
        swizzle(FBSceneClass, @selector(_performUpdateWithoutActivation:), @selector(hook__performUpdateWithoutActivation:));
    }
}
