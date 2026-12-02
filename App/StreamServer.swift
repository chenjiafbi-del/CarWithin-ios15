//
//  StreamServer.swift
//  DashCast
//
//  LAN side of the pipeline: serves the receiver page (HTTP) and fans encoded
//  media frames out to every connected browser (WebSocket). Media is encoded
//  once and the same Data is handed to every client, so adding viewers does not
//  multiply copy cost.
//
import Foundation
import Network

final class StreamServer {
    private let queue = DispatchQueue(label: "com.dashcast.stream")
    private let settings: Settings

    private var listener: NWListener?
    private var clients: [UUID: StreamClient] = [:]
    private var publisher: DNSSDPublisher?
    private var pingTimer: DispatchSourceTimer?
    private var pendingKeyframe = false
    private var lastKeyframeAt = Date.distantPast
    private var statsWindow = StatsWindow()

    private(set) var format: FormatMessage?
    private(set) var config: ConfigMessage?
    private(set) var lastError: String?

    var onClientCountChange: ((Int) -> Void)?
    var onKeyframeRequested: (() -> Void)?
    var onQualityRequested: ((QualityMessage) -> Void)?
    var onAudioToggle: ((Bool) -> Void)?
    var onLog: ((String, LogLevel) -> Void)?
    var onFirstClient: (() -> Void)?

    init(settings: Settings) {
        self.settings = settings
    }

    func start() throws {
        stop()
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.includePeerToPeer = true
        guard let port = NWEndpoint.Port(rawValue: settings.port) else {
            throw DashCastError.invalidHandshake("invalid stream port \(settings.port)")
        }
        let listener = try NWListener(using: parameters, on: port)
        listener.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.onLog?("局域网接收页已就绪：http://\(self.settings.deviceName):\(self.settings.port)/", .info)
            case let .failed(error):
                self.lastError = "端口 \(self.settings.port) 监听失败：\(error.localizedDescription)"
                self.onLog?(self.lastError ?? "监听失败", .error)
            default:
                break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            self?.queue.async { self?.accept(connection) }
        }
        listener.start(queue: queue)
        self.listener = listener

        let advertisement = DNSSDAdvertisement(name: DNSSDAdvertisement.defaultName(deviceName: settings.deviceName),
                                              port: settings.port,
                                              resolution: settings.resolution.advertised,
                                              audioEnabled: settings.audioEnabled)
        let publisher = DNSSD.publish(advertisement)
        publisher.onStateChange = { [weak self] (text: String) in
            self?.onLog?("Bonjour：\(text)", .debug)
        }
        publisher.start()
        self.publisher = publisher

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.sendPing() }
        timer.resume()
        pingTimer = timer
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pingTimer?.cancel()
            self.pingTimer = nil
            for client in self.clients.values { client.close(code: 1000, reason: "server stopped") }
            self.clients.removeAll()
            self.publisher?.stop()
            self.publisher = nil
            self.listener?.cancel()
            self.listener = nil
            self.format = nil
            self.config = nil
            self.onClientCountChange?(0)
        }
    }

    // MARK: - Media

    func setFormat(_ format: FormatMessage) {
        queue.async { [weak self] in
            guard let self else { return }
            self.format = format
            let data = (try? JSONEncoder().encode(format)) ?? Data()
            for client in self.clients.values where client.ready {
                client.sendJSONData(data)
            }
        }
    }

    func setConfig(_ config: ConfigMessage) {
        queue.async { [weak self] in
            guard let self else { return }
            self.config = config
            let data = (try? JSONEncoder().encode(config)) ?? Data()
            for client in self.clients.values where client.ready {
                client.sendJSONData(data)
            }
        }
    }

    /// Hands one encoded frame to every ready client.
    func broadcast(_ frame: MediaFrame) {
        guard let encoded = try? frame.encoded() else { return }
        queue.async { [weak self] in
            guard let self else { return }
            let keyframe = frame.isKeyframe
            if keyframe { self.statsWindow.noteKeyframe() }
            self.statsWindow.note(bytes: encoded.count)
            for client in self.clients.values {
                client.sendMedia(encoded, keyframe: keyframe)
            }
        }
    }

    func sendStatus(_ message: StatusMessage) {
        let data = (try? JSONEncoder().encode(message)) ?? Data()
        queue.async { [weak self] in
            self?.clients.values.filter(\.ready).forEach { $0.sendJSONData(data) }
        }
    }

    func sendEnd(reason: String) {
        let data = (try? JSONEncoder().encode(EndMessage(reason: reason))) ?? Data()
        queue.async { [weak self] in
            self?.clients.values.forEach { client in
                client.sendJSONData(data)
                client.close(code: 1000, reason: "broadcast ended")
            }
        }
    }

    func requestKeyframe() {
        let now = Date()
        guard now.timeIntervalSince(lastKeyframeAt) > 1.0 else { return }
        lastKeyframeAt = now
        onKeyframeRequested?()
    }

    private func sendPing() {
        let ping = PingMessage(t: Int(Date().timeIntervalSince1970 * 1000))
        let data = (try? JSONEncoder().encode(ping)) ?? Data()
        let stats = StatsMessage(fps: statsWindow.fps, kbps: statsWindow.kbps, rttMs: 0, dropped: 0)
        let statsData = (try? JSONEncoder().encode(stats)) ?? Data()
        for client in clients.values where client.ready {
            client.sendJSONData(data)
            client.sendJSONData(statsData)
        }
        statsWindow = StatsWindow()
    }

    // MARK: - Accepting connections

    private func accept(_ connection: NWConnection) {
        var buffer = Data()

        func readMore() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { data, _, isComplete, error in
                if let data, !data.isEmpty { buffer.append(data) }
                do {
                    if let parsed = try HTTPRequestParser.parse(buffer) {
                        let leftover = Data(buffer.dropFirst(parsed.consumed))
                        self.handle(parsed.request, leftover: leftover, connection: connection)
                        return
                    }
                } catch {
                    connection.cancel()
                    return
                }
                if error != nil || isComplete || buffer.count > DashCastProtocol.maxHTTPHeaderBytes {
                    connection.cancel()
                    return
                }
                readMore()
            }
        }

        connection.stateUpdateHandler = { state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: queue)
        readMore()
    }

    private func handle(_ request: HTTPRequest, leftover: Data, connection: NWConnection) {
        if request.path == "/ws" {
            let client = StreamClient(connection: connection, queue: queue)
            wire(client)
            clients[client.id] = client
            client.upgrade(with: request, leftover: leftover)
            client.start()
            onClientCountChange?(clients.count)
            return
        }
        let response = staticResponse(for: request)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func wire(_ client: StreamClient) {
        client.onUpgrade = { [weak self] _ in
            self?.onLog?("浏览器已连接", .info)
        }
        client.onHello = { [weak self] client, hello in
            guard let self else { return }
            client.sendJSON(ReadyMessage(codec: "h264", audio: self.settings.audioEnabled))
            if let format = self.format { client.sendJSON(format) }
            if let config = self.config { client.sendJSON(config) }
            self.onFirstClient?()
            self.onLog?("接收端就绪：\(Int(hello.screen.w))×\(Int(hello.screen.h)) @\(hello.screen.scale ?? 1)x", .info)
            self.requestKeyframe()
        }
        client.onQuality = { [weak self] _, quality in
            self?.onQualityRequested?(quality)
        }
        client.onAudioToggle = { [weak self] _, enabled in
            self?.onAudioToggle?(enabled)
        }
        client.onControl = { [weak self] _, type in
            switch type {
            case "keyframe":
                self?.requestKeyframe()
            default:
                self?.onLog?("接收端消息：\(type)", .debug)
            }
        }
        client.onClose = { [weak self] client in
            guard let self else { return }
            self.clients.removeValue(forKey: client.id)
            self.onClientCountChange?(self.clients.count)
            self.onLog?("浏览器已断开（剩余 \(self.clients.count) 台）", .info)
        }
    }

    private func staticResponse(for request: HTTPRequest) -> Data {
        if request.path == "/health" {
            return HTTPResponse.json(["ok": true, "clients": clients.count])
        }
        var name = request.path == "/" ? "index.html" : String(request.path.dropFirst())
        name = (name as NSString).lastPathComponent
        let candidates = ["Receiver/\(name)", name]
        let bundle = Bundle.main
        for candidate in candidates {
            let base = (candidate as NSString).deletingPathExtension
            let ext = (candidate as NSString).pathExtension
            if let url = bundle.url(forResource: base, withExtension: ext, subdirectory: "Receiver") ?? bundle.url(forResource: base, withExtension: ext),
               let body = try? Data(contentsOf: url) {
                return HTTPResponse.make(status: "200 OK", contentType: HTTPResponse.mimeType(for: name), body: body)
            }
        }
        return HTTPResponse.text("404 Not Found", "not found: \(name)")
    }
}

struct StatsWindow {
    private var started = Date()
    private var bytes = 0
    private var frames = 0
    private var keyframes = 0

    mutating func note(bytes count: Int) {
        bytes += count
        frames += 1
    }

    mutating func noteKeyframe() {
        keyframes += 1
    }

    var fps: Double {
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        return Double(frames) / elapsed
    }

    var kbps: Double {
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        return Double(bytes) * 8 / 1000 / elapsed
    }
}
