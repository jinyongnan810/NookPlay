//
//  StreamServer.swift
//  NookPlaySender
//

import Foundation
import Network
import NookPlayStreamProtocol
import Synchronization

/// Advertises the Mac sender via Bonjour and streams framed video/audio packets over TCP.
final nonisolated class StreamServer: @unchecked Sendable {
    /// Maximum unacknowledged video frames queued per client before dropping non-IDR frames.
    private static let maxInFlightVideoFrames = 3

    /// Per-client connection wrapper managing framing, backpressure, and incoming controls.
    private final class ClientSession: @unchecked Sendable {
        /// Mutable session state synchronized by `Mutex`.
        struct SessionState {
            /// Friendly device name reported by the receiver during handshake.
            var deviceName = "Vision Pro"
            /// Incremental packet parser reading incoming control/ping packets.
            var decoder = StreamPacketDecoder()
            /// Number of video packets currently queued in `NWConnection`.
            var inFlightVideoFrames = 0
            /// Wait for an IDR keyframe after dropping frames under backpressure.
            var waitingForKeyframe = true
            /// Whether the receiver asked to pause media delivery.
            var isPaused = false
            /// Whether the session has been cancelled.
            var isClosed = false
        }

        /// Stable unique identifier for this client session.
        let id = UUID()
        /// Active TCP connection to the receiver.
        let connection: NWConnection
        /// Serial queue driving reads, writes, and state updates for this connection.
        let queue: DispatchQueue
        /// Synchronized runtime state for this client.
        let state = Mutex(SessionState())
        /// Callback invoked when the client requests an immediate keyframe.
        let onRequestKeyframe: @Sendable () -> Void
        /// Callback invoked when a client reports its name or disconnects.
        let onStateChange: @Sendable () -> Void
        /// Callback invoked when a video frame is dropped due to backpressure.
        let onFrameDropped: @Sendable () -> Void
        /// Callback invoked when this session terminates.
        let onClosed: @Sendable (UUID) -> Void

        /// Creates a managed client session for an accepted `NWConnection`.
        init(
            connection: NWConnection,
            queue: DispatchQueue,
            onRequestKeyframe: @escaping @Sendable () -> Void,
            onStateChange: @escaping @Sendable () -> Void,
            onFrameDropped: @escaping @Sendable () -> Void,
            onClosed: @escaping @Sendable (UUID) -> Void
        ) {
            self.connection = connection
            self.queue = queue
            self.onRequestKeyframe = onRequestKeyframe
            self.onStateChange = onStateChange
            self.onFrameDropped = onFrameDropped
            self.onClosed = onClosed
        }

        /// Starts receiving packets and transitions the connection to ready.
        func start(initialHello: StreamHelloMessage, initialVideoConfig: Data?) {
            connection.stateUpdateHandler = { [weak self] newState in
                guard let self else {
                    return
                }

                switch newState {
                case .ready:
                    sendHello(initialHello)
                    if let initialVideoConfig {
                        sendPacket(StreamPacket(type: .videoConfig, payload: initialVideoConfig), isVideoFrame: false)
                    }
                    onRequestKeyframe()
                    receiveNextChunk()
                    onStateChange()

                case .failed, .cancelled:
                    close()

                default:
                    break
                }
            }
            connection.start(queue: queue)
        }

        /// Returns the client's display name for UI status labels.
        var deviceName: String {
            state.withLock { $0.deviceName }
        }

        /// Sends a JSON `hello` packet describing the current Mac sender configuration.
        func sendHello(_ hello: StreamHelloMessage) {
            guard let packet = try? StreamPacket.json(type: .hello, value: hello) else {
                return
            }

            sendPacket(packet, isVideoFrame: false)
        }

        /// Sends an encoded video frame while enforcing strict low-latency backpressure.
        func sendVideo(_ chunk: EncodedVideoChunk) {
            let decision: (shouldSend: Bool, requestKeyframe: Bool) = state.withLock { state in
                guard !state.isClosed, !state.isPaused else {
                    return (false, false)
                }

                if state.inFlightVideoFrames >= StreamServer.maxInFlightVideoFrames {
                    state.waitingForKeyframe = true
                    return (false, true)
                }

                if state.waitingForKeyframe {
                    guard chunk.isKeyframe else {
                        return (false, false)
                    }

                    state.waitingForKeyframe = false
                }

                state.inFlightVideoFrames += 1
                return (true, false)
            }

            guard decision.shouldSend else {
                onFrameDropped()
                if decision.requestKeyframe {
                    onRequestKeyframe()
                }
                return
            }

            if chunk.isKeyframe, let configData = chunk.configData {
                sendPacket(StreamPacket(type: .videoConfig, payload: configData), isVideoFrame: false)
            }

            let packet = StreamPacket.videoFrame(
                presentationTimeMicroseconds: chunk.presentationTimeMicroseconds,
                isKeyframe: chunk.isKeyframe,
                naluData: chunk.naluData
            )
            sendPacket(packet, isVideoFrame: true)
        }

        /// Sends an encoded AAC-LC audio packet to this client.
        func sendAudio(_ chunk: EncodedAudioChunk) {
            let canSend = state.withLock { !$0.isClosed && !$0.isPaused }
            guard canSend else {
                return
            }

            let packet = StreamPacket(
                type: .audioFrame,
                presentationTimeMicroseconds: chunk.presentationTimeMicroseconds,
                payload: chunk.data
            )
            sendPacket(packet, isVideoFrame: false)
        }

        /// Sends an encoded packet over the TCP connection and tracks in-flight video frames.
        func sendPacket(_ packet: StreamPacket, isVideoFrame: Bool) {
            let encoded = packet.encoded()
            connection.send(content: encoded, completion: .contentProcessed { [weak self] error in
                guard let self else {
                    return
                }

                if isVideoFrame {
                    state.withLock { state in
                        state.inFlightVideoFrames = max(0, state.inFlightVideoFrames - 1)
                    }
                }

                if error != nil {
                    close()
                }
            })
        }

        /// Cancels the underlying TCP connection and notifies the server once.
        func close() {
            let shouldNotify = state.withLock { state -> Bool in
                guard !state.isClosed else {
                    return false
                }

                state.isClosed = true
                return true
            }

            guard shouldNotify else {
                return
            }

            connection.cancel()
            onClosed(id)
        }

        /// Loops reading arbitrary TCP chunks and feeding complete packets into the dispatcher.
        private func receiveNextChunk() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
                guard let self else {
                    return
                }

                if let data, !data.isEmpty {
                    handleIncomingBytes(data)
                }

                if isComplete || error != nil {
                    close()
                    return
                }

                let stillOpen = state.withLock { !$0.isClosed }
                if stillOpen {
                    receiveNextChunk()
                }
            }
        }

        /// Decodes incoming framed packets and reacts to hello, control, and ping messages.
        private func handleIncomingBytes(_ data: Data) {
            var packets: [StreamPacket] = []
            var decodeFailed = false

            state.withLock { state in
                state.decoder.append(data)
                do {
                    while let packet = try state.decoder.nextPacket() {
                        packets.append(packet)
                    }
                } catch {
                    decodeFailed = true
                }
            }

            if decodeFailed {
                close()
                return
            }

            for packet in packets {
                switch packet.type {
                case .hello:
                    if let hello = try? StreamCodecJSON.decoder.decode(StreamHelloMessage.self, from: packet.payload) {
                        state.withLock { $0.deviceName = hello.deviceName }
                        onStateChange()
                    }

                case .control:
                    if let control = try? StreamCodecJSON.decoder.decode(StreamControlMessage.self, from: packet.payload) {
                        handleControl(control)
                    }

                case .ping:
                    sendPacket(StreamPacket(type: .pong, payload: packet.payload), isVideoFrame: false)

                case .videoConfig, .videoFrame, .audioFrame, .pong:
                    break
                }
            }
        }

        /// Applies receiver-issued control commands.
        private func handleControl(_ control: StreamControlMessage) {
            switch control.action {
            case .requestKeyframe:
                state.withLock { $0.waitingForKeyframe = true }
                onRequestKeyframe()

            case .pause:
                state.withLock { $0.isPaused = true }

            case .resume:
                state.withLock { state in
                    state.isPaused = false
                    state.waitingForKeyframe = true
                }
                onRequestKeyframe()

            case .stop:
                close()
            }
        }
    }

    /// Synchronized server state shared across capture, network, and UI calls.
    private struct ServerState {
        /// Active `NWListener` advertising the Bonjour service.
        var listener: NWListener?
        /// Connected Vision Pro client sessions keyed by UUID.
        var sessions: [UUID: ClientSession] = [:]
        /// Latest handshake metadata sent to newly connected clients.
        var latestHello = StreamHelloMessage(deviceName: Host.current().localizedName ?? "Mac")
        /// Latest serialized codec parameter sets sent before the first video frame.
        var latestVideoConfig: Data?
    }

    /// Mutex guarding listener lifecycle, session table, and handshake metadata.
    private let state = Mutex(ServerState())
    /// Serial queue servicing listener accept events and client socket IO.
    private let queue = DispatchQueue(label: "com.kinn.NookPlaySender.network", qos: .userInteractive)
    /// Callback asking the video encoder for an immediate IDR frame.
    private let onRequestKeyframe: @Sendable () -> Void
    /// Callback fired whenever connected clients change.
    private let onClientsChanged: @Sendable ([String]) -> Void
    /// Callback fired when a video packet is dropped due to backpressure.
    private let onFrameDropped: @Sendable () -> Void
    /// Callback fired when listener state transitions to failed.
    private let onServerError: @Sendable (String) -> Void

    /// Creates a LAN stream server ready to advertise via Bonjour.
    init(
        onRequestKeyframe: @escaping @Sendable () -> Void,
        onClientsChanged: @escaping @Sendable ([String]) -> Void,
        onFrameDropped: @escaping @Sendable () -> Void,
        onServerError: @escaping @Sendable (String) -> Void
    ) {
        self.onRequestKeyframe = onRequestKeyframe
        self.onClientsChanged = onClientsChanged
        self.onFrameDropped = onFrameDropped
        self.onServerError = onServerError
    }

    /// Starts listening on an ephemeral TCP port and advertises `_nookplaystream._tcp`.
    func start(hello: StreamHelloMessage) throws {
        stop()

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 5

        let parameters = NWParameters(tls: nil, tcp: tcpOptions)
        parameters.includePeerToPeer = true

        let listener = try NWListener(using: parameters)
        let serviceName = Host.current().localizedName ?? "Mac"
        listener.service = NWListener.Service(
            name: serviceName,
            type: StreamProtocolConstants.bonjourServiceType
        )

        listener.stateUpdateHandler = { [weak self] newState in
            guard let self else {
                return
            }

            if case let .failed(error) = newState {
                onServerError(error.localizedDescription)
            }
        }

        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }

        state.withLock { state in
            state.listener = listener
            state.latestHello = hello
        }
        listener.start(queue: queue)
    }

    /// Updates cached session metadata and broadcasts a refreshed `hello` to connected clients.
    func updateHello(_ hello: StreamHelloMessage) {
        let sessions = state.withLock { state -> [ClientSession] in
            state.latestHello = hello
            return Array(state.sessions.values)
        }
        for session in sessions {
            session.sendHello(hello)
        }
    }

    /// Broadcasts an encoded video frame to all connected receivers.
    func broadcast(video chunk: EncodedVideoChunk) {
        let sessions = state.withLock { state -> [ClientSession] in
            if let configData = chunk.configData {
                state.latestVideoConfig = configData
            }
            return Array(state.sessions.values)
        }
        for session in sessions {
            session.sendVideo(chunk)
        }
    }

    /// Broadcasts an encoded AAC-LC audio frame to all connected receivers.
    func broadcast(audio chunk: EncodedAudioChunk) {
        let sessions = state.withLock { Array($0.sessions.values) }
        for session in sessions {
            session.sendAudio(chunk)
        }
    }

    /// Disconnects all active clients and stops Bonjour advertisement.
    func stop() {
        let (listener, sessions) = state.withLock { state -> (NWListener?, [ClientSession]) in
            let currentListener = state.listener
            let currentSessions = Array(state.sessions.values)
            state.listener = nil
            state.sessions.removeAll()
            state.latestVideoConfig = nil
            return (currentListener, currentSessions)
        }

        listener?.cancel()
        for session in sessions {
            session.close()
        }
        onClientsChanged([])
    }

    /// Wraps an incoming TCP connection in a managed `ClientSession`.
    private func accept(_ connection: NWConnection) {
        let session = ClientSession(
            connection: connection,
            queue: queue,
            onRequestKeyframe: onRequestKeyframe,
            onStateChange: { [weak self] in
                self?.notifyClientsChanged()
            },
            onFrameDropped: onFrameDropped,
            onClosed: { [weak self] sessionID in
                self?.removeSession(id: sessionID)
            }
        )

        let (hello, videoConfig) = state.withLock { state -> (StreamHelloMessage, Data?) in
            state.sessions[session.id] = session
            return (state.latestHello, state.latestVideoConfig)
        }
        session.start(initialHello: hello, initialVideoConfig: videoConfig)
    }

    /// Removes a closed session and updates UI client list.
    private func removeSession(id: UUID) {
        let removed = state.withLock { state -> Bool in
            state.sessions.removeValue(forKey: id) != nil
        }
        if removed {
            notifyClientsChanged()
        }
    }

    /// Publishes the latest connected client device names.
    private func notifyClientsChanged() {
        let names = state.withLock { $0.sessions.values.map(\.deviceName) }
        onClientsChanged(names)
    }
}
