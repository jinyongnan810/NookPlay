//
//  ImmersivePlayerView.swift
//  NookPlay
//
//  Created by Codex on 2026/03/19.
//

import AetherEngine
import AVFoundation
import RealityKit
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
    /// Entity name of the live light-spill floor plane inside `Scene.reality`.
    private static let groundEntityName = "Ground"
    /// Entity name assigned to the cloned live light-spill ceiling plane.
    private static let ceilingEntityName = "Ceiling"
    /// Entity name of the docked video region inside `Scene.reality`.
    private static let videoDockEntityName = "Video_Dock"
    /// Fixed width of the `DockingRegionComponent` bounding box in meters.
    private static let dockingRegionWidthMeters: Float = 30
    /// Fixed height of the `DockingRegionComponent` bounding box in meters (2.4:1 ratio).
    private static let dockingRegionHeightMeters: Float = 12.5
    /// Fallback center position of the docked screen if `Video_Dock` is missing.
    private static let defaultDockCenter = SIMD3<Float>(0, 8, -22)
    /// Tight vertical clearance kept between the video edge and the floor/ceiling in meters.
    private static let screenGapMeters: Float = 0.12
    /// Minimal clearance between a software-decoded MKV screen attachment and its spill planes.
    private static let softwareScreenGapMeters: Float = 0.06
    /// Horizontal multiplier stretching the live diffuse spill to match the full video width.
    private static let spillWidthScale: Float = 1.35
    /// Depth multiplier extending the live diffuse spill further toward the viewer from `z = -22`.
    private static let spillDepthScale: Float = 1.45
    /// Duration used to smoothly interpolate seat position changes inside the theater.
    private static let seatMoveDuration: TimeInterval = 0.45
    /// Vertical offset placing the stereo dome origin near seated eye height.
    private static let stereoDomeHeightMeters: Float = 1.4
    /// Attachment identifier for floating VR playback controls.
    private static let controlsAttachmentID = "stereo-controls"
    /// Attachment identifier hosting a software-decoded MKV surface inside Nook.
    private static let softwareScreenAttachmentID = "mkv-software-screen"
    /// Attachment identifier hosting floating playback and seat controls for software MKV in Nook.
    private static let softwareControlsAttachmentID = "mkv-software-controls"
    /// Attachment identifier displaying instant PGS/DVD/DVB bitmap subtitles over docked `.loopback` MKVs.
    private static let loopbackBitmapSubtitleAttachmentID = "mkv-loopback-bitmap-subtitles"
    /// Forward offset placing the bitmap subtitle plane cleanly in front of `Video_Dock`.
    private static let loopbackSubtitleZOffsetMeters: Float = 0.8
    /// Approximate SwiftUI point-to-meter conversion scale used by visionOS attachments.
    private static let attachmentPointsPerMeter: Float = 1360
    /// Base width in points for the software-decoded MKV theater screen attachment.
    private static let softwareScreenBaseWidthPoints: CGFloat = 1920
    /// Duration before the VR control panel automatically fades out after inactivity.
    private static let controlsAutoHideDelay: Duration = .seconds(5)
    /// Fade-in duration used when revealing the VR control panel.
    private static let controlsFadeInDuration: Double = 0.18
    /// Fade-out duration used when hiding the VR control panel.
    private static let controlsFadeOutDuration: Double = 0.35
    /// Maximum vertical tilt allowed when dragging the dome so the horizon never flips.
    private static let maxPitchRadians: Float = .pi / 3
    /// Multiplier controlling how quickly one-hand drag gestures rotate the VR dome.
    private static let dragRotationSensitivity: Float = 2.0
    /// Minimum forward/backward distance offset (negative pushes the video farther away).
    private static let minDistanceOffsetMeters: Float = -6.0
    /// Maximum forward/backward distance offset (positive brings the front surface closer).
    private static let maxDistanceOffsetMeters: Float = 5.0
    /// Sensitivity converting magnify gesture scale changes into distance offset meters.
    private static let magnifyDistanceScale: Float = 8.0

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
    /// Live `Ground` entity receiving docked-video diffuse/specular light spill.
    @State private var floorSpillEntity: Entity?
    /// Cloned `Ground` entity mirrored onto the ceiling above the docked screen.
    @State private var ceilingSpillEntity: Entity?
    /// Reference to `Video_Dock` so its position tracks aspect ratio and seat presets.
    @State private var videoDockEntity: Entity?
    /// Entity holding `DockingRegionComponent` so runtime seat changes force re-docking.
    @State private var dockingRegionEntity: Entity?
    /// Cached `DockingRegionComponent` retained for restoring after scene dismissal.
    @State private var savedDockingRegionComponent: DockingRegionComponent?
    /// RealityKit attachment entity hosting `AetherPlayerSurface` for software-decoded MKVs in Nook.
    @State private var softwareScreenEntity: Entity?
    /// RealityKit attachment entity floating PGS/DVD/DVB bitmap subtitles over docked `.loopback` MKVs.
    @State private var loopbackBitmapSubtitleEntity: Entity?
    /// Drives live ambient floor/ceiling light spill for software-decoded MKVs inside Nook.
    @State private var mkvSpillRenderer = MKVTheaterSpillRenderer()
    /// Whether the inline seat preset panel is expanded inside the floating software MKV controls.
    @State private var showsSoftwareSeatPanel = false
    /// Horizontal X and back-plane Z center of the docked video region.
    @State private var dockBaseCenter: SIMD3<Float> = Self.defaultDockCenter
    /// RealityKit dome entity displaying stereoscopic SBS video.
    @State private var stereoDomeEntity = ModelEntity()
    /// RealityKit frame-loop subscription driving texture updates.
    @State private var updateSubscription: EventSubscription?
    /// Last projection mode applied to the dome mesh.
    @State private var activeDomeMode: StereoProjectionMode?
    /// Whether the floating VR control bar is currently shown inside the dome.
    @State private var areControlsVisible = true
    /// Pending countdown task that hides the VR control bar after inactivity.
    @State private var controlsAutoHideTask: Task<Void, Never>?
    /// Tracks whether the user is actively dragging the VR playback scrubber.
    @State private var isScrubbing = false
    /// Temporary scrubber value displayed while the user drags the playback bar.
    @State private var scrubbedTime: Double = 0
    /// Committed horizontal rotation (yaw) applied to the stereo dome in radians.
    @State private var domeYaw: Float = 0
    /// Committed vertical tilt (pitch) applied to the stereo dome in radians.
    @State private var domePitch: Float = 0
    /// Yaw angle captured when a one-hand drag gesture begins.
    @State private var dragStartYaw: Float?
    /// Pitch angle captured when a one-hand drag gesture begins.
    @State private var dragStartPitch: Float?
    /// Committed distance offset moving the dome closer (positive) or farther (negative) along its view axis.
    @State private var domeDistanceOffset: Float = 0
    /// Distance offset captured when a two-hand magnify gesture begins.
    @State private var magnifyStartDistanceOffset: Float?
    /// Optional error message shown if loading the stereo shader material fails.
    @State private var stereoErrorMessage: String?

    // MARK: Active Session Helpers

    /// Returns the active projection mode across normal `AVPlayer` and MKV sessions.
    private var activeProjectionMode: StereoProjectionMode {
        appModel.activePlayerViewModel?.projectionMode
            ?? appModel.activeMKVViewModel?.projectionMode
            ?? .flat2D
    }

    /// Returns the active video aspect ratio across normal `AVPlayer` and MKV sessions.
    private var activeVideoAspectRatio: CGFloat? {
        appModel.activePlayerViewModel?.videoAspectRatio
            ?? appModel.activeMKVViewModel?.videoAspectRatio
    }

    /// Returns the active `AVPlayer` when playing a normal video or native-loopback MKV.
    private var activeAVPlayer: AVPlayer? {
        appModel.activePlayerViewModel?.player
            ?? appModel.activeMKVViewModel?.currentAVPlayer
    }

    /// Whether the theater should render a software-decoded MKV via a RealityKit attachment.
    private var isSoftwareMKVInTheater: Bool {
        appModel.activePlayerViewModel == nil
            && appModel.activeMKVViewModel?.usesSoftwareSurface == true
            && activeProjectionMode == .flat2D
    }

    /// Whether a docked `.loopback` MKV needs the instant bitmap subtitle attachment in Nook.
    private var isLoopbackBitmapSubtitleInTheater: Bool {
        appModel.activePlayerViewModel == nil
            && appModel.activeMKVViewModel?.usesNativeAVPlayer == true
            && appModel.activeMKVViewModel?.isActiveSubtitleBitmap == true
            && activeProjectionMode == .flat2D
    }

    // MARK: Body

    var body: some View {
        RealityView { content, attachments in
            // Step 1: Load `Scene.reality`, align `Video_Dock`, and mirror live light-spill `Ground` onto the ceiling.
            if let scene = try? await Entity(named: "Scene") {
                environmentRoot.addChild(scene)
                installTheaterSpillIfNeeded(in: scene)
            }
            content.add(environmentRoot)

            // Step 2: Prepare the stereo dome entity centered at seated eye height.
            stereoDomeEntity.position = [0, Self.stereoDomeHeightMeters, 0]
            stereoDomeEntity.isEnabled = false
            content.add(stereoDomeEntity)

            // Step 3: Place floating VR controls comfortably below the forward sightline.
            if let controls = attachments.entity(for: Self.controlsAttachmentID) {
                controls.position = [0, 0.90, -1.52]
                controls.transform.rotation = simd_quatf(angle: -.pi / 12, axis: [1, 0, 0])
                controls.isEnabled = false
                content.add(controls)
            }

            // Step 4: Mount the software-decoded MKV screen, ambient spill planes, and floating controls.
            mkvSpillRenderer.install(in: environmentRoot)
            if let softwareScreen = attachments.entity(for: Self.softwareScreenAttachmentID) {
                softwareScreen.isEnabled = false
                softwareScreenEntity = softwareScreen
                content.add(softwareScreen)
            }
            if let softwareControls = attachments.entity(for: Self.softwareControlsAttachmentID) {
                softwareControls.position = [0, 0.90, -1.52]
                softwareControls.transform.rotation = simd_quatf(angle: -.pi / 12, axis: [1, 0, 0])
                softwareControls.isEnabled = false
                content.add(softwareControls)
            }
            if let bitmapSubtitles = attachments.entity(for: Self.loopbackBitmapSubtitleAttachmentID) {
                bitmapSubtitles.isEnabled = false
                loopbackBitmapSubtitleEntity = bitmapSubtitles
                content.add(bitmapSubtitles)
            }
            syncSoftwareTheaterMode()
            updateTheaterLayout(
                for: activeVideoAspectRatio,
                position: appModel.theaterSeatPosition,
                height: appModel.theaterSeatHeight,
                animated: false
            )

            // Step 5: Subscribe to RealityKit's frame loop to update SBS video frames smoothly.
            updateSubscription = content.subscribe(to: SceneEvents.Update.self) { _ in
                guard activeProjectionMode.isStereoImmersive else {
                    return
                }

                stereoRenderer.updateFrame()
            }

            await configureScene(for: activeProjectionMode, attachments: attachments)
        } update: { _, attachments in
            updateVisibility(for: activeProjectionMode, attachments: attachments)
        } attachments: {
            Attachment(id: Self.controlsAttachmentID) {
                stereoControlsBar
            }

            Attachment(id: Self.softwareScreenAttachmentID) {
                softwareMKVTheaterScreen
            }

            Attachment(id: Self.softwareControlsAttachmentID) {
                softwareMKVControlsBar
            }

            Attachment(id: Self.loopbackBitmapSubtitleAttachmentID) {
                loopbackBitmapSubtitleOverlay
            }
        }
        .gesture(
            SpatialTapGesture(count: 2)
                .targetedToEntity(stereoDomeEntity)
                .exclusively(
                    before: SpatialTapGesture(count: 1)
                        .targetedToEntity(stereoDomeEntity)
                )
                .onEnded { value in
                    guard activeProjectionMode.isStereoImmersive else {
                        return
                    }

                    switch value {
                    case .first:
                        resetDomeTransform()
                    case .second:
                        toggleControlsVisibility()
                    }
                }
        )
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .targetedToEntity(stereoDomeEntity)
                .onChanged { value in
                    handleDomeDragChanged(value)
                }
                .onEnded { _ in
                    dragStartYaw = nil
                    dragStartPitch = nil
                }
        )
        .simultaneousGesture(
            MagnifyGesture()
                .targetedToEntity(stereoDomeEntity)
                .onChanged { value in
                    handleDomeMagnifyChanged(value)
                }
                .onEnded { _ in
                    magnifyStartDistanceOffset = nil
                }
        )
        .onChange(of: activeProjectionMode) { _, newMode in
            Task {
                await configureStereoDomeIfNeeded(for: newMode)
            }
        }
        .onChange(of: appModel.theaterSeatPosition) { _, newPosition in
            updateTheaterLayout(
                for: activeVideoAspectRatio,
                position: newPosition,
                height: appModel.theaterSeatHeight,
                animated: true
            )
        }
        .onChange(of: appModel.theaterSeatHeight) { _, newHeight in
            updateTheaterLayout(
                for: activeVideoAspectRatio,
                position: appModel.theaterSeatPosition,
                height: newHeight,
                animated: true
            )
        }
        .onChange(of: activeVideoAspectRatio) { _, newAspectRatio in
            updateTheaterLayout(
                for: newAspectRatio,
                position: appModel.theaterSeatPosition,
                height: appModel.theaterSeatHeight,
                animated: false
            )
        }
        .onChange(of: isSoftwareMKVInTheater) { _, _ in
            syncSoftwareTheaterMode()
            updateTheaterLayout(
                for: activeVideoAspectRatio,
                position: appModel.theaterSeatPosition,
                height: appModel.theaterSeatHeight,
                animated: false
            )
        }
        .onAppear {
            showControlsAndScheduleAutoHide()
            resetDomeTransform()
            syncSoftwareTheaterMode()
            appModel.setImmersiveSpacePresented(true)
        }
        .onDisappear {
            cancelControlsAutoHide()
            mkvSpillRenderer.deactivate()
            floorSpillEntity?.isEnabled = true
            ceilingSpillEntity?.isEnabled = true
            if let dockingRegionEntity, let savedDockingRegionComponent {
                dockingRegionEntity.components.set(savedDockingRegionComponent)
            }
            updateSubscription?.cancel()
            updateSubscription = nil
            stereoRenderer.detach()
            activeDomeMode = nil

            let shouldRestoreWindow = appModel.isStereoWindowDismissed
            appModel.activePlayerViewModel?.setProjectionMode(.flat2D)
            appModel.activeMKVViewModel?.setProjectionMode(.flat2D)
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
            appModel.activeMKVViewModel?.handleScenePhaseChange(newPhase)
        }
        .upperLimbVisibility(.visible)
        .persistentSystemOverlays(.visible)
    }

    // MARK: Subviews

    /// Instant PGS/DVD/DVB bitmap subtitle plane floated right in front of `Video_Dock` in Nook.
    private var loopbackBitmapSubtitleOverlay: some View {
        let aspect = max(appModel.activeMKVViewModel?.videoAspectRatio ?? (16.0 / 9.0), 0.1)
        let screenHeightPoints = Self.softwareScreenBaseWidthPoints / aspect
        return ZStack {
            if let mkvViewModel = appModel.activeMKVViewModel, isLoopbackBitmapSubtitleInTheater {
                MKVSubtitleOverlayView(
                    cues: mkvViewModel.activeSubtitleCues,
                    containerWidth: Self.softwareScreenBaseWidthPoints
                )
            }
        }
        .frame(width: Self.softwareScreenBaseWidthPoints, height: screenHeightPoints)
        .allowsHitTesting(false)
    }

    /// Software-decoded MKV video surface and subtitle overlay mounted at `Video_Dock`'s position inside Nook.
    @ViewBuilder
    private var softwareMKVTheaterScreen: some View {
        if let mkvViewModel = appModel.activeMKVViewModel,
           let engine = mkvViewModel.engine,
           isSoftwareMKVInTheater
        {
            let aspect = max(mkvViewModel.videoAspectRatio, 0.1)
            let screenHeightPoints = Self.softwareScreenBaseWidthPoints / aspect
            ZStack {
                AetherPlayerSurface(engine: engine)

                MKVSubtitleOverlayView(
                    cues: mkvViewModel.activeSubtitleCues,
                    containerWidth: Self.softwareScreenBaseWidthPoints
                )
            }
            .frame(width: Self.softwareScreenBaseWidthPoints, height: screenHeightPoints)
            .background(Color.black)
            .contentShape(Rectangle())
            .onTapGesture {
                toggleControlsVisibility()
            }
        }
    }

    /// Floating glass control bar shown inside Nook for software-decoded MKV playback.
    @ViewBuilder
    private var softwareMKVControlsBar: some View {
        if let mkvViewModel = appModel.activeMKVViewModel, isSoftwareMKVInTheater {
            VStack(spacing: 12) {
                if showsSoftwareSeatPanel {
                    TheaterSeatControlsView(appModel: appModel)
                        .padding(16)
                        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                }

                HStack(spacing: 16) {
                    Button {
                        mkvViewModel.skip(by: -10)
                        scheduleControlsAutoHide()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title2.weight(.medium))
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip back 10 seconds")

                    Button {
                        mkvViewModel.togglePlayback()
                        scheduleControlsAutoHide()
                    } label: {
                        Image(systemName: mkvViewModel.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title.weight(.semibold))
                            .frame(width: 58, height: 58)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .background(.white.opacity(0.16), in: Circle())
                    .accessibilityLabel(mkvViewModel.isPlaying ? "Pause" : "Play")

                    Button {
                        mkvViewModel.skip(by: 10)
                        scheduleControlsAutoHide()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title2.weight(.medium))
                            .frame(width: 48, height: 48)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip forward 10 seconds")

                    Slider(
                        value: Binding(
                            get: { displayedTime(for: mkvViewModel.currentTime, duration: mkvViewModel.duration) },
                            set: { scrubbedTime = $0 }
                        ),
                        in: 0 ... max(mkvViewModel.duration, 1),
                        onEditingChanged: { editing in
                            if editing {
                                cancelControlsAutoHide()
                                scrubbedTime = mkvViewModel.currentTime
                                isScrubbing = true
                            } else {
                                let target = scrubbedTime
                                isScrubbing = false
                                mkvViewModel.seek(to: target)
                                scheduleControlsAutoHide()
                            }
                        }
                    )
                    .tint(.white)
                    .disabled(mkvViewModel.duration <= 0)
                    .frame(maxWidth: .infinity)

                    if mkvViewModel.audioTracks.count > 1 {
                        Menu {
                            ForEach(mkvViewModel.audioTracks) { track in
                                Button {
                                    mkvViewModel.selectAudioTrack(index: track.id)
                                    scheduleControlsAutoHide()
                                } label: {
                                    if mkvViewModel.activeAudioTrackIndex == track.id {
                                        Label(MKVPlayerViewModel.trackLabel(track), systemImage: "checkmark")
                                    } else {
                                        Text(MKVPlayerViewModel.trackLabel(track))
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "waveform")
                                .font(.title3.weight(.medium))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .buttonBorderShape(.circle)
                        .background(.white.opacity(0.10), in: Circle())
                        .accessibilityLabel("Audio tracks")
                    }

                    if !mkvViewModel.discTitles.isEmpty || !mkvViewModel.discChapters.isEmpty {
                        Menu {
                            if !mkvViewModel.discTitles.isEmpty {
                                Section("Titles") {
                                    ForEach(mkvViewModel.discTitles) { title in
                                        Button {
                                            mkvViewModel.selectDiscTitle(id: title.id)
                                            scheduleControlsAutoHide()
                                        } label: {
                                            let label = "\(title.name) (\(MKVDiscInfoView.formatTimestamp(title.durationSeconds)))"
                                            if mkvViewModel.selectedDiscTitle?.id == title.id {
                                                Label(label, systemImage: "checkmark")
                                            } else {
                                                Text(label)
                                            }
                                        }
                                    }
                                }
                            }

                            if !mkvViewModel.discChapters.isEmpty {
                                Section("Chapters") {
                                    ForEach(mkvViewModel.discChapters) { chapter in
                                        Button {
                                            mkvViewModel.selectDiscChapter(id: chapter.id)
                                            scheduleControlsAutoHide()
                                        } label: {
                                            Text("\(MKVDiscInfoView.formatTimestamp(chapter.startSeconds))  \(chapter.name)")
                                        }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "opticaldisc")
                                .font(.title3.weight(.medium))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .buttonBorderShape(.circle)
                        .background(.white.opacity(0.10), in: Circle())
                        .accessibilityLabel("Disc titles and chapters")
                    }

                    if !mkvViewModel.subtitleTracks.isEmpty {
                        Menu {
                            Button {
                                mkvViewModel.selectSubtitleTrack(index: nil)
                                scheduleControlsAutoHide()
                            } label: {
                                if mkvViewModel.activeSubtitleTrackIndex == nil {
                                    Label("Off", systemImage: "checkmark")
                                } else {
                                    Text("Off")
                                }
                            }

                            ForEach(mkvViewModel.subtitleTracks) { track in
                                Button {
                                    mkvViewModel.selectSubtitleTrack(index: track.id)
                                    scheduleControlsAutoHide()
                                } label: {
                                    if mkvViewModel.activeSubtitleTrackIndex == track.id {
                                        Label(MKVPlayerViewModel.trackLabel(track), systemImage: "checkmark")
                                    } else {
                                        Text(MKVPlayerViewModel.trackLabel(track))
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "captions.bubble")
                                .font(.title3.weight(.medium))
                                .frame(width: 44, height: 44)
                        }
                        .buttonStyle(.borderless)
                        .buttonBorderShape(.circle)
                        .background(mkvViewModel.activeSubtitleTrackIndex != nil ? .white.opacity(0.24) : .white.opacity(0.10), in: Circle())
                        .accessibilityLabel("Subtitle tracks")
                    }

                    Button {
                        showsSoftwareSeatPanel.toggle()
                        scheduleControlsAutoHide()
                    } label: {
                        Image(systemName: "chair.lounge")
                            .font(.title3.weight(.medium))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .background(showsSoftwareSeatPanel ? .white.opacity(0.24) : .white.opacity(0.10), in: Circle())
                    .accessibilityLabel("Theater position")

                    Button {
                        cancelControlsAutoHide()
                        exitMKVStereoMode(for: mkvViewModel, closeVideo: false)
                    } label: {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.title3.weight(.medium))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .background(.white.opacity(0.10), in: Circle())
                    .accessibilityLabel("Exit Nook")

                    Button {
                        cancelControlsAutoHide()
                        exitMKVStereoMode(for: mkvViewModel, closeVideo: true)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.title3.weight(.semibold))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .background(.white.opacity(0.12), in: Circle())
                    .accessibilityLabel("Close video")
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
                .glassBackgroundEffect(in: Capsule())
            }
            .frame(width: 1020)
            .foregroundStyle(.white)
            .opacity(areControlsVisible ? 1 : 0)
            .allowsHitTesting(areControlsVisible)
            .animation(
                .easeInOut(duration: areControlsVisible ? Self.controlsFadeInDuration : Self.controlsFadeOutDuration),
                value: areControlsVisible
            )
        }
    }

    /// Floating playback control capsule modeled after the visionOS system video player bar.
    @ViewBuilder
    private var stereoControlsBar: some View {
        if let playerViewModel = appModel.activePlayerViewModel,
           playerViewModel.projectionMode.isStereoImmersive
        {
            StereoControlsBar(
                displayedTime: displayedTime(for: playerViewModel.currentTime, duration: playerViewModel.duration),
                duration: playerViewModel.duration,
                isPlaying: playerViewModel.isPlaying,
                isScrubbing: isScrubbing,
                errorMessage: stereoErrorMessage,
                onScrubChanged: { newValue in
                    scrubbedTime = newValue
                },
                onScrubEditingChanged: { editing in
                    if editing {
                        cancelControlsAutoHide()
                        scrubbedTime = playerViewModel.currentTime
                        isScrubbing = true
                    } else {
                        let targetTime = scrubbedTime
                        isScrubbing = false
                        playerViewModel.seek(to: targetTime)
                        scheduleControlsAutoHide()
                    }
                },
                onSkipBackward: {
                    playerViewModel.skip(by: -10)
                    scheduleControlsAutoHide()
                },
                onTogglePlayback: {
                    playerViewModel.togglePlayback()
                    scheduleControlsAutoHide()
                },
                onSkipForward: {
                    playerViewModel.skip(by: 10)
                    scheduleControlsAutoHide()
                },
                onClose: {
                    cancelControlsAutoHide()
                    exitStereoMode(for: playerViewModel, closeVideo: true)
                }
            )
            // Keep the attachment mounted so opacity transitions play cleanly in both directions.
            .opacity(areControlsVisible ? 1 : 0)
            .allowsHitTesting(areControlsVisible)
            .animation(
                .easeInOut(duration: areControlsVisible ? Self.controlsFadeInDuration : Self.controlsFadeOutDuration),
                value: areControlsVisible
            )
        } else if let mkvViewModel = appModel.activeMKVViewModel,
                  mkvViewModel.projectionMode.isStereoImmersive
        {
            StereoControlsBar(
                displayedTime: displayedTime(for: mkvViewModel.currentTime, duration: mkvViewModel.duration),
                duration: mkvViewModel.duration,
                isPlaying: mkvViewModel.isPlaying,
                isScrubbing: isScrubbing,
                errorMessage: stereoErrorMessage,
                onScrubChanged: { newValue in
                    scrubbedTime = newValue
                },
                onScrubEditingChanged: { editing in
                    if editing {
                        cancelControlsAutoHide()
                        scrubbedTime = mkvViewModel.currentTime
                        isScrubbing = true
                    } else {
                        let targetTime = scrubbedTime
                        isScrubbing = false
                        mkvViewModel.seek(to: targetTime)
                        scheduleControlsAutoHide()
                    }
                },
                onSkipBackward: {
                    mkvViewModel.skip(by: -10)
                    scheduleControlsAutoHide()
                },
                onTogglePlayback: {
                    mkvViewModel.togglePlayback()
                    scheduleControlsAutoHide()
                },
                onSkipForward: {
                    mkvViewModel.skip(by: 10)
                    scheduleControlsAutoHide()
                },
                onClose: {
                    cancelControlsAutoHide()
                    exitMKVStereoMode(for: mkvViewModel, closeVideo: true)
                }
            )
            .opacity(areControlsVisible ? 1 : 0)
            .allowsHitTesting(areControlsVisible)
            .animation(
                .easeInOut(duration: areControlsVisible ? Self.controlsFadeInDuration : Self.controlsFadeOutDuration),
                value: areControlsVisible
            )
        }
    }

    // MARK: Helpers

    /// Toggles control panel visibility with a fade animation and updates the auto-hide timer.
    private func toggleControlsVisibility() {
        if areControlsVisible {
            hideControls()
        } else {
            showControlsAndScheduleAutoHide()
        }
    }

    /// Fades in the VR control panel and starts the 5-second auto-hide countdown.
    private func showControlsAndScheduleAutoHide() {
        withAnimation(.easeInOut(duration: Self.controlsFadeInDuration)) {
            areControlsVisible = true
        }
        scheduleControlsAutoHide()
    }

    /// Fades out the VR control panel and cancels any pending auto-hide countdown.
    private func hideControls() {
        cancelControlsAutoHide()
        withAnimation(.easeInOut(duration: Self.controlsFadeOutDuration)) {
            areControlsVisible = false
        }
    }

    /// Restarts the 5-second countdown that fades out the VR or software Nook control panel.
    private func scheduleControlsAutoHide() {
        cancelControlsAutoHide()
        guard !isScrubbing,
              !showsSoftwareSeatPanel,
              stereoErrorMessage == nil,
              activeProjectionMode.isStereoImmersive || isSoftwareMKVInTheater
        else {
            return
        }

        controlsAutoHideTask = Task {
            try? await Task.sleep(for: Self.controlsAutoHideDelay)
            guard !Task.isCancelled else {
                return
            }

            await MainActor.run {
                guard !isScrubbing, stereoErrorMessage == nil else {
                    return
                }
                withAnimation(.easeInOut(duration: Self.controlsFadeOutDuration)) {
                    areControlsVisible = false
                }
            }
        }
    }

    /// Cancels any active auto-hide countdown task.
    private func cancelControlsAutoHide() {
        controlsAutoHideTask?.cancel()
        controlsAutoHideTask = nil
    }

    /// Rotates the stereo dome smoothly to follow a one-hand pinch-and-drag gesture.
    private func handleDomeDragChanged(_ value: EntityTargetValue<DragGesture.Value>) {
        // Ignore single-hand drag updates while a two-hand pinch/zoom is active.
        guard activeProjectionMode.isStereoImmersive,
              magnifyStartDistanceOffset == nil
        else {
            return
        }

        // Step 1: Latch the starting orientation when the drag begins.
        if dragStartYaw == nil || dragStartPitch == nil {
            dragStartYaw = domeYaw
            dragStartPitch = domePitch
        }

        // Step 2: Convert start and current pinch locations into unit directions around the dome center.
        let origin = SIMD3<Float>(0, Self.stereoDomeHeightMeters, 0)
        let startScene = value.convert(value.startLocation3D, from: .local, to: .scene) - origin
        let currentScene = value.convert(value.location3D, from: .local, to: .scene) - origin
        let startLength = simd_length(startScene)
        let currentLength = simd_length(currentScene)
        guard startLength > 0.001, currentLength > 0.001 else {
            return
        }

        let startDir = startScene / startLength
        let currentDir = currentScene / currentLength

        // Step 3: Compute signed yaw/pitch deltas so dragging right moves the video right and up moves it up.
        let startYaw = atan2(startDir.x, -startDir.z)
        let currentYaw = atan2(currentDir.x, -currentDir.z)
        let yawDelta = Self.wrappedAngleDelta(from: startYaw, to: currentYaw)

        let startPitch = asin(min(max(startDir.y, -1), 1))
        let currentPitch = asin(min(max(currentDir.y, -1), 1))
        let pitchDelta = currentPitch - startPitch

        domeYaw = (dragStartYaw ?? domeYaw) - yawDelta * Self.dragRotationSensitivity
        domePitch = min(
            max((dragStartPitch ?? domePitch) + pitchDelta * Self.dragRotationSensitivity, -Self.maxPitchRadians),
            Self.maxPitchRadians
        )
        applyDomeTransform()
    }

    /// Moves the stereo dome closer or farther in response to a two-hand pinch gesture.
    private func handleDomeMagnifyChanged(_ value: EntityTargetValue<MagnifyGesture.Value>) {
        guard activeProjectionMode.isStereoImmersive else {
            return
        }

        // Clear any pending drag anchor so switching from 1 hand to 2 hands never jumps rotation.
        dragStartYaw = nil
        dragStartPitch = nil

        if magnifyStartDistanceOffset == nil {
            magnifyStartDistanceOffset = domeDistanceOffset
        }

        let scaleDelta = Float(value.magnification - 1.0)
        let nextOffset = (magnifyStartDistanceOffset ?? domeDistanceOffset) + scaleDelta * Self.magnifyDistanceScale
        domeDistanceOffset = min(max(nextOffset, Self.minDistanceOffsetMeters), Self.maxDistanceOffsetMeters)
        applyDomeTransform()
    }

    /// Applies the current yaw, pitch, and distance offset to `stereoDomeEntity`.
    private func applyDomeTransform() {
        let yawRotation = simd_quatf(angle: domeYaw, axis: [0, 1, 0])
        let pitchRotation = simd_quatf(angle: domePitch, axis: [1, 0, 0])
        let orientation = yawRotation * pitchRotation
        let basePosition = SIMD3<Float>(0, Self.stereoDomeHeightMeters, 0)
        let forward = orientation.act(SIMD3<Float>(0, 0, -1))

        stereoDomeEntity.transform.rotation = orientation
        stereoDomeEntity.position = basePosition - forward * domeDistanceOffset
    }

    /// Restores the stereo dome to its default centered orientation and distance.
    private func resetDomeTransform() {
        domeYaw = 0
        domePitch = 0
        domeDistanceOffset = 0
        dragStartYaw = nil
        dragStartPitch = nil
        magnifyStartDistanceOffset = nil
        applyDomeTransform()
    }

    /// Returns the shortest signed angular difference in `[-π, π]` between two radians angles.
    private static func wrappedAngleDelta(from start: Float, to end: Float) -> Float {
        var delta = end - start
        while delta > .pi {
            delta -= 2 * .pi
        }
        while delta < -.pi {
            delta += 2 * .pi
        }
        return delta
    }

    /// Returns the scrubber value while dragging, otherwise the current playback timestamp.
    private func displayedTime(for currentTime: Double, duration: Double) -> Double {
        let upperBound = max(duration, 1)
        let rawTime = isScrubbing ? scrubbedTime : currentTime
        return min(max(rawTime, 0), upperBound)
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

    /// Exits the stereo dome for a native-loopback MKV session and restores the primary window.
    private func exitMKVStereoMode(for mkvViewModel: MKVPlayerViewModel, closeVideo: Bool) {
        mkvViewModel.setProjectionMode(.flat2D)
        if closeVideo {
            mkvViewModel.handleDisappear()
            appModel.endMKVPlayback(for: mkvViewModel)
        }

        if !appModel.isMainWindowOpen {
            appModel.setMainWindowOpen(true)
            openWindow(id: AppModel.mainWindowID)
        }

        Task {
            await dismissImmersiveSpace()
        }
    }

    /// Enables `Ground` at full strength and mirrors it onto the ceiling aligned to `Video_Dock`.
    private func installTheaterSpillIfNeeded(in scene: Entity) {
        guard floorSpillEntity == nil else {
            return
        }

        // Step 1: Locate `Video_Dock` and the entity holding `DockingRegionComponent`.
        let initialAspect = activeVideoAspectRatio
        let dockNode = scene.findEntity(named: Self.videoDockEntityName)
        let baseCenter = dockNode?.position ?? Self.defaultDockCenter
        dockBaseCenter = baseCenter
        videoDockEntity = dockNode
        if let regionEntity = findDockingRegionEntity(in: scene) {
            dockingRegionEntity = regionEntity
            savedDockingRegionComponent = regionEntity.components[DockingRegionComponent.self]
        }

        // Step 2: Keep `Ground` enabled at full opacity, widen/lengthen its spill footprint,
        // and clone an inverted `Ceiling` sibling (`local z = 0` stays anchored at the screen plane).
        if let ground = scene.findEntity(named: Self.groundEntityName),
           let parent = ground.parent
        {
            let scaledSpill = SIMD3<Float>(
                ground.scale.x * Self.spillWidthScale,
                ground.scale.y,
                ground.scale.z * Self.spillDepthScale
            )
            ground.isEnabled = true
            ground.scale = scaledSpill
            ground.components.remove(OpacityComponent.self)
            floorSpillEntity = ground

            let ceiling = ground.clone(recursive: true)
            ceiling.name = Self.ceilingEntityName
            // Flip only local Y instead of rotating 180° around Z so left/right spill stays aligned
            // with the video and floor, and disable face culling so the plane renders from below.
            ceiling.scale = SIMD3<Float>(scaledSpill.x, -scaledSpill.y, scaledSpill.z)
            ceiling.orientation = ground.orientation
            ceiling.components.remove(OpacityComponent.self)
            setFaceCulling(.none, recursivelyOn: ceiling)
            parent.addChild(ceiling)
            ceilingSpillEntity = ceiling
        }

        updateTheaterLayout(
            for: initialAspect,
            position: appModel.theaterSeatPosition,
            height: appModel.theaterSeatHeight,
            animated: false
        )
    }

    /// Applies the specified face culling mode to all supported materials on an entity subtree.
    private func setFaceCulling(
        _ faceCulling: MaterialParameterTypes.FaceCulling,
        recursivelyOn entity: Entity
    ) {
        if var modelComponent = entity.components[ModelComponent.self] {
            modelComponent.materials = modelComponent.materials.map { material in
                if var shaderMaterial = material as? ShaderGraphMaterial {
                    shaderMaterial.faceCulling = faceCulling
                    return shaderMaterial
                }
                if var pbrMaterial = material as? PhysicallyBasedMaterial {
                    pbrMaterial.faceCulling = faceCulling
                    return pbrMaterial
                }
                if var unlitMaterial = material as? UnlitMaterial {
                    unlitMaterial.faceCulling = faceCulling
                    return unlitMaterial
                }
                if var simpleMaterial = material as? SimpleMaterial {
                    simpleMaterial.faceCulling = faceCulling
                    return simpleMaterial
                }
                return material
            }
            entity.components.set(modelComponent)
        }

        for child in entity.children {
            setFaceCulling(faceCulling, recursivelyOn: child)
        }
    }

    /// Synchronizes `Video_Dock`, floor, ceiling, and optional software MKV screen for the current layout.
    private func updateTheaterLayout(
        for aspectRatio: CGFloat?,
        position: TheaterSeatPosition,
        height: TheaterSeatHeight,
        animated: Bool
    ) {
        let screenHeight = fittedScreenHeight(for: aspectRatio)
        let aspect = Float(max(aspectRatio ?? 16.0 / 9.0, 0.1))
        let floorY = height.floorYMeters
        let targetZ = position.dockZMeters

        // Measure the real unscaled attachment bounds when available so software MKV screens
        // fit tightly against the floor and ceiling regardless of visionOS attachment DPI.
        let naturalWidthMeters: Float
        let naturalHeightMeters: Float
        if let softwareScreenEntity {
            let localExtents = softwareScreenEntity.visualBounds(relativeTo: softwareScreenEntity).extents
            let fallbackWidth = Float(Self.softwareScreenBaseWidthPoints) / Self.attachmentPointsPerMeter
            naturalWidthMeters = localExtents.x > 0.1 ? localExtents.x : fallbackWidth
            naturalHeightMeters = localExtents.y > 0.1 ? localExtents.y : (naturalWidthMeters / aspect)
        } else {
            naturalWidthMeters = Float(Self.softwareScreenBaseWidthPoints) / Self.attachmentPointsPerMeter
            naturalHeightMeters = naturalWidthMeters / aspect
        }

        let softwareScaleFactor = min(
            Self.dockingRegionWidthMeters / max(naturalWidthMeters, 0.001),
            Self.dockingRegionHeightMeters / max(naturalHeightMeters, 0.001)
        )
        let effectiveScreenHeight = isSoftwareMKVInTheater
            ? (naturalHeightMeters * softwareScaleFactor)
            : screenHeight
        let effectiveScreenWidth = isSoftwareMKVInTheater
            ? (naturalWidthMeters * softwareScaleFactor)
            : (screenHeight * aspect)
        let effectiveGap = isSoftwareMKVInTheater ? Self.softwareScreenGapMeters : Self.screenGapMeters

        let dockCenterY = floorY + effectiveGap + effectiveScreenHeight / 2
        let ceilingY = dockCenterY + effectiveScreenHeight / 2 + effectiveGap

        let targetDockPosition = SIMD3<Float>(dockBaseCenter.x, dockCenterY, targetZ)
        let targetFloorPosition = SIMD3<Float>(dockBaseCenter.x, floorY, targetZ)
        let targetCeilingPosition = SIMD3<Float>(dockBaseCenter.x, ceilingY, targetZ)

        // Toggle `DockingRegionComponent` off only while a software-decoded MKV owns the screen plane.
        // Note: on `.loopback` routes, `currentAVPlayer` is active so native docking remains intact.
        if let dockingRegionEntity, let savedDockingRegionComponent {
            if isSoftwareMKVInTheater {
                dockingRegionEntity.components.remove(DockingRegionComponent.self)
            } else if dockingRegionEntity.components[DockingRegionComponent.self] == nil {
                dockingRegionEntity.components.set(savedDockingRegionComponent)
            }
        }

        // Size and position the software-decoded MKV screen attachment tightly against floor and ceiling.
        let scaleFactor = softwareScaleFactor
        let screenWidth = effectiveScreenWidth
        if let softwareScreenEntity {
            let targetTransform = Transform(
                scale: SIMD3<Float>(repeating: scaleFactor),
                rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
                translation: targetDockPosition
            )
            if animated, simd_distance(softwareScreenEntity.position, targetDockPosition) > 0.001 {
                softwareScreenEntity.move(
                    to: targetTransform,
                    relativeTo: softwareScreenEntity.parent,
                    duration: Self.seatMoveDuration,
                    timingFunction: .easeInOut
                )
            } else {
                softwareScreenEntity.transform = targetTransform
            }
        }

        // Keep the floating `.loopback` bitmap subtitle plane in front of `Video_Dock`,
        // scaled down proportionally for its slightly closer distance so edges stay aligned.
        if let loopbackBitmapSubtitleEntity {
            let dockDistance = max(abs(targetDockPosition.z), 2.0)
            let subtitleDistance = max(dockDistance - Self.loopbackSubtitleZOffsetMeters, 1.0)
            let perspectiveScale = scaleFactor * (subtitleDistance / dockDistance)
            let subtitlePosition = SIMD3<Float>(
                targetDockPosition.x,
                targetDockPosition.y,
                targetDockPosition.z + Self.loopbackSubtitleZOffsetMeters
            )
            let subtitleTransform = Transform(
                scale: SIMD3<Float>(repeating: perspectiveScale),
                rotation: simd_quatf(ix: 0, iy: 0, iz: 0, r: 1),
                translation: subtitlePosition
            )
            if animated, simd_distance(loopbackBitmapSubtitleEntity.position, subtitlePosition) > 0.001 {
                loopbackBitmapSubtitleEntity.move(
                    to: subtitleTransform,
                    relativeTo: loopbackBitmapSubtitleEntity.parent,
                    duration: Self.seatMoveDuration,
                    timingFunction: .easeInOut
                )
            } else {
                loopbackBitmapSubtitleEntity.transform = subtitleTransform
            }
        }

        var didMove = false
        didMove = moveEntity(videoDockEntity, to: targetDockPosition, animated: animated) || didMove
        didMove = moveEntity(floorSpillEntity, to: targetFloorPosition, animated: animated) || didMove
        didMove = moveEntity(ceilingSpillEntity, to: targetCeilingPosition, animated: animated) || didMove
        mkvSpillRenderer.updateLayout(
            centerX: dockBaseCenter.x,
            floorY: floorY,
            ceilingY: ceilingY,
            screenZ: targetZ,
            screenWidth: screenWidth,
            duration: Self.seatMoveDuration,
            animated: animated
        )

        if didMove {
            #if DEBUG
                print(
                    "=== THEATER SEAT === position:", position.rawValue,
                    "height:", height.rawValue,
                    "dock:", targetDockPosition,
                    "animated:", animated
                )
            #endif
        }
    }

    /// Moves `entity` immediately or smoothly interpolates its transform using RealityKit `move(to:)`.
    private func moveEntity(
        _ entity: Entity?,
        to targetPosition: SIMD3<Float>,
        animated: Bool
    ) -> Bool {
        guard let entity, simd_distance(entity.position, targetPosition) > 0.001 else {
            return false
        }

        if animated {
            var targetTransform = entity.transform
            targetTransform.translation = targetPosition
            entity.move(
                to: targetTransform,
                relativeTo: entity.parent,
                duration: Self.seatMoveDuration,
                timingFunction: .easeInOut
            )
        } else {
            entity.position = targetPosition
        }

        return true
    }

    /// Recursively locates the first entity containing a `DockingRegionComponent`.
    private func findDockingRegionEntity(in entity: Entity) -> Entity? {
        if entity.components[DockingRegionComponent.self] != nil {
            return entity
        }

        for child in entity.children {
            if let match = findDockingRegionEntity(in: child) {
                return match
            }
        }

        return nil
    }

    /// Computes the aspect-fitted video height inside the fixed `2.4:1` docking region.
    private func fittedScreenHeight(for aspectRatio: CGFloat?) -> Float {
        let aspect = Float(max(aspectRatio ?? 16.0 / 9.0, 0.1))
        return min(Self.dockingRegionHeightMeters, Self.dockingRegionWidthMeters / aspect)
    }

    /// Synchronizes entity visibility and stereo dome resources for the given mode.
    private func configureScene(for mode: StereoProjectionMode, attachments: RealityViewAttachments) async {
        updateVisibility(for: mode, attachments: attachments)
        await configureStereoDomeIfNeeded(for: mode)
    }

    /// Toggles between native `Ground`/`Ceiling` light spill and live software MKV spill planes.
    private func syncSoftwareTheaterMode() {
        if isSoftwareMKVInTheater, let engine = appModel.activeMKVViewModel?.engine {
            floorSpillEntity?.isEnabled = false
            ceilingSpillEntity?.isEnabled = false
            mkvSpillRenderer.activate(engine: engine)
        } else {
            mkvSpillRenderer.deactivate()
            floorSpillEntity?.isEnabled = true
            ceilingSpillEntity?.isEnabled = true
        }
    }

    /// Toggles between the docked 2D theater scene, software MKV screen, and the stereo SBS dome.
    private func updateVisibility(for mode: StereoProjectionMode, attachments: RealityViewAttachments) {
        let isStereo = mode.isStereoImmersive
        environmentRoot.isEnabled = !isStereo
        stereoDomeEntity.isEnabled = isStereo
        // Keep the attachment entity enabled during stereo playback so fade-out animations stay visible.
        attachments.entity(for: Self.controlsAttachmentID)?.isEnabled = isStereo
        attachments.entity(for: Self.softwareScreenAttachmentID)?.isEnabled = isSoftwareMKVInTheater
        attachments.entity(for: Self.softwareControlsAttachmentID)?.isEnabled = isSoftwareMKVInTheater
        // Disable the RealityKit fallback attachment while `contentOverlayView` stays active
        // so docked `.loopback` MKVs never render duplicate bitmap subtitles.
        attachments.entity(for: Self.loopbackBitmapSubtitleAttachmentID)?.isEnabled = false
    }

    /// Builds the spherical mesh and binds `StereoVideoRenderer` when entering a stereo mode.
    private func configureStereoDomeIfNeeded(for mode: StereoProjectionMode) async {
        guard mode.isStereoImmersive else {
            cancelControlsAutoHide()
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
        guard let player = activeAVPlayer else {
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

/// Reusable floating glass transport bar shown inside the VR dome.
private struct StereoControlsBar: View {
    /// Current playback time shown on the scrubber and elapsed label.
    let displayedTime: Double
    /// Total duration of the active video in seconds.
    let duration: Double
    /// Whether the active video is currently playing.
    let isPlaying: Bool
    /// Whether the user is actively dragging the scrubber bar.
    let isScrubbing: Bool
    /// Optional error banner displayed above the bar.
    let errorMessage: String?
    /// Invoked as the user drags the scrubber slider.
    let onScrubChanged: (Double) -> Void
    /// Invoked when scrubbing begins or ends.
    let onScrubEditingChanged: (Bool) -> Void
    /// Invoked when tapping skip back 10 seconds.
    let onSkipBackward: () -> Void
    /// Invoked when tapping play/pause.
    let onTogglePlayback: () -> Void
    /// Invoked when tapping skip forward 10 seconds.
    let onSkipForward: () -> Void
    /// Invoked when tapping the close button.
    let onClose: () -> Void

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

    var body: some View {
        VStack(spacing: 10) {
            if let errorMessage {
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .glassBackgroundEffect(in: Capsule())
            }

            // Reserved space inside the attachment bounds so the hover timestamp pill is never clipped.
            GeometryReader { geometry in
                let progress = duration > 0 ? min(max(displayedTime / duration, 0), 1) : 0
                let pillHalfWidth: CGFloat = 62
                let clampedCenterX = min(
                    max(geometry.size.width * progress, pillHalfWidth),
                    max(geometry.size.width - pillHalfWidth, pillHalfWidth)
                )

                Text("\(Self.formatTimestamp(displayedTime)) / \(Self.formatTimestamp(duration))")
                    .font(.callout.monospacedDigit().weight(.semibold))
                    .fixedSize()
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .glassBackgroundEffect(in: Capsule())
                    .position(x: clampedCenterX, y: geometry.size.height / 2)
                    .opacity(isScrubbing && duration > 0 ? 1 : 0)
            }
            .frame(height: 44)
            .padding(.leading, 228)
            .padding(.trailing, 92)
            .allowsHitTesting(false)

            // Single floating transport capsule: skip/play controls, scrubber, and close.
            HStack(spacing: 20) {
                HStack(spacing: 8) {
                    Button {
                        onSkipBackward()
                    } label: {
                        Image(systemName: "gobackward.10")
                            .font(.title2.weight(.medium))
                            .frame(width: 52, height: 52)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip back 10 seconds")

                    Button {
                        onTogglePlayback()
                    } label: {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.title.weight(.semibold))
                            .frame(width: 64, height: 64)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .background(.white.opacity(0.16), in: Circle())
                    .accessibilityLabel(isPlaying ? "Pause" : "Play")

                    Button {
                        onSkipForward()
                    } label: {
                        Image(systemName: "goforward.10")
                            .font(.title2.weight(.medium))
                            .frame(width: 52, height: 52)
                    }
                    .buttonStyle(.borderless)
                    .buttonBorderShape(.circle)
                    .accessibilityLabel("Skip forward 10 seconds")
                }

                Slider(
                    value: Binding(
                        get: { displayedTime },
                        set: onScrubChanged
                    ),
                    in: 0 ... max(duration, 1),
                    onEditingChanged: onScrubEditingChanged
                )
                .tint(.white)
                .disabled(duration <= 0)
                .frame(maxWidth: .infinity)

                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                }
                .buttonStyle(.borderless)
                .buttonBorderShape(.circle)
                .background(.white.opacity(0.12), in: Circle())
                .accessibilityLabel("Close")
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 14)
            .glassBackgroundEffect(in: Capsule())
        }
        .padding(.top, 8)
        .padding(.bottom, 8)
        .frame(width: 840)
        .foregroundStyle(.white)
    }
}

#Preview {
    ZStack {
        LinearGradient(
            colors: [.indigo.opacity(0.65), .purple.opacity(0.4), .black.opacity(0.8)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        StereoControlsBar(
            displayedTime: 84,
            duration: 760,
            isPlaying: true,
            isScrubbing: true,
            errorMessage: nil,
            onScrubChanged: { _ in },
            onScrubEditingChanged: { _ in },
            onSkipBackward: {},
            onTogglePlayback: {},
            onSkipForward: {},
            onClose: {}
        )
        .padding(40)
    }
    .frame(width: 960, height: 260)
}
