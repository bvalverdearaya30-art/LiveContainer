import SwiftUI
import UIKit

@available(iOS 16.0, *)
@MainActor
@objc final class GuestSessionManager: NSObject, ObservableObject, AppSceneViewControllerDelegate, UIGestureRecognizerDelegate {
    @objc static let shared = GuestSessionManager()

    private enum State {
        case starting, background, foreground, closing
    }

    private final class Session {
        let id: String
        let name: String
        let process: AppSceneViewController
        let surface: UIView
        var state = State.starting
        var requestedOrientations: UIInterfaceOrientationMask?
        var pendingURLs: [String] = []
        var onPID: CheckedContinuation<Int, Error>?

        init(id: String, name: String, process: AppSceneViewController, surface: UIView, onPID: CheckedContinuation<Int, Error>) {
            self.id = id
            self.name = name
            self.process = process
            self.surface = surface
            self.onPID = onPID
        }

        func completeLaunch(_ result: Result<Int, Error>) {
            let continuation = onPID
            onPID = nil
            continuation?.resume(with: result)
        }
    }

    struct MenuItem: Identifiable, Equatable {
        let id: String
        let name: String
        let isClosing: Bool
    }

    @Published private(set) var menuItems: [MenuItem] = []
    private weak var menuController: UIViewController?
    private lazy var menuGesture: UITapGestureRecognizer = {
        let gesture = UITapGestureRecognizer(target: self, action: #selector(showSessionMenu))
        gesture.numberOfTapsRequired = 2
        gesture.numberOfTouchesRequired = 2
        gesture.cancelsTouchesInView = false
        gesture.delaysTouchesBegan = false
        gesture.delaysTouchesEnded = false
        gesture.delegate = self
        return gesture
    }()
    private var sessions: [String: Session] = [:]
    private var foreground: Session?
    private var launcherOrientations: UIInterfaceOrientationMask?
    private var requested: Session?

    private(set) var isPreparingNormalLaunch = false

    func prepareForNormalLaunch() async throws {
        guard !isPreparingNormalLaunch else { throw "lc.container.inUse".loc }
        isPreparingNormalLaunch = true
        let closing = Array(sessions.values)
        for session in closing {
            close(session)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 10
        do {
            while !sessions.isEmpty || closing.contains(where: { $0.process.isAppRunning }) {
                guard ProcessInfo.processInfo.systemUptime < deadline else {
                    throw "LiveContainer could not close all multitasking sessions. Try opening the app again."
                }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        } catch {
            finishNormalLaunch()
            throw error
        }
    }

    func finishNormalLaunch() {
        isPreparingNormalLaunch = false
    }

    private override init() {
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(hostSceneDidActivate),
                                               name: UIScene.didActivateNotification, object: nil)
    }

    @objc private func hostSceneDidActivate(_ notification: Notification) {
        guard let scene = notification.object as? UIWindowScene,
              let session = foreground,
              let window = session.surface.window ?? scene.keyWindow,
              window.windowScene === scene,
              let parent = window.rootViewController else { return }
        guard session.process.isAppRunning else {
            session.process.appTerminationCleanUp()
            return
        }

        // SwiftUI can replace the launcher view while the guest stays alive.
        let host = parent.view.subviews.first ?? parent.view!
        if session.process.parent !== parent || session.surface.superview !== host {
            attach(session, to: window, parent: parent)
        }
        host.bringSubviewToFront(session.surface)
        session.surface.isHidden = false
        session.process.refreshForegroundGuest()
    }

    var hasSessions: Bool {
        for session in Array(sessions.values) where session.process.pid > 0 && !session.process.isAppRunning {
            session.process.appTerminationCleanUp()
        }
        return !sessions.isEmpty
    }

    func resume(container: String, bundle: String, url: String?) throws -> Bool {
        guard !isPreparingNormalLaunch else { throw "lc.container.inUse".loc }
        guard let session = sessions[container] else { return false }
        guard session.process.bundleId == bundle, session.state != .closing else { throw "lc.container.inUse".loc }
        if session.process.pid > 0 && !session.process.isAppRunning {
            // Wait for LiveProcess to finish cleanup before the container is reused.
            session.process.appTerminationCleanUp()
            throw "lc.container.inUse".loc
        }
        requested = session
        if let url {
            if session.state == .starting {
                session.pendingURLs.append(url)
            } else {
                session.process.openURLScheme(url)
            }
        }
        if session.state != .starting {
            try show(session)
        }
        return true
    }

    func launch(bundle: String, container: String, name: String, url: String?) async throws -> Int {
        guard !isPreparingNormalLaunch, sessions[container] == nil else { throw "lc.container.inUse".loc }
        guard LCUtils.liveProcessBundleIdentifier() != nil else {
            throw "LiveProcess extension not found. Reinstall with app extensions enabled."
        }
        guard let window = launcherWindow(), let parent = window.rootViewController else {
            throw "LiveContainer's foreground window is unavailable."
        }

        return try await withCheckedThrowingContinuation { continuation in
            let process: AppSceneViewController = AppSceneViewController(bundleId: bundle, dataUUID: container, delegate: self)
            let surface = UIView()
            surface.isHidden = true
            surface.backgroundColor = .black

            let gesture = UITapGestureRecognizer(target: self, action: #selector(returnToLauncher))
            gesture.numberOfTapsRequired = 2
            gesture.numberOfTouchesRequired = 3
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.delegate = self
            surface.addGestureRecognizer(gesture)

            let session = Session(id: container, name: name, process: process, surface: surface, onPID: continuation)
            attach(session, to: window, parent: parent)
            sessions[container] = session
            requested = session
            process.start(launchURL: url)

            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak session] in
                guard let self, let session, self.sessions[session.id] === session, session.state == .starting else { return }
                session.completeLaunch(.failure("LiveProcess did not attach its scene."))
                self.close(session)
            }
        }
    }

    private func launcherWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
            .lazy.compactMap { $0.keyWindow }.first
    }

    private func attach(_ session: Session, to window: UIWindow, parent: UIViewController) {
        if menuGesture.view !== window {
            window.addGestureRecognizer(menuGesture)
        }
        let process = session.process
        if process.parent != nil {
            process.willMove(toParent: nil)
            process.view.removeFromSuperview()
            process.removeFromParent()
        }
        // Use the same host window for presentation and native display metrics.
        let host = parent.view.subviews.first ?? parent.view!
        session.surface.frame = host.convert(window.bounds, from: window)
        session.surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.addSubview(session.surface)
        parent.addChild(process)
        process.view.frame = session.surface.bounds
        process.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        session.surface.addSubview(process.view)
        process.didMove(toParent: parent)
    }

    private func show(_ session: Session) throws {
        if session.surface.window == nil {
            guard let window = launcherWindow(), let parent = window.rootViewController else {
                throw "LiveContainer's foreground window is unavailable."
            }
            attach(session, to: window, parent: parent)
        }
        if foreground === session {
            session.surface.superview?.bringSubviewToFront(session.surface)
            session.surface.isHidden = false
            if session.surface.window?.windowScene?.activationState == .foregroundActive {
                session.process.refreshForegroundGuest()
            }
            return
        }
        if let previous = foreground {
            previous.state = .background
            previous.surface.isHidden = true
            previous.process.setSessionForeground(false)
        }
        if foreground == nil, let scene = session.surface.window?.windowScene {
            launcherOrientations = orientationMask(for: scene.interfaceOrientation)
        }
        session.surface.superview?.bringSubviewToFront(session.surface)
        session.surface.isHidden = false
        session.state = .foreground
        foreground = session
        session.process.setSessionForeground(true)
        requestOrientations(session.requestedOrientations ?? launcherOrientations, in: session.surface.window)
    }

    @objc private func returnToLauncher() {
        guard foreground != nil else { return }
        requested = nil
        hideForegroundSession()
    }

    private func hideForegroundSession() {
        guard let session = foreground else { return }
        foreground = nil
        session.state = .background
        session.surface.isHidden = true
        session.process.setSessionForeground(false)
        restoreLauncherOrientation(in: session.surface.window)
        DataManager.shared.model.selectedTab = .apps
    }

    private func orientationMask(for orientation: UIInterfaceOrientation) -> UIInterfaceOrientationMask? {
        switch orientation {
        case .portrait: return .portrait
        case .landscapeLeft: return .landscapeLeft
        case .landscapeRight: return .landscapeRight
        default: return nil
        }
    }

    private func requestOrientations(_ orientations: UIInterfaceOrientationMask?, in window: UIWindow?) {
        guard let orientations, let scene = window?.windowScene,
              scene.activationState == .foregroundActive || scene.activationState == .foregroundInactive else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: orientations)) { error in
            NSLog("LiveContainer orientation request failed: %@", error.localizedDescription)
        }
    }

    private func restoreLauncherOrientation(in window: UIWindow?) {
        requestOrientations(launcherOrientations, in: window)
        launcherOrientations = nil
    }

    func appSceneVC(_ process: AppSceneViewController!, didRequestOrientations orientations: UIInterfaceOrientationMask) {
        guard let session = sessions[process.dataUUID], session.process === process, session.state != .closing else { return }
        session.requestedOrientations = orientations
        if foreground === session {
            requestOrientations(orientations, in: session.surface.window)
        }
    }

    private func updateMenuItems() {
        menuItems = sessions.values.filter { $0.state != .starting }.map {
            MenuItem(id: $0.id, name: $0.name, isClosing: $0.state == .closing)
        }.sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
        }
    }

    @objc private func showSessionMenu() {
        guard menuController?.presentingViewController == nil, !menuItems.isEmpty,
              let window = foreground?.surface.window ?? launcherWindow(),
              var presenter = window.rootViewController else { return }
        while let presented = presenter.presentedViewController {
            guard !presented.isBeingDismissed else { return }
            presenter = presented
        }
        let menu = UIHostingController(rootView: GuestSessionMenu(manager: self))
        menu.modalPresentationStyle = .pageSheet
        menuController = menu
        presenter.present(menu, animated: true)
    }

    func openSession(_ id: String) throws -> Bool {
        guard let session = sessions[id], session.state == .background || session.state == .foreground else {
            return false
        }
        return try resume(container: id, bundle: session.process.bundleId, url: nil)
    }

    func closeSession(_ id: String) {
        guard let session = sessions[id], session.state != .starting else { return }
        close(session)
    }

    private func close(_ session: Session) {
        guard session.state != .closing else { return }
        if foreground === session {
            hideForegroundSession()
        }
        if requested === session { requested = nil }
        session.state = .closing
        updateMenuItems()
        session.process.terminate()
    }

    func appSceneVCDidRequestSessionMenu(_ process: AppSceneViewController!) {
        if foreground?.process === process { showSessionMenu() }
    }

    @objc func forwardStatusBarTap(_ action: UIAction) -> Bool {
        guard let session = foreground, session.surface.window != nil, session.process.isAppRunning else { return false }
        session.process.handleStatusBarTap(action)
        return true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        true
    }

    func appSceneVCDidRequestLauncher(_ process: AppSceneViewController!) {
        if foreground?.process === process { returnToLauncher() }
    }

    func appSceneVC(_ process: AppSceneViewController!, didInitializeWithError error: Error!) {
        guard let session = sessions[process.dataUUID], session.process === process else { return }
        if let error {
            session.completeLaunch(.failure(error))
        } else {
            session.completeLaunch(.success(Int(process.pid)))
        }
    }

    func appSceneVCDidAttachPresenter(_ process: AppSceneViewController!) {
        guard let session = sessions[process.dataUUID], session.process === process, session.state != .closing else { return }
        session.state = .background
        updateMenuItems()
        if requested === session {
            // The launcher can leave the foreground while a process starts.
            // Keep the attached session available for its next shortcut.
            try? show(session)
        }
        for url in session.pendingURLs { process.openURLScheme(url) }
        session.pendingURLs.removeAll()
    }

    func appSceneVCAppDidExit(_ process: AppSceneViewController!) {
        guard let session = sessions[process.dataUUID], session.process === process else { return }
        sessions.removeValue(forKey: session.id)
        updateMenuItems()
        if requested === session { requested = nil }
        if foreground === session {
            foreground = nil
            restoreLauncherOrientation(in: session.surface.window)
        }
        process.willMove(toParent: nil)
        process.view.removeFromSuperview()
        process.removeFromParent()
        session.surface.removeFromSuperview()
        session.completeLaunch(.failure("LiveProcess exited before launch completed."))
    }
}


@available(iOS 16.0, *)
private struct GuestSessionMenu: View {
    @ObservedObject var manager: GuestSessionManager
    @Environment(\.dismiss) private var dismiss
    @State private var openError: String?
    @State private var showOpenError = false

    var body: some View {
        NavigationStack {
            List(manager.menuItems) { item in
                HStack {
                    if item.isClosing {
                        Text(item.name)
                        Spacer()
                        ProgressView()
                    } else {
                        Button {
                            do {
                                if try manager.openSession(item.id) { dismiss() }
                            } catch {
                                openError = error.localizedDescription
                                showOpenError = true
                            }
                        } label: {
                            Text(item.name)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Button(role: .destructive) {
                            manager.closeSession(item.id)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .imageScale(.large)
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(Text("lc.common.close".loc))
                        .accessibilityHint(Text(item.name))
                    }
                }
            }
            .overlay {
                if manager.menuItems.isEmpty {
                    Text("lc.sessionMenu.empty".loc)
                        .foregroundStyle(.secondary)
                }
            }
            .alert("lc.common.error".loc, isPresented: $showOpenError) {
                Button("lc.common.ok".loc, role: .cancel) {}
            } message: {
                Text(openError ?? "")
            }
            .navigationTitle("lc.sessionMenu.title".loc)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("lc.common.done".loc) { dismiss() }
                }
            }
        }
    }
}
