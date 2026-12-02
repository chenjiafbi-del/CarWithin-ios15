//
//  BroadcastCoordinator.swift
//  DashCast
//
//  The glue between three moving parts:
//    * BroadcastExtension (a separate process) 鈫?loopback relay WebSocket
//    * this app 鈫?LAN WebSocket fan-out (StreamServer)
//    * the UI 鈫?StatusStore
//
//  It also owns the health timers: "extension never showed up", "media stopped
//  arriving", "browser never connected". Each one turns into a user-visible
//  sentence instead of a silent spinner.
//
import Foundation
import UIKit
public enum BroadcastPhase: Equatable {
    case idle
    case starting
    case waitingForExtension
    case live
    case failed(String)
}

final class BroadcastCoordinator {
    private let settings: Settings
    private let store: StatusStore
    private let relay: RelayServer
    private let stream: StreamServer
    private let queue = DispatchQueue(label: "com.dashcast.coordinator")
    private var healthTimer: DispatchSourceTimer?
    private var lastFrameAt = Date.distantPast
    private var lastExtensionPingAt: Date.distantPast
    private var framesSinceTick = 0
    private var frameWatchdogFired = false
    private var extensionWatchdogFired = false

    private(set) var phase: BroadcastPhase = .idle
    var phaseChanged: ((BroadcastPhase) -> Void)?
    var metrics: ((Double, Double) -> Void)?

    /// Latest encoder-reported format, kept so late joiners get it immediately.
    private(set) var format: FormatMessage?
    private(set) var config: ConfigMessage?

    init(settings: Settings, store: StatusStore) {
        self.settings = settings
        self.store = store
        self.relay = RelayServer(port: settings.relayPort)
        self.stream = StreamServer(settings: settings)
        wire()
    }

    // MARK: - Lifecycle

    func start() throws {
        guard phase == .idle || isFailed else { return }
        setPhase(.starting)
        store.setStatus("姝ｅ湪鍚姩灞€鍩熺綉鎺ユ敹椤碘€?, level: .info)
        try stream.start()
        do {
            try relay.start()
        } catch {
            stream.stop()
            fail("鍥炵幆涓户鍚姩澶辫触锛歕(error.localizedDescription)")
            throw error
        }
        lastFrameAt = .distantPast
        lastExtensionPingAt = Date()
        framesSinceTick = 0
        frameWatchdogFired = false
        extensionWatchdogFired = false
        startHealthTimer()
        setPhase(.waitingForExtension)
        store.setStatus("绛夊緟鎶曞睆鎵╁睍杩炴帴锛堝湪鎺у埗涓績闀挎寜褰曞睆 鈫?DashCast锛?, level: .info)
    }

    func stop() {
        healthTimer?.cancel()
        healthTimer = nil
        relay.stop()
        stream.stop()
        format = nil
        config = nil
        setPhase(.idle)
        store.setStatus("宸插仠姝?, level: .info)
    }

    func requestKeyframe() {
        relay.sendJSON(KeyframeMessage())
    }

    func apply(_ quality: QualityMessage) {
        relay.sendJSON(quality)
        let kbps = quality.maxKbps / 1000
        let fps = quality.maxFps
        store.log("鐢昏川宸插垏鎹細涓婇檺 \(fps) FPS / \(kbps) Mbps", level: .info)
    }

    private var isFailed: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func fail(_ text: String) {
        healthTimer?.cancel()
        healthTimer = nil
        relay.stop()
        stream.stop()
        setPhase(.failed(text))
        store.setStatus(text, level: .error)
    }

    private func setPhase(_ next: BroadcastPhase) {
        guard next != phase else { return }
        phase = next
        phaseChanged?(next)
    }

    // MARK: - Wiring

    private func wire() {
        relay.onFrame = { [weak self] frame in
            guard let self else { return }
            self.lastFrameAt = Date()
            self.framesSinceTick += 1
            if !self.frameWatchdogFired {
                self.frameWatchdogFired = true
            }
            if self.phase != .live {
                self.setPhase(.live)
                self.store.setStatus("鎶曞睆涓?, level: .info)
            }
            self.stream.broadcast(frame)
        }

        relay.onControlMessage = { [weak self] text in
            self?.handleExtensionText(text)
        }

        relay.onExtensionConnected = { [weak self] connected in
            guard let self else { return }
            if connected {
                self.lastExtensionPingAt = Date()
                self.extensionWatchdogFired = false
                self.store.log("鎶曞睆鎵╁睍宸茶繛鎺?, level: .debug)
                self.setPhase(.waitingForExtension)
                self.store.setStatus("鎵╁睍宸茶繛鎺ワ紝绛夊緟绯荤粺寮€濮嬮噰闆嗏€?, level: .info)
            } else if self.phase == .live || self.phase == .waitingForExtension {
                self.store.setStatus("鎶曞睆鎵╁睍宸叉柇寮€", level: .warning)
                self.setPhase(.waitingForExtension)
            }
        }

        stream.onClientCountChange = { [weak self] count in
            guard let self else { return }
            DispatchQueue.main.async {
                if count > 0 {
                    self.store.log("宸茶繛鎺?\(count) 涓祻瑙堝櫒鎺ユ敹绔?, level: .debug)
                }
            }
        }

        stream.onKeyframeRequested = { [weak self] in
            self?.requestKeyframe()
        }

        stream.onQualityRequested = { [weak self] quality in
            self?.apply(quality)
        }

        stream.onLog = { [weak self] text, level in
            DispatchQueue.main.async {
                self?.store.log(text, level: level)
            }
        }
    }

    private func handleExtensionText(_ text: String) {
        let decoder = JSONDecoder()
        guard let data = text.data(using: .utf8),
              let probe = try? decoder.decode(ExtProbe.self, from: data) else { return }
        switch probe.type {
        case "format":
            if let format = try? decoder.decode(FormatMessage.self, from: data) {
                self.format = format
                stream.setFormat(format)
                DispatchQueue.main.async {
                    self.store.log("缂栫爜鍙傛暟锛歕(format.w)脳\(format.h) @ \(format.fps) FPS 路 \(format.bitrate / 1000) kbps", level: .info)
                }
            }
        case "config":
            if let config = try? decoder.decode(ConfigMessage.self, from: data) {
                self.config = config
                stream.setConfig(config)
            }
        case "status":
            if let status = try? decoder.decode(StatusMessage.self, from: data) {
                DispatchQueue.main.async {
                    self.store.log("鎵╁睍锛歕(status.text)", level: status.levelValue == .error ? .error : .info)
                }
                stream.sendStatus(status)
                if status.levelValue == .error { fail(status.text) }
            }
        case "bye":
            let reason = (try? decoder.decode(EndMessage.self, from: data))?.reason ?? "鎵╁睍宸茬粨鏉?
            DispatchQueue.main.async { self.store.setStatus("鎶曞睆宸茬粨鏉燂細\(reason)", level: .warning) }
            stream.sendEnd(reason: reason)
            stop()
        default:
            break
        }
    }

    private struct ExtProbe: Decodable {
        let type: String
    }

    // MARK: - Health

    private func startHealthTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.tick() }
        timer.resume()
        healthTimer = timer
    }

    private func tick() {
        let now = Date()
        let frames = framesSinceTick
        framesSinceTick = 0
        metrics?(Double(frames), 0)

        switch phase {
        case .waitingForExtension:
            if now.timeIntervalSince(lastExtensionPingAt) > 10 && !extensionWatchdogFired {
                extensionWatchdogFired = true
                DispatchQueue.main.async {
                    self.store.setStatus("10 绉掑唴娌℃湁鏀跺埌鎵╁睍杩炴帴銆傝鍦ㄦ帶鍒朵腑蹇冮暱鎸夈€屽睆骞曞綍鍒躲€嶏紝閫夋嫨 DashCast 鍚庡紑濮嬪箍鎾€?, level: .warning)
                }
            }
        case .live:
            if now.timeIntervalSince(lastFrameAt) > 3 && !frameWatchdogFired {
                frameWatchdogFired = true
                DispatchQueue.main.async {
                    self.store.setStatus("鐢婚潰宸插仠姝㈡洿鏂帮紝璇峰湪鎺у埗涓績閲嶆柊寮€濮嬪箍鎾?, level: .warning)
                }
            }
        default:
            break
        }
    }
}