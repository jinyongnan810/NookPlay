//
//  MacStreamHLSBridge.swift
//  NookPlay
//

import AVFoundation
import CoreMedia
import Foundation
import Network
import Synchronization
import UniformTypeIdentifiers

/// Muxes incoming live video/audio samples into in-memory fMP4 HLS segments served on `127.0.0.1`
/// so `AVPlayer` / `AVPlayerViewController` can dock the stream into Apple's system Environments.
final nonisolated class MacStreamHLSBridge: NSObject, AVAssetWriterDelegate, @unchecked Sendable {
    /// Fixed target segment interval matching the sender's 1-second keyframe cadence.
    private static let segmentIntervalSeconds: Double = 1.0
    /// Minimum elapsed duration before flushing a new keyframe-aligned HLS segment.
    private static let minFlushIntervalSeconds: Double = 0.85
    /// Number of trailing segments retained in the sliding live playlist.
    private static let maxRetainedSegments = 6
    /// Minimum separable segments buffered before notifying `AVPlayer` to start loading.
    private static let minSegmentsBeforeReady = 2
    /// Grace period waiting for the AAC magic cookie before starting a video-only HLS writer.
    private static let audioConfigGraceSeconds: Double = 0.8

    /// Single in-memory separable fMP4 media segment (`.m4s`).
    private struct Segment {
        /// Monotonically increasing HLS media sequence index.
        let index: Int
        /// Segment playback duration in seconds.
        let duration: Double
        /// Raw fMP4 segment bytes.
        let data: Data
    }

    /// Mutable writer and playlist state guarded by `Mutex`.
    private struct State {
        /// Indicates whether the bridge is currently active.
        var isActive = false
        /// Whether the Mac sender advertised audio for this session.
        var expectsAudio = false
        /// Time when the first video keyframe arrived while waiting for audio config.
        var firstVideoArrivalUptime: TimeInterval?
        /// Active `NWListener` serving `/live.m3u8`, `/init.mp4`, and `/seg_*.m4s`.
        var listener: NWListener?
        /// Bound loopback HTTP port reported once the listener is ready.
        var port: UInt16?
        /// Active passthrough `AVAssetWriter` producing fragmented MP4 segments.
        var assetWriter: AVAssetWriter?
        /// Passthrough video track input.
        var videoInput: AVAssetWriterInput?
        /// Optional passthrough AAC audio track input.
        var audioInput: AVAssetWriterInput?
        /// Video format description backing `videoInput`.
        var videoFormatDescription: CMVideoFormatDescription?
        /// Audio format description backing `audioInput`.
        var audioFormatDescription: CMAudioFormatDescription?
        /// Timestamp anchored to `AVAssetWriter.startSession(atSourceTime:)`.
        var sessionStartPTS: CMTime?
        /// Presentation timestamp where the currently open HLS segment started.
        var currentSegmentStartPTS: CMTime?
        /// Shared fMP4 initialization segment bytes (`init.mp4`).
        var initSegmentData: Data?
        /// Sliding window of recent separable media segments.
        var segments: [Segment] = []
        /// Next segment sequence index to assign.
        var nextSegmentIndex = 0
        /// Ensures `onPlaylistReady` fires only once per activation.
        var didNotifyReady = false
    }

    /// Serializes writer appends, segment rotation, and HTTP reads safely across threads.
    private let state = Mutex(State())
    /// Dedicated serial queue servicing loopback HTTP connections.
    private let serverQueue = DispatchQueue(label: "com.kinn.NookPlay.hlsLoopback", qos: .userInteractive)
    /// Dedicated serial queue serializing `AVAssetWriter` appends.
    private let writerQueue = DispatchQueue(label: "com.kinn.NookPlay.hlsWriter", qos: .userInteractive)
    /// Callback fired once the loopback playlist URL has enough segments for `AVPlayer`.
    private let onPlaylistReady: @Sendable (URL) -> Void
    /// Callback fired when the bridge fails to start or mux media.
    private let onError: @Sendable (String) -> Void

    /// Creates a loopback HLS bridge forwarding live media to `AVPlayerViewController`.
    init(
        onPlaylistReady: @escaping @Sendable (URL) -> Void,
        onError: @escaping @Sendable (String) -> Void
    ) {
        self.onPlaylistReady = onPlaylistReady
        self.onError = onError
        super.init()
    }

    /// Starts the loopback HTTP server and resets segment buffers for a new Cinema session.
    func start(expectsAudio: Bool, videoFormat: CMVideoFormatDescription?, audioFormat: CMAudioFormatDescription?) {
        stop()

        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

        let listener: NWListener
        do {
            listener = try NWListener(using: parameters)
        } catch {
            onError("Failed to start local Cinema server: \(error.localizedDescription)")
            return
        }

        listener.stateUpdateHandler = { [weak self] newState in
            guard let self else {
                return
            }

            switch newState {
            case .ready:
                let port = listener.port?.rawValue
                state.withLock { $0.port = port }
            case let .failed(error):
                onError("Local Cinema server error: \(error.localizedDescription)")
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.handleHTTPConnection(connection)
        }

        state.withLock { state in
            state.isActive = true
            state.expectsAudio = expectsAudio
            state.listener = listener
            state.videoFormatDescription = videoFormat
            state.audioFormatDescription = audioFormat
            state.firstVideoArrivalUptime = nil
            state.initSegmentData = nil
            state.segments.removeAll()
            state.nextSegmentIndex = 0
            state.didNotifyReady = false
            state.sessionStartPTS = nil
            state.currentSegmentStartPTS = nil
        }

        listener.start(queue: serverQueue)
    }

    /// Updates the cached video format description when codec parameter sets arrive.
    func updateVideoFormat(_ formatDescription: CMVideoFormatDescription) {
        state.withLock { state in
            state.videoFormatDescription = formatDescription
        }
    }

    /// Updates the cached audio format description once the AAC magic cookie is known.
    func updateAudioFormat(_ formatDescription: CMAudioFormatDescription) {
        state.withLock { state in
            state.audioFormatDescription = formatDescription
            state.expectsAudio = true
        }
    }

    /// Appends an incoming encoded video frame into the live HLS segmenter.
    func appendVideo(sampleBuffer: CMSampleBuffer, isKeyframe: Bool) {
        let isActive = state.withLock { $0.isActive }
        guard isActive else {
            return
        }

        writerQueue.async { [weak self] in
            guard let self else {
                return
            }

            appendVideoOnWriterQueue(sampleBuffer: sampleBuffer, isKeyframe: isKeyframe)
        }
    }

    /// Appends an incoming encoded AAC-LC audio frame into the live HLS segmenter.
    func appendAudio(sampleBuffer: CMSampleBuffer) {
        let isActive = state.withLock { $0.isActive }
        guard isActive else {
            return
        }

        writerQueue.async { [weak self] in
            guard let self else {
                return
            }

            let (audioInput, sessionStartPTS) = state.withLock { ($0.audioInput, $0.sessionStartPTS) }
            guard let audioInput, let sessionStartPTS else {
                return
            }

            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard pts.isValid, pts >= sessionStartPTS, audioInput.isReadyForMoreMediaData else {
                return
            }

            audioInput.append(sampleBuffer)
        }
    }

    /// Stops the loopback server, cancels the active writer, and releases all segment buffers.
    func stop() {
        let (listener, writer) = state.withLock { state -> (NWListener?, AVAssetWriter?) in
            state.isActive = false
            let currentListener = state.listener
            let currentWriter = state.assetWriter
            state.listener = nil
            state.port = nil
            state.assetWriter = nil
            state.videoInput = nil
            state.audioInput = nil
            state.sessionStartPTS = nil
            state.currentSegmentStartPTS = nil
            state.firstVideoArrivalUptime = nil
            state.initSegmentData = nil
            state.segments.removeAll()
            state.nextSegmentIndex = 0
            state.didNotifyReady = false
            return (currentListener, currentWriter)
        }

        listener?.cancel()
        writer?.cancelWriting()
    }

    // MARK: AVAssetWriterDelegate

    /// Captures generated `init.mp4` and `.m4s` segment data directly into memory.
    func assetWriter(
        _: AVAssetWriter,
        didOutputSegmentData segmentData: Data,
        segmentType: AVAssetSegmentType,
        segmentReport: AVAssetSegmentReport?
    ) {
        let readyURL: URL? = state.withLock { state in
            guard state.isActive else {
                return nil
            }

            switch segmentType {
            case .initialization:
                state.initSegmentData = segmentData
                return nil

            case .separable:
                let duration = Self.extractSegmentDuration(from: segmentReport)
                let segment = Segment(
                    index: state.nextSegmentIndex,
                    duration: duration,
                    data: segmentData
                )
                state.nextSegmentIndex += 1
                state.segments.append(segment)
                if state.segments.count > Self.maxRetainedSegments {
                    state.segments.removeFirst(state.segments.count - Self.maxRetainedSegments)
                }

                if !state.didNotifyReady,
                   state.initSegmentData != nil,
                   state.segments.count >= Self.minSegmentsBeforeReady,
                   let port = state.port
                {
                    state.didNotifyReady = true
                    return URL(string: "http://127.0.0.1:\(port)/live.m3u8")
                }
                return nil

            @unknown default:
                return nil
            }
        }

        if let readyURL {
            onPlaylistReady(readyURL)
        }
    }

    // MARK: Writer Helpers

    /// Initializes the passthrough `AVAssetWriter` on the first keyframe and appends the sample.
    private func appendVideoOnWriterQueue(sampleBuffer: CMSampleBuffer, isKeyframe: Bool) {
        // Step 1: Check whether the writer session is already running.
        let snapshot = state.withLock { state in
            (
                isActive: state.isActive,
                writer: state.assetWriter,
                videoInput: state.videoInput,
                videoFormat: state.videoFormatDescription,
                audioFormat: state.audioFormatDescription,
                expectsAudio: state.expectsAudio,
                firstArrival: state.firstVideoArrivalUptime,
                currentSegmentStartPTS: state.currentSegmentStartPTS
            )
        }
        guard snapshot.isActive else {
            return
        }

        if let writer = snapshot.writer, let videoInput = snapshot.videoInput {
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            if isKeyframe,
               pts.isValid,
               let segmentStart = snapshot.currentSegmentStartPTS,
               (pts - segmentStart).seconds >= Self.minFlushIntervalSeconds
            {
                // Flush the previous segment right before appending the new IDR keyframe so
                // every `.m4s` segment starts independently without re-encoding either track.
                writer.flushSegment()
                state.withLock { $0.currentSegmentStartPTS = pts }
            }

            guard videoInput.isReadyForMoreMediaData else {
                return
            }

            videoInput.append(sampleBuffer)
            return
        }

        // Step 2: Wait for an IDR keyframe so the very first HLS segment is independently decodable.
        guard isKeyframe, let videoFormat = snapshot.videoFormat else {
            return
        }

        // Step 3: Give the AAC magic cookie a brief grace window so audio joins `init.mp4`.
        let now = ProcessInfo.processInfo.systemUptime
        if snapshot.expectsAudio, snapshot.audioFormat == nil {
            let firstArrival = snapshot.firstArrival ?? now
            if snapshot.firstArrival == nil {
                state.withLock { $0.firstVideoArrivalUptime = firstArrival }
            }
            if now - firstArrival < Self.audioConfigGraceSeconds {
                return
            }
        }

        // Step 4: Create and start the passthrough fMP4 HLS writer using manual keyframe flushing.
        // Note: `AVAssetWriter` forbids positive `preferredOutputSegmentInterval` when both video
        // and audio inputs use passthrough (`outputSettings: nil`) in `.mpeg4AppleHLS`.
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = .indefinite
        writer.initialSegmentStartTime = pts
        writer.delegate = self

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: videoFormat)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            onError("Unable to add video track to Cinema muxer.")
            return
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if let audioFormat = snapshot.audioFormat {
            let candidate = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audioFormat)
            candidate.expectsMediaDataInRealTime = true
            if writer.canAdd(candidate) {
                writer.add(candidate)
                audioInput = candidate
            }
        }

        guard writer.startWriting() else {
            let detail: String = if let error = writer.error as NSError? {
                (error.userInfo[NSDebugDescriptionErrorKey] as? String)
                    ?? error.localizedFailureReason
                    ?? error.localizedDescription
            } else {
                "Unknown error"
            }
            onError("Failed to start Cinema muxer: \(detail)")
            return
        }

        writer.startSession(atSourceTime: pts)
        state.withLock { state in
            state.assetWriter = writer
            state.videoInput = videoInput
            state.audioInput = audioInput
            state.sessionStartPTS = pts
            state.currentSegmentStartPTS = pts
        }

        if videoInput.isReadyForMoreMediaData {
            videoInput.append(sampleBuffer)
        }
    }

    /// Computes a segment's duration from `AVAssetSegmentReport`, falling back to `segmentIntervalSeconds`.
    private static func extractSegmentDuration(from report: AVAssetSegmentReport?) -> Double {
        guard let report else {
            return segmentIntervalSeconds
        }

        let maxTrackDuration = report.trackReports
            .map(\.duration.seconds)
            .filter { $0.isFinite && $0 > 0 }
            .max()
        return maxTrackDuration ?? segmentIntervalSeconds
    }

    // MARK: Loopback HTTP Server

    /// Handles a single loopback HTTP/1.1 request from `AVPlayer`.
    private func handleHTTPConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, let requestText = String(data: data, encoding: .utf8) else {
                connection.cancel()
                return
            }

            let response = buildHTTPResponse(for: requestText)
            connection.send(content: response, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }

    /// Generates an HTTP/1.1 response for `/live.m3u8`, `/init.mp4`, and `/seg_<index>.m4s`.
    private func buildHTTPResponse(for requestText: String) -> Data {
        let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.components(separatedBy: " ")
        guard parts.count >= 2 else {
            return httpResponse(status: "400 Bad Request", contentType: "text/plain", body: Data())
        }

        let method = parts[0].uppercased()
        let isHead = method == "HEAD"
        let rawPath = parts[1].components(separatedBy: "?").first ?? parts[1]

        if rawPath == "/live.m3u8" {
            let playlist = makePlaylistString()
            guard let body = playlist.data(using: .utf8) else {
                return httpResponse(status: "503 Service Unavailable", contentType: "text/plain", body: Data())
            }

            return httpResponse(
                status: "200 OK",
                contentType: "application/vnd.apple.mpegurl",
                body: isHead ? Data() : body,
                contentLengthOverride: body.count
            )
        }

        if rawPath == "/init.mp4" {
            guard let initData = state.withLock({ $0.initSegmentData }) else {
                return httpResponse(status: "404 Not Found", contentType: "text/plain", body: Data())
            }

            return httpResponse(
                status: "200 OK",
                contentType: "video/mp4",
                body: isHead ? Data() : initData,
                contentLengthOverride: initData.count
            )
        }

        if rawPath.hasPrefix("/seg_"), rawPath.hasSuffix(".m4s") {
            let indexText = rawPath.dropFirst(5).dropLast(4)
            guard let index = Int(indexText),
                  let segment = state.withLock({ $0.segments.first(where: { $0.index == index }) })
            else {
                return httpResponse(status: "404 Not Found", contentType: "text/plain", body: Data())
            }

            return httpResponse(
                status: "200 OK",
                contentType: "video/iso.segment",
                body: isHead ? Data() : segment.data,
                contentLengthOverride: segment.data.count
            )
        }

        return httpResponse(status: "404 Not Found", contentType: "text/plain", body: Data())
    }

    /// Renders an HLS v7 live playlist referencing the retained in-memory fMP4 segments.
    private func makePlaylistString() -> String {
        let segments = state.withLock { $0.segments }
        guard let first = segments.first else {
            return "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:2\n"
        }

        let maxDuration = segments.map(\.duration).max() ?? Self.segmentIntervalSeconds
        let targetDuration = max(1, Int(ceil(maxDuration)))
        var lines = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(targetDuration)",
            "#EXT-X-MEDIA-SEQUENCE:\(first.index)",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"init.mp4\"",
        ]

        for segment in segments {
            lines.append(String(format: "#EXTINF:%.3f,", segment.duration))
            lines.append("seg_\(segment.index).m4s")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Serializes a minimal HTTP/1.1 response header and payload.
    private func httpResponse(
        status: String,
        contentType: String,
        body: Data,
        contentLengthOverride: Int? = nil
    ) -> Data {
        let length = contentLengthOverride ?? body.count
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(length)",
            "Cache-Control: no-cache",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")

        var response = Data(header.utf8)
        response.append(body)
        return response
    }
}
