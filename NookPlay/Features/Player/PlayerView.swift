//
//  PlayerView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import AVKit
import SwiftUI

/// The fullscreen playback screen for a selected media item.
///
/// This view intentionally delegates actual transport controls to the system
/// player UI and only manages lifecycle, error handling, and immersive entry.
struct PlayerView: View {
    // MARK: Environment

    /// Shared app state used for immersive playback handoff.
    @Environment(AppModel.self) private var appModel
    /// Dismiss action for the fullscreen player presentation.
    @Environment(\.dismiss) private var dismiss
    /// System action used to open the app's immersive playback scene.
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    /// System action used to dismiss the app's immersive playback scene.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    /// System action used to hide the primary window while stereo VR is active.
    @Environment(\.dismissWindow) private var dismissWindow
    /// The scene phase for the current player presentation.
    @Environment(\.scenePhase) private var scenePhase
    /// The playback state and lifecycle coordinator for this screen.
    @State private var viewModel: PlayerViewModel

    // MARK: Initialization

    /// Creates a playback screen for an existing shared playback session.
    ///
    /// - Parameter viewModel: The shared playback view model to present.
    init(viewModel: PlayerViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    /// Creates a playback screen for a specific media source.
    ///
    /// - Parameter mediaSource: The media item that should be played.
    init(mediaSource: AnyPlayableMediaSource) {
        self.init(viewModel: PlayerViewModel(mediaSource: mediaSource))
    }

    // MARK: Body

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let errorMessage = viewModel.errorMessage {
                VStack(spacing: 24) {
                    ContentUnavailableView {
                        Label("Playback Error", systemImage: "exclamationmark.triangle.fill")
                    } description: {
                        Text(errorMessage)
                    }

                    // When playback preparation fails, the system player never presents its own
                    // fullscreen chrome. Provide an explicit exit action here so the user is not
                    // trapped on the error screen with no route back to the main app UI.
                    Button("Back to Library") {
                        closePlayer()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .foregroundStyle(.white)
            } else if viewModel.projectionMode.isStereoImmersive {
                // Remove `SystemVideoPlayer` as soon as a stereo mode is selected so AVKit tears
                // down its flat player window before the immersive dome opens.
                VStack(spacing: 20) {
                    ContentUnavailableView {
                        Label("\(viewModel.projectionMode.title) Active", systemImage: "view.3d")
                    } description: {
                        Text("Look around inside the immersive dome to view the stereoscopic video.")
                    } actions: {
                        HStack(spacing: 12) {
                            Button(viewModel.isPlaying ? "Pause" : "Play", systemImage: viewModel.isPlaying ? "pause.fill" : "play.fill") {
                                viewModel.togglePlayback()
                            }
                            .buttonStyle(.borderedProminent)

                            Button("Exit VR", systemImage: "xmark") {
                                Task {
                                    await exitStereoImmersiveMode()
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }
                }
                .foregroundStyle(.white)
            } else {
                SystemVideoPlayer(
                    player: viewModel.player,
                    videoGravity: .resizeAspect,
                    appModel: appModel,
                    showsSeatControls: appModel.isImmersiveSpacePresented && viewModel.projectionMode == .flat2D,
                    onWillEndFullScreenPresentation: closePlayer
                )
                .ignoresSafeArea()
            }
        }
        .immersiveEnvironmentPicker {
            Button(
                appModel.isImmersiveSpacePresented && viewModel.projectionMode == .flat2D
                    ? "Close Environment"
                    : "Nook",
                systemImage: "vision.pro"
            ) {
                Task {
                    await toggleFlatImmersiveEnvironment()
                }
            }

            Button("180° SBS", systemImage: "view.3d") {
                Task {
                    await enterStereoImmersiveMode(.sideBySide180)
                }
            }
        }
        .task {
            await viewModel.prepare()
            if viewModel.projectionMode.isStereoImmersive, !appModel.isImmersiveSpacePresented {
                await enterStereoImmersiveMode(viewModel.projectionMode)
            }
        }
        .onDisappear {
            // Keep playback alive when the window is closed or hidden to view the stereo dome unobstructed.
            guard !appModel.isStereoWindowDismissed, !viewModel.projectionMode.isStereoImmersive else {
                return
            }

            viewModel.handleDisappear()
            appModel.endPlayback(for: viewModel)
            if appModel.isImmersiveSpacePresented {
                Task {
                    await dismissImmersiveSpace()
                }
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            viewModel.handleScenePhaseChange(newPhase)
        }
    }

    // MARK: Helpers

    /// Toggles the 2D theater environment inside the app's player immersive space.
    private func toggleFlatImmersiveEnvironment() async {
        if appModel.isImmersiveSpacePresented, viewModel.projectionMode == .flat2D {
            await dismissImmersiveSpace()
            return
        }

        if appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        appModel.playerImmersionStyle = .full
        viewModel.setProjectionMode(.flat2D)
        if !appModel.isImmersiveSpacePresented {
            _ = await openImmersiveSpace(id: AppModel.playerImmersiveSpaceID)
        }
    }

    /// Switches playback into the RealityKit stereo dome for the requested SBS projection.
    ///
    /// - Parameter mode: The target stereoscopic projection (`sideBySide180`).
    private func enterStereoImmersiveMode(_ mode: StereoProjectionMode) async {
        // Step 1: Close any website immersive space before opening the player space.
        if appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        // Step 2: Use mixed immersion so real-life surroundings remain visible behind the 180° dome,
        // and switch projection mode first so SwiftUI dismantles `AVPlayerViewController` before opening.
        appModel.playerImmersionStyle = .mixed
        let wasAlreadyStereo = viewModel.projectionMode.isStereoImmersive
        viewModel.setProjectionMode(mode)

        if !wasAlreadyStereo {
            try? await Task.sleep(for: .milliseconds(250))
        }

        // Step 3: Ensure playback continues and open the immersive dome if not already open.
        viewModel.player.play()
        var isSpaceReady = appModel.isImmersiveSpacePresented
        if !isSpaceReady {
            let result = await openImmersiveSpace(id: AppModel.playerImmersiveSpaceID)
            isSpaceReady = result == .opened
        }

        // Step 4: Hide the player window automatically once the stereo dome is open so it
        // does not block the user's view.
        if isSpaceReady {
            appModel.markStereoWindowDismissed()
            dismissWindow(id: AppModel.mainWindowID)
        }
    }

    /// Exits stereo dome mode and returns playback to the flat system player.
    private func exitStereoImmersiveMode() async {
        viewModel.setProjectionMode(.flat2D)
        if appModel.isImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }
    }

    /// Stops playback, clears shared session state, and closes the player cover.
    private func closePlayer() {
        viewModel.setProjectionMode(.flat2D)
        viewModel.handleDisappear()
        appModel.endPlayback(for: viewModel)
        dismiss()
    }
}

#Preview {
    NavigationStack {
        PlayerView(mediaSource: DemoMediaSource.bigBuckBunny)
    }
    .environment(AppModel())
}
