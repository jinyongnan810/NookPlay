//
//  SystemVideoPlayer.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import AVFoundation
import AVKit
import SwiftUI

/// Optional custom info tab configuration hosted inside `AVPlayerViewController.customInfoViewControllers`.
struct PlayerInfoTab {
    /// Localized title displayed on the info-panel tab bar.
    let title: String
    /// Preferred content dimensions for the tab sheet.
    let preferredSize: CGSize
    /// SwiftUI content rendered inside the custom info tab.
    let content: AnyView
}

/// A SwiftUI wrapper around `AVPlayerViewController`.
///
/// This is the native system media player on visionOS, so using it preserves
/// expected controls, fullscreen behavior, and immersive affordances.
struct SystemVideoPlayer: UIViewControllerRepresentable {
    // MARK: Properties

    /// The player instance that the system player view controller should present.
    let player: AVPlayer
    /// The gravity used to display video content inside the player view controller.
    let videoGravity: AVLayerVideoGravity
    /// Shared app state powering the custom theater position info tab.
    let appModel: AppModel
    /// Whether the theater position info tab should be shown inside the system panel.
    let showsSeatControls: Bool
    /// Optional non-interactive SwiftUI overlay hosted inside `AVPlayerViewController.contentOverlayView`.
    let overlayContent: AnyView?
    /// Optional additional info tabs (e.g., MKV audio/disc selectors) shown alongside `"Position"`.
    let extraInfoTabs: [PlayerInfoTab]
    /// Called when the system player is about to end fullscreen presentation.
    let onWillEndFullScreenPresentation: (() -> Void)?

    /// Creates a system player wrapper with an optional `contentOverlayView` (defaults to `nil`).
    init(
        player: AVPlayer,
        videoGravity: AVLayerVideoGravity,
        appModel: AppModel,
        showsSeatControls: Bool,
        overlayContent: AnyView? = nil,
        extraInfoTabs: [PlayerInfoTab] = [],
        onWillEndFullScreenPresentation: (() -> Void)? = nil
    ) {
        self.player = player
        self.videoGravity = videoGravity
        self.appModel = appModel
        self.showsSeatControls = showsSeatControls
        self.overlayContent = overlayContent
        self.extraInfoTabs = extraInfoTabs
        self.onWillEndFullScreenPresentation = onWillEndFullScreenPresentation
    }

    // MARK: UIViewControllerRepresentable

    /// Creates the delegate and retained info-panel coordinator.
    func makeCoordinator() -> Coordinator {
        Coordinator(
            appModel: appModel,
            onWillEndFullScreenPresentation: onWillEndFullScreenPresentation
        )
    }

    /// Creates the underlying `AVPlayerViewController`.
    ///
    /// - Parameter context: The representable context from SwiftUI.
    /// - Returns: A configured system player view controller.
    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = videoGravity
        controller.view.backgroundColor = .black
        controller.updatesNowPlayingInfoCenter = true
        controller.delegate = context.coordinator
        context.coordinator.updateCustomInfoViewControllers(
            on: controller,
            showsSeatControls: showsSeatControls,
            extraInfoTabs: extraInfoTabs
        )
        context.coordinator.updateOverlayContent(overlayContent, on: controller)
        return controller
    }

    /// Updates the underlying system player view controller when SwiftUI state changes.
    ///
    /// - Parameters:
    ///   - controller: The existing player player controller instance.
    ///   - context: The representable context from SwiftUI.
    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player {
            controller.player = player
        }

        if controller.videoGravity != videoGravity {
            controller.videoGravity = videoGravity
        }

        context.coordinator.updateCustomInfoViewControllers(
            on: controller,
            showsSeatControls: showsSeatControls,
            extraInfoTabs: extraInfoTabs
        )
        context.coordinator.updateOverlayContent(overlayContent, on: controller)
    }

    /// Detaches the player when `AVPlayerViewController` leaves the hierarchy so AVKit
    /// releases its video surface before a stereo immersive dome takes over.
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.removeOverlayContent(from: controller)
        controller.customInfoViewControllers = []
        controller.delegate = nil
        controller.player = nil
    }
}

extension SystemVideoPlayer {
    /// Coordinates delegate callbacks and retains custom info-panel controllers for `AVPlayerViewController`.
    @MainActor
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        /// Preferred dimensions for the custom seat-position tab inside the system panel.
        private static let seatControlsPreferredSize = CGSize(width: 480, height: 180)
        /// Callback invoked when the player exits fullscreen presentation.
        private let onWillEndFullScreenPresentation: (() -> Void)?
        /// Shared app state bound to the hosted seat-controls view.
        private let appModel: AppModel
        /// Lazily created hosting controller reused across SwiftUI updates.
        private var seatControlsController: UIHostingController<TheaterSeatControlsView>?
        /// Retained hosting controllers keyed by tab title for optional extra info tabs.
        private var extraInfoHostingControllers: [String: UIHostingController<AnyView>] = [:]
        /// Retained hosting controller mounted inside `AVPlayerViewController.contentOverlayView`.
        private var overlayHostingController: UIHostingController<AnyView>?

        /// Creates a coordinator bound to `appModel` and the fullscreen exit callback.
        init(
            appModel: AppModel,
            onWillEndFullScreenPresentation: (() -> Void)?
        ) {
            self.appModel = appModel
            self.onWillEndFullScreenPresentation = onWillEndFullScreenPresentation
        }

        /// Adds or removes custom info tabs without replacing existing controllers on unrelated updates.
        ///
        /// - Parameters:
        ///   - controller: The active `AVPlayerViewController`.
        ///   - showsSeatControls: Whether the flat custom environment is currently presented.
        ///   - extraInfoTabs: Optional extra tabs such as Audio and Disc selectors.
        func updateCustomInfoViewControllers(
            on controller: AVPlayerViewController,
            showsSeatControls: Bool,
            extraInfoTabs: [PlayerInfoTab]
        ) {
            var desired: [UIViewController] = []

            if showsSeatControls {
                desired.append(seatControlsHostingController())
            }

            let activeTitles = Set(extraInfoTabs.map(\.title))
            extraInfoHostingControllers = extraInfoHostingControllers.filter { activeTitles.contains($0.key) }

            for tab in extraInfoTabs {
                desired.append(extraInfoController(for: tab))
            }

            let isUnchanged = controller.customInfoViewControllers.count == desired.count
                && zip(controller.customInfoViewControllers, desired).allSatisfy { $0 === $1 }
            if !isUnchanged {
                controller.customInfoViewControllers = desired
            }
        }

        /// Returns or updates the retained hosting controller for an optional extra info tab.
        private func extraInfoController(for tab: PlayerInfoTab) -> UIHostingController<AnyView> {
            if let existing = extraInfoHostingControllers[tab.title] {
                existing.rootView = tab.content
                existing.title = tab.title
                existing.preferredContentSize = tab.preferredSize
                return existing
            }

            let hostingController = UIHostingController(rootView: tab.content)
            hostingController.title = tab.title
            hostingController.preferredContentSize = tab.preferredSize
            hostingController.view.backgroundColor = .clear
            extraInfoHostingControllers[tab.title] = hostingController
            return hostingController
        }

        /// Installs, updates, or removes the optional non-interactive overlay inside `contentOverlayView`.
        func updateOverlayContent(_ overlayContent: AnyView?, on controller: AVPlayerViewController) {
            guard let overlayContent, let contentOverlayView = controller.contentOverlayView else {
                removeOverlayContent(from: controller)
                return
            }

            if let overlayHostingController {
                overlayHostingController.rootView = overlayContent
                if overlayHostingController.view.superview !== contentOverlayView {
                    attachOverlayView(overlayHostingController.view, to: contentOverlayView)
                }
                return
            }

            let hostingController = UIHostingController(rootView: overlayContent)
            hostingController.view.backgroundColor = .clear
            hostingController.view.isUserInteractionEnabled = false
            hostingController.view.translatesAutoresizingMaskIntoConstraints = false
            overlayHostingController = hostingController
            attachOverlayView(hostingController.view, to: contentOverlayView)
        }

        /// Removes any hosted overlay view from `contentOverlayView`.
        func removeOverlayContent(from _: AVPlayerViewController) {
            overlayHostingController?.view.removeFromSuperview()
            overlayHostingController = nil
        }

        /// Pins an overlay subview edge-to-edge inside `AVPlayerViewController.contentOverlayView`.
        private func attachOverlayView(_ overlayView: UIView, to container: UIView) {
            container.addSubview(overlayView)
            NSLayoutConstraint.activate([
                overlayView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                overlayView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                overlayView.topAnchor.constraint(equalTo: container.topAnchor),
                overlayView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        }

        /// Returns the retained hosting controller wrapping `TheaterSeatControlsView`.
        private func seatControlsHostingController() -> UIHostingController<TheaterSeatControlsView> {
            if let seatControlsController {
                return seatControlsController
            }

            let hostingController = UIHostingController(
                rootView: TheaterSeatControlsView(appModel: appModel)
            )
            hostingController.title = "Position"
            hostingController.preferredContentSize = Self.seatControlsPreferredSize
            hostingController.view.backgroundColor = .clear
            seatControlsController = hostingController
            return hostingController
        }

        /// Notifies the owner once the fullscreen dismissal transition finishes without cancellation.
        func playerViewController(
            _: AVPlayerViewController,
            willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator
        ) {
            coordinator.animate(alongsideTransition: nil) { [onWillEndFullScreenPresentation] context in
                guard !context.isCancelled else {
                    return
                }

                onWillEndFullScreenPresentation?()
            }
        }
    }
}
