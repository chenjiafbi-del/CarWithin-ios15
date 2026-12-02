//
//  SampleHandler.swift
//  DashCastExtension
//
//  ReplayKit entry point. Wires captured video into the hardware H.264 encoder
//  and the (optional) microphone into the PCM tap, then pushes every frame into
//  the host app through the loopback relay.
//
import ReplayKit
import CoreMedia
import AVFoundation
final class SampleHandler: RPBroadcastSampleHandler {
    private let settings = Settings.shared
    private let relay = RelayClient(port: Settings.shared.relayPort)
    private let encoder = VideoEncoder()
    private let audio = AudioTap()
    private var started = false

    // MARK: - ReplayKit lifecycle

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        super.broadcastStarted(withSetupInfo: setupInfo)
        guard !started else { return }
        started = true

        let resolution = settings.resolution
        let configuration = VideoEncoder.Configuration(width: resolution.width,
                                                       height: resolution.height,
                                                       fps: settings.frameRate.rawValue,
                                                       bitrate: settings.bitrate.bitsPerSecond)

        encoder.onFrame = { [weak self] frame in
            self?.relay.send(frame: frame)
        }
        encoder.onConfig = { [weak self] config in
            self?.relay.sendJSON(config)
        }
        encoder.onFormat = { [weak self] format in
            self?.relay.sendJSON(format)
        }
        encoder.onStats = { [weak self] fps, kbps in
            self?.relay.sendJSON(StatsMessage(fps: fps, kbps: kbps, rttMs: 0, dropped: 0))
        }
        encoder.onError = { [weak self] text in
            self?.sendStatus(text, level: .error)
        }

        do {
            try encoder.configure(configuration)
        } catch {
            sendStatus("缂栫爜鍣ㄥ垵濮嬪寲澶辫触锛歕(error.localizedDescription)", level: .error)
            return
        }

        audio.setEnabled(settings.audioEnabled && settings.micEnabled)
        audio.onFrame = { [weak self] frame in
            self?.relay.send(frame: frame)
        }
        audio.onError = { [weak self] text in
            self?.sendStatus(text, level: .warn)
        }

        relay.onControl = { [weak self] text in
            self?.handleControl(text)
        }
        relay.onConnected = { [weak self] in
            guard let self else { return }
            self.sendStatus("鎶曞睆鎵╁睍宸茶繛涓婂涓诲簲鐢?, level: .info)
            self.encoder.forceKeyframe()
        }
        relay.onDisconnected = { [weak self] in
            self?.encoder.forceKeyframe()
        }
        relay.start()

        if !(settings.audioEnabled && settings.micEnabled) {
            sendStatus("楹﹀厠椋庨噰闆嗘湭寮€鍚紙浠呰棰戯級", level: .info)
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard started else { return }
        switch sampleBufferType {
        case .video:
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
            let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            let duration = CMSampleBufferGetDuration(sampleBuffer)
            encoder.encode(pixelBuffer, presentationTime: pts, duration: duration)
        case .audioMic:
            audio.append(sampleBuffer)
        case .audioApp:
            // iOS does not deliver other apps' audio to a third-party broadcast
            // extension; nothing to forward here.
            break
        @unknown default:
            break
        }
    }

    override func broadcastPaused() {
        super.broadcastPaused()
        sendStatus("鎶曞睆宸叉殏鍋?, level: .warn)
    }

    override func broadcastResumed() {
        super.broadcastResumed()
        sendStatus("鎶曞睆宸茬户缁?, level: .info)
        encoder.forceKeyframe()
    }

    override func broadcastFinished() {
        super.broadcastFinished()
        guard started else { return }
        started = false
        relay.sendJSON(EndMessage(reason: "鎵╁睍宸茬粨鏉?))
        encoder.invalidate()
        audio.reset()
        relay.stop()
    }

    // MARK: - Host 鈫?extension messages

    private func handleControl(_ text: String) {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else { return }
        switch type {
        case "keyframe":
            encoder.forceKeyframe()
        case "quality":
            guard let maxKbps = object["maxKbps"] as? Int, let maxFps = object["maxFps"] as? Int else { return }
            let resolution = settings.resolution
            let configuration = VideoEncoder.Configuration(width: resolution.width,
                                                           height: resolution.height,
                                                           fps: max(10, min(maxFps, 60)),
                                                           bitrate: max(1_000_000, maxKbps * 1000))
            do {
                try encoder.configure(configuration)
                sendStatus("鐢昏川宸茶皟鏁达細\(configuration.fps) FPS / \(configuration.bitrate / 1000) kbps", level: .info)
            } catch {
                sendStatus("璋冩暣鐢昏川澶辫触锛歕(error.localizedDescription)", level: .warn)
            }
        case "stop":
            finishBroadcastWithError(NSError(domain: "DashCast", code: 0,
                                             userInfo: [NSLocalizedDescriptionKey: "鐢ㄦ埛鍋滄浜嗘姇灞?]))
        default:
            break
        }
    }

    private func sendStatus(_ text: String, level: StatusLevel) {
        relay.sendJSON(StatusMessage(level: level, text: text, code: "ext"))
    }
}