//
//  MKVPlayerView.swift
//  NookPlay
//
//  Created by Codex on 2026/12/29.
//

import AetherEngine
import AVKit
import SwiftUI

/// Fullscreen playback UI for MKV files powered by `AetherEngine`.
///
/// When AetherEngine selects its native loopback route (`currentAVPlayer != nil`), this view
/// delegates directly to `SystemVideoPlayer` so Nook docking, light spill, seat controls, and
/// 180° SBS VR work identically to standard videos. When a codec requires software decoding, it
/// renders `AetherPlayerSurface` with custom glass transport controls (and docks that surface
/// inside the Nook RealityKit space when the theater environment is opened).
struct MKVPlayerView: View {
    // MARK: Constants

    /// Inactivity delay before floating software-player controls fade out.
    private static let controlsAutoHideDelay: Duration = .seconds(4)

    // MARK: Environment

    /// Shared app state coordinating immersive theater spaces and session teardown.
    @Environment(AppModel.self) private var appModel
    /// Dismiss action closing the fullscreen player cover.
    @Environment(\.dismiss) private var dismiss
    /// System action opening the player immersive space.
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    /// System action closing the player immersive space.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace
    /// System action hiding the main window during unobstructed stereo VR playback.
    @Environment(\.dismissWindow) private var dismissWindow
    /// Current scene lifecycle phase used to persist resume progress.
    @Environment(\.scenePhase) private var scenePhase

    // MARK: State

    /// View model driving the `AetherEngine` MKV playback session.
    @State private var viewModel: MKVPlayerViewModel
    /// Whether the software-route overlay transport bar is visible.
    @State private var areControlsVisible = true
    /// Pending task that fades out software-route controls after inactivity.
    @State private var controlsAutoHideTask: Task<Void, Never>?
    /// Whether the user is actively dragging the software-route scrubber.
    @State private var isScrubbing = false
    /// Temporary scrubber value displayed while dragging.
    @State private var scrubbedTime: Double = 0

    // MARK: Initialization

    /// Creates an MKV player screen for an active playback session.
    init(viewModel: MKVPlayerViewModel) {
        _viewModel = State(initialValue: viewModel)
    }

    // MARK: Body

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            if let errorMessage = viewModel.errorMessage {
                errorOverlay(message: errorMessage)
            } else if viewModel.projectionMode.isStereoImmersive {
                stereoActiveOverlay
            } else if let nativePlayer = viewModel.currentAVPlayer, viewModel.usesNativeAVPlayer {
                // Keep bitmap subtitles inside `AVPlayerViewController.contentOverlayView` in both
                // windowed and docked Nook modes so they stay locked directly to the video plane.
                let bitmapOverlay: AnyView? = viewModel.shouldRenderOverlaySubtitles
                    ? AnyView(
                        GeometryReader { geometry in
                            let videoSize = aspectFittedSize(
                                aspectRatio: viewModel.videoAspectRatio,
                                in: geometry.size
                            )
                            MKVSubtitleOverlayView(
                                cues: viewModel.activeSubtitleCues,
                                containerWidth: videoSize.width
                            )
                            .frame(width: videoSize.width, height: videoSize.height)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                        }
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                    )
                    : nil

                SystemVideoPlayer(
                    player: nativePlayer,
                    videoGravity: .resizeAspect,
                    appModel: appModel,
                    showsSeatControls: appModel.isImmersiveSpacePresented && viewModel.projectionMode == .flat2D,
                    overlayContent: bitmapOverlay,
                    extraInfoTabs: nativeInfoTabs,
                    onWillEndFullScreenPresentation: closePlayer
                )
                .ignoresSafeArea()
                .overlay(alignment: .topTrailing) {
                    if !viewModel.nativeSubtitleRenditionsServed,
                       !viewModel.bitmapSubtitleTracks.isEmpty,
                       !appModel.isImmersiveSpacePresented
                    {
                        bitmapSubtitleMenu
                            .padding(20)
                    }
                }
            } else if viewModel.usesSoftwareSurface, appModel.isImmersiveSpacePresented {
                // Keep the transitioning window unobtrusive while Nook owns the video and controls.
                VStack(spacing: 16) {
                    ProgressView()
                    Button("Exit Nook", systemImage: "xmark") {
                        Task {
                            await dismissImmersiveSpace()
                        }
                    }
                    .buttonStyle(.bordered)
                }
                .foregroundStyle(.white)
            } else if let engine = viewModel.engine, viewModel.usesSoftwareSurface {
                softwareSurfaceView(engine: engine)
            } else {
                ProgressView("Preparing \(mediaKindLabel)…")
                    .controlSize(.large)
                    .foregroundStyle(.white)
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

            if viewModel.usesNativeAVPlayer {
                Button("180° SBS", systemImage: "view.3d") {
                    Task {
                        await enterStereoImmersiveMode(.sideBySide180)
                    }
                }
            }
        }
        .task {
            await viewModel.prepare()
            if viewModel.projectionMode.isStereoImmersive,
               viewModel.usesNativeAVPlayer,
               !appModel.isImmersiveSpacePresented
            {
                await enterStereoImmersiveMode(viewModel.projectionMode)
            }
        }
        .onDisappear {
            cancelControlsAutoHide()
            guard !appModel.isStereoWindowDismissed, !viewModel.projectionMode.isStereoImmersive else {
                return
            }

            viewModel.handleDisappear()
            appModel.endMKVPlayback(for: viewModel)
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

    // MARK: Subviews

    /// Error view with an explicit escape hatch back to the library.
    private func errorOverlay(message: String) -> some View {
        VStack(spacing: 24) {
            ContentUnavailableView {
                Label("\(mediaKindLabel) Playback Error", systemImage: "exclamationmark.triangle.fill")
            } description: {
                Text(message)
            }

            Button("Back to Library") {
                closePlayer()
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
    }

    /// Minimal control surface shown in the main window while 180° SBS VR is active.
    private var stereoActiveOverlay: some View {
        VStack(spacing: 20) {
            ContentUnavailableView {
                Label("\(viewModel.projectionMode.title) Active", systemImage: "view.3d")
            } description: {
                Text("Look around inside the immersive dome to view the stereoscopic video.")
            } actions: {
                HStack(spacing: 12) {
                    Button(
                        viewModel.isPlaying ? "Pause" : "Play",
                        systemImage: viewModel.isPlaying ? "pause.fill" : "play.fill"
                    ) {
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
    }

    /// Renders AetherEngine's software-decoded video surface with subtitle overlay and auto-hiding controls.
    private func softwareSurfaceView(engine: AetherEngine) -> some View {
        ZStack {
            GeometryReader { geometry in
                let videoSize = aspectFittedSize(
                    aspectRatio: viewModel.videoAspectRatio,
                    in: geometry.size
                )

                ZStack {
                    AetherPlayerSurface(engine: engine)

                    MKVSubtitleOverlayView(
                        cues: viewModel.activeSubtitleCues,
                        containerWidth: videoSize.width
                    )
                }
                .frame(width: videoSize.width, height: videoSize.height)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .contentShape(Rectangle())
                .onTapGesture {
                    toggleControlsVisibility()
                }
            }

            VStack {
                topBar
                Spacer()
                transportBar
            }
            .padding(24)
            .opacity(areControlsVisible ? 1 : 0)
            .allowsHitTesting(areControlsVisible)
            .animation(.easeInOut(duration: 0.2), value: areControlsVisible)
        }
        .onAppear {
            showControlsAndScheduleAutoHide()
        }
    }

    /// Computes an aspect-fitted rectangle centered inside `containerSize`.
    private func aspectFittedSize(aspectRatio: CGFloat, in containerSize: CGSize) -> CGSize {
        let safeAspect = max(aspectRatio, 0.1)
        let widthBasedHeight = containerSize.width / safeAspect
        if widthBasedHeight <= containerSize.height {
            return CGSize(width: containerSize.width, height: widthBasedHeight)
        }
        return CGSize(width: containerSize.height * safeAspect, height: containerSize.height)
    }

    /// Compact subtitle menu shown on native-loopback MKVs that include PGS/DVD/DVB bitmap subtitles.
    private var bitmapSubtitleMenu: some View {
        Menu {
            Button {
                viewModel.selectSubtitleTrack(index: nil)
            } label: {
                if viewModel.activeSubtitleTrackIndex == nil {
                    Label("Off", systemImage: "checkmark")
                } else {
                    Text("Off")
                }
            }

            ForEach(viewModel.bitmapSubtitleTracks) { track in
                Button {
                    viewModel.selectSubtitleTrack(index: track.id)
                } label: {
                    if viewModel.activeSubtitleTrackIndex == track.id {
                        Label(MKVPlayerViewModel.trackLabel(track), systemImage: "checkmark")
                    } else {
                        Text(MKVPlayerViewModel.trackLabel(track))
                    }
                }
            }
        } label: {
            Label("PGS", systemImage: "captions.bubble")
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
        }
        .buttonStyle(.borderless)
        .glassBackgroundEffect(in: Capsule())
        .accessibilityLabel("Bitmap subtitle tracks")
    }

    /// Top bar displaying the title, close action, and audio/subtitle track pickers.
    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                closePlayer()
            } label: {
                Image(systemName: "xmark")
                    .font(.body.weight(.semibold))
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .buttonBorderShape(.circle)
            .glassBackgroundEffect(in: Circle())
            .accessibilityLabel("Close video")

            Text(viewModel.mediaSource.title)
                .font(.headline)
                .lineLimit(1)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .glassBackgroundEffect(in: Capsule())

            Spacer()

            trackMenus

            Button {
                Task {
                    await toggleFlatImmersiveEnvironment()
                }
            } label: {
                Label(
                    appModel.isImmersiveSpacePresented ? "Close Nook" : "Nook",
                    systemImage: "vision.pro"
                )
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderless)
            .glassBackgroundEffect(in: Capsule())
        }
    }

    /// Audio and subtitle picker menus populated from FFmpeg track probing.
    @ViewBuilder
    private var trackMenus: some View {
        if viewModel.audioTracks.count > 1 {
            Menu {
                ForEach(viewModel.audioTracks) { track in
                    Button {
                        viewModel.selectAudioTrack(index: track.id)
                    } label: {
                        if viewModel.activeAudioTrackIndex == track.id {
                            Label(trackLabel(track), systemImage: "checkmark")
                        } else {
                            Text(trackLabel(track))
                        }
                    }
                }
            } label: {
                Image(systemName: "waveform")
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .glassBackgroundEffect(in: Circle())
            .accessibilityLabel("Audio tracks")
        }

        if !viewModel.discTitles.isEmpty || !viewModel.discChapters.isEmpty {
            Menu {
                if !viewModel.discTitles.isEmpty {
                    Section("Titles") {
                        ForEach(viewModel.discTitles) { title in
                            Button {
                                viewModel.selectDiscTitle(id: title.id)
                            } label: {
                                let label = "\(title.name) (\(Self.formatTimestamp(title.durationSeconds)))"
                                if viewModel.selectedDiscTitle?.id == title.id {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }
                    }
                }

                if !viewModel.discChapters.isEmpty {
                    Section("Chapters") {
                        ForEach(viewModel.discChapters) { chapter in
                            Button {
                                viewModel.selectDiscChapter(id: chapter.id)
                            } label: {
                                Text("\(Self.formatTimestamp(chapter.startSeconds))  \(chapter.name)")
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "opticaldisc")
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .glassBackgroundEffect(in: Circle())
            .accessibilityLabel("Disc titles and chapters")
        }

        if !viewModel.subtitleTracks.isEmpty {
            Menu {
                Button {
                    viewModel.selectSubtitleTrack(index: nil)
                } label: {
                    if viewModel.activeSubtitleTrackIndex == nil {
                        Label("Off", systemImage: "checkmark")
                    } else {
                        Text("Off")
                    }
                }

                ForEach(viewModel.subtitleTracks) { track in
                    Button {
                        viewModel.selectSubtitleTrack(index: track.id)
                    } label: {
                        if viewModel.activeSubtitleTrackIndex == track.id {
                            Label(trackLabel(track), systemImage: "checkmark")
                        } else {
                            Text(trackLabel(track))
                        }
                    }
                }
            } label: {
                Image(systemName: "captions.bubble")
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.borderless)
            .glassBackgroundEffect(in: Circle())
            .accessibilityLabel("Subtitle tracks")
        }
    }

    /// Floating glass transport capsule for software-decoded MKV playback.
    private var transportBar: some View {
        HStack(spacing: 16) {
            Button {
                viewModel.skip(by: -10)
                scheduleControlsAutoHide()
            } label: {
                Image(systemName: "gobackward.10")
                    .font(.title3.weight(.medium))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Skip back 10 seconds")

            Button {
                viewModel.togglePlayback()
                scheduleControlsAutoHide()
            } label: {
                Image(systemName: viewModel.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title2.weight(.semibold))
                    .frame(width: 52, height: 52)
            }
            .buttonStyle(.borderless)
            .buttonBorderShape(.circle)
            .background(.white.opacity(0.16), in: Circle())
            .accessibilityLabel(viewModel.isPlaying ? "Pause" : "Play")

            Button {
                viewModel.skip(by: 10)
                scheduleControlsAutoHide()
            } label: {
                Image(systemName: "goforward.10")
                    .font(.title3.weight(.medium))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .buttonBorderShape(.circle)
            .accessibilityLabel("Skip forward 10 seconds")

            Text(Self.formatTimestamp(displayedTime))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .trailing)

            Slider(
                value: Binding(
                    get: { displayedTime },
                    set: { scrubbedTime = $0 }
                ),
                in: 0 ... max(viewModel.duration, 1),
                onEditingChanged: { editing in
                    if editing {
                        cancelControlsAutoHide()
                        scrubbedTime = viewModel.currentTime
                        isScrubbing = true
                    } else {
                        let target = scrubbedTime
                        isScrubbing = false
                        viewModel.seek(to: target)
                        scheduleControlsAutoHide()
                    }
                }
            )
            .disabled(viewModel.duration <= 0)

            Text(Self.formatTimestamp(viewModel.duration))
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 52, alignment: .leading)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .glassBackgroundEffect(in: Capsule())
    }

    // MARK: Actions & Helpers

    /// Custom info tabs mounted inside `AVPlayerViewController.customInfoViewControllers`.
    private var nativeInfoTabs: [PlayerInfoTab] {
        var tabs: [PlayerInfoTab] = []

        if viewModel.audioTracks.count > 1 {
            let height = min(360, max(140, CGFloat(viewModel.audioTracks.count) * 62 + 32))
            tabs.append(
                PlayerInfoTab(
                    title: "Audio",
                    preferredSize: CGSize(width: 440, height: height),
                    content: AnyView(MKVAudioTracksInfoView(viewModel: viewModel))
                )
            )
        }

        if !viewModel.discTitles.isEmpty || !viewModel.discChapters.isEmpty {
            let rowCount = viewModel.discTitles.count + viewModel.discChapters.count
            let height = min(440, max(200, CGFloat(rowCount) * 54 + 80))
            tabs.append(
                PlayerInfoTab(
                    title: "Disc",
                    preferredSize: CGSize(width: 440, height: height),
                    content: AnyView(MKVDiscInfoView(viewModel: viewModel))
                )
            )
        }

        return tabs
    }

    /// Human-readable media format label matching the active disc or MKV source.
    private var mediaKindLabel: String {
        if let discKind = viewModel.mediaSource.discDescriptor?.kind {
            return discKind == .bluray ? "Blu-ray" : "DVD"
        }
        if viewModel.mediaSource.playbackID.sourceType == .disc {
            return "Disc"
        }
        return "MKV"
    }

    /// Returns the scrubber position while dragging, otherwise the active playback timestamp.
    private var displayedTime: Double {
        let upper = max(viewModel.duration, 1)
        let raw = isScrubbing ? scrubbedTime : viewModel.currentTime
        return min(max(raw, 0), upper)
    }

    /// Formats a track label using the shared `MKVPlayerViewModel` helper.
    private func trackLabel(_ track: TrackInfo) -> String {
        MKVPlayerViewModel.trackLabel(track)
    }

    /// Formats a playback timestamp in seconds as `m:ss` or `h:mm:ss`.
    private static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else {
            return "0:00"
        }

        let total = Int(seconds.rounded(.down))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let remaining = total % 60

        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, remaining)
        }
        return String(format: "%d:%02d", minutes, remaining)
    }

    /// Toggles overlay control visibility for software-decoded playback.
    private func toggleControlsVisibility() {
        if areControlsVisible {
            cancelControlsAutoHide()
            areControlsVisible = false
        } else {
            showControlsAndScheduleAutoHide()
        }
    }

    /// Reveals software-player controls and schedules inactivity fade-out.
    private func showControlsAndScheduleAutoHide() {
        areControlsVisible = true
        scheduleControlsAutoHide()
    }

    /// Restarts the inactivity countdown to fade out software-player controls.
    private func scheduleControlsAutoHide() {
        cancelControlsAutoHide()
        guard !isScrubbing else {
            return
        }

        controlsAutoHideTask = Task {
            try? await Task.sleep(for: Self.controlsAutoHideDelay)
            guard !Task.isCancelled else {
                return
            }

            await MainActor.run {
                guard !isScrubbing else {
                    return
                }
                areControlsVisible = false
            }
        }
    }

    /// Cancels any pending control fade-out task.
    private func cancelControlsAutoHide() {
        controlsAutoHideTask?.cancel()
        controlsAutoHideTask = nil
    }

    /// Toggles the flat 2D Nook theater environment.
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

        var isSpaceReady = appModel.isImmersiveSpacePresented
        if !isSpaceReady {
            let result = await openImmersiveSpace(id: AppModel.playerImmersiveSpaceID)
            isSpaceReady = result == .opened
        }

        // On the software route, hide the main window so only the Nook screen and floating
        // theater controls remain visible (matching the native docked Nook experience).
        if isSpaceReady, viewModel.usesSoftwareSurface {
            appModel.markStereoWindowDismissed()
            dismissWindow(id: AppModel.mainWindowID)
        }
    }

    /// Opens the 180° SBS VR dome for native-loopback MKV playback.
    private func enterStereoImmersiveMode(_ mode: StereoProjectionMode) async {
        guard viewModel.usesNativeAVPlayer else {
            return
        }

        if appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        appModel.playerImmersionStyle = .mixed
        let wasAlreadyStereo = viewModel.projectionMode.isStereoImmersive
        viewModel.setProjectionMode(mode)

        if !wasAlreadyStereo {
            try? await Task.sleep(for: .milliseconds(250))
        }

        viewModel.play()
        var isSpaceReady = appModel.isImmersiveSpacePresented
        if !isSpaceReady {
            let result = await openImmersiveSpace(id: AppModel.playerImmersiveSpaceID)
            isSpaceReady = result == .opened
        }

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

    /// Stops MKV playback, clears shared session state, and dismisses the cover.
    private func closePlayer() {
        viewModel.setProjectionMode(.flat2D)
        viewModel.handleDisappear()
        appModel.endMKVPlayback(for: viewModel)
        dismiss()
    }
}
