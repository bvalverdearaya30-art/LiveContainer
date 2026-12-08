import UIKit

@available(iOS 16.0, *)
@MainActor
@objc final class GuestSessionManager: NSObject, AppSceneViewControllerDelegate, UIGestureRecognizerDelegate {
    @objc static let shared = GuestSessionManager()

    private enum State {
        case starting, background, foreground
    }

    private final class Session {
        let id: String
        let process: AppSceneViewController
        let surface: UIView
        var state = State.starting
        var pendingURLs: [String] = []
        var onPID: CheckedContinuation<Int, Error>?

        init(id: String, process: AppSceneViewController, surface: UIView, onPID: CheckedContinuation<Int, Error>) {
            self.id = id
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

    private var sessions: [String: Session] = [:]
    private var foreground: Session?
    private var requested: Session?

    var hasSessions: Bool {
        for session in Array(sessions.values) where session.process.pid > 0 && !session.process.isAppRunning {
            session.process.appTerminationCleanUp()
        }
        return !sessions.isEmpty
    }

    func resume(container: String, bundle: String, url: String?) throws -> Bool {
        guard let session = sessions[container] else { return false }
        guard session.process.bundleId == bundle else { throw "lc.container.inUse".loc }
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

    func launch(bundle: String, container: String, url: String?) async throws -> Int {
        guard sessions[container] == nil else { throw "lc.container.inUse".loc }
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
            gesture.numberOfTouchesRequired = 2
            gesture.cancelsTouchesInView = false
            gesture.delaysTouchesBegan = false
            gesture.delaysTouchesEnded = false
            gesture.delegate = self
            surface.addGestureRecognizer(gesture)

            let session = Session(id: container, process: process, surface: surface, onPID: continuation)
            attach(session, to: window, parent: parent)
            sessions[container] = session
            requested = session
            process.start(launchURL: url)

            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self, weak session] in
                guard let self, let session, self.sessions[session.id] === session, session.state == .starting else { return }
                session.completeLaunch(.failure("LiveProcess did not attach its scene."))
                session.process.terminate()
                session.process.appTerminationCleanUp()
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
        if foreground === session { return }
        if let previous = foreground {
            previous.state = .background
            previous.surface.isHidden = true
            previous.process.setSessionForeground(false)
        }
        session.surface.superview?.bringSubviewToFront(session.surface)
        session.surface.isHidden = false
        session.state = .foreground
        foreground = session
        session.process.setSessionForeground(true)
    }

    @objc private func returnToLauncher() {
        guard let session = foreground else { return }
        requested = nil
        foreground = nil
        session.state = .background
        session.surface.isHidden = true
        session.process.setSessionForeground(false)
        DataManager.shared.model.selectedTab = .apps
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
        guard let session = sessions[process.dataUUID], session.process === process else { return }
        session.state = .background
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
        if requested === session { requested = nil }
        if foreground === session { foreground = nil }
        process.willMove(toParent: nil)
        process.view.removeFromSuperview()
        process.removeFromParent()
        session.surface.removeFromSuperview()
        session.completeLaunch(.failure("LiveProcess exited before launch completed."))
    }
}
