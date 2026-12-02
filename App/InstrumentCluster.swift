import Foundation
import Network

/// Owns the "instrument panel" endpoint: Bonjour discovery, the panel URL and the small
/// reconnect/recovery state machine around it.
///
/// The picture itself is the ordinary browser stream — a car display opens
/// `http://<phone>:<port>/cluster` and gets the same low-latency player with the phone-only
/// chrome removed. Keeping this in its own object means the main receiver path stays untouched.
final class InstrumentCluster: NSObject, NetServiceDelegate {

    enum Phase: Equatable {
        case idle
        case advertising
        case paired
        case connected(viewers: Int)
        case failed(String)

        var isActive: Bool { self != .idle }

        var title: String {
            switch self {
            case .idle: return CWL("未开启")
            case .advertising: return CWL("正在广播仪表端地址")
            case .paired: return CWL("仪表端已打开页面")
            case .connected(let viewers): return CWL("仪表端已连接（{1} 路）", [String(describing: viewers)])
            case .failed(let reason): return CWL("仪表端异常：{1}", [reason])
            }
        }
    }

    var onPhaseChange: ((Phase) -> Void)?
    var onLog: ((String) -> Void)?

    /// Asked when the panel has been waiting for a picture; the receiver turns this into a
    /// key-frame request so a lost key frame does not leave the panel black forever.
    var onRecoveryKeyframe: ((String) -> Void)?

    private(set) var phase: Phase = .idle {
        didSet {
            guard phase != oldValue else { return }
            onPhaseChange?(phase)
        }
    }

    private(set) var port: UInt16?
    private(set) var isRunning = false

    private var services: [NetService] = []
    private var deviceName = "CarWithin"
    private var healthTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var lastViewerAt = Date.distantPast
    private var waitingSince: Date?
    private var lastRecoveryAt = Date.distantPast

    /// How long the panel may report no viewers before we nudge it with a key frame.
    private let stallThreshold: TimeInterval = 6
    /// Minimum spacing between automatic recoveries.
    private let recoveryCooldown: TimeInterval = 8

    // MARK: - Lifecycle

    func start(port: UInt16, deviceName: String) {
        stop()
        self.port = port
        self.deviceName = deviceName.isEmpty ? "CarWithin" : deviceName
        isRunning = true
        publish()
        startHealthTimer()
        onLog?(CWL("仪表端地址：{1}/cluster", [urlString(port: port) ?? "-"]))
    }

    func stop() {
        isRunning = false
        healthTimer?.cancel(); healthTimer = nil
        retryTimer?.cancel(); retryTimer = nil
        services.forEach { $0.stop() }
        services = []
        port = nil
        waitingSince = nil
        lastViewerAt = .distantPast
        phase = .idle
    }

    // MARK: - Inputs from the receiver

    /// Called periodically with the number of attached streams.
    func reportViewers(_ count: Int) {
        guard isRunning else { return }
        guard count > 0 else { return }
        lastViewerAt = Date()
        waitingSince = nil
        if case .connected(let previous) = phase, previous == count { return }
        phase = .connected(viewers: count)
    }

    /// Called when a car display fetches the panel page.
    func reportPageRequest(peer: String) {
        guard isRunning else { return }
        if case .connected = phase {} else { phase = .paired }
        onLog?(CWL("{1} 请求了仪表端页面", [peer]))
    }

    func urlString(port: UInt16) -> String? {
        guard let address = ReceiverConfiguration.wifiIPv4Address() else { return nil }
        return "http://\(address):\(port)/cluster"
    }

    // MARK: - Discovery

    private func publish() {
        guard let port else { return }
        if phase == .idle || phase == .advertising { phase = .advertising }
        let txt: [String: Data] = [
            "url": Data("/cluster".utf8),
            "name": Data(deviceName.utf8),
            "role": Data("cluster".utf8)
        ]
        for type in ["_carkit-cluster._tcp", "_carplay-cluster._tcp"] {
            let service = NetService(domain: "local.", type: type, name: deviceName, port: Int32(port))
            service.delegate = self
            service.setTXTRecord(NetService.data(fromTXTRecord: txt))
            service.publish()
            services.append(service)
        }
    }

    func netServiceDidPublish(_ sender: NetService) {
        onLog?(CWL("仪表端广播已发布：{1}", [sender.type]))
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? 0
        // -72000: name conflict, -72004: already published. Retry once after a short back-off.
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2)
        timer.setEventHandler { [weak self] in
            guard let self, self.isRunning, self.services.contains(where: { $0 == sender }) else { return }
            self.onLog?(CWL("仪表端广播未成功（{1}），重新发布", [String(describing: code)]))
            sender.stop()
            sender.publish()
        }
        retryTimer = timer
        timer.resume()
    }

    // MARK: - Recovery

    private func startHealthTimer() {
        healthTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self] in self?.tick() }
        healthTimer = timer
        timer.resume()
    }

    private func tick() {
        guard isRunning, port != nil, phase.isActive else { return }
        let now = Date()
        guard now.timeIntervalSince(lastViewerAt) > stallThreshold else {
            waitingSince = nil
            return
        }
        if waitingSince == nil { waitingSince = now }
        guard let waitingSince, now.timeIntervalSince(waitingSince) > stallThreshold,
              now.timeIntervalSince(lastRecoveryAt) > recoveryCooldown else { return }
        lastRecoveryAt = now
        onRecoveryKeyframe?(CWL("仪表端等待画面"))
    }
}