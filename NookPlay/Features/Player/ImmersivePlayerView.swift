//
//  ImmersivePlayerView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import RealityKit
import RealityKitContent
import SwiftUI

/// The content shown inside the app's immersive playback scene.
///
/// In flat 2D mode, the system docks the full-screen AVKit player into the
/// RealityKit environment. In stereoscopic SBS modes, this view renders an
/// inward-facing 180° or 360° dome driven by `StereoVideoRenderer`.
struct ImmersivePlayerView: View {
    // MARK: Constants

    /// Root node name for the docked 2D theater environment.
    private static let environmentRootName = "dark-environment"
    /// Vertical offset placing the stereo dome origin near seated eye height.
    private static let stereoDomeHeightMeters: Float = 1.4
    /// Attachment identifier for floating VR playback controls.
    private static let controlsAttachmentID = "stereo-controls"

    // MARK: Environment

    /// Shared app state exposing the active playback session.
    @Environment(AppModel.self) private var appModel
    /// System action used to close the immersive space.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    /// System action used to restore the primary window when exiting VR mode.
    @Environment(\.openWindow) private var openWindow
    /// Current scene lifecycle phase.
    @Environment(\.scenePhase) private var scenePhase

    // MARK: State

    /// Frame splitter updating left/right eye textures for stereo SBS playback.
    @State private var stereoRenderer = StereoVideoRenderer()
    /// RealityKit root entity holding the docked 2D environment.
    @State private var environmentRoot = Entity()
    /// RealityKit dome entity displaying stereoscopic SBS video.
    @State private var stereoDomeEntity = ModelEntity()
    /// RealityKit frame-loop subscription driving texture updates.
    @State private var updateSubscription: EventSubscription?
    /// Last projection mode applied to the dome mesh.
    @State private var activeDomeMode: StereoProjectionMode?
    /// Whether the full floating VR control bar is expanded or collapsed to a small pill.
    @State private var areControlsVisible = true
    /// Optional error message shown if loading the stereo shader material fails.
    @State private var stereoErrorMessage: String?

    // MARK: Body

    var body: some View {
        RealityView { content, attachments in
            // Step 1: Load the existing 2D theater environment for flat docking mode.
            if let scene = try? await Entity(named: "Scene", in: realityKitContentBundle) {
                environmentRoot.addChild(scene)
            }
            content.add(environmentRoot)

            // Step 2: Prepare the stereo dome entity centered at seated eye height.
            stereoDomeEntity.position = [0, Self.stereoDomeHeightMeters, 0]
            stereoDomeEntity.isEnabled = false
            content.add(stereoDomeEntity)

            // Step 3: Place floating VR controls comfortably below the forward sightline.
            if let controls = attachments.entity(for: Self.controlsAttachmentID) {
                controls.position = [0, 0.92, -1.6]
                controls.transform.rotation = simd_quatf(angle: -.pi / 12, axis: [1, 0, 0])
                controls.isEnabled = false
                content.add(controls)
            }

            // Step 4: Subscribe to RealityKit's frame loop to update SBS video frames smoothly.
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { _ in
                guard appModel.activePlayerViewModel?.projectionMode.isStereoImmersive == true else {
                    return
                }

                stereoRenderer.updateFrame()
            }

            await configureScene(for: appModel.activePlayerViewModel?.projectionMode ?? .flat2D, attachments: attachments)
        } update: { _, attachments in
            let mode = appModel.activePlayerViewModel?.projectionMode ?? .flat2D
            updateVisibility(for: mode, attachments: attachments)
        } attachments: {
            Attachment(id: Self.controlsAttachmentID) {
                stereoControlsBar
            }
        }
        .onChange(of: appModel.activePlayerViewModel?.projectionMode ?? .flat2D) { _, newMode in
            Task {
                await configureStereoDomeIfNeeded(for: newMode)
            }
        }
        .onAppear {
            areControlsVisible = true
            appModel.setImmersiveSpacePresented(true)
        }
        .onDisappear {
            updateSubscription?.cancel()
            updateSubscription = nil
            stereoRenderer.detach()
            activeDomeMode = nil

            let shouldRestoreWindow = appModel.isStereoWindowDismissed
            appModel.activePlayerViewModel?.setProjectionMode(.flat2D)
            appModel.setImmersiveSpacePresented(false)

            // Always restore the primary app window when exiting VR (including Digital Crown exit)
            // so the user is never left with no visible UI.
            if shouldRestoreWindow {
                appModel.setMainWindowOpen(true)
                openWindow(id: AppModel.mainWindowID)
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            appModel.activePlayerViewModel?.handleScenePhaseChange(newPhase)
        }
        .persistentSystemOverlays(.hidden)
    }

    // MARK: Subviews

    /// Floating playback and projection controls displayed inside the stereo dome.
    @ViewBuilder
    private var stereoControlsBar: some View {
        if let playerViewModel = appModel.activePlayerViewModel, playerViewModel.projectionMode.isStereoImmersive {
            if areControlsVisible {
                VStack(spacing: 12) {
                    if let stereoErrorMessage {
                        Text(stereoErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }

                    HStack(spacing: 16) {
                        Button {
                            playerViewModel.skip(by: -10)
                        } label: {
                            Image(systemName: "gobackward.10")
                        }
                        .buttonStyle(.bordered)

                        Button {
                            playerViewModel.togglePlayback()
                        } label: {
                            Image(systemName: playerViewModel.isPlaying ? "pause.fill" : "play.fill")
                        }
                        .buttonStyle(.borderedProminent)

                        Button {
                            playerViewModel.skip(by: 10)
                        } label: {
                            Image(systemName: "goforward.10")
                        }
                        .buttonStyle(.bordered)

                        Divider()
                            .frame(height: 24)

                        Button("180° SBS") {
                            playerViewModel.setProjectionMode(.sideBySide180)
                        }
                        .buttonStyle(.bordered)
                        .tint(playerViewModel.projectionMode == .sideBySide180 ? .accentColor : nil)

                        Button("360° SBS") {
                            playerViewModel.setProjectionMode(.sideBySide360)
                        }
                        .buttonStyle(.bordered)
                        .tint(playerViewModel.projectionMode == .sideBySide360 ? .accentColor : nil)

                        Button("Hide", systemImage: "eye.slash") {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                areControlsVisible = false
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("Exit VR", systemImage: "rectangle.on.rectangle") {
                            exitStereoMode(for: playerViewModel, closeVideo: false)
                        }
                        .buttonStyle(.bordered)

                        Button("Done", systemImage: "xmark") {
                            exitStereoMode(for: playerViewModel, closeVideo: true)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .glassBackgroundEffect()
            } else {
                // Keep a tiny translucent toggle pill when collapsed so the user can always bring
                // the control bar back without leaving immersion.
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        areControlsVisible = true
                    }
                } label: {
                    Label("Controls", systemImage: "slider.horizontal.3")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .glassBackgroundEffect()
                .opacity(0.45)
            }
        }
    }

    // MARK: Helpers

    /// Exits the stereo dome and restores the primary window, optionally closing the active video.
    private func exitStereoMode(for playerViewModel: PlayerViewModel, closeVideo: Bool) {
        playerViewModel.setProjectionMode(.flat2D)
        if closeVideo {
            playerViewModel.handleDisappear()
            appModel.endPlayback(for: playerViewModel)
        }

        if !appModel.isMainWindowOpen {
            appModel.setMainWindowOpen(true)
            openWindow(id: AppModel.mainWindowID)
        }

        Task {
            await dismissImmersiveSpace()
        }
    }

    /// Synchronizes entity visibility and stereo dome resources for the given mode.
    private func configureScene(for mode: StereoProjectionMode, attachments: RealityViewAttachments) async {
        updateVisibility(for: mode, attachments: attachments)
        await configureStereoDomeIfNeeded(for: mode)
    }

    /// Toggles between the docked 2D theater scene and the stereo SBS dome.
    private func updateVisibility(for mode: StereoProjectionMode, attachments: RealityViewAttachments) {
        let isStereo = mode.isStereoImmersive
        environmentRoot.isEnabled = !isStereo
        stereoDomeEntity.isEnabled = isStereo
        attachments.entity(for: Self.controlsAttachmentID)?.isEnabled = isStereo
    }

    /// Builds the spherical mesh and binds `StereoVideoRenderer` when entering a stereo mode.
    private func configureStereoDomeIfNeeded(for mode: StereoProjectionMode) async {
        guard mode.isStereoImmersive else {
            stereoRenderer.detach()
            activeDomeMode = nil
            stereoErrorMessage = nil
            return
        }

        // Step 1: Rebuild the spherical dome mesh only when switching between 180° and 360°.
        if activeDomeMode != mode {
            do {
                let mesh = try StereoDomeMesh.makeMesh(for: mode)
                let existingMaterials = stereoDomeEntity.model?.materials ?? []
                stereoDomeEntity.model = ModelComponent(mesh: mesh, materials: existingMaterials)
                activeDomeMode = mode
                stereoErrorMessage = nil
            } catch {
                stereoErrorMessage = "Failed to build VR dome mesh."
                return
            }
        }

        // Step 2: Bind the active player and shader material to the dome entity.
        guard let player = appModel.activePlayerViewModel?.player else {
            return
        }

        do {
            try await stereoRenderer.attach(player: player, to: stereoDomeEntity)
            stereoErrorMessage = nil
        } catch {
            stereoErrorMessage = "Failed to load stereo video material."
            #if DEBUG
                print("=== STEREO VR ERROR === Failed to attach renderer:", error)
            #endif
        }
    }
}
