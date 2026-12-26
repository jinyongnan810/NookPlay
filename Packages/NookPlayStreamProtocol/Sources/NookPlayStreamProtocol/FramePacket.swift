//
//  FramePacket.swift
//  NookPlayStreamProtocol
//

import Foundation

/// A single framed message sent over the NookPlay LAN streaming connection.
public struct StreamPacket: Sendable, Equatable {
    /// The packet kind indicating how `payload` should be interpreted.
    public let type: StreamPacketType
    /// Presentation timestamp in microseconds on the sender's stream clock.
    public let presentationTimeMicroseconds: Int64
    /// Raw payload bytes following the 13-byte fixed header.
    public let payload: Data

    /// Creates a framed stream packet ready for wire encoding.
    public init(
        type: StreamPacketType,
        presentationTimeMicroseconds: Int64 = 0,
        payload: Data
    ) {
        self.type = type
        self.presentationTimeMicroseconds = presentationTimeMicroseconds
        self.payload = payload
    }

    /// Serializes the 13-byte big-endian header and payload into a contiguous buffer.
    public func encoded() -> Data {
        // Step 1: Reserve exact capacity to avoid repeated reallocations on video frames.
        let payloadLength = UInt32(payload.count)
        var data = Data(capacity: StreamProtocolConstants.packetHeaderSize + payload.count)

        // Step 2: Append type (1 byte), payload length (4 bytes BE), and PTS (8 bytes BE).
        data.append(type.rawValue)
        data.appendBigEndian(payloadLength)
        data.appendBigEndian(UInt64(bitPattern: presentationTimeMicroseconds))

        // Step 3: Append raw payload bytes.
        data.append(payload)
        return data
    }

    /// Wraps encoded video NALUs with a leading one-byte flag prefix.
    public static func videoFrame(
        presentationTimeMicroseconds: Int64,
        isKeyframe: Bool,
        naluData: Data
    ) -> StreamPacket {
        // Step 1: Prefix the encoded sample data with the frame flags byte.
        var payload = Data(capacity: 1 + naluData.count)
        let flags: StreamVideoFrameFlags = isKeyframe ? [.keyframe] : []
        payload.append(flags.rawValue)
        payload.append(naluData)

        // Step 2: Return the completed packet.
        return StreamPacket(
            type: .videoFrame,
            presentationTimeMicroseconds: presentationTimeMicroseconds,
            payload: payload
        )
    }

    /// Encodes a Codable message as a JSON stream packet.
    public static func json(
        type: StreamPacketType,
        value: some Encodable,
        presentationTimeMicroseconds: Int64 = 0
    ) throws -> StreamPacket {
        let payload = try StreamCodecJSON.encoder.encode(value)
        return StreamPacket(
            type: type,
            presentationTimeMicroseconds: presentationTimeMicroseconds,
            payload: payload
        )
    }
}

/// Errors raised while decoding incoming framed bytes from a TCP stream.
public enum StreamPacketDecoderError: Error, Sendable, Equatable {
    /// Encountered a packet type byte not defined by the protocol.
    case unknownPacketType(UInt8)
    /// Declared payload length exceeded `StreamProtocolConstants.maxPayloadSize`.
    case payloadTooLarge(UInt32)
}

/// Incrementally parses complete `StreamPacket` values from an arbitrary byte stream.
public struct StreamPacketDecoder: Sendable {
    /// Unparsed bytes accumulated from recent socket reads.
    private var buffer = Data()

    /// Creates an empty incremental packet decoder.
    public init() {}

    /// Appends newly received bytes from the transport into the internal buffer.
    public mutating func append(_ data: Data) {
        buffer.append(data)
    }

    /// Extracts the next complete packet if enough bytes are buffered, or returns `nil`.
    public mutating func nextPacket() throws -> StreamPacket? {
        // Step 1: Wait until the full 13-byte fixed header is available.
        let headerSize = StreamProtocolConstants.packetHeaderSize
        guard buffer.count >= headerSize else {
            return nil
        }

        // Step 2: Read header fields using start-index-safe big-endian decoding.
        let start = buffer.startIndex
        let rawType = buffer[start]
        guard let packetType = StreamPacketType(rawValue: rawType) else {
            buffer.removeAll(keepingCapacity: false)
            throw StreamPacketDecoderError.unknownPacketType(rawType)
        }

        let payloadLength = buffer.readBigEndianUInt32(at: start + 1)
        guard payloadLength <= StreamProtocolConstants.maxPayloadSize else {
            buffer.removeAll(keepingCapacity: false)
            throw StreamPacketDecoderError.payloadTooLarge(payloadLength)
        }

        let rawPTS = buffer.readBigEndianUInt64(at: start + 5)
        let totalLength = headerSize + Int(payloadLength)

        // Step 3: Wait until the entire payload has arrived before consuming any bytes.
        guard buffer.count >= totalLength else {
            return nil
        }

        // Step 4: Slice out the payload and compact the remaining unread bytes.
        let payloadStart = start + headerSize
        let payloadEnd = start + totalLength
        let payload = Data(buffer[payloadStart ..< payloadEnd])
        buffer.removeSubrange(start ..< payloadEnd)

        return StreamPacket(
            type: packetType,
            presentationTimeMicroseconds: Int64(bitPattern: rawPTS),
            payload: payload
        )
    }

    /// Discards any buffered partial bytes, useful when resetting a connection.
    public mutating func reset() {
        buffer.removeAll(keepingCapacity: false)
    }
}

/// Big-endian serialization helpers kept internal to `StreamPacket`.
private extension Data {
    /// Appends a 32-bit unsigned integer in network (big-endian) byte order.
    mutating func appendBigEndian(_ value: UInt32) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes in
            append(contentsOf: bytes)
        }
    }

    /// Appends a 64-bit unsigned integer in network (big-endian) byte order.
    mutating func appendBigEndian(_ value: UInt64) {
        var bigEndian = value.bigEndian
        Swift.withUnsafeBytes(of: &bigEndian) { bytes in
            append(contentsOf: bytes)
        }
    }

    /// Reads a big-endian `UInt32` starting at the given index.
    func readBigEndianUInt32(at index: Index) -> UInt32 {
        (UInt32(self[index]) << 24)
            | (UInt32(self[index + 1]) << 16)
            | (UInt32(self[index + 2]) << 8)
            | UInt32(self[index + 3])
    }

    /// Reads a big-endian `UInt64` starting at the given index.
    func readBigEndianUInt64(at index: Index) -> UInt64 {
        let high = UInt64(readBigEndianUInt32(at: index))
        let low = UInt64(readBigEndianUInt32(at: index + 4))
        return (high << 32) | low
    }
}
