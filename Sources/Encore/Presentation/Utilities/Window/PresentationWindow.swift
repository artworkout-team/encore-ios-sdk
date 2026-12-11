// Presentation/Utils/Window/PresentationWindow.swift
//
// UIWindow utilities for presentation management.
// Encapsulates UIKit bridging for SwiftUI overlay presentation.
//

import UIKit
import SwiftUI

/// Manages presentation windows and view controller discovery.
///
/// This is the SDK's UIKit escape hatch for "present above everything" semantics.
/// SwiftUI views are hosted in a custom `UIWindow` at the highest window level.
///
/// Thread Safety: All operations are `@MainActor` isolated.
internal extension OfferContext.AppearanceMode {
    /// `.unspecified` for `auto` so the sheet inherits the HOST app rather than
    /// the device — a light-only publisher should not get a dark sheet.
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .light: return .light
        case .dark:  return .dark
        case .auto:  return .unspecified
        }
    }
}

@MainActor
private final class PresentationHostingController<Content: View>: UIHostingController<Content> {
    private let orientationMask: UIInterfaceOrientationMask
    private let preferredOrientation: UIInterfaceOrientation
    private let allowsAutorotation: Bool
    
    init(
        rootView: Content,
        orientationMask: UIInterfaceOrientationMask,
        preferredOrientation: UIInterfaceOrientation,
        allowsAutorotation: Bool
    ) {
        self.orientationMask = orientationMask
        self.preferredOrientation = preferredOrientation
        self.allowsAutorotation = allowsAutorotation
        super.init(rootView: rootView)
    }

    @available(*, unavailable)
    dynamic required init?(coder _: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        orientationMask
    }

    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        preferredOrientation
    }

    override var shouldAutorotate: Bool {
        allowsAutorotation
    }
}

@MainActor
internal enum PresentationWindow {
    // MARK: - Window State
    
    /// The custom window used for presenting offer sheets.
    private(set) static var window: UIWindow?
    
    /// The hosting controller for the presented SwiftUI view.
    private static var hostingController: UIViewController?
    
    /// The host window restored after the Encore overlay closes. Weak so the
    /// SDK never extends the host window's lifetime.
    private weak static var previousKeyWindow: UIWindow?

    /// Called when the window is dismissed (cleanup, swipe-away, etc.)
    private static var onDismissHandler: (() -> Void)?
    
    /// Whether an offer sheet is currently presented.
    static var isPresented: Bool { window != nil }
    
    // MARK: - Present SwiftUI View
    
    /// Presents a SwiftUI view in a transparent overlay `UIWindow` above all other content.
    /// Returns the created window on success, nil when no window scene is available.
    /// `overrideUserInterfaceStyle` forces the sheet's appearance; `.unspecified` (the
    /// default) inherits the host app, which is what `auto` means.
    /// `onDismiss` fires when the window is cleaned up (dismissal, system removal, etc).
    @discardableResult
    static func present<Content: View>(
        _ rootView: Content,
        presentationStyle: SDUIPresentationStyle,
        overrideUserInterfaceStyle: UIUserInterfaceStyle = .unspecified,
        _ onDismiss: (() -> Void)? = nil
    ) -> UIWindow? {
        // A presented trigger look gives way to the sheet.
        containerYieldsToSheet()
        // Auto-clean stale window instead of bailing — prevents stuck states
        if window != nil {
            Logger.warn(.presentation, "Stale window detected — cleaning up")
            analyticsClient?.track(SDKErrorEvent(
                error: .domain("Stale presentation window detected"),
                context: .presentOfferInitialization
            ))
            cleanup()
        }
        
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene else {
            Logger.error(.integration(.notConfigured), context: .presentOfferInitialization)
            return nil
        }
        
        // Store dismiss handler
        onDismissHandler = onDismiss
        
        // Read before the overlay exists, so it is the host's window and not ours or another SDK's.
        let appWindows = windowScene.windows.filter { $0.windowLevel == .normal }
        let hostWindow = appWindows.first(where: \.isKeyWindow) ?? appWindows.first

        // Create overlay window
        let newWindow = UIWindow(windowScene: windowScene)
        // Set on the WINDOW, not via `.preferredColorScheme`: the SDUI palette
        // is dynamic UIColors, which resolve against the UIKit trait collection
        // and ignore the SwiftUI environment — so an explicit `appearance_mode`
        // had no effect inside a host that pins its own style.
        newWindow.overrideUserInterfaceStyle = overrideUserInterfaceStyle
        newWindow.frame = windowScene.coordinateSpace.bounds
        newWindow.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1000)
        newWindow.backgroundColor = .clear

        let sourceWindow = hostWindow
        let sourceRootViewController = sourceWindow?.rootViewController
        let orientationMask = supportedInterfaceOrientationsFromInfoPlist()
            ?? UIApplication.shared.delegate?.application?(
                UIApplication.shared,
                supportedInterfaceOrientationsFor: sourceWindow
            )
            ?? sourceRootViewController?.supportedInterfaceOrientations
            ?? .all
        let preferredOrientation = windowScene.interfaceOrientation
        
        // Create hosting controller
        let hosting = PresentationHostingController(
            rootView: rootView,
            orientationMask: orientationMask,
            preferredOrientation: preferredOrientation,
            allowsAutorotation: sourceRootViewController?.shouldAutorotate ?? true
        )
        hosting.modalPresentationStyle = .overFullScreen
        hosting.modalTransitionStyle = .coverVertical
        hosting.view.backgroundColor = .clear

        // Sheets use SwiftUI's own presentation from a root-hosted container.
        // Full-screen content is rendered directly by OfferSheetContainer and
        // presented once through UIKit's cover-vertical modal transition.
        let hostsDirectlyAtRoot = presentationStyle == .sheet

        if hostsDirectlyAtRoot {
            newWindow.rootViewController = hosting
        } else {
            let presentingController = UIViewController()
            presentingController.view.backgroundColor = .clear
            newWindow.rootViewController = presentingController
        }

        previousKeyWindow = sourceWindow
        
        // Store references
        window = newWindow
        hostingController = hosting
        
        newWindow.makeKeyAndVisible()

        if !hostsDirectlyAtRoot {
            newWindow.rootViewController?.present(hosting, animated: true)
        }
        return newWindow
    }

    private static func supportedInterfaceOrientationsFromInfoPlist() -> UIInterfaceOrientationMask? {
        let idiomSuffix = UIDevice.current.userInterfaceIdiom == .pad ? "~ipad" : "~iphone"
        let info = Bundle.main.infoDictionary
        let orientationNames = info?["UISupportedInterfaceOrientations\(idiomSuffix)"] as? [String]
            ?? info?["UISupportedInterfaceOrientations"] as? [String]
        guard let orientationNames, !orientationNames.isEmpty else { return nil }

        return orientationNames.reduce(into: UIInterfaceOrientationMask(rawValue: 0)) { mask, orientationName in
            switch orientationName {
            case "UIInterfaceOrientationPortrait": mask.insert(.portrait)
            case "UIInterfaceOrientationPortraitUpsideDown": mask.insert(.portraitUpsideDown)
            case "UIInterfaceOrientationLandscapeLeft": mask.insert(.landscapeLeft)
            case "UIInterfaceOrientationLandscapeRight": mask.insert(.landscapeRight)
            default: break
            }
        }
    }
    
    // MARK: - Cleanup

    /// Dismisses the presented hosting controller before removing its window.
    /// Root-hosted sheets have already animated out through SwiftUI, so they
    /// fall through to immediate teardown even when `animated` is true.
    static func cleanup(animated: Bool = false, completion: (() -> Void)? = nil) {
        let handler = onDismissHandler
        let keyWindowToRestore = previousKeyWindow
        let hostingControllerToDismiss = hostingController
        let windowToRemove = window
        onDismissHandler = nil
        
        let finish = {
            if hostingController === hostingControllerToDismiss {
                hostingController = nil
            }
            if window === windowToRemove {
                windowToRemove?.resignKey()
                windowToRemove?.isHidden = true
                windowToRemove?.rootViewController = nil
                window = nil
                previousKeyWindow = nil
                keyWindowToRestore?.makeKey()
            }

            // Fire callbacks after clearing state to prevent re-entrancy.
            handler?()
            completion?()
        }

        guard animated,
              let hostingControllerToDismiss,
              hostingControllerToDismiss.presentingViewController != nil
        else {
            hostingControllerToDismiss?.dismiss(animated: false)
            finish()
            return
        }

        hostingControllerToDismiss.dismiss(animated: true, completion: finish)
    }
    
    // MARK: - Presented trigger looks

    /// The window holding a presented trigger look's container (vocab §2.11), apart from the sheet's.
    private(set) static var containerWindow: UIWindow?
    private static var containerRemoved: (@MainActor () -> Void)?

    /// Whether a presented trigger look is on screen.
    static var isContainerPresented: Bool { containerWindow != nil }

    /// Shows a presented trigger look over everything, as the sheet is shown. False with no window
    /// scene or while a sheet is up (it never covers one). A sheet presenting later removes it.
    static func presentContainer(_ container: TriggerContainer) -> Bool {
        guard window == nil else { return false }
        removeContainer(notify: false)
        guard let windowScene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.first as? UIWindowScene else { return false }
        let appWindows = windowScene.windows.filter { $0.windowLevel == .normal }
        let overlay = UIWindow(windowScene: windowScene)
        let hostWindow = appWindows.first(where: \.isKeyWindow) ?? appWindows.first
        // The app's own style (a light-only app on a dark device), as an inline look inherits it.
        overlay.overrideUserInterfaceStyle = hostWindow?.overrideUserInterfaceStyle ?? .unspecified
        overlay.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1000)
        overlay.backgroundColor = .clear
        let hosting = HostOrientationHostingController(rootView: container.view)
        hosting.hostWindow = hostWindow
        hosting.view.backgroundColor = .clear
        // VoiceOver reads only the container while it is up.
        hosting.view.accessibilityViewIsModal = true
        overlay.rootViewController = hosting
        overlay.isHidden = false
        containerWindow = overlay
        containerRemoved = container.onRemoved
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        return true
    }

    /// Takes the container down at once, without telling its host (the host closed it).
    static func closeContainer() {
        removeContainer(notify: false)
    }

    /// An Encore sheet is about to show, in this window or over the app's own controller: the
    /// container goes, and its host falls back to its slot.
    static func containerYieldsToSheet() {
        removeContainer(notify: true)
    }

    private static func removeContainer(notify: Bool) {
        guard let overlay = containerWindow else { return }
        let removed = containerRemoved
        overlay.isHidden = true
        overlay.rootViewController = nil
        containerWindow = nil
        containerRemoved = nil
        // VoiceOver's focus was inside it: move it back to the app.
        UIAccessibility.post(notification: .screenChanged, argument: nil)
        if notify { removed?() }
    }

    #if DEBUG
    /// Test-only: set the dismiss handler without presenting a window.
    static func _setDismissHandler(_ handler: (() -> Void)?) {
        onDismissHandler = handler
    }
    #endif

    // MARK: - Orientation

    /// The orientations the sheet allows: the host's, as UIKit reads them, so a game that fixes its orientation
    /// in code keeps it. Nil with no host, or no overlap with the app's own orientations, so the system default applies.
    static func sheetOrientations(host: UIViewController?, app: UIInterfaceOrientationMask) -> UIInterfaceOrientationMask? {
        guard var controller = host else { return nil }
        // UIKit asks the root and full-screen presentations only, never a container's child.
        while let presented = controller.presentedViewController,
              [.fullScreen, .overFullScreen].contains(presented.modalPresentationStyle) {
            controller = presented
        }
        let mask = controller.supportedInterfaceOrientations.intersection(app)
        return mask.isEmpty ? nil : mask
    }

    // MARK: - View Controller Discovery
    
    /// Finds the top-most presented view controller in the app's window hierarchy.
    static func topViewController() -> UIViewController? {
        guard let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let window = windowScene.windows.first,
              let rootViewController = window.rootViewController else {
            return nil
        }
        return topViewController(from: rootViewController)
    }
    
    /// Recursively traverses view controller hierarchy to find the top-most controller.
    static func topViewController(from viewController: UIViewController) -> UIViewController {
        if let presentedViewController = viewController.presentedViewController {
            return topViewController(from: presentedViewController)
        }
        if let navigationController = viewController as? UINavigationController,
           let top = navigationController.topViewController {
            return topViewController(from: top)
        }
        if let tabBarController = viewController as? UITabBarController,
           let selected = tabBarController.selectedViewController {
            return topViewController(from: selected)
        }
        return viewController
    }
}

/// The overlay is the top window, so iOS takes the scene's orientation from it; it answers with the host's rules.
@MainActor
final class HostOrientationHostingController<Content: View>: UIHostingController<Content> {
    weak var hostWindow: UIWindow?
    /// The app's own orientations for a window; a seam so tests run without an app scene.
    var appOrientations: (UIWindow?) -> UIInterfaceOrientationMask = { UIApplication.shared.supportedInterfaceOrientations(for: $0) }

    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        PresentationWindow.sheetOrientations(host: hostWindow?.rootViewController, app: appOrientations(hostWindow))
            ?? super.supportedInterfaceOrientations
    }
}
