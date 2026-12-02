//
//  RelayServer.swift
//  DashCast
//
//  Loopback WebSocket endpoint (default port 8791) that the broadcast extension
//  connects to. Only the local app process talks to it, so there is no auth, but
//  it still goes through the same RFC 6455 handshake helpers as the LAN server.
//
//  Protocol on this socket: binary = 15-byte header + H.264/PCM payload,
//  text = JSON control (the receiver sends {"type":"keyframe"} when it needs an
//  IDR frame, the extension answers by encoding one immediately).
//
import Foundation
import Network
import DashCastCore

final class RelayServer {
    private let queue = DispatchQueue(label: "com.dashcast.relay")
    private let port: UInt16
    private var listener: NWListener?
    private var connection: NWConnection?
    private var decoder = WebSocketFrameDecoder()
    private var handshakeBuffer = Data()
    private var upgraded = false

    /// Media frames arriving from the extension.
    var onFrame: ((MediaFrame) -> Void)?
    /// Connection state as seen by the LAN server (drives the status label).
    var onExtensionConnected: ((Bool) -> Void)?
    /// Called when a browser asks for a keyframe and the request should reach
    /// the encoder (the extension listens for it on the same socket).
    var onControlMessage: ((String) -> Void)?

    private(set) var framesReceived = 0
    private(set) var bytesReceived = 0

    init(port: UInt16) {
        self.port = port
    }

    func start() throws {
        stop()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw DashCastError.invalidHandshake("invalid relay port \(port)")
        }
        let listener = try NWListener(using: parameters, on: nwPort)
        listener.stateUpdateHandler = { [weak self] state in
            self?.queue.async {
                guard let self else { return }
                if case let .failed(error) = state {
                    self.onExtensionConnected?(false)
                    self.lastError = "监听失败: \(error)"
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.accept(connection)
        }
        self.listener = listener
        listener.start(queue: queue)
    }

    private(set) var lastError: String?

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = nil
            self.listener?.cancel()
            self.listener = nil
            self.upgraded = false
            self.handshakeBuffer.removeAll()
            self.decoder = WebSocketFrameDecoder()
            self.onExtensionConnected?(false)
        }
    }

    // MARK: - Connection handling

    private func accept(_ incoming: NWConnection) {
        queue.async { [weak self] in
            guard let self else { return }
            self.connection?.cancel()
            self.connection = incoming
            self.upgraded = false
            self.handshakeBuffer.removeAll()
            self.decoder = WebSocketFrameDecoder()
            incoming.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.onExtensionConnected?(true)
                    self.receive()
                case .failed, .cancelled:
                    self.onExtensionConnected?(false)
                default:
                    break
                }
            }
            incoming.start(queue: self.queue)
        }
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let error {
                self.lastError = "接收失败: \(error)"
                self.onExtensionConnected?(false)
                return
            }
            if let data, !data.isEmpty {
                self.consume(data)
            }
            if isComplete {
                self.onExtensionConnected?(false)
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
                    send(HTTPResponse.text("400 Bad Request", "websocket endpoint"))
                    connection?.cancel()
                    return
                }
                upgraded = true
                send(response)
                let leftover = handshakeBuffer.subdata(in: handshakeBuffer.startIndex.advanced(by: parsed.consumed)..<handshakeBuffer.endIndex)
                handshakeBuffer.removeAll()
                if !leftover.isEmpty {
                    decoder.append(leftover)
                    drainFrames()
                }
            } catch {
                send(HTTPResponse.text("400 Bad Request", "malformed handshake"))
                connection?.cancel()
            }
            return
        }
        decoder.append(data)
        drainFrames()
    }

    private func drainFrames() {
        do {
            while let frame = try decoder.next() {
                switch frame.opcode {
                case .binary:
                    framesReceived += 1
                    bytesReceived += frame.payload.count
                    if let media = try? MediaFrame.decode(frame.payload) {
                        onFrame?(media)
                    }
                case .text:
                    onControlMessage?(String(decoding: frame.payload, as: UTF8.self))
                case .ping:
                    send(WebSocketFrame(opcode: .pong, payload: frame.payload).encoded())
                case .close:
                    send(WebSocketFrame(opcode: .close, payload: WebSocketHandshake.closePayload(code: 1000)).encoded())
                    connection?.cancel()
                default:
                    break
                }
            }
        } catch {
            lastError = "帧解析失败: \(error)"
            connection?.cancel()
        }
    }

    private func send(_ data: Data) {
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            if let error { self?.lastError = "发送失败: \(error)" }
        })
    }

    /// Sends one JSON text message to the extension (keyframe / quality / stop).
    func sendJSONData(_ data: Data) {
        guard upgraded else { return }
        queue.async { [weak self] in
            self?.send(WebSocketFrame(opcode: .text, payload: data).encoded())
        }
    }

    func sendJSON<T: Encodable>(_ message: T) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        sendJSONData(data)
    }
}