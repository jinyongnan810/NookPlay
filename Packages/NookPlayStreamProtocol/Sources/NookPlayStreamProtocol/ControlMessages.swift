//
//  ControlMessages.swift
//  NookPlayStreamProtocol
//

import Foundation

/// Video codecs supported on the LAN streaming wire protocol.
public enum StreamVideoCodec: String, Codable, Sendable, Equatable {
    /// High Efficiency Video Coding (H.265) in length-prefixed `hvcc` format.
    case hevc
    /// Advanced Video Coding (H.264) in length-prefixed `avcc` format.
    case h264
}

/// Audio codecs supported on the LAN streaming wire protocol.
public enum StreamAudioCodec: String, Codable, Sendable, Equatable {
    /// Low-Complexity AAC access units with an optional AudioSpecificConfig magic cookie.
    case aacLC = "aac-lc"
}

/// Initial session handshake exchanged when a visionOS receiver connects to a Mac sender.
public struct StreamHelloMessage: Codable, Sendable, Equatable {
    /// Protocol revision number used to reject incompatible peers cleanly.
    public let protocolVersion: Int
    /// Human-readable name of the sending Mac or receiving Vision Pro.
    public let deviceName: String
    /// Title of the currently projected display, window, or application.
    public let sourceTitle: String?
    /// Encoded video frame width in pixels.
    public let width: Int?
    /// Encoded video frame height in pixels.
    public let height: Int?
    /// Target frame rate in frames per second.
    public let fps: Int?
    /// Active video codec used for `videoFrame` payloads.
    public let videoCodec: StreamVideoCodec?
    /// Whether the sender is streaming system or app audio alongside video.
    public let audioEnabled: Bool
    /// Active audio codec used for `audioFrame` payloads.
    public let audioCodec: StreamAudioCodec?
    /// Audio sample rate in Hz (typically 48000).
    public let audioSampleRate: Int?
    /// Number of interleaved/planar audio channels (typically 2).
    public let audioChannelCount: Int?
    /// Base64-encoded AudioToolbox magic cookie (`AudioSpecificConfig`) for AAC initialization.
    public let audioMagicCookieBase64: String?

    /// Creates a session hello payload.
    public init(
        protocolVersion: Int = StreamProtocolConstants.protocolVersion,
        deviceName: String,
        sourceTitle: String? = nil,
        width: Int? = nil,
        height: Int? = nil,
        fps: Int? = nil,
        videoCodec: StreamVideoCodec? = nil,
        audioEnabled: Bool = false,
        audioCodec: StreamAudioCodec? = nil,
        audioSampleRate: Int? = nil,
        audioChannelCount: Int? = nil,
        audioMagicCookieBase64: String? = nil
    ) {
        self.protocolVersion = protocolVersion
        self.deviceName = deviceName
        self.sourceTitle = sourceTitle
        self.width = width
        self.height = height
        self.fps = fps
        self.videoCodec = videoCodec
        self.audioEnabled = audioEnabled
        self.audioCodec = audioCodec
        self.audioSampleRate = audioSampleRate
        self.audioChannelCount = audioChannelCount
        self.audioMagicCookieBase64 = audioMagicCookieBase64
    }
}

/// Control commands exchanged during an active streaming session.
public enum StreamControlAction: String, Codable, Sendable, Equatable {
    /// Asks the sender to emit an immediate IDR keyframe for recovery or late join.
    case requestKeyframe
    /// Asks the sender to pause media transmission temporarily.
    case pause
    /// Asks the sender to resume media transmission.
    case resume
    /// Asks the sender to terminate the current client session gracefully.
    case stop
}

/// JSON control message payload carried inside `.control` packets.
public struct StreamControlMessage: Codable, Sendable, Equatable {
    /// Requested control operation.
    public let action: StreamControlAction
    /// Optional human-readable diagnostic or reason text.
    public let reason: String?

    /// Creates a control message with the specified action.
    public init(action: StreamControlAction, reason: String? = nil) {
        self.action = action
        self.reason = reason
    }
}

/// Timestamp payload carried inside `.ping` and `.pong` packets for RTT calculation.
public struct StreamPingMessage: Codable, Sendable, Equatable {
    /// Sender monotonic timestamp in microseconds when the ping was created.
    public let timestampMicroseconds: Int64

    /// Creates a ping/pong payload carrying the origin timestamp.
    public init(timestampMicroseconds: Int64) {
        self.timestampMicroseconds = timestampMicroseconds
    }
}

/// Shared JSON encoder/decoder configuration for protocol control payloads.
public enum StreamCodecJSON {
    /// Encoder used for JSON packets.
    public static let encoder = JSONEncoder()
    /// Decoder used for JSON packets.
    public static let decoder = JSONDecoder()
}
