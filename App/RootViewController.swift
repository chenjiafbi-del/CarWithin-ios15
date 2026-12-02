//
//  RootViewController.swift
//  DashCast
//
//  One screen: big state sentence, the URL a TV browser should open, a QR code,
//  the start/stop button, four compact settings controls, and a log the user can
//  screenshot when something goes wrong.
//
import UIKit
final class RootViewController: UIViewController, UITextFieldDelegate {
    private let settings = Settings.shared
    private let store = StatusStore()
    private var coordinator: BroadcastCoordinator?

    private let scrollView = UIScrollView()
    private let contentView = UIStackView()
    private let statusPill = UILabel()
    private let detailLabel = UILabel()
    private let urlLabel = UILabel()
    private let copyButton = UIButton(type: .system)
    private let qrView = QRCodeView()
    private let primaryButton = UIButton(type: .system)
    private let hintLabel = UILabel()
    private let statsLabel = UILabel()
    private let logView = UITextView()
    private let logScroll = UIScrollView()

    private let resolutionControl = UISegmentedControl(items: CaptureResolution.allCases.map(\.label))
    private let fpsControl = UISegmentedControl(items: CaptureFrameRate.allCases.map(\.label))
    private let bitrateControl = UISegmentedControl(items: CaptureBitrate.allCases.map(\.label))
    private let audioSwitch = UISwitch()
    private let micSwitch = UISwitch()
    private let nameField = UITextField()

    private var isRunning = false

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "DashCast"
        view.backgroundColor = .systemBackground
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "娓呴櫎鏃ュ織", style: .plain,
                                                            target: self, action: #selector(clearLog))
        buildUI()
        bindSettings()
        bindStore()
        refreshNetworkState()
        store.setStatus("鍑嗗灏辩华锛岀偣鍑讳笅鏂规寜閽紑濮?, level: .info)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        view.endEditing(true)
    }

    // MARK: - UI

    private func buildUI() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        view.addSubview(scrollView)

        contentView.axis = .vertical
        contentView.spacing = 16
        contentView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentView)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: 16),
            contentView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: 16),
            contentView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -16),
            contentView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -24),
            contentView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -32)
        ])

        // Status
        statusPill.font = .systemFont(ofSize: 15, weight: .semibold)
        statusPill.numberOfLines = 0
        contentView.addArrangedSubview(statusPill)

        detailLabel.font = .preferredFont(forTextStyle: .footnote)
        detailLabel.textColor = .secondaryLabel
        detailLabel.numberOfLines = 0
        contentView.addArrangedSubview(detailLabel)

        // URL + copy
        let urlRow = UIStackView(arrangedSubviews: [urlLabel, copyButton])
        urlRow.axis = .horizontal
        urlRow.spacing = 8
        urlRow.alignment = .center
        urlLabel.font = .monospacedSystemFont(ofSize: 15, weight: .medium)
        urlLabel.numberOfLines = 0
        urlLabel.lineBreakMode = .byCharWrapping
        copyButton.setTitle("澶嶅埗", for: .normal)
        copyButton.addTarget(self, action: #selector(copyURL), for: .touchUpInside)
        copyButton.setContentHuggingPriority(.required, for: .horizontal)
        contentView.addArrangedSubview(urlRow)

        qrView.translatesAutoresizingMaskIntoConstraints = false
        qrView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        contentView.addArrangedSubview(qrView)

        // Primary action
        primaryButton.titleLabel?.font = .systemFont(ofSize: 18, weight: .semibold)
        primaryButton.layer.cornerRadius = 14
        primaryButton.layer.cornerCurve = .continuous
        primaryButton.contentEdgeInsets = UIEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
        primaryButton.addTarget(self, action: #selector(toggle), for: .touchUpInside)
        contentView.addArrangedSubview(primaryButton)

        hintLabel.font = .preferredFont(forTextStyle: .footnote)
        hintLabel.textColor = .secondaryLabel
        hintLabel.numberOfLines = 0
        contentView.addArrangedSubview(hintLabel)

        // Settings
        contentView.addArrangedSubview(sectionTitle("鐢昏川"))
        contentView.addArrangedSubview(labelledControl("鍒嗚鲸鐜?, resolutionControl))
        contentView.addArrangedSubview(labelledControl("甯х巼", fpsControl))
        contentView.addArrangedSubview(labelledControl("鐮佺巼", bitrateControl))
        contentView.addArrangedSubview(labelledSwitch("浼犺緭绯荤粺澹伴煶", audioSwitch))
        contentView.addArrangedSubview(labelledSwitch("閲囬泦楹﹀厠椋?, micSwitch))

        nameField.borderStyle = .roundedRect
        nameField.autocapitalizationType = .none
        nameField.autocorrectionType = .no
        nameField.returnKeyType = .done
        nameField.delegate = self
        contentView.addArrangedSubview(sectionTitle("璁惧鍚嶇О"))
        contentView.addArrangedSubview(nameField)

        // Stats + log
        statsLabel.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        statsLabel.textColor = .secondaryLabel
        statsLabel.text = "绛夊緟鏁版嵁"
        contentView.addArrangedSubview(statsLabel)

        contentView.addArrangedSubview(sectionTitle("鏃ュ織"))
        logView.isEditable = false
        logView.isSelectable = true
        logView.isScrollEnabled = false
        logView.backgroundColor = .secondarySystemBackground
        logView.layer.cornerRadius = 10
        logView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        logView.textColor = .label
        logView.textContainerInset = UIEdgeInsets(top: 10, left: 8, bottom: 10, right: 8)
        logView.heightAnchor.constraint(equalToConstant: 220).isActive = true
        contentView.addArrangedSubview(logView)

        updatePrimaryButton()
    }

    private func sectionTitle(_ text: String) -> UILabel {
        let label = UILabel()
        label.text = text.uppercased()
        label.font = .systemFont(ofSize: 12, weight: .semibold)
        label.textColor = .tertiaryLabel
        return label
    }

    private func labelledControl(_ title: String, _ control: UIView) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .subheadline)
        let stack = UIStackView(arrangedSubviews: [label, control])
        stack.axis = .vertical
        stack.spacing = 6
        return stack
    }

    private func labelledSwitch(_ title: String, _ control: UISwitch) -> UIView {
        let label = UILabel()
        label.text = title
        label.font = .preferredFont(forTextStyle: .subheadline)
        let spacer = UIView()
        let stack = UIStackView(arrangedSubviews: [label, spacer, control])
        stack.axis = .horizontal
        stack.spacing = 8
        stack.alignment = .center
        return stack
    }

    // MARK: - Settings binding

    private func bindSettings() {
        resolutionControl.selectedSegmentIndex = CaptureResolution.allCases.firstIndex(of: settings.resolution) ?? 1
        fpsControl.selectedSegmentIndex = CaptureFrameRate.allCases.firstIndex(of: settings.frameRate) ?? 0
        bitrateControl.selectedSegmentIndex = CaptureBitrate.allCases.firstIndex(of: settings.bitrate) ?? 1
        audioSwitch.isOn = settings.audioEnabled
        micSwitch.isOn = settings.micEnabled
        nameField.text = settings.deviceName

        resolutionControl.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        fpsControl.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        bitrateControl.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        audioSwitch.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        micSwitch.addTarget(self, action: #selector(settingsChanged), for: .valueChanged)
        nameField.addTarget(self, action: #selector(settingsChanged), for: .editingChanged)
    }

    @objc private func settingsChanged() {
        let resolution = CaptureResolution.allCases[max(0, min(resolutionControl.selectedSegmentIndex, CaptureResolution.allCases.count - 1))]
        let fps = CaptureFrameRate.allCases[max(0, min(fpsControl.selectedSegmentIndex, CaptureFrameRate.allCases.count - 1))]
        let bitrate = CaptureBitrate.allCases[max(0, min(bitrateControl.selectedSegmentIndex, CaptureBitrate.allCases.count - 1))]
        settings.resolution = resolution
        settings.frameRate = fps
        settings.bitrate = bitrate
        settings.audioEnabled = audioSwitch.isOn
        settings.micEnabled = micSwitch.isOn
        settings.deviceName = nameField.text ?? ""
        settings.synchronizeShared()
        if isRunning {
            store.log("璁剧疆宸蹭繚瀛橈紱鎵╁睍浼氬湪涓嬫寮€濮嬪箍鎾椂鐢熸晥", level: .info)
        }
    }

    // MARK: - Store binding

    private func bindStore() {
        store.onStatus = { [weak self] text, level in
            guard let self else { return }
            self.statusPill.text = self.statusText(text, level: level)
            self.statusPill.textColor = self.statusColor(level)
            self.detailLabel.text = text
        }
        store.onEntry = { [weak self] entry in
            guard let self else { return }
            self.appendLog(self.store.formattedLine(entry))
        }
    }

    private func statusText(_ text: String, level: LogLevel) -> String {
        switch level {
        case .error: return "鈼?" + text
        case .warning: return "鈼?" + text
        case .info: return "鈼?" + text
        case .debug: return text
        }
    }

    private func statusColor(_ level: LogLevel) -> UIColor {
        switch level {
        case .error: return .systemRed
        case .warning: return .systemOrange
        case .info: return .label
        case .debug: return .secondaryLabel
        }
    }

    private func appendLog(_ line: String) {
        let existing = logView.text ?? ""
        logView.text = existing.isEmpty ? line : existing + "\n" + line
        let length = (logView.text as NSString).length
        if length > 0 {
            logView.scrollRangeToVisible(NSRange(location: length - 1, length: 1))
        }
    }

    @objc private func clearLog() {
        store.clear()
        logView.text = ""
    }

    // MARK: - Actions

    @objc private func toggle() {
        if isRunning { stopBroadcast() } else { startBroadcast() }
    }

    private func startBroadcast() {
        guard coordinator == nil else { return }
        let coordinator = BroadcastCoordinator(settings: settings, store: store)
        coordinator.phaseChanged = { [weak self] phase in
            self?.handle(phase)
        }
        coordinator.metrics = { [weak self] fps, _ in
            DispatchQueue.main.async {
                self?.statsLabel.text = String(format: "鎺ユ敹甯х巼 %.1f fps", fps)
            }
        }
        do {
            try coordinator.start()
            self.coordinator = coordinator
            isRunning = true
            UIApplication.shared.isIdleTimerDisabled = true
            updatePrimaryButton()
            hintLabel.text = "淇濇寔姝ら〉闈㈠湪鍓嶅彴銆傚紑濮嬫姇灞忥細涓嬫媺鎺у埗涓績 鈫?闀挎寜銆屽睆骞曞綍鍒躲€嶁啋 閫夋嫨 DashCast 鈫?寮€濮嬪箍鎾€?
        } catch {
            coordinator.stop()
            self.coordinator = nil
            store.log("鍚姩澶辫触锛歕(error.localizedDescription)", level: .error)
            store.setStatus("鍚姩澶辫触锛歕(error.localizedDescription)", level: .error)
        }
    }

    private func stopBroadcast() {
        coordinator?.stop()
        coordinator = nil
        isRunning = false
        UIApplication.shared.isIdleTimerDisabled = false
        updatePrimaryButton()
    }

    private func updatePrimaryButton() {
        primaryButton.setTitle(isRunning ? "鍋滄鎺ユ敹" : "寮€濮嬫帴鏀?, for: .normal)
        primaryButton.backgroundColor = isRunning ? .systemRed : .systemBlue
        primaryButton.setTitleColor(.white, for: .normal)
        primaryButton.accessibilityLabel = isRunning ? "鍋滄鎺ユ敹" : "寮€濮嬫帴鏀?
    }

    private func handle(_ phase: BroadcastPhase) {
        DispatchQueue.main.async {
            switch phase {
            case .idle:
                self.statsLabel.text = "绛夊緟鏁版嵁"
            case .starting, .waitingForExtension:
                self.statsLabel.text = "绛夊緟鎵╁睍杩炴帴"
            case .live:
                self.statsLabel.text = "宸插嚭鐢伙紝绛夊緟缁熻鏁版嵁"
            case let .failed(text):
                self.store.setStatus(text, level: .error)
            }
        }
    }

    @objc private func copyURL() {
        guard let text = urlLabel.text, !text.isEmpty else { return }
        UIPasteboard.general.string = text
        let alert = UIAlertController(title: "宸插鍒?, message: text, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "濂?, style: .default))
        present(alert, animated: true)
    }

    // MARK: - Network

    func refreshNetworkState() {
        if let wifi = NetworkAddress.wifiIPv4() {
            let url = "http://\(wifi):\(settings.port)/"
            urlLabel.text = url
            qrView.update(url: url)
        } else {
            urlLabel.text = "灏氭湭杩炴帴 Wi-Fi"
            qrView.update(url: nil)
        }
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        textField.resignFirstResponder()
        settingsChanged()
        return true
    }
}

/// Reads the IPv4 address of the Wi-Fi interface without triggering the local
/// network permission prompt (getifaddrs is metadata only).
enum NetworkAddress {
    static func wifiIPv4() -> String? {
        var address: String?
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var pointer = first
        while true {
            let interface = pointer.pointee
            if interface.ifa_addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: interface.ifa_name)
                if name == "en0" || name == "en1" {
                    var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    let result = getnameinfo(interface.ifa_addr, socklen_t(interface.ifa_addr.pointee.sa_len),
                                             &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST)
                    if result == 0 {
                        let candidate = String(cString: hostname)
                        if !candidate.isEmpty, candidate != "0.0.0.0" {
                            address = candidate
                            break
                        }
                    }
                }
            }
            guard let next = interface.ifa_next else { break }
            pointer = next
        }
        return address
    }
}