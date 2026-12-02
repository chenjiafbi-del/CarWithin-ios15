//
//  RelayClient.swift
//  DashCastExtension
//
//  Loopback WebSocket client. The extension process cannot open ports, so it
//  dials the host app's 127.0.0.1:8791 relay and streams frames into it. A
//  reconnect loop keeps working when the host app restarts.
//
import Foundation
import Network
import Security

final class RelayClient {
    private let queue = DispatchQueue(label: "com.dashcast.ext.relay")
    private let port: UInt16
    private var connection: NWConnection?
    private var decoder = WebSocketFrameDecoder(requireMask: false)
    private var handshakeBuffer = Data()
    private var upgraded = false
    private var reconnectTimer: DispatchSourceTimer?
    private var retryDelay: TimeInterval = 0.25
    private var key: String = RelayClient.randomKey()

    /// Text messages from the host app: keyframe / quality / stop.
    var onControl: ((String) -> Void)?
    var onConnected: (() -> Void)?
    var onDisconnected: (() -> Void)?

    private(set) var isConnected = false
    private var droppedSendFailures = 0

    init(port: UInt16 = DashCastProtocol.defaultRelayPort) {
        self.port = port
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.stop()
            self.connect()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.reconnectTimer?.cancel()
            self.reconnectTimer = nil
            self.connection?.cancel()
            self.connection = nil
            self.upgraded = false
            self.isConnected = false
        }
    }

    // MARK: - Connect

    private func connect() {
        guard connection == nil else { return }
        key = RelayClient.randomKey()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let connection = NWConnection(host: NWEndpoint.Host("127.0.0.1"), port: nwPort, using: parameters)
        self.connection = connection
        handshakeBuffer.removeAll()
        decoder = WebSocketFrameDecoder(requireMask: false)
        upgraded = false

        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendHandshake()
                self.receive()
            case .failed, .cancelled:
                self.handleDisconnect()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func sendHandshake() {
        let lines = [
            "GET /ws HTTP/1.1",
            "Host: 127.0.0.1:\(port)",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: \(key)",
            "Sec-WebSocket-Version: 13",
            "",
            ""
        ]
        let request = lines.joined(separator: "\r\n")
        connection?.send(content: Data(request.utf8), completion: .contentProcessed { _ in })
    }

    private func receive() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 32 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.consume(data) }
            if error != nil || isComplete {
                self.handleDisconnect()
                return
            }
            self.receive()
        }
    }

    private func consume(_ data: Data) {
        if !upgraded {
            handshakeBuffer.append(data)
            guard let text = String(data: handshakeBuffer, encoding: .utf8),
                  let range = text.range(of: "\r\n\r\n") else { return }
            guard text.hasPrefix("HTTP/1.1 101") else {
                ensureDisconnected()
                return
            }
            upgraded = true
            isConnected = true
            retryDelay = 0.25
            let consumed = handshakeBuffer.distance(from: handshakeBuffer.startIndex,
                                                    to: handshakeBuffer.startIndex.advanced(by: text.distance(from: text.startIndex, to: range.upperBound)))
            let leftover = handshakeBuffer.subdata(in: handshakeBuffer.startIndex.advanced(by: consumed)..<handshakeBuffer.endIndex)
            handshakeBuffer.removeAll()
            onConnected?()
            if !leftover.isEmpty { decoder.append(leftover) }
            drain()
            return
        }
        decoder.append(data)
        drain()
    }

    private func drain() {
        while let frame = try? decoder.next() {
            switch frame.opcode {
            case .text:
                onControl?(String(decoding: frame.payload, as: UTF8.self))
            case .ping:
                sendRaw(WebSocketFrame(opcode: .pong, payload: frame.payload).encoded(mask: true))
            case .close:
                ensureDisconnected()
            default:
                break
            }
        }
    }

    // MARK: - Send

    func send(frame: MediaFrame) {
        guard let data = try? frame.encoded() else { return }
        sendRaw(WebSocketFrame(opcode: .binary, payload: data).encoded(mask: true))
    }

    func sendJSON(_ data: Data) {
        sendRaw(WebSocketFrame(opcode: .text, payload: data).encoded(mask: true))
    }

    func sendJSON<T: Encodable>(_ message: T) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        sendJSON(data)
    }

    private func sendRaw(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.isConnected, let connection = self.connection else { return }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                guard error != nil, let self else { return }
                self.droppedSendFailures += 1
                if self.droppedSendFailures > 30 {
                    self.ensureDisconnected()
                }
            })
        }
    }

    // MARK: - Reconnect

    private func handleDisconnect() {
        ensureDisconnected()
        scheduleReconnect()
    }

    private func ensureDisconnected() {
        let wasConnected = isConnected
        connection?.cancel()
        connection = nil
        upgraded = false
        isConnected = false
        if wasConnected { onDisconnected?() }
    }

    private func scheduleReconnect() {
        reconnectTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let delay = retryDelay
        timer.schedule(deadline: .now() + delay)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryDelay = min(self.retryDelay * 1.8, 3.0)
            self.connect()
        }
        timer.resume()
        reconnectTimer = timer
    }

    static func randomKey() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
    }
}
