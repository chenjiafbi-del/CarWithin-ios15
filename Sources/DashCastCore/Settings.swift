//
//  Settings.swift
//  DashCast
//
//  User facing configuration. Persisted twice:
//    * standard UserDefaults for the app UI;
//    * the shared App Group suite so the broadcast extension can read the same
//      values. Every read from the shared suite has a constant fallback, because
//      unsigned CI builds have no App Group container at all.
//
import Foundation

public enum CaptureResolution: String, CaseIterable {
    case hd720 = "720p"
    case hd1080 = "1080p"

    public var width: Int32 { self == .hd720 ? 1280 : 1920 }
    public var height: Int32 { self == .hd720 ? 720 : 1080 }
    public var label: String { self == .hd720 ? "720p" : "1080p" }
    public var advertised: String { "\(width)x\(height)" }

    public var next: CaptureResolution { self == .hd720 ? .hd1080 : .hd720 }
}

public enum CaptureFrameRate: Int, CaseIterable {
    case fps30 = 30
    case fps60 = 60

    public var label: String { "\(rawValue) fps" }
    public var next: CaptureFrameRate { self == .fps30 ? .fps60 : .fps30 }
}

public enum CaptureBitrate: Int, CaseIterable {
    case low = 2
    case medium = 4
    case high = 6

    public var label: String { "\(rawValue) Mbps" }
    public var bitsPerSecond: Int { rawValue * 1_000_000 }
    public var next: CaptureBitrate {
        switch self {
        case .low: return .medium
        case .medium: return .high
        case .high: return .low
        }
    }
}

public final class Settings {
    public static let shared = Settings()

    private let defaults: UserDefaults
    private let shared: UserDefaults

    private enum Key {
        static let port = "lanPort"
        static let resolution = "resolution"
        static let fps = "fps"
        static let bitrate = "bitrateMbps"
        static let audio = "audioEnabled"
        static let mic = "micEnabled"
        static let deviceName = "deviceName"
    }

    public init(defaults: UserDefaults = .standard,
                shared: UserDefaults? = UserDefaults(suiteName: DashCastDefaults.appGroup)) {
        self.defaults = defaults
        self.shared = shared ?? defaults
    }

    public var port: UInt16 {
        get {
            let value = defaults.integer(forKey: Key.port)
            guard value > 0, value <= Int(UInt16.max) else { return DashCastProtocol.defaultPort }
            return UInt16(value)
        }
        set {
            defaults.set(Int(newValue), forKey: Key.port)
            shared.set(Int(newValue), forKey: DashCastDefaults.lanPortKey)
        }
    }

    /// Port the app listens on for the broadcast extension. Fixed in protocol v1.
    public var relayPort: UInt16 {
        let value = shared.integer(forKey: DashCastDefaults.relayPortKey)
        guard value > 0, value <= Int(UInt16.max) else { return DashCastProtocol.defaultRelayPort }
        return UInt16(value)
    }

    public var resolution: CaptureResolution {
        get {
            let raw = defaults.string(forKey: Key.resolution) ?? CaptureResolution.hd1080.rawValue
            return CaptureResolution(rawValue: raw) ?? .hd1080
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.resolution)
            shared.set(newValue.advertised, forKey: DashCastDefaults.resolutionKey)
        }
    }

    public var frameRate: CaptureFrameRate {
        get {
            let value = defaults.integer(forKey: Key.fps)
            return CaptureFrameRate(rawValue: value) ?? .fps30
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.fps)
            shared.set(newValue.rawValue, forKey: DashCastDefaults.fpsKey)
        }
    }

    public var bitrate: CaptureBitrate {
        get {
            let value = defaults.integer(forKey: Key.bitrate)
            return CaptureBitrate(rawValue: value) ?? .medium
        }
        set {
            defaults.set(newValue.rawValue, forKey: Key.bitrate)
            shared.set(newValue.bitsPerSecond, forKey: DashCastDefaults.bitrateKey)
        }
    }

    public var audioEnabled: Bool {
        get {
            if defaults.object(forKey: Key.audio) == nil { return true }
            return defaults.bool(forKey: Key.audio)
        }
        set {
            defaults.set(newValue, forKey: Key.audio)
            shared.set(newValue, forKey: DashCastDefaults.audioKey)
        }
    }

    public var micEnabled: Bool {
        get {
            if defaults.object(forKey: Key.mic) == nil { return false }
            return defaults.bool(forKey: Key.mic)
        }
        set {
            defaults.set(newValue, forKey: Key.mic)
            shared.set(newValue, forKey: DashCastDefaults.micKey)
        }
    }

    public var deviceName: String {
        get {
            let stored = defaults.string(forKey: Key.deviceName) ?? ""
            return stored.isEmpty ? Settings.defaultDeviceName() : stored
        }
        set { defaults.set(newValue, forKey: Key.deviceName) }
    }

    /// Mirrors current settings into the shared suite; call when the UI changes any value.
    public func synchronizeShared() {
        shared.set(Int(DashCastProtocol.defaultRelayPort), forKey: DashCastDefaults.relayPortKey)
        shared.set(Int(port), forKey: DashCastDefaults.lanPortKey)
        shared.set(resolution.advertised, forKey: DashCastDefaults.resolutionKey)
        shared.set(frameRate.rawValue, forKey: DashCastDefaults.fpsKey)
        shared.set(bitrate.bitsPerSecond, forKey: DashCastDefaults.bitrateKey)
        shared.set(audioEnabled, forKey: DashCastDefaults.audioKey)
        shared.set(micEnabled, forKey: DashCastDefaults.micKey)
        defaults.synchronize()
        shared.synchronize()
    }

    public static func defaultDeviceName() -> String {
        let name = UIDeviceName.current
        return DNSSDAdvertisement.defaultName(deviceName: name)
    }
}

/// Kept in a separate enum so Settings.swift stays free of UIKit.
enum UIDeviceName {
    static var current: String {
        let value = DeviceNameProvider.name
        return value.isEmpty ? "iPhone" : value
    }
}

#if canImport(UIKit)
import UIKit
enum DeviceNameProvider {
    static var name: String { UIDevice.current.name }
}
#else
enum DeviceNameProvider {
    static var name: String { "iPhone" }
}
#endif
