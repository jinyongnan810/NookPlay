//
//  ProtocolConstants.swift
//  NookPlayStreamProtocol
//

import Foundation

/// Shared constants defining the NookPlay LAN streaming wire protocol.
public enum StreamProtocolConstants {
    /// Bonjour service type advertised by the macOS sender over TCP.
    public static let bonjourServiceType = "_nookplaystream._tcp"
    /// Current protocol version negotiated during the initial hello exchange.
    public static let protocolVersion = 1
    /// Fixed byte length of each packet header (`type` + `length` + `pts`).
    public static let packetHeaderSize = 13
    /// Upper payload limit guarding against malformed or runaway frames (16 MiB).
    public static let maxPayloadSize: UInt32 = 16 * 1024 * 1024
    /// Default sample rate used for captured system and app audio (48 kHz).
    public static let audioSampleRate = 48000
    /// Default channel count used for captured stereo audio.
    public static let audioChannelCount = 2
    /// Default AAC-LC target bitrate in bits per second.
    public static let audioBitrate = 160_000
}

/// Identifies the payload format carried by a `StreamPacket`.
public enum StreamPacketType: UInt8, Sendable {
    /// Initial JSON session handshake containing device and codec metadata.
    case hello = 0x01
    /// Video codec configuration record (`hvcc` or `avcc` parameter sets).
    case videoConfig = 0x02
    /// Length-prefixed encoded video frame preceded by a one-byte flag header.
    case videoFrame = 0x03
    /// Raw encoded audio access unit (AAC-LC).
    case audioFrame = 0x04
    /// JSON control command sent between receiver and sender.
    case control = 0x05
    /// Keepalive / RTT measurement request payload.
    case ping = 0x06
    /// Keepalive / RTT measurement reply payload.
    case pong = 0x07
}

/// Bitmask flags stored in the first byte of every `videoFrame` payload.
public struct StreamVideoFrameFlags: OptionSet, Sendable, Equatable {
    /// Raw single-byte bitmask value transmitted on the wire.
    public let rawValue: UInt8

    /// Creates a video frame flag set from a raw byte.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Marks the frame as an IDR/sync keyframe that can be decoded independently.
    public static let keyframe = StreamVideoFrameFlags(rawValue: 1 << 0)
}
