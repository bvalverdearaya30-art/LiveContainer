//
//  LaunchAppExtension.swift
//  LaunchAppExtension
//
//  Created by s s on 2026/1/23.
//

import AppIntents
import UIKit

private struct LaunchAppExtensionError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct LaunchAppExtension: AppIntent {
    static var title: LocalizedStringResource { "Launch App" }
    static var description: IntentDescription { "This action launches an app in multitasking mode in LiveContainer. To get the launch URL, open LiveContainer, hold the app, tap \"Add to Home Screen\" -> \"Copy Launch URL\"" }
    @Parameter(title: "Launch URL")
    var launchURL: URL
    
    static var bookmarkResolved = false
    static var ext: NSExtension? = nil

    func openURL(launchOptions: [String: Any]) async throws {
        var ext : NSExtension? = LaunchAppExtension.ext
        if ext == nil {
            do {
                ext = try NSExtension(identifier: ((Bundle.main.bundleIdentifier! as NSString).deletingPathExtension as NSString).appendingPathExtension("ShareExtension") )
                LaunchAppExtension.ext = ext
            } catch {
                NSLog("Failed to start extension \(error)")
                throw LaunchAppExtensionError("Failed to start extension \(error). To use the Launch App shortcut, reinstall LiveContainer with LaunchAppExtension and ShareExtension installed. If you use SideStore, choose \"Keep App Extensions (Use Main Profile)\". If you use Impactor, choose \"Only Register Main Bundle\". For other sideloaders, select keep all extensions, i.e. DO NOT Remove any extension.")
            }
            
        }
        let extensionItem = NSExtensionItem()
        extensionItem.userInfo = launchOptions
        await ext?.beginRequest(withInputItems: [extensionItem])
    }
    
    func perform() async throws -> some IntentResult {
        // sanitize url
        let normalizedLaunchScheme = launchURL.scheme?.lowercased()
        var isLiveContainerURL = normalizedLaunchScheme == "livecontainer"
        let preferredScheme = isLiveContainerURL ? nil : (normalizedLaunchScheme == "livecontainer1" ? "livecontainer" : normalizedLaunchScheme)
        
        if let preferredScheme, let schemes = LCSharedUtils.lcUnorderedUrlSchemes() {
            isLiveContainerURL = schemes.contains(preferredScheme)
        }
        
        if !isLiveContainerURL && normalizedLaunchScheme != "sidestore" {
            throw LaunchAppExtensionError("Not a livecontainer URL!")
        }
        
        guard
            let appGroupId = LCSharedUtils.appGroupID(),
            let lcSharedDefaults = UserDefaults(suiteName: appGroupId)
        else {
            throw LaunchAppExtensionError("lcSharedDefaults failed to initialize, because no app group was found. Did you sign LiveContainer correctly?")
        }
        
        if normalizedLaunchScheme == "sidestore" {
            lcSharedDefaults.set("livecontainer", forKey: "LCLaunchExtensionScheme")
            lcSharedDefaults.set("builtinSideStore", forKey: "LCLaunchExtensionBundleID")
            lcSharedDefaults.set(Date.now, forKey: "LCLaunchExtensionLaunchDate")
            try await openURL(launchOptions: ["url": launchURL])
            return .result()
        }
        
        if launchURL.host != "livecontainer-launch" {
            throw LaunchAppExtensionError("Not a livecontainer launch URL!")
        }

        var bundleId: String? = nil
        var containerName: String? = nil
        guard var components = URLComponents(url: launchURL, resolvingAgainstBaseURL: false) else {
            throw LaunchAppExtensionError("URLComponents failed to initialize.")
        }
        
        for queryItem in components.queryItems ?? [] {
            if queryItem.name == "bundle-name", let bundleId1 = queryItem.value {
                bundleId = bundleId1
            } else if queryItem.name == "container-folder-name", let containerName1 = queryItem.value {
                containerName = containerName1

            }
        }
        guard let bundleId else {
            throw LaunchAppExtensionError("No bundle-name parameter found.")
        }
                
        // resolve private Documents bookmark
        if !LaunchAppExtension.bookmarkResolved, let bookmarkData = lcSharedDefaults.data(forKey: "LCLaunchExtensionPrivateDocBookmark") {
            var isStale = false
            do {
                let url = try URL(resolvingBookmarkData: bookmarkData, bookmarkDataIsStale: &isStale)
                let access = url.startAccessingSecurityScopedResource()
                if access {
                    setenv("LC_HOME_PATH", (url.deletingLastPathComponent().path as NSString).utf8String, 1)
                } else {
                    print("Failed to startAccessingSecurityScopedResource")
                    lcSharedDefaults.set(nil, forKey: "LCLaunchExtensionPrivateDocBookmark")
                }
            } catch {
                print("Failed to resolve bookmark")
                lcSharedDefaults.set(nil, forKey: "LCLaunchExtensionPrivateDocBookmark")
            }
            LaunchAppExtension.bookmarkResolved = true

        }
        
        // launch app
        var isSharedApp = false
        let appBundle = LCSharedUtils.findBundle(withBundleId: bundleId, isSharedAppOut: &isSharedApp)
        guard let appBundle else {
            // app bundle cannot be found, we pass the url as-is in case it can only be handled by lc1
            try await openURL(launchOptions: ["url": launchURL])
            return .result()
        }
        
        if containerName == nil {
            if let infoURL = appBundle.url(forResource: "LCAppInfo", withExtension: "plist"),
               let info = NSDictionary(contentsOf: infoURL) {
                containerName = info["LCDataUUID"] as? String
            }
        }

        // Keep using the host of an existing guest. Otherwise open the host UI;
        // writing a bootstrap selection here would launch the guest in single-app mode.
        if let runningScheme = LCSharedUtils.getContainerUsingLCScheme(withFolderName: containerName) {
            components.scheme = runningScheme.hasSuffix(".liveprocess")
                ? (runningScheme as NSString).deletingPathExtension
                : runningScheme
        } else {
            components.scheme = isSharedApp ? (preferredScheme ?? "livecontainer") : "livecontainer"
        }
        guard let newURL = components.url else {
            throw LaunchAppExtensionError("unable to construct new url")
        }

        try await openURL(launchOptions: ["url": newURL])
        return .result()
    }
}
