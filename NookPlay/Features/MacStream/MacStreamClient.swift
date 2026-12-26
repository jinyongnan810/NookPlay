//
//  MacStreamClient.swift
//  NookPlay
//

import Foundation
import Network
import NookPlayStreamProtocol
import Synchronization
import UIKit

/// Manages the low-latency TCP client connection and packet demuxing from a Mac sender.
final nonisolated class MacStreamClient: @unchecked Sendable {
    /// Callbacks invoked on the network queue as packets arrive from the Mac sender.
    struct Handlers: Sendable {
        /// Fired when the TCP connection becomes ready or fails/closes.
        let onStateChanged: @Sendable (MacStreamConnectionState) -> Void
        /// Fired whenever the sender transmits initial or updated session metadata.
        let onHello: @Sendable (StreamHelloMessage) -> Void
        /// Fired whenever codec parameter sets (`hvcc`/`avcc`) arrive.
        let onVideoConfig: @Sendable (Data) -> Void
        /// Fired for every incoming encoded video frame.
        let onVideoFrame: @Sendable (IncomingVideoFrame) -> Void
        /// Fired for every incoming encoded AAC-LC audio frame.
        let onAudioFrame: @Sendable (IncomingAudioFrame) -> Void
        /// Fired when a `pong` returns with the measured round-trip latency in milliseconds.
        let onRTTUpdated: @Sendable (Int) -> Void
    }

    /// Thread-safe connection state wrapped inside `Mutex`.
    private struct ClientState {
        /// Active TCP connection to the Mac sender.
        var connection: NWConnection?
        /// Incremental stream parser converting TCP chunks into complete `StreamPacket` values.
        var decoder = StreamPacketDecoder()
        /// Repeating keepalive ping task measuring RTT.
        var pingTask: Task<Void, Never>?
        /// Indicates whether the client has been disconnected.
        var isClosed = false
    }

    /// Serializes connection lifecycle and packet buffer mutations.
    private let state = Mutex(ClientState())
    /// High-priority serial queue servicing TCP reads and writes.
    private let queue = DispatchQueue(label: "com.kinn.NookPlay.macStreamClient", qos: .userInteractive)
    /// Event handlers wired by `MacStreamSession`.
    private let handlers: Handlers
    /// Monotonic device name sent in the initial receiver `hello` message.
    private let deviceName: String

    /// Creates a new stream client targeting one Mac sender.
    init(deviceName: String, handlers: Handlers) {
        self.deviceName = deviceName
        self.handlers = handlers
    }

    /// Opens a TCP connection (`noDelay = true`) to the given Bonjour endpoint.
    func connect(to endpoint: NWEndpoint) {
        // Step 1: Close any previous connection cleanly before dialing again.
        disconnect()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.includePeerToPeer = true

        let connection = NWConnection(to: endpoint, using: parameters)
        state.withLock { state in
            state.connection = connection
            state.decoder.reset()
            state.isClosed = false
        }

        handlers.onStateChanged(.connecting)

        // Step 2: Observe readiness, send receiver hello, and begin the read loop.
        connection.stateUpdateHandler = { [weak self] newState in
            guard let self else {
                return
            }

            switch newState {
            case .ready:
                handlers.onStateChanged(.connected)
                sendHello()
                requestKeyframe()
                startPingLoop()
                receiveNextChunk()

            case let .failed(error):
                close(with: .failed(error.localizedDescription))

            case .cancelled:
                close(with: .idle)

            default:
                break
            }
        }

        connection.start(queue: queue)
    }

    /// Gracefully sends a `.stop` control command and tears down the socket.
    func disconnect() {
        let (connection, pingTask) = state.withLock { state -> (NWConnection?, Task<Void, Never>?) in
            state.isClosed = true
            let conn = state.connection
            let task = state.pingTask
            state.connection = nil
            state.pingTask = nil
            state.decoder.reset()
            return (conn, task)
        }

        pingTask?.cancel()
        if let connection {
            if let stopPacket = try? StreamPacket.json(
                type: .control,
                value: StreamControlMessage(action: .stop)
            ) {
                connection.send(content: stopPacket.encoded(), completion: .contentProcessed { _ in
                    connection.cancel()
                })
            } else {
                connection.cancel()
            }
        }
    }

    /// Asks the Mac sender to emit an immediate IDR keyframe.
    func requestKeyframe() {
        guard let packet = try? StreamPacket.json(
            type: .control,
            value: StreamControlMessage(action: .requestKeyframe)
        ) else {
            return
        }

        send(packet)
    }

    /// Sends the receiver's identification handshake to the Mac sender.
    private func sendHello() {
        let hello = StreamHelloMessage(deviceName: deviceName)
        guard let packet = try? StreamPacket.json(type: .hello, value: hello) else {
            return
        }

        send(packet)
    }

    /// Encodes and writes a packet onto the active connection.
    private func send(_ packet: StreamPacket) {
        let connection = state.withLock { state -> NWConnection? in
            state.isClosed ? nil : state.connection
        }
        guard let connection else {
            return
        }

        connection.send(content: packet.encoded(), completion: .contentProcessed { _ in })
    }

    /// Loops reading arbitrary TCP byte chunks until the stream closes or errors.
    private func receiveNextChunk() {
        let connection = state.withLock { state -> NWConnection? in
            state.isClosed ? nil : state.connection
        }
        guard let connection else {
            return
        }

        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else {
                return
            }

            if let data, !data.isEmpty {
                handleIncomingBytes(data)
            }

            if let error {
                close(with: .failed(error.localizedDescription))
                return
            }

            if isComplete {
                close(with: .failed("The Mac stopped streaming."))
                return
            }

            let stillOpen = state.withLock { !$0.isClosed }
            if stillOpen {
                receiveNextChunk()
            }
        }
    }

    /// Appends received bytes to the incremental decoder and dispatches complete packets.
    private func handleIncomingBytes(_ data: Data) {
        var packets: [StreamPacket] = []
        var decodeError: Error?

        state.withLock { state in
            state.decoder.append(data)
            do {
                while let packet = try state.decoder.nextPacket() {
                    packets.append(packet)
                }
            } catch {
                decodeError = error
            }
        }

        if let decodeError {
            close(with: .failed("Stream protocol error: \(decodeError.localizedDescription)"))
            return
        }

        for packet in packets {
            switch packet.type {
            case .hello:
                if let hello = try? StreamCodecJSON.decoder.decode(StreamHelloMessage.self, from: packet.payload) {
                    handlers.onHello(hello)
                }

            case .videoConfig:
                handlers.onVideoConfig(packet.payload)

            case .videoFrame:
                guard packet.payload.count > 1 else {
                    continue
                }

                let start = packet.payload.startIndex
                let flags = StreamVideoFrameFlags(rawValue: packet.payload[start])
                let naluData = Data(packet.payload[(start + 1)...])
                handlers.onVideoFrame(
                    IncomingVideoFrame(
                        presentationTimeMicroseconds: packet.presentationTimeMicroseconds,
                        isKeyframe: flags.contains(.keyframe),
                        naluData: naluData
                    )
                )

            case .audioFrame:
                handlers.onAudioFrame(
                    IncomingAudioFrame(
                        presentationTimeMicroseconds: packet.presentationTimeMicroseconds,
                        data: packet.payload
                    )
                )

            case .pong:
                if let ping = try? StreamCodecJSON.decoder.decode(StreamPingMessage.self, from: packet.payload) {
                    let elapsed = Self.monotonicMicroseconds() - ping.timestampMicroseconds
                    let rttMs = max(0, Int((Double(elapsed) / 1000.0).rounded()))
                    handlers.onRTTUpdated(rttMs)
                }

            case .ping:
                send(StreamPacket(type: .pong, payload: packet.payload))

            case .control:
                break
            }
        }
    }

    /// Starts a 2-second keepalive ping loop to track network RTT.
    private func startPingLoop() {
        let task = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, let self else {
                    return
                }

                let ping = StreamPingMessage(timestampMicroseconds: Self.monotonicMicroseconds())
                if let packet = try? StreamPacket.json(type: .ping, value: ping) {
                    send(packet)
                }
            }
        }

        let previousTask = state.withLock { state -> Task<Void, Never>? in
            let prev = state.pingTask
            state.pingTask = task
            return prev
        }
        previousTask?.cancel()
    }

    /// Closes the connection once and reports the terminal state to listeners.
    private func close(with finalState: MacStreamConnectionState) {
        let (connection, pingTask) = state.withLock { state -> (NWConnection?, Task<Void, Never>?) in
            guard !state.isClosed else {
                return (nil, nil)
            }

            state.isClosed = true
            let conn = state.connection
            let task = state.pingTask
            state.connection = nil
            state.pingTask = nil
            state.decoder.reset()
            return (conn, task)
        }

        pingTask?.cancel()
        connection?.cancel()
        handlers.onStateChanged(finalState)
    }

    /// Returns monotonic uptime in microseconds for accurate RTT calculation.
    private static func monotonicMicroseconds() -> Int64 {
        Int64((ProcessInfo.processInfo.systemUptime * 1_000_000.0).rounded())
    }
}
