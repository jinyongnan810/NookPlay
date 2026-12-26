//
//  MacStreamModels.swift
//  NookPlay
//

import Foundation
import Network
import NookPlayStreamProtocol

/// Represents a Mac running NookPlay Sender discovered via Bonjour on the local network.
struct DiscoveredMacSender: Identifiable, Hashable, Sendable {
    /// Stable identifier derived from the Bonjour service name and type.
    let id: String
    /// Friendly Mac name advertised by `NWListener.Service`.
    let name: String
    /// Network endpoint used to open a direct TCP stream connection.
    let endpoint: NWEndpoint
}

/// High-level connection lifecycle for a live Mac streaming session.
enum MacStreamConnectionState: Equatable, Sendable {
    /// Not currently connected to any Mac sender.
    case idle
    /// Establishing TCP connection and waiting for the initial handshake.
    case connecting
    /// Actively connected and receiving stream metadata or media frames.
    case connected
    /// Connection failed or closed unexpectedly with a user-readable message.
    case failed(String)

    /// Short user-facing status label shown in the overlay controls.
    var statusText: String {
        switch self {
        case .idle: "Idle"
        case .connecting: "Connecting…"
        case .connected: "Live"
        case let .failed(message): message
        }
    }
}

/// Metadata advertised by the Mac sender during the `hello` handshake.
nonisolated struct MacStreamMetadata: Equatable, Sendable {
    /// Friendly name of the remote Mac.
    var deviceName: String
    /// Title of the currently projected display, window, or application.
    var sourceTitle: String
    /// Encoded video width in pixels.
    var width: Int
    /// Encoded video height in pixels.
    var height: Int
    /// Target frame rate advertised by the sender.
    var fps: Int
    /// Active video codec used for incoming frames.
    var videoCodec: StreamVideoCodec
    /// Whether the sender is streaming stereo AAC-LC audio.
    var audioEnabled: Bool

    /// Aspect ratio derived from the encoded frame dimensions, defaulting to `16 / 9`.
    var aspectRatio: Double {
        guard width > 0, height > 0 else {
            return 16.0 / 9.0
        }

        return Double(width) / Double(height)
    }

    /// Creates initial placeholder metadata for a newly selected Mac sender.
    static func placeholder(for sender: DiscoveredMacSender) -> MacStreamMetadata {
        MacStreamMetadata(
            deviceName: sender.name,
            sourceTitle: "Waiting for stream…",
            width: 1920,
            height: 1080,
            fps: 60,
            videoCodec: .hevc,
            audioEnabled: true
        )
    }
}

/// Live rolling receiver telemetry displayed inside the subtle stream overlay.
struct MacStreamStats: Sendable {
    /// Video frames received during the last 1-second interval.
    var fps = 0
    /// Approximate incoming video bitrate in kilobits per second.
    var videoKbps = 0
    /// Approximate incoming audio bitrate in kilobits per second.
    var audioKbps = 0
    /// Latest measured round-trip latency in milliseconds, if available.
    var rttMilliseconds: Int?
}

/// Immutable encoded video frame parsed off the incoming TCP byte stream.
nonisolated struct IncomingVideoFrame: Sendable {
    /// Presentation timestamp in microseconds on the sender clock.
    let presentationTimeMicroseconds: Int64
    /// Whether the payload represents an independently decodable sync/IDR frame.
    let isKeyframe: Bool
    /// Length-prefixed `hvcc` or `avcc` NALU bytes.
    let naluData: Data
}

/// Immutable encoded AAC-LC audio access unit parsed off the incoming TCP byte stream.
nonisolated struct IncomingAudioFrame: Sendable {
    /// Presentation timestamp in microseconds on the sender clock.
    let presentationTimeMicroseconds: Int64
    /// Raw AAC-LC access unit bytes.
    let data: Data
}
