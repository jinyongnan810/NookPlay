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
/// RealityKit environment. In 180° SBS mode, this view renders an inward-facing
/// dome driven by `StereoVideoRenderer`.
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
    /// Whether the floating VR control bar is currently shown inside the dome.
    @State private var areControlsVisible = true
    /// Tracks whether the user is actively dragging the VR playback scrubber.
    @State private var isScrubbing = false
    /// Temporary scrubber value displayed while the user drags the playback bar.
    @State private var scrubbedTime: Double = 0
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
        .gesture(
            SpatialTapGesture()
                .targetedToEntity(stereoDomeEntity)
                .onEnded { _ in
                    guard appModel.activePlayerViewModel?.projectionMode.isStereoImmersive == true else {
                        return
                    }

                    withAnimation(.easeInOut(duration: 0.2)) {
                        areControlsVisible.toggle()
                    }
                }
        )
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
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.visible)
    }

    // MARK: Subviews

    /// Floating playback and projection controls displayed inside the stereo dome.
    @ViewBuilder
    private var stereoControlsBar: some View {
        if let playerViewModel = appModel.activePlayerViewModel,
           playerViewModel.projectionMode.isStereoImmersive,
           areControlsVisible
        {
            VStack(spacing: 12) {
                if let stereoErrorMessage {
                    Text(stereoErrorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }

                // Playback scrubber row with elapsed and total timestamps.
                HStack(spacing: 12) {
                    Text(Self.formatTimestamp(displayedTime(for: playerViewModel)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, alignment: .trailing)

                    Slider(
                        value: Binding(
                            get: {
                                displayedTime(for: playerViewModel)
                            },
                            set: { newValue in
                                scrubbedTime = newValue
                            }
                        ),
                        in: 0 ... max(playerViewModel.duration, 1),
                        onEditingChanged: { editing in
                            if editing {
                                scrubbedTime = playerViewModel.currentTime
                                isScrubbing = true
                            } else {
                                let targetTime = scrubbedTime
                                isScrubbing = false
                                playerViewModel.seek(to: targetTime)
                            }
                        }
                    )
                    .disabled(playerViewModel.duration <= 0)

                    Text(playerViewModel.duration > 0 ? Self.formatTimestamp(playerViewModel.duration) : "--:--")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, alignment: .leading)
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
            .frame(minWidth: 460)
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            .glassBackgroundEffect()
        }
    }

    // MARK: Helpers

    /// Returns the scrubber value while dragging, otherwise the player's current timestamp.
    private func displayedTime(for playerViewModel: PlayerViewModel) -> Double {
        let upperBound = max(playerViewModel.duration, 1)
        let rawTime = isScrubbing ? scrubbedTime : playerViewModel.currentTime
        return min(max(rawTime, 0), upperBound)
    }

    /// Formats a playback timestamp in seconds as `m:ss` or `h:mm:ss`.
    private static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else {
            return "0:00"
        }

        let totalSeconds = Int(seconds.rounded(.down))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let remainingSeconds = totalSeconds % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remainingSeconds)
        }

        return String(format: "%d:%02d", minutes, remainingSeconds)
    }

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
        attachments.entity(for: Self.controlsAttachmentID)?.isEnabled = isStereo && areControlsVisible
    }

    /// Builds the spherical mesh and binds `StereoVideoRenderer` when entering a stereo mode.
    private func configureStereoDomeIfNeeded(for mode: StereoProjectionMode) async {
        guard mode.isStereoImmersive else {
            stereoRenderer.detach()
            stereoDomeEntity.components.remove(CollisionComponent.self)
            stereoDomeEntity.components.remove(InputTargetComponent.self)
            activeDomeMode = nil
            stereoErrorMessage = nil
            return
        }

        // Step 1: Rebuild the 180° dome mesh and tap collision shape if not yet configured.
        if activeDomeMode != mode {
            do {
                let mesh = try StereoDomeMesh.makeMesh(for: mode)
                let existingMaterials = stereoDomeEntity.model?.materials ?? []
                stereoDomeEntity.model = ModelComponent(mesh: mesh, materials: existingMaterials)
                let collisionShape = try await ShapeResource.generateStaticMesh(from: mesh)
                stereoDomeEntity.components.set(CollisionComponent(shapes: [collisionShape]))
                stereoDomeEntity.components.set(InputTargetComponent())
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
