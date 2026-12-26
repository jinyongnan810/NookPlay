//
//  SystemVideoPlayer.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import AVFoundation
import AVKit
import SwiftUI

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
    /// Called when the system player is about to end fullscreen presentation.
    let onWillEndFullScreenPresentation: (() -> Void)?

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
            showsSeatControls: showsSeatControls
        )
        return controller
    }

    /// Updates the underlying system player view controller when SwiftUI state changes.
    ///
    /// - Parameters:
    ///   - controller: The existing player view controller instance.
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
            showsSeatControls: showsSeatControls
        )
    }

    /// Detaches the player when `AVPlayerViewController` leaves the hierarchy so AVKit
    /// releases its video surface before a stereo immersive dome takes over.
    static func dismantleUIViewController(_ controller: AVPlayerViewController, coordinator _: Coordinator) {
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

        /// Creates a coordinator bound to `appModel` and the fullscreen exit callback.
        init(
            appModel: AppModel,
            onWillEndFullScreenPresentation: (() -> Void)?
        ) {
            self.appModel = appModel
            self.onWillEndFullScreenPresentation = onWillEndFullScreenPresentation
        }

        /// Adds or removes the theater position tab without replacing it on unrelated updates.
        ///
        /// - Parameters:
        ///   - controller: The active `AVPlayerViewController`.
        ///   - showsSeatControls: Whether the flat custom environment is currently presented.
        func updateCustomInfoViewControllers(
            on controller: AVPlayerViewController,
            showsSeatControls: Bool
        ) {
            if showsSeatControls {
                let hostingController = seatControlsHostingController()
                let isAlreadyInstalled = controller.customInfoViewControllers.count == 1
                    && controller.customInfoViewControllers.first === hostingController
                if !isAlreadyInstalled {
                    controller.customInfoViewControllers = [hostingController]
                }
            } else if !controller.customInfoViewControllers.isEmpty {
                controller.customInfoViewControllers = []
            }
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
