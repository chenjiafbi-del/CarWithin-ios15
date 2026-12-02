//
//  DNSSD.swift
//  DashCastCore
//
//  Publishes the `_dashcast._tcp` Bonjour service on the LAN (PROTOCOL.md section 2).
//  NetService lives in Foundation, so nothing here needs Network.framework or UIKit.
//
//  TXT record keys (all values are plain ASCII strings, `key=value`):
//      v   protocol version, currently "1"
//      n   human readable device name
//      p   WebSocket/HTTP port, e.g. "8790"
//      res advertised capture resolution, e.g. "1920x1080"
//      a   audio present: "0" or "1"
//
import Foundation

public struct DNSSDAdvertisement: Equatable {
    public var name: String
    public var port: UInt16
    public var protocolVersion: Int
    public var resolution: String
    public var audioEnabled: Bool

    public init(name: String, port: UInt16, protocolVersion: Int = DashCastProtocol.version,
                resolution: String, audioEnabled: Bool) {
        self.name = name
        self.port = port
        self.protocolVersion = protocolVersion
        self.resolution = resolution
        self.audioEnabled = audioEnabled
    }

    /// TXT record fields, encoded as `key=value` strings.
    public var txtFields: [String] {
        let safeName = name.replacingOccurrences(of: "=", with: "-").replacingOccurrences(of: "\n", with: " ")
        return [
            "v=\(protocolVersion)",
            "n=\(safeName)",
            "p=\(port)",
            "res=\(resolution)",
            "a=\(audioEnabled ? 1 : 0)"
        ]
    }

    public func txtRecordData() -> Data {
        NetService.data(fromTXTRecord: txtFields.reduce(into: [String: Data]()) { result, field in
            guard let equals = field.firstIndex(of: "=") else { return }
            let key = String(field[..<equals])
            let value = String(field[field.index(after: equals)...])
            result[key] = Data(value.utf8)
        })
    }

    /// `DashCast-<device name>` but the caller may already provide a name.
    public static func defaultName(deviceName: String) -> String {
        let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "DashCast" }
        return trimmed.hasPrefix("DashCast") ? trimmed : "DashCast-\(trimmed)"
    }
}

public final class DNSSD {
    /// Publishes the service. Retries once per second for ~8 s when the
    /// name collides with another device on the network.
    public static func publish(_ advertisement: DNSSDAdvertisement) -> DNSSDPublisher {
        let publisher = DNSSDPublisher(advertisement)
        publisher.start()
        return publisher
    }
}

public final class DNSSDPublisher: NSObject, NetServiceDelegate {
    private let advertisement: DNSSDAdvertisement
    private var service: NetService?
    private var retries = 0
    private var stopped = false
    private let maximumRetries = 8

    /// Called on the main queue whenever the underlying NetService changes state.
    public var onStateChange: ((String) -> Void)?

    public init(_ advertisement: DNSSDAdvertisement) {
        self.advertisement = advertisement
        super.init()
    }

    public func start() {
        guard !stopped else { return }
        publish(named: advertisement.name)
    }

    private func publish(named name: String) {
        let service = NetService(domain: DashCastProtocol.serviceDomain,
                                 type: DashCastProtocol.serviceType,
                                 name: name,
                                 port: Int32(advertisement.port))
        service.delegate = self
        service.setTXTRecord(advertisement.txtRecordData())
        self.service = service
        service.schedule(in: RunLoop.main, forMode: .common)
        service.publish()
    }

    public func stop() {
        stopped = true
        service?.stop()
        service?.remove(from: RunLoop.main, forMode: .common)
        service?.delegate = nil
        service = nil
        onStateChange?("stopped")
    }

    // MARK: NetServiceDelegate

    public func netServiceDidPublish(_ sender: NetService) {
        onStateChange?("published \(sender.name) on port \(sender.port)")
    }

    public func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        let code = errorDict[NetService.errorCode]?.intValue ?? -1
        // -72000 range: name collision. Retry with a suffix instead of giving up.
        if code == NetServiceErrorCode.collision.rawValue || code == -72000 || code == -72004 {
            retries += 1
            if retries <= maximumRetries && !stopped {
                sender.stop()
                sender.remove(from: RunLoop.main, forMode: .common)
                publish(named: advertisement.name + " (\(retries + 1))")
                return
            }
        }
        onStateChange?("publish failed code=\(code) \(errorDict)")
    }

    public func netServiceDidStop(_ sender: NetService) {
        onStateChange?("stopped")
    }
}

/// NetService error codes are normally delivered as plain integers inside a dictionary.
/// This tiny shim keeps the retry logic readable without importing dnssd headers.
public enum NetServiceErrorCode: Int {
    case unknown = -65537
    case collision = -72000
    case badArgument = -72002
    case notRunning = -72007
}
