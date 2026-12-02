//
//  StreamClient.swift
//  DashCast
//
//  One browser connection. Owns its WebSocket framing state and a bounded
//  outbound queue: when the browser falls behind we drop whole media frames
//  instead of growing memory (the protocol is lossy by design, the receiver
//  asks for a keyframe after a gap).
//
import Foundation
import Network

final class StreamClient {
    let id: UUID
    let connection: NWConnection
    private let queue: DispatchQueue
    private var decoder = WebSocketFrameDecoder()
    private var handshakeBuffer = Data()
    private var pending = Data()
    private(set) var upgraded = false
    private(set) var ready = false
    private(set) var hello: ClientHelloMessage?
    private(set) var droppedFrames = 0
    private(set) var framesSent = 0
    private(set) var bytesSent = 0
    private var closed = false
    private var maxReplayBytes = DashCastProtocol.maxClientBacklogBytes

    /// Reported once per connection so the coordinator can log "browser joined".
    var onUpgrade: ((StreamClient) -> Void)?
    var onHello: ((StreamClient, ClientHelloMessage) -> Void)?
    var onQuality: ((StreamClient, QualityMessage) -> Void)?
    var onAudioToggle: ((StreamClient, Bool) -> Void)?
    var onControl: ((StreamClient, String) -> Void)?
    var onClose: ((StreamClient) -> Void)?
    var onLatency: ((StreamClient, TimeInterval) -> Void)?

    init(connection: NWConnection, queue: DispatchQueue) {
        self.id = UUID()
        self.connection = connection
        self.queue = queue
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.receive()
            case .failed, .cancelled:
                self.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    /// Completes the upgrade that `StreamServer` already parsed. Any bytes that
    /// arrived after the request headers are handed to the frame decoder, so a
    /// browser that sends its first message immediately is not dropped.
    func upgrade(with request: HTTPRequest, leftover: Data) {
        queue.async { [weak self] in
            guard let self, !self.upgraded else { return }
            guard let response = WebSocketHandshake.response(for: request) else {
                self.send(HTTPResponse.text("400 Bad Request", "expected a WebSocket upgrade"))
                self.connection.cancel()
                return
            }
            self.upgraded = true
            self.send(response)
            self.onUpgrade?(self)
            if !leftover.isEmpty {
                self.decoder.append(leftover)
                self.drain()
            }
        }
    }

    func close(code: UInt16 = 1000, reason: String = "") {
        guard !closed else { return }
        closed = true
        let payload = WebSocketHandshake.closePayload(code: code, reason: reason)
        connection.send(content: WebSocketFrame(opcode: .close, payload: payload).encoded(),
                        completion: .contentProcessed { _ in })
        connection.cancel()
        onClose?(self)
    }

    private func finish() {
        guard !closed else { return }
        closed = true
        onClose?(self)
    }

    // MARK: - Inbound

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.consume(data)
            }
            if error != nil || isComplete {
                self.finish()
                return
            }
            self.receive()
        }
    }

    private func consume(_ data: Data) {
        if !upgraded {
            handshakeBuffer.append(data)
            do {
                guard let parsed = try HTTPRequestParser.parse(handshakeBuffer) else { return }
                guard let response = WebSocketHandshake.response(for: parsed.request) else {
                    send(HTTPResponse.text("400 Bad Request", "expected a WebSocket upgrade"))
                    connection.cancel()
                    return
                }
                upgraded = true
                send(response)
                let leftover = handshakeBuffer.subdata(in: handshakeBuffer.startIndex.advanced(by: parsed.consumed)..<handshakeBuffer.endIndex)
                handshakeBuffer.removeAll()
                onUpgrade?(self)
                if !leftover.isEmpty {
                    decoder.append(leftover)
                    drain()
                }
            } catch {
                send(HTTPResponse.text("400 Bad Request", "malformed handshake"))
                connection.cancel()
            }
            return
        }
        decoder.append(data)
        drain()
    }

    private func drain() {
        do {
            while let frame = try decoder.next() {
                switch frame.opcode {
                case .text:
                    handleText(frame.payload)
                case .ping:
                    send(WebSocketFrame(opcode: .pong, payload: frame.payload).encoded())
                case .close:
                    closed = true
                    connection.cancel()
                    onClose?(self)
                default:
                    break
                }
            }
        } catch {
            close(code: 1002, reason: "frame error")
        }
    }

    private func handleText(_ payload: Data) {
        guard payload.count <= DashCastProtocol.maxTextBytes else {
            close(code: 1009, reason: "text too large")
            return
        }
        let decoder = JSONDecoder()
        guard let probe = try? decoder.decode(TypeProbe.self, from: payload) else { return }
        switch probe.type {
        case "hello":
            guard let hello = try? decoder.decode(ClientHelloMessage.self, from: payload) else {
                close(code: 1008, reason: "bad hello")
                return
            }
            ready = true
            self.hello = hello
            onHello?(self, hello)
        case "ping":
            if let ping = try? decoder.decode(PingMessage.self, from: payload) {
                sendJSON(PongMessage(t: ping.t))
            }
        case "pong":
            break
        case "quality":
            if let quality = try? decoder.decode(QualityMessage.self, from: payload) {
                onQuality?(self, quality)
            }
        case "audio":
            if let toggle = try? decoder.decode(AudioControlMessage.self, from: payload) {
                onAudioToggle?(self, toggle.enabled)
            }
        case "bye", "end":
            close(code: 1000, reason: "bye")
        default:
            onControl?(self, probe.type)
        }
    }

    private struct TypeProbe: Decodable {
        let type: String
    }

    // MARK: - Outbound

    func sendJSON<T: Encodable>(_ message: T) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        send(WebSocketFrame(opcode: .text, payload: data).encoded())
    }

    func sendJSONData(_ data: Data) {
        send(WebSocketFrame(opcode: .text, payload: data).encoded())
    }

    /// Sends one already-encoded media frame; skips the client when it is behind.
    func sendMedia(_ encodedFrame: Data, keyframe: Bool) {
        guard upgraded, ready, !closed else { return }
        if pending.count > maxReplayBytes {
            droppedFrames += 1
            if keyframe { pending.removeAll(keepingCapacity: true) } else { return }
        }
        if keyframe {
            // A new keyframe makes any queued delta frames useless.
            pending.removeAll(keepingCapacity: true)
        }
        let frame = WebSocketFrame(opcode: .binary, payload: encodedFrame).encoded()
        pending.append(frame)
        framesSent += 1
        bytesSent += encodedFrame.count
        flush()
    }

    private func flush() {
        guard !pending.isEmpty, !closed else { return }
        let chunk = pending
        pending = Data()
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil {
                self.finish()
                return
            }
            if !self.pending.isEmpty {
                self.flush()
            }
        })
    }

    private func send(_ data: Data) {
        guard !closed else { return }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    var isAlive: Bool { !closed }
}
