//
//  ScreenCaptureService.swift
//  NookPlaySender
//

import CoreMedia
import CoreVideo
import Foundation
import NookPlayStreamProtocol
import ScreenCaptureKit
import Synchronization

/// Owns the `ScreenCaptureKit` stream and forwards raw video/audio buffers to encoders.
final nonisolated class ScreenCaptureService: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Mutable runtime state synchronized across delegate and control calls.
    private struct State {
        /// Active `SCStream` instance while capturing.
        var stream: SCStream?
        /// Current output dimensions and frame-rate preset.
        var preset: StreamPreset = .p1080_60
        /// Whether system or app audio capture is currently enabled.
        var audioEnabled = true
    }

    /// Synchronizes access to the active `SCStream` and configuration flags.
    private let state = Mutex(State())
    /// High-priority serial queue receiving video sample buffers from `ScreenCaptureKit`.
    private let videoQueue = DispatchQueue(label: "com.kinn.NookPlaySender.videoCapture", qos: .userInteractive)
    /// High-priority serial queue receiving audio sample buffers from `ScreenCaptureKit`.
    private let audioQueue = DispatchQueue(label: "com.kinn.NookPlaySender.audioCapture", qos: .userInteractive)
    /// Callback invoked with each captured video frame.
    private let onVideoSample: @Sendable (CMSampleBuffer, StreamPreset) -> Void
    /// Callback invoked with each captured audio sample buffer.
    private let onAudioSample: @Sendable (CMSampleBuffer) -> Void
    /// Callback invoked if macOS stops the stream unexpectedly (e.g., window closed).
    private let onStreamStopped: @Sendable (Error) -> Void

    /// Creates a capture service delivering raw samples to the supplied encoder handlers.
    init(
        onVideoSample: @escaping @Sendable (CMSampleBuffer, StreamPreset) -> Void,
        onAudioSample: @escaping @Sendable (CMSampleBuffer) -> Void,
        onStreamStopped: @escaping @Sendable (Error) -> Void
    ) {
        self.onVideoSample = onVideoSample
        self.onAudioSample = onAudioSample
        self.onStreamStopped = onStreamStopped
        super.init()
    }

    /// Starts capturing the resolved display, window, or application.
    func start(
        capture: CaptureSourceProvider.ResolvedCapture,
        preset: StreamPreset,
        audioEnabled: Bool
    ) async throws {
        // Step 1: Stop any previous capture session before constructing a new stream.
        await stop()

        // Step 2: Build low-latency capture configuration matching the target preset and audio flag.
        let configuration = Self.makeConfiguration(
            width: capture.width,
            height: capture.height,
            preset: preset,
            audioEnabled: audioEnabled
        )

        // Step 3: Attach video and optional audio outputs on dedicated real-time queues.
        let stream = SCStream(filter: capture.filter, configuration: configuration, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if audioEnabled {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue)
        }

        // Step 4: Start capture and store the active stream reference.
        try await stream.startCapture()
        state.withLock { state in
            state.stream = stream
            state.preset = preset
            state.audioEnabled = audioEnabled
        }
    }

    /// Updates the live capture filter and dimensions without tearing down the stream.
    func update(
        capture: CaptureSourceProvider.ResolvedCapture,
        preset: StreamPreset,
        audioEnabled: Bool
    ) async throws {
        let currentStream = state.withLock { $0.stream }
        guard let currentStream else {
            try await start(capture: capture, preset: preset, audioEnabled: audioEnabled)
            return
        }

        let previousAudioEnabled = state.withLock { $0.audioEnabled }
        if previousAudioEnabled != audioEnabled {
            // Recreate the stream when audio output membership changes.
            try await start(capture: capture, preset: preset, audioEnabled: audioEnabled)
            return
        }

        let configuration = Self.makeConfiguration(
            width: capture.width,
            height: capture.height,
            preset: preset,
            audioEnabled: audioEnabled
        )
        try await currentStream.updateContentFilter(capture.filter)
        try await currentStream.updateConfiguration(configuration)
        state.withLock { $0.preset = preset }
    }

    /// Stops the active `SCStream` if one is running.
    func stop() async {
        let streamToStop = state.withLock { state -> SCStream? in
            let current = state.stream
            state.stream = nil
            return current
        }

        guard let streamToStop else {
            return
        }

        try? await streamToStop.stopCapture()
    }

    // MARK: SCStreamOutput

    /// Dispatches incoming video and audio buffers to the encoder callbacks.
    func stream(
        _: SCStream,
        didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
        of type: SCStreamOutputType
    ) {
        guard sampleBuffer.isValid else {
            return
        }

        switch type {
        case .screen:
            // Skip idle/blank status frames emitted by ScreenCaptureKit when nothing changed.
            guard Self.hasCompleteFrame(sampleBuffer) else {
                return
            }

            let preset = state.withLock { $0.preset }
            onVideoSample(sampleBuffer, preset)

        case .audio:
            onAudioSample(sampleBuffer)

        case .microphone:
            break

        @unknown default:
            break
        }
    }

    // MARK: SCStreamDelegate

    /// Forwards unexpected stream termination events back to `SenderModel`.
    func stream(_: SCStream, didStopWithError error: Error) {
        state.withLock { $0.stream = nil }
        onStreamStopped(error)
    }

    // MARK: Helpers

    /// Builds an `SCStreamConfiguration` optimized for hardware video + 48 kHz stereo audio.
    private static func makeConfiguration(
        width: Int,
        height: Int,
        preset: StreamPreset,
        audioEnabled: Bool
    ) -> SCStreamConfiguration {
        let configuration = SCStreamConfiguration()
        configuration.width = width
        configuration.height = height
        configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        configuration.colorSpaceName = CGColorSpace.itur_709
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(preset.fps))
        configuration.queueDepth = 3
        configuration.showsCursor = true
        configuration.capturesAudio = audioEnabled
        configuration.excludesCurrentProcessAudio = true
        configuration.sampleRate = StreamProtocolConstants.audioSampleRate
        configuration.channelCount = StreamProtocolConstants.audioChannelCount
        return configuration
    }

    /// Returns `true` only when the video sample carries a freshly composited complete frame.
    private static func hasCompleteFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let rawStatus = first[.status] as? Int,
              let status = SCFrameStatus(rawValue: rawStatus)
        else {
            return true
        }

        return status == .complete
    }
}
