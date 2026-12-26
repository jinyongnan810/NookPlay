//
//  MacStreamSession.swift
//  NookPlay
//

import AVFoundation
import AVKit
import CoreMedia
import Foundation
import NookPlayStreamProtocol
import Observation
import Synchronization
import UIKit

/// Coordinates a live Mac streaming session across networking, audio, windowed video, and RealityKit.
@MainActor
@Observable
final class MacStreamSession: Identifiable {
    /// Lock-protected counters incremented on the high-priority network receive queue.
    private nonisolated struct Counters: Sendable {
        /// Video frames received since the last telemetry tick.
        var videoFrames = 0
        /// Video payload bytes received since the last telemetry tick.
        var videoBytes = 0
        /// Audio payload bytes received since the last telemetry tick.
        var audioBytes = 0
        /// Latest round-trip latency in milliseconds measured via ping/pong.
        var rttMilliseconds: Int?
    }

    /// Reference wrapper sharing `Mutex<Counters>` across network callbacks and the UI stats loop.
    private final nonisolated class CountersBox: Sendable {
        /// Synchronized rolling counters.
        private let state = Mutex(Counters())

        /// Records an incoming video frame and byte size.
        func recordVideo(byteCount: Int) {
            state.withLock { counters in
                counters.videoFrames += 1
                counters.videoBytes += byteCount
            }
        }

        /// Records an incoming audio access unit and byte size.
        func recordAudio(byteCount: Int) {
            state.withLock { counters in
                counters.audioBytes += byteCount
            }
        }

        /// Stores the latest RTT measurement in milliseconds.
        func setRTT(_ milliseconds: Int) {
            state.withLock { counters in
                counters.rttMilliseconds = milliseconds
            }
        }

        /// Reads and resets per-second byte/frame accumulators.
        func takeSnapshot() -> Counters {
            state.withLock { counters in
                let copy = counters
                counters.videoFrames = 0
                counters.videoBytes = 0
                counters.audioBytes = 0
                return copy
            }
        }
    }

    /// Thread-safe video routing state accessed directly on the network receive queue.
    private final nonisolated class VideoPipeline: Sendable {
        /// Mutable decoder state guarded by `Mutex`.
        struct State {
            /// Current CoreMedia format description built from the sender's parameter sets.
            var formatDescription: CMVideoFormatDescription?
            /// Wait for an IDR keyframe before feeding frames to a freshly attached renderer.
            var waitingForKeyframe = true
            /// Whether RealityKit immersive mode is active instead of the flat display layer.
            var isImmersiveMode = false
            /// Whether loopback HLS + `AVPlayerViewController` OS Environment mode is active.
            var isCinemaMode = true
            /// Weakly retained video renderer extracted on the main actor from `AVSampleBufferDisplayLayer`.
            weak var videoRenderer: AVSampleBufferVideoRenderer?
        }

        /// Mutex protecting format description and target renderer routing.
        let state = Mutex(State())
        /// RealityKit texture renderer used while `isImmersiveMode` is `true`.
        let screenRenderer = MacStreamScreenRenderer()
        /// Loopback HLS bridge feeding `AVPlayerViewController` while `isCinemaMode` is `true`.
        let hlsBridge: MacStreamHLSBridge

        /// Creates a video pipeline wired to the supplied Cinema HLS callbacks.
        init(
            onPlaylistReady: @escaping @Sendable (URL) -> Void,
            onHLSError: @escaping @Sendable (String) -> Void
        ) {
            hlsBridge = MacStreamHLSBridge(
                onPlaylistReady: onPlaylistReady,
                onError: onHLSError
            )
        }

        /// Installs a newly received video codec parameter-set record.
        func updateConfig(_ configData: Data) {
            guard let (formatDescription, _) = MacStreamSampleBufferBuilder.makeVideoFormatDescription(from: configData) else {
                return
            }

            state.withLock { state in
                state.formatDescription = formatDescription
            }
            hlsBridge.updateVideoFormat(formatDescription)
        }

        /// Returns the latest decoded `CMVideoFormatDescription`, if received.
        var currentFormatDescription: CMVideoFormatDescription? {
            state.withLock { $0.formatDescription }
        }

        /// Returns whether OS Environment (Cinema HLS) mode is currently enabled.
        var isCinemaMode: Bool {
            state.withLock { $0.isCinemaMode }
        }

        /// Routes an incoming video frame to Cinema HLS, the RealityKit screen, or the flat display layer.
        ///
        /// - Returns: `true` if a decode failure occurred and the caller should request a keyframe.
        func enqueue(_ frame: IncomingVideoFrame) -> Bool {
            let (formatDescription, isImmersive, isCinema, videoRenderer, shouldDrop) = state.withLock { state -> (CMVideoFormatDescription?, Bool, Bool, AVSampleBufferVideoRenderer?, Bool) in
                guard let format = state.formatDescription else {
                    return (nil, state.isImmersiveMode, state.isCinemaMode, state.videoRenderer, true)
                }

                if state.waitingForKeyframe {
                    guard frame.isKeyframe else {
                        return (format, state.isImmersiveMode, state.isCinemaMode, state.videoRenderer, true)
                    }

                    state.waitingForKeyframe = false
                }

                return (format, state.isImmersiveMode, state.isCinemaMode, state.videoRenderer, false)
            }

            guard !shouldDrop, let formatDescription,
                  let sampleBuffer = MacStreamSampleBufferBuilder.makeVideoSampleBuffer(
                      from: frame,
                      formatDescription: formatDescription
                  )
            else {
                return false
            }

            if isCinema {
                hlsBridge.appendVideo(sampleBuffer: sampleBuffer, isKeyframe: frame.isKeyframe)
                return false
            }

            if isImmersive {
                screenRenderer.decode(sampleBuffer: sampleBuffer, formatDescription: formatDescription)
                return false
            }

            guard let videoRenderer else {
                return false
            }

            if videoRenderer.status == .failed {
                videoRenderer.flush(removingDisplayedImage: false)
                state.withLock { $0.waitingForKeyframe = true }
                return true
            }

            if videoRenderer.isReadyForMoreMediaData {
                videoRenderer.enqueue(sampleBuffer)
            }
            return false
        }

        /// Attaches a windowed video renderer and forces waiting for the next keyframe.
        func attachVideoRenderer(_ renderer: AVSampleBufferVideoRenderer) {
            state.withLock { state in
                state.videoRenderer = renderer
                state.waitingForKeyframe = true
            }
        }

        /// Switches routing between flat window playback and the RealityKit immersive screen.
        func setImmersiveMode(_ enabled: Bool) {
            state.withLock { state in
                state.isImmersiveMode = enabled
                if enabled {
                    state.isCinemaMode = false
                }
                state.waitingForKeyframe = true
            }
            if !enabled {
                screenRenderer.invalidateDecoder()
            } else {
                hlsBridge.stop()
            }
        }

        /// Switches routing into or out of OS Environment (Cinema HLS) mode.
        func setCinemaMode(_ enabled: Bool) {
            state.withLock { state in
                state.isCinemaMode = enabled
                if enabled {
                    state.isImmersiveMode = false
                }
                state.waitingForKeyframe = true
            }
            if !enabled {
                hlsBridge.stop()
            }
        }

        /// Clears cached format description and flushes active rendering targets.
        func reset() {
            let renderer = state.withLock { state -> AVSampleBufferVideoRenderer? in
                let current = state.videoRenderer
                state.videoRenderer = nil
                state.formatDescription = nil
                state.waitingForKeyframe = true
                state.isImmersiveMode = false
                return current
            }
            renderer?.flush(removingDisplayedImage: true)
            screenRenderer.invalidateDecoder()
            hlsBridge.stop()
        }
    }

    // MARK: Identity & Observable State

    /// Unique identifier for SwiftUI cover presentation.
    let id = UUID()
    /// Selected Mac sender targeted by this session.
    let sender: DiscoveredMacSender
    /// Current TCP connection lifecycle state.
    private(set) var connectionState: MacStreamConnectionState = .idle
    /// Latest stream metadata received from the Mac sender.
    private(set) var metadata: MacStreamMetadata
    /// Rolling telemetry snapshot rendered in the overlay bar.
    private(set) var stats = MacStreamStats()
    /// Whether incoming Mac audio is currently muted on Vision Pro.
    private(set) var isMuted = false
    /// Whether the RealityKit immersive screen is currently active.
    private(set) var isImmersiveMode = false
    /// Whether `AVPlayerViewController` OS Environment docking mode is active.
    private(set) var isCinemaMode = true
    /// `AVPlayer` instance playing the loopback HLS stream in OS Environment mode.
    private(set) var cinemaPlayer: AVPlayer?
    /// Indicates whether the loopback HLS bridge is still buffering its opening segments.
    private(set) var isPreparingCinema = false
    /// Optional error message surfaced if the loopback Cinema muxer fails.
    private(set) var cinemaErrorMessage: String?

    // MARK: Private Dependencies

    /// Thread-safe telemetry counters shared with the network queue.
    @ObservationIgnored
    private let counters = CountersBox()
    /// Thread-safe video routing and hardware decoding pipeline.
    @ObservationIgnored
    private var videoPipeline: VideoPipeline!
    /// Synchronized AAC-LC audio renderer.
    @ObservationIgnored
    private let audioPlayer = MacStreamAudioPlayer()
    /// TCP client managing packet framing, pings, and control messages.
    @ObservationIgnored
    private var client: MacStreamClient!
    /// Repeating 1-second task publishing stats into observable state.
    @ObservationIgnored
    private var statsTask: Task<Void, Never>?

    // MARK: Initialization

    /// Creates a new receiver session targeting `sender`.
    init(sender: DiscoveredMacSender) {
        self.sender = sender
        metadata = MacStreamMetadata.placeholder(for: sender)

        let countersRef = counters
        let audio = audioPlayer
        let clientRelay = ClientRelay()

        let pipeline = VideoPipeline(
            onPlaylistReady: { [weak self] url in
                Task { @MainActor [weak self] in
                    self?.startCinemaPlayer(with: url)
                }
            },
            onHLSError: { [weak self] message in
                Task { @MainActor [weak self] in
                    self?.cinemaErrorMessage = message
                    self?.isPreparingCinema = false
                }
            }
        )
        videoPipeline = pipeline

        let streamClient = MacStreamClient(
            deviceName: UIDevice.current.name,
            handlers: MacStreamClient.Handlers(
                onStateChanged: { [weak self] newState in
                    Task { @MainActor [weak self] in
                        self?.connectionState = newState
                    }
                },
                onHello: { [weak self] hello in
                    if hello.audioEnabled {
                        audio.configure(
                            sampleRate: hello.audioSampleRate ?? StreamProtocolConstants.audioSampleRate,
                            channels: hello.audioChannelCount ?? StreamProtocolConstants.audioChannelCount,
                            magicCookieBase64: hello.audioMagicCookieBase64
                        )
                        if let format = audio.currentFormatDescription {
                            pipeline.hlsBridge.updateAudioFormat(format)
                        }
                    }
                    Task { @MainActor [weak self] in
                        self?.applyHello(hello)
                    }
                },
                onVideoConfig: { configData in
                    pipeline.updateConfig(configData)
                },
                onVideoFrame: { frame in
                    countersRef.recordVideo(byteCount: frame.naluData.count)
                    if pipeline.enqueue(frame) {
                        clientRelay.requestKeyframe()
                    }
                },
                onAudioFrame: { frame in
                    countersRef.recordAudio(byteCount: frame.data.count)
                    if pipeline.isCinemaMode {
                        if let sampleBuffer = audio.makeSampleBuffer(from: frame) {
                            pipeline.hlsBridge.appendAudio(sampleBuffer: sampleBuffer)
                        }
                    } else {
                        audio.enqueue(frame)
                    }
                },
                onRTTUpdated: { rttMs in
                    countersRef.setRTT(rttMs)
                }
            )
        )
        clientRelay.set(streamClient)
        client = streamClient
    }

    /// Exposes the RealityKit screen renderer for `MacStreamImmersiveView`.
    var screenRenderer: MacStreamScreenRenderer {
        videoPipeline.screenRenderer
    }

    // MARK: Actions

    /// Opens the TCP stream connection and starts rolling telemetry updates.
    func start() {
        guard connectionState == .idle || connectionState.isFailed else {
            return
        }

        if isCinemaMode {
            beginCinemaBridge()
        }
        client.connect(to: sender.endpoint)
        startStatsLoop()
    }

    /// Stops telemetry, disconnects from the Mac, and flushes audio/video pipelines.
    func stop() {
        statsTask?.cancel()
        statsTask = nil
        cinemaPlayer?.pause()
        cinemaPlayer = nil
        isPreparingCinema = false
        cinemaErrorMessage = nil
        client.disconnect()
        audioPlayer.stop()
        videoPipeline.reset()
        connectionState = .idle
        isImmersiveMode = false
    }

    /// Requests an immediate IDR keyframe from the Mac sender.
    func requestKeyframe() {
        client.requestKeyframe()
    }

    /// Toggles local audio muting on Vision Pro.
    func toggleMute() {
        isMuted.toggle()
        audioPlayer.setMuted(isMuted)
        cinemaPlayer?.isMuted = isMuted
    }

    /// Attaches the windowed `AVSampleBufferDisplayLayer` to receive decoded frames.
    func attachDisplayLayer(_ layer: AVSampleBufferDisplayLayer) {
        videoPipeline.attachVideoRenderer(layer.sampleBufferRenderer)
        if connectionState == .connected {
            client.requestKeyframe()
        }
    }

    /// Switches video routing between the flat window and the RealityKit immersive screen.
    func setImmersiveMode(_ enabled: Bool) {
        if enabled {
            cinemaPlayer?.pause()
            cinemaPlayer = nil
            isCinemaMode = false
            isPreparingCinema = false
        }
        isImmersiveMode = enabled
        videoPipeline.setImmersiveMode(enabled)
        if connectionState == .connected {
            client.requestKeyframe()
        }
    }

    /// Enables or disables OS Environment docking mode via loopback HLS + `AVPlayerViewController`.
    func setCinemaMode(_ enabled: Bool) {
        guard isCinemaMode != enabled else {
            return
        }

        isCinemaMode = enabled
        cinemaErrorMessage = nil
        if enabled {
            isImmersiveMode = false
            audioPlayer.stop()
            videoPipeline.setCinemaMode(true)
            beginCinemaBridge()
        } else {
            cinemaPlayer?.pause()
            cinemaPlayer = nil
            isPreparingCinema = false
            videoPipeline.setCinemaMode(false)
        }

        if connectionState == .connected {
            client.requestKeyframe()
        }
    }

    /// Starts the in-memory HLS segmenter so `AVPlayer` can dock into Apple OS Environments.
    private func beginCinemaBridge() {
        cinemaPlayer?.pause()
        cinemaPlayer = nil
        cinemaErrorMessage = nil
        isPreparingCinema = true
        videoPipeline.hlsBridge.start(
            expectsAudio: metadata.audioEnabled,
            videoFormat: videoPipeline.currentFormatDescription,
            audioFormat: audioPlayer.currentFormatDescription
        )
    }

    /// Instantiates the low-buffer `AVPlayer` once the loopback HLS playlist has opening segments.
    private func startCinemaPlayer(with url: URL) {
        guard isCinemaMode else {
            return
        }

        let item = AVPlayerItem(url: url)
        item.preferredForwardBufferDuration = 0.5
        item.externalMetadata = makeDisplayMetadata()

        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.isMuted = isMuted
        cinemaPlayer = player
        isPreparingCinema = false
        player.play()
    }

    /// Publishes stream title metadata for `AVPlayerViewController`'s native chrome.
    private func makeDisplayMetadata() -> [AVMetadataItem] {
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = metadata.sourceTitle as NSString
        titleItem.extendedLanguageTag = "und"

        let subtitleItem = AVMutableMetadataItem()
        subtitleItem.identifier = .iTunesMetadataTrackSubTitle
        subtitleItem.value = metadata.deviceName as NSString
        subtitleItem.extendedLanguageTag = "und"

        return [
            titleItem.copy() as? AVMetadataItem ?? titleItem,
            subtitleItem.copy() as? AVMetadataItem ?? subtitleItem,
        ]
    }

    // MARK: Private Helpers

    /// Updates observable session metadata from a decoded `StreamHelloMessage`.
    private func applyHello(_ hello: StreamHelloMessage) {
        metadata.deviceName = hello.deviceName
        if let title = hello.sourceTitle, !title.isEmpty {
            metadata.sourceTitle = title
        }
        if let width = hello.width, width > 0 {
            metadata.width = width
        }
        if let height = hello.height, height > 0 {
            metadata.height = height
        }
        if let fps = hello.fps, fps > 0 {
            metadata.fps = fps
        }
        if let codec = hello.videoCodec {
            metadata.videoCodec = codec
        }
        metadata.audioEnabled = hello.audioEnabled
    }

    /// Samples rolling receive counters once per second while connected.
    private func startStatsLoop() {
        statsTask?.cancel()
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self else {
                    return
                }

                let snapshot = counters.takeSnapshot()
                stats.fps = snapshot.videoFrames
                stats.videoKbps = (snapshot.videoBytes * 8) / 1000
                stats.audioKbps = (snapshot.audioBytes * 8) / 1000
                stats.rttMilliseconds = snapshot.rttMilliseconds
            }
        }
    }

    /// Late-bound relay allowing video decode errors to request a keyframe without capturing `self`.
    private final nonisolated class ClientRelay: Sendable {
        /// Synchronized client reference.
        private let client = Mutex<MacStreamClient?>(nil)

        /// Stores the active `MacStreamClient`.
        func set(_ value: MacStreamClient) {
            client.withLock { $0 = value }
        }

        /// Forwards a keyframe request to the active client.
        func requestKeyframe() {
            let current = client.withLock { $0 }
            current?.requestKeyframe()
        }
    }
}

private extension MacStreamConnectionState {
    /// Returns `true` when the state represents a terminal connection failure.
    var isFailed: Bool {
        if case .failed = self {
            return true
        }

        return false
    }
}
