//
//  MacStreamImmersiveView.swift
//  NookPlay
//

import RealityKit
import RealityKitContent
import SwiftUI

/// Projects a live Mac screen/app stream onto a docked resizable screen inside Void Space.
struct MacStreamImmersiveView: View {
    // MARK: Constants

    /// Attachment ID for floating glass controls positioned beneath the virtual display.
    private static let controlsAttachmentID = "mac-stream-controls"
    /// Default screen width in meters when placed 2.6 meters ahead of the viewer.
    private static let defaultScreenWidth: Float = 2.8
    /// Default screen height origin near comfortable seated eye level.
    private static let defaultScreenHeight: Float = 1.45
    /// Default forward distance placing the screen ahead of the user.
    private static let defaultScreenDistance: Float = 2.6
    /// Minimum pinch scale allowed when shrinking the virtual screen.
    private static let minScale: Float = 0.45
    /// Maximum pinch scale allowed when enlarging the virtual screen.
    private static let maxScale: Float = 2.4

    // MARK: Environment

    /// Shared app state exposing the active Mac stream session.
    @Environment(AppModel.self) private var appModel
    /// Dismisses the immersive space when returning to windowed viewing.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    // MARK: State

    /// RealityKit root holding the dark theater environment.
    @State private var environmentRoot = Entity()
    /// RealityKit plane displaying decoded Mac frames via `LowLevelTexture`.
    @State private var screenEntity = ModelEntity()
    /// Frame-loop subscription updating the GPU texture each display frame.
    @State private var updateSubscription: EventSubscription?
    /// Last aspect ratio used to generate the screen mesh.
    @State private var activeAspectRatio: Float = 16.0 / 9.0
    /// Committed horizontal angle offset around the viewer.
    @State private var screenYaw: Float = 0
    /// Committed vertical angle offset around the viewer.
    @State private var screenPitch: Float = 0
    /// Committed uniform scale applied to the virtual screen.
    @State private var screenScale: Float = 1.0
    /// Starting yaw captured when a drag gesture begins.
    @State private var dragStartYaw: Float?
    /// Starting pitch captured when a drag gesture begins.
    @State private var dragStartPitch: Float?
    /// Starting scale captured when a magnify gesture begins.
    @State private var magnifyStartScale: Float?

    // MARK: Body

    var body: some View {
        RealityView { content, attachments in
            // Step 1: Load the existing Void Space environment asset.
            if let scene = try? await Entity(named: "Scene", in: realityKitContentBundle) {
                environmentRoot.addChild(scene)
            }
            content.add(environmentRoot)

            // Step 2: Build the floating virtual display plane matching the stream aspect ratio.
            let initialAspect = Float(appModel.activeMacStreamSession?.metadata.aspectRatio ?? (16.0 / 9.0))
            rebuildScreenMesh(aspectRatio: initialAspect)
            applyScreenTransform()
            content.add(screenEntity)

            // Step 3: Place floating controls comfortably below the virtual screen.
            if let controls = attachments.entity(for: Self.controlsAttachmentID) {
                controls.position = [0, 0.72, -1.65]
                controls.transform.rotation = simd_quatf(angle: -.pi / 14, axis: [1, 0, 0])
                content.add(controls)
            }

            // Step 4: Bind the active Mac stream renderer and subscribe to the frame loop.
            appModel.activeMacStreamSession?.screenRenderer.attach(to: screenEntity)
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { _ in
                appModel.activeMacStreamSession?.screenRenderer.updateFrame()
            }
        } update: { _, _ in
            let nextAspect = Float(appModel.activeMacStreamSession?.metadata.aspectRatio ?? (16.0 / 9.0))
            if abs(nextAspect - activeAspectRatio) > 0.01 {
                rebuildScreenMesh(aspectRatio: nextAspect)
            }
        } attachments: {
            Attachment(id: Self.controlsAttachmentID) {
                controlsBar
            }
        }
        .gesture(
            SpatialTapGesture(count: 2)
                .targetedToEntity(screenEntity)
                .onEnded { _ in
                    resetTransform()
                }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 10)
                .targetedToEntity(screenEntity)
                .onChanged { value in
                    handleDragChanged(value)
                }
                .onEnded { _ in
                    dragStartYaw = nil
                    dragStartPitch = nil
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToEntity(screenEntity)
                .onChanged { value in
                    handleMagnifyChanged(value)
                }
                .onEnded { _ in
                    magnifyStartScale = nil
                }
        )
        .onAppear {
            appModel.setMacImmersiveSpacePresented(true)
        }
        .onDisappear {
            updateSubscription?.cancel()
            updateSubscription = nil
            appModel.activeMacStreamSession?.screenRenderer.detach()
            appModel.activeMacStreamSession?.setImmersiveMode(false)
            appModel.setMacImmersiveSpacePresented(false)
        }
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.visible)
    }

    // MARK: Subviews

    /// Floating glass bar giving quick access to Mute, Refresh, Return, and Disconnect.
    @ViewBuilder
    private var controlsBar: some View {
        if let session = appModel.activeMacStreamSession {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.metadata.sourceTitle)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    Text("\(session.stats.fps) fps · \(String(format: "%.1f", Double(session.stats.videoKbps) / 1000.0)) Mbps")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    session.toggleMute()
                } label: {
                    Image(systemName: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(session.isMuted ? "Unmute" : "Mute")

                Button {
                    session.requestKeyframe()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh stream")

                Button("Window") {
                    session.setImmersiveMode(false)
                    Task {
                        await dismissImmersiveSpace()
                    }
                }
                .buttonStyle(.bordered)

                Button {
                    session.stop()
                    appModel.endMacStream(for: session)
                    Task {
                        await dismissImmersiveSpace()
                    }
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Disconnect")
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
            .frame(width: 620)
            .foregroundStyle(.white)
            .glassBackgroundEffect(in: Capsule())
        }
    }

    // MARK: Helpers

    /// Generates a flat plane mesh and matching collision shape for the current aspect ratio.
    private func rebuildScreenMesh(aspectRatio: Float) {
        let clampedAspect = min(max(aspectRatio, 0.5), 4.0)
        activeAspectRatio = clampedAspect
        let width = Self.defaultScreenWidth
        let height = width / clampedAspect
        let mesh = MeshResource.generatePlane(width: width, height: height, cornerRadius: 0.04)
        let existingMaterials = screenEntity.model?.materials ?? [UnlitMaterial(color: .black)]
        screenEntity.model = ModelComponent(mesh: mesh, materials: existingMaterials)
        screenEntity.components.set(CollisionComponent(shapes: [.generateBox(width: width, height: height, depth: 0.02)]))
        screenEntity.components.set(InputTargetComponent())
    }

    /// Rotates the screen smoothly around the viewer in response to a one-hand drag gesture.
    private func handleDragChanged(_ value: EntityTargetValue<DragGesture.Value>) {
        guard magnifyStartScale == nil else {
            return
        }

        if dragStartYaw == nil || dragStartPitch == nil {
            dragStartYaw = screenYaw
            dragStartPitch = screenPitch
        }

        let translation = value.translation3D
        let deltaYaw = Float(translation.x) * 0.65
        let deltaPitch = Float(translation.y) * 0.45
        screenYaw = (dragStartYaw ?? screenYaw) + deltaYaw
        screenPitch = min(max((dragStartPitch ?? screenPitch) + deltaPitch, -.pi / 4), .pi / 4)
        applyScreenTransform()
    }

    /// Resizes the virtual screen smoothly in response to a two-hand pinch gesture.
    private func handleMagnifyChanged(_ value: EntityTargetValue<MagnifyGesture.Value>) {
        dragStartYaw = nil
        dragStartPitch = nil

        if magnifyStartScale == nil {
            magnifyStartScale = screenScale
        }

        let next = (magnifyStartScale ?? screenScale) * Float(value.magnification)
        screenScale = min(max(next, Self.minScale), Self.maxScale)
        applyScreenTransform()
    }

    /// Applies yaw, pitch, distance, and scale to `screenEntity`.
    private func applyScreenTransform() {
        let yaw = simd_quatf(angle: -screenYaw, axis: [0, 1, 0])
        let pitch = simd_quatf(angle: screenPitch, axis: [1, 0, 0])
        let orientation = yaw * pitch
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))
        let anchor = SIMD3<Float>(0, Self.defaultScreenHeight, 0)

        screenEntity.position = anchor + forward * Self.defaultScreenDistance
        screenEntity.transform.rotation = orientation
        screenEntity.scale = SIMD3<Float>(repeating: screenScale)
    }

    /// Restores the virtual screen to its centered default position and size.
    private func resetTransform() {
        screenYaw = 0
        screenPitch = 0
        screenScale = 1.0
        dragStartYaw = nil
        dragStartPitch = nil
        magnifyStartScale = nil
        applyScreenTransform()
    }
}
