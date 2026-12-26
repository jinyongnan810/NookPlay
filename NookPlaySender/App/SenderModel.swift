//
//  SenderModel.swift
//  NookPlaySender
//

import AppKit
import CoreMedia
import Foundation
import NookPlayStreamProtocol
import Observation
import Synchronization

/// Main-actor coordinator managing capture sources, streaming lifecycle, and live telemetry.
@MainActor
@Observable
final class SenderModel {
    /// Lock-protected byte/frame counters incremented from capture and network threads.
    private nonisolated struct TelemetryCounters: Sendable {
        /// Encoded video frames emitted since the last stats tick.
        var videoFrames = 0
        /// Encoded video bytes emitted since the last stats tick.
        var videoBytes = 0
        /// Encoded audio bytes emitted since the last stats tick.
        var audioBytes = 0
        /// Cumulative video frames dropped due to receiver backpressure.
        var droppedFrames = 0
    }

    /// Reference wrapper around `Mutex<TelemetryCounters>` so real-time closures share one counter instance.
    private final nonisolated class TelemetryBox: Sendable {
        /// Synchronized rolling counters updated from capture and network threads.
        private let state = Mutex(TelemetryCounters())

        /// Records one encoded video frame and its byte size.
        func recordVideoFrame(byteCount: Int) {
            state.withLock { counters in
                counters.videoFrames += 1
                counters.videoBytes += byteCount
            }
        }

        /// Records one encoded audio access unit and its byte size.
        func recordAudioFrame(byteCount: Int) {
            state.withLock { counters in
                counters.audioBytes += byteCount
            }
        }

        /// Records one dropped video frame due to receiver backpressure.
        func recordDroppedFrame() {
            state.withLock { counters in
                counters.droppedFrames += 1
            }
        }

        /// Resets all counters prior to starting a new stream.
        func reset() {
            state.withLock { counters in
                counters = TelemetryCounters()
            }
        }

        /// Returns the last interval's counters and zeroes per-second accumulators.
        func takeIntervalSnapshot() -> TelemetryCounters {
            state.withLock { counters in
                let copy = counters
                counters.videoFrames = 0
                counters.videoBytes = 0
                counters.audioBytes = 0
                return copy
            }
        }
    }

    /// Late-bound references allowing `StreamServer` and `AudioEncoder` callbacks to avoid capturing `self`.
    private final nonisolated class EncoderRelay: Sendable {
        /// Late-bound video encoder reference for receiver keyframe requests.
        let video = Mutex<VideoEncoder?>(nil)
        /// Late-bound audio encoder reference for reading the AAC magic cookie.
        let audio = Mutex<AudioEncoder?>(nil)
    }

    // MARK: Observable UI State

    /// Active source category tab shown in the menu bar picker.
    var selectedCategory: CaptureSourceCategory = .display
    /// Currently selected display, window, or application source.
    var selectedSource: CaptureSourceItem?
    /// Active resolution and frame-rate preset.
    var selectedPreset: StreamPreset = .p1080_60
    /// Whether system or per-app audio should be captured alongside video.
    var isAudioEnabled = true
    /// Full list of shareable displays, windows, and running apps.
    private(set) var sources: [CaptureSourceItem] = []
    /// Indicates whether the app is currently capturing and advertising on the LAN.
    private(set) var isStreaming = false
    /// Indicates whether start/stop/refresh work is currently in progress.
    private(set) var isBusy = false
    /// Indicates whether macOS denied Screen Recording permission.
    private(set) var needsScreenRecordingPermission = false
    /// Latest user-facing error message, if any operation failed.
    private(set) var errorMessage: String?
    /// Live telemetry snapshot displayed in the menu bar popover.
    private(set) var stats = SenderStreamStats()

    // MARK: Private Dependencies

    /// Queries and resolves `ScreenCaptureKit` content filters.
    @ObservationIgnored
    private let sourceProvider = CaptureSourceProvider()
    /// Thread-safe telemetry counters sampled once per second on the main actor.
    @ObservationIgnored
    private let telemetry = TelemetryBox()
    /// Active video encoder created during model initialization.
    @ObservationIgnored
    private var videoEncoder: VideoEncoder!
    /// Active audio encoder created during model initialization.
    @ObservationIgnored
    private var audioEncoder: AudioEncoder!
    /// Active Bonjour + TCP LAN stream server.
    @ObservationIgnored
    private var streamServer: StreamServer!
    /// Active `ScreenCaptureKit` capture session manager.
    @ObservationIgnored
    private var captureService: ScreenCaptureService!
    /// Activity assertion preventing App Nap from throttling capture while running in the menu bar.
    @ObservationIgnored
    private var activityToken: NSObjectProtocol?
    /// Repeating task sampling telemetry counters every second while streaming.
    @ObservationIgnored
    private var statsTask: Task<Void, Never>?
    /// Title of the currently projected source.
    @ObservationIgnored
    private var activeSourceTitle = ""
    /// Tracks whether the audio magic cookie has already been pushed into the hello message.
    @ObservationIgnored
    private var didPublishAudioCookie = false

    // MARK: Initialization

    /// Wires capture, hardware encoding, and LAN networking callbacks together.
    init() {
        // Step 1: Prepare thread-safe telemetry and late-bound encoder relays without capturing `self`.
        let telemetryRef = telemetry
        let relay = EncoderRelay()

        // Step 2: Create the LAN stream server before the encoders so they can broadcast directly.
        let server = StreamServer(
            onRequestKeyframe: {
                let encoder = relay.video.withLock { $0 }
                encoder?.requestKeyframe()
            },
            onClientsChanged: { [weak self] clients in
                Task { @MainActor [weak self] in
                    self?.stats.connectedClients = clients
                }
            },
            onFrameDropped: {
                telemetryRef.recordDroppedFrame()
            },
            onServerError: { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.errorMessage = "Network error: \(message)"
                }
            }
        )

        // Step 3: Wire hardware encoders straight to the server broadcast path.
        let vEncoder = VideoEncoder { chunk in
            telemetryRef.recordVideoFrame(byteCount: chunk.naluData.count)
            server.broadcast(video: chunk)
        }
        relay.video.withLock { $0 = vEncoder }

        let aEncoder = AudioEncoder { [weak self] chunk in
            telemetryRef.recordAudioFrame(byteCount: chunk.data.count)
            server.broadcast(audio: chunk)
            if let cookie = relay.audio.withLock({ $0?.magicCookieBase64 }) {
                self?.publishAudioCookieIfNeeded(cookie)
            }
        }
        relay.audio.withLock { $0 = aEncoder }

        // Step 4: Wire ScreenCaptureKit output straight to the encoders.
        let capture = ScreenCaptureService(
            onVideoSample: { sampleBuffer, preset in
                vEncoder.encode(sampleBuffer: sampleBuffer, preset: preset)
            },
            onAudioSample: { sampleBuffer in
                aEncoder.encode(sampleBuffer: sampleBuffer)
            },
            onStreamStopped: { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self else {
                        return
                    }

                    errorMessage = "Capture stopped: \(error.localizedDescription)"
                    await stopStreaming()
                }
            }
        )

        // Step 5: Store references on the main-actor model for lifecycle control.
        streamServer = server
        videoEncoder = vEncoder
        audioEncoder = aEncoder
        captureService = capture
    }

    // MARK: Derived Properties

    /// Sources matching the currently selected category tab.
    var filteredSources: [CaptureSourceItem] {
        sources.filter { $0.category == selectedCategory }
    }

    /// Short status headline displayed in the popover header.
    var statusText: String {
        if !isStreaming {
            return "Ready"
        }

        if stats.connectedClients.isEmpty {
            return "Waiting for Vision Pro…"
        }

        if stats.connectedClients.count == 1, let first = stats.connectedClients.first {
            return "Streaming to \(first)"
        }

        return "Streaming to \(stats.connectedClients.count) devices"
    }

    // MARK: Actions

    /// Refreshes capturable displays, windows, and running applications.
    func refreshSources() async {
        guard !isBusy else {
            return
        }

        isBusy = true
        defer { isBusy = false }

        do {
            let fetched = try await sourceProvider.fetchSources()
            sources = fetched
            needsScreenRecordingPermission = false
            errorMessage = nil

            // Keep existing selection when still valid; otherwise pick the first visible source.
            if let current = selectedSource,
               let updated = fetched.first(where: { $0.id == current.id })
            {
                selectedSource = updated
            } else {
                selectedSource = fetched.first(where: { $0.category == selectedCategory }) ?? fetched.first
            }
        } catch {
            sources = []
            needsScreenRecordingPermission = true
            errorMessage = "Allow Screen & System Audio Recording for NookPlay Sender in System Settings."
        }
    }

    /// Starts capturing the selected source and advertising the stream on the local network.
    func startStreaming() async {
        // Step 1: Ensure a valid source is selected before touching capture or networking.
        if sources.isEmpty {
            await refreshSources()
        }

        guard let source = selectedSource ?? filteredSources.first ?? sources.first else {
            if !needsScreenRecordingPermission {
                errorMessage = "Select a display, window, or app to project."
            }
            return
        }

        selectedSource = source
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }

        do {
            // Step 2: Resolve the SCContentFilter and clamp pixel dimensions to the active preset.
            let capture = try await sourceProvider.resolveCapture(for: source, preset: selectedPreset)
            activeSourceTitle = capture.title
            didPublishAudioCookie = false
            resetTelemetry()

            // Step 3: Start Bonjour advertisement and TCP server before capture emits keyframes.
            let hello = makeHelloMessage(width: capture.width, height: capture.height)
            try streamServer.start(hello: hello)

            // Step 4: Start ScreenCaptureKit capture and prevent App Nap throttling.
            try await captureService.start(
                capture: capture,
                preset: selectedPreset,
                audioEnabled: isAudioEnabled
            )
            beginActivityAssertion()
            stats.width = capture.width
            stats.height = capture.height
            isStreaming = true
            startStatsLoop()
        } catch {
            streamServer.stop()
            await captureService.stop()
            videoEncoder.invalidate()
            audioEncoder.invalidate()
            errorMessage = error.localizedDescription
        }
    }

    /// Stops capture, tears down encoders, and disconnects all receivers.
    func stopStreaming() async {
        statsTask?.cancel()
        statsTask = nil
        await captureService.stop()
        videoEncoder.invalidate()
        audioEncoder.invalidate()
        streamServer.stop()
        endActivityAssertion()
        isStreaming = false
        didPublishAudioCookie = false
        stats = SenderStreamStats()
    }

    /// Switches the active source, updating the live stream seamlessly when already streaming.
    func selectSource(_ source: CaptureSourceItem) {
        selectedSource = source
        guard isStreaming else {
            return
        }

        Task {
            await applyLiveConfigurationUpdate()
        }
    }

    /// Re-applies the current source, preset, and audio setting while streaming.
    func applyLiveConfigurationUpdate() async {
        guard isStreaming, let source = selectedSource else {
            return
        }

        do {
            let capture = try await sourceProvider.resolveCapture(for: source, preset: selectedPreset)
            activeSourceTitle = capture.title
            didPublishAudioCookie = false
            try await captureService.update(
                capture: capture,
                preset: selectedPreset,
                audioEnabled: isAudioEnabled
            )
            if !isAudioEnabled {
                audioEncoder.invalidate()
            }
            stats.width = capture.width
            stats.height = capture.height
            videoEncoder.requestKeyframe()
            streamServer.updateHello(makeHelloMessage(width: capture.width, height: capture.height))
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Opens macOS Screen & System Audio Recording privacy settings.
    func openScreenRecordingSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") else {
            return
        }

        NSWorkspace.shared.open(url)
    }

    // MARK: Private Helpers

    /// Builds a `StreamHelloMessage` describing the active Mac capture configuration.
    private func makeHelloMessage(width: Int, height: Int) -> StreamHelloMessage {
        StreamHelloMessage(
            deviceName: Host.current().localizedName ?? "Mac",
            sourceTitle: activeSourceTitle,
            width: width,
            height: height,
            fps: selectedPreset.fps,
            videoCodec: videoEncoder.activeCodec,
            audioEnabled: isAudioEnabled,
            audioCodec: isAudioEnabled ? .aacLC : nil,
            audioSampleRate: isAudioEnabled ? StreamProtocolConstants.audioSampleRate : nil,
            audioChannelCount: isAudioEnabled ? StreamProtocolConstants.audioChannelCount : nil,
            audioMagicCookieBase64: isAudioEnabled ? audioEncoder.magicCookieBase64 : nil
        )
    }

    /// Pushes an updated hello once the AAC converter exposes its magic cookie.
    private nonisolated func publishAudioCookieIfNeeded(_ cookie: String) {
        Task { @MainActor [weak self] in
            guard let self, isStreaming, !self.didPublishAudioCookie, isAudioEnabled else {
                return
            }

            didPublishAudioCookie = true
            let hello = StreamHelloMessage(
                deviceName: Host.current().localizedName ?? "Mac",
                sourceTitle: activeSourceTitle,
                width: stats.width,
                height: stats.height,
                fps: selectedPreset.fps,
                videoCodec: videoEncoder.activeCodec,
                audioEnabled: true,
                audioCodec: .aacLC,
                audioSampleRate: StreamProtocolConstants.audioSampleRate,
                audioChannelCount: StreamProtocolConstants.audioChannelCount,
                audioMagicCookieBase64: cookie
            )
            streamServer.updateHello(hello)
        }
    }

    /// Acquires a macOS activity token so background scheduling does not stall capture callbacks.
    private func beginActivityAssertion() {
        guard activityToken == nil else {
            return
        }

        activityToken = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleSystemSleepDisabled],
            reason: "Streaming screen and audio to NookPlay on Apple Vision Pro"
        )
    }

    /// Releases the activity assertion when streaming ends.
    private func endActivityAssertion() {
        if let activityToken {
            ProcessInfo.processInfo.endActivity(activityToken)
            self.activityToken = nil
        }
    }

    /// Clears all rolling telemetry counters before starting a new stream.
    private func resetTelemetry() {
        telemetry.reset()
    }

    /// Starts a 1-second timer updating live FPS, bitrate, and drop counters.
    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else {
                    return
                }

                let snapshot = telemetry.takeIntervalSnapshot()

                stats.fps = snapshot.videoFrames
                stats.videoKbps = (snapshot.videoBytes * 8) / 1000
                stats.audioKbps = (snapshot.audioBytes * 8) / 1000
                stats.droppedFrames = snapshot.droppedFrames
            }
        }
    }
}
