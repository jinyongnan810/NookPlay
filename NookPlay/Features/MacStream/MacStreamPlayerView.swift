//
//  MacStreamPlayerView.swift
//  NookPlay
//

import AVFoundation
import SwiftUI

/// Fullscreen receiver window displaying a live Mac screen/app stream with auto-hiding controls.
struct MacStreamPlayerView: View {
    // MARK: Constants

    /// Auto-hide delay before the floating overlay capsule fades out during playback.
    private static let controlsAutoHideDelay: Duration = .seconds(4)

    // MARK: Environment

    /// Shared app state coordinating immersive space transitions and dismissal.
    @Environment(AppModel.self) private var appModel
    /// Dismisses the fullscreen stream cover.
    @Environment(\.dismiss) private var dismiss
    /// Opens the dedicated RealityKit Void Space environment for the Mac stream.
    @Environment(\.openImmersiveSpace) private var openImmersiveSpace
    /// Closes the dedicated RealityKit Void Space environment.
    @Environment(\.dismissImmersiveSpace) private var dismissImmersiveSpace

    // MARK: State

    /// Active Mac stream session receiving video and audio.
    let session: MacStreamSession
    /// Whether the floating glass control overlay is currently visible.
    @State private var areControlsVisible = true
    /// Pending task fading controls out after inactivity.
    @State private var hideTask: Task<Void, Never>?

    // MARK: Body

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if session.isImmersiveMode {
                immersivePlaceholder
            } else if session.isCinemaMode {
                cinemaContent
            } else {
                MacStreamDisplayView(session: session)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        toggleControls()
                    }
            }

            if case let .failed(message) = session.connectionState {
                failureOverlay(message: message)
            } else if session.connectionState == .connecting {
                connectingOverlay
            }

            if !session.isImmersiveMode, !session.isCinemaMode {
                overlayBar
            }
        }
        .immersiveEnvironmentPicker {
            Button(session.isCinemaMode ? "Low-Latency Window" : "OS Environment (Cinema)", systemImage: session.isCinemaMode ? "bolt.fill" : "mountain.2") {
                session.setCinemaMode(!session.isCinemaMode)
            }

            Button("Void Space", systemImage: "vision.pro") {
                Task {
                    await enterImmersiveMode()
                }
            }
        }
        .task {
            session.start()
            scheduleAutoHide()
        }
        .onDisappear {
            hideTask?.cancel()
            guard !session.isImmersiveMode else {
                return
            }

            session.stop()
            appModel.endMacStream(for: session)
        }
    }

    // MARK: Subviews

    /// Plays the live loopback HLS stream inside `AVPlayerViewController` for native OS Environment docking.
    @ViewBuilder
    private var cinemaContent: some View {
        if let cinemaPlayer = session.cinemaPlayer {
            SystemVideoPlayer(
                player: cinemaPlayer,
                videoGravity: .resizeAspect,
                onWillEndFullScreenPresentation: closeStream
            )
            .ignoresSafeArea()
        } else if let errorMessage = session.cinemaErrorMessage {
            VStack(spacing: 16) {
                ContentUnavailableView {
                    Label("Cinema Mode Error", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(errorMessage)
                }

                HStack(spacing: 12) {
                    Button("Use Low-Latency Window") {
                        session.setCinemaMode(false)
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Close") {
                        closeStream()
                    }
                    .buttonStyle(.bordered)
                }
            }
            .foregroundStyle(.white)
        } else if session.connectionState == .connected {
            VStack(spacing: 14) {
                ProgressView()
                    .tint(.white)
                Text("Preparing OS Environment stream…")
                    .font(.callout)
                    .foregroundStyle(.white.opacity(0.9))

                Button("Switch to Low-Latency Window") {
                    session.setCinemaMode(false)
                }
                .buttonStyle(.bordered)
            }
        }
    }

    /// Shown in the main window while the Mac stream is projected inside Void Space.
    private var immersivePlaceholder: some View {
        ContentUnavailableView {
            Label("Projecting in Environment", systemImage: "vision.pro")
        } description: {
            Text("\(session.metadata.deviceName) — \(session.metadata.sourceTitle)")
        } actions: {
            HStack(spacing: 12) {
                Button(session.isMuted ? "Unmute" : "Mute", systemImage: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill") {
                    session.toggleMute()
                }
                .buttonStyle(.bordered)

                Button("Return to Window") {
                    Task {
                        await exitImmersiveMode()
                    }
                }
                .buttonStyle(.borderedProminent)

                Button("Disconnect", role: .destructive) {
                    closeStream()
                }
                .buttonStyle(.bordered)
            }
        }
        .foregroundStyle(.white)
    }

    /// Subtle loading badge while waiting for the TCP handshake.
    private var connectingOverlay: some View {
        VStack(spacing: 12) {
            ProgressView()
                .tint(.white)
            Text("Connecting to \(session.sender.name)…")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.9))
        }
        .padding(24)
        .glassBackgroundEffect(in: RoundedRectangle(cornerRadius: 20))
    }

    /// Error view providing Retry and Close actions when a stream drops.
    private func failureOverlay(message: String) -> some View {
        VStack(spacing: 16) {
            ContentUnavailableView {
                Label("Stream Disconnected", systemImage: "wifi.exclamationmark")
            } description: {
                Text(message)
            }

            HStack(spacing: 12) {
                Button("Reconnect") {
                    session.start()
                }
                .buttonStyle(.borderedProminent)

                Button("Close") {
                    closeStream()
                }
                .buttonStyle(.bordered)
            }
        }
        .foregroundStyle(.white)
    }

    /// Floating glass control capsule showing title, live stats, and quick actions.
    private var overlayBar: some View {
        VStack {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.metadata.sourceTitle)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)

                    HStack(spacing: 8) {
                        Text(session.metadata.deviceName)
                        Text("·")
                        Text("\(session.stats.fps) fps")
                        Text("·")
                        Text(String(format: "%.1f Mbps", Double(session.stats.videoKbps) / 1000.0))
                        if let rtt = session.stats.rttMilliseconds {
                            Text("·")
                            Text("\(rtt) ms")
                        }
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }

                Spacer()

                Button {
                    session.toggleMute()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(session.isMuted ? "Unmute" : "Mute")

                Button {
                    session.requestKeyframe()
                    scheduleAutoHide()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Refresh stream")

                Button {
                    session.setCinemaMode(true)
                    hideTask?.cancel()
                } label: {
                    Image(systemName: "mountain.2")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("OS Environment (Cinema)")

                Button {
                    Task {
                        await enterImmersiveMode()
                    }
                } label: {
                    Image(systemName: "vision.pro")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Project in Void Space")

                Button {
                    closeStream()
                } label: {
                    Image(systemName: "xmark")
                        .fontWeight(.semibold)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Disconnect")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .glassBackgroundEffect(in: Capsule())
            .frame(maxWidth: 720)
            .padding(.top, 24)
            .padding(.horizontal, 24)

            Spacer()
        }
        .opacity(areControlsVisible ? 1 : 0)
        .allowsHitTesting(areControlsVisible)
        .animation(.easeInOut(duration: 0.25), value: areControlsVisible)
    }

    // MARK: Actions

    /// Toggles overlay visibility and refreshes the auto-hide countdown.
    private func toggleControls() {
        areControlsVisible.toggle()
        if areControlsVisible {
            scheduleAutoHide()
        } else {
            hideTask?.cancel()
        }
    }

    /// Restarts the inactivity timer that fades the overlay out.
    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(for: Self.controlsAutoHideDelay)
            guard !Task.isCancelled else {
                return
            }

            await MainActor.run {
                if session.connectionState == .connected {
                    areControlsVisible = false
                }
            }
        }
    }

    /// Routes the Mac stream into NookPlay's Void Space RealityKit environment.
    private func enterImmersiveMode() async {
        hideTask?.cancel()
        if appModel.isImmersiveSpacePresented || appModel.isWebImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }

        session.setImmersiveMode(true)
        let result = await openImmersiveSpace(id: AppModel.macImmersiveSpaceID)
        if result != .opened {
            session.setImmersiveMode(false)
        }
    }

    /// Exits Void Space and returns video to the flat window display layer.
    private func exitImmersiveMode() async {
        session.setImmersiveMode(false)
        if appModel.isMacImmersiveSpacePresented {
            await dismissImmersiveSpace()
        }
    }

    /// Stops the session, dismisses any immersive space, and closes the cover.
    private func closeStream() {
        hideTask?.cancel()
        let wasImmersive = appModel.isMacImmersiveSpacePresented
        session.stop()
        appModel.endMacStream(for: session)
        if wasImmersive {
            Task {
                await dismissImmersiveSpace()
            }
        }
        dismiss()
    }
}
