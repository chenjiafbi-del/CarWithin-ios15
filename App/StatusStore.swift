//
//  StatusStore.swift
//  DashCast
//
//  Single place that owns the strings the UI shows. Everything else (servers,
//  coordinator, view controller) reports through this object, so the screen,
//  the log view and the diagnostics file can never disagree.
//
import Foundation

public enum LogLevel: Int {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    var label: String {
        switch self {
        case .debug: return "调试"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }
}

public struct LogEntry {
    public let time: Date
    public let level: LogLevel
    public let text: String
}

/// Main-thread confined store; assert in debug builds when called off-thread.
public final class StatusStore {
    public private(set) var statusText: String = "准备就绪"
    public private(set) var statusLevel: LogLevel = .info
    public private(set) var entries: [LogEntry] = []

    /// Called whenever `statusText`/`statusLevel` change.
    public var onStatus: ((String, LogLevel) -> Void)?
    /// Called for every appended entry (already capped).
    public var onEntry: ((LogEntry) -> Void)?

    private let capacity: Int
    private let timeFormatter: DateFormatter

    public init(capacity: Int = 400) {
        self.capacity = capacity
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss"
        self.timeFormatter = formatter
    }

    public func setStatus(_ text: String, level: LogLevel = .info) {
        if Thread.isMainThread {
            applyStatus(text, level: level)
        } else {
            DispatchQueue.main.async { [weak self] in self?.applyStatus(text, level: level) }
        }
    }

    public func log(_ text: String, level: LogLevel = .info) {
        if Thread.isMainThread {
            append(text, level: level)
        } else {
            DispatchQueue.main.async { [weak self] in self?.append(text, level: level) }
        }
    }

    private func applyStatus(_ text: String, level: LogLevel) {
        statusText = text
        statusLevel = level
        onStatus?(text, level)
        append(text, level: level)
    }

    public func formattedLine(_ entry: LogEntry) -> String {
        "\(timeFormatter.string(from: entry.time)) [\(entry.level.label)] \(entry.text)"
    }

    public func clear() {
        if Thread.isMainThread {
            entries.removeAll(keepingCapacity: true)
        } else {
            DispatchQueue.main.async { [weak self] in self?.entries.removeAll(keepingCapacity: true) }
        }
    }

    private func append(_ text: String, level: LogLevel) {
        let entry = LogEntry(time: Date(), level: level, text: text)
        entries.append(entry)
        if entries.count > capacity {
            entries.removeFirst(entries.count - capacity)
        }
        onEntry?(entry)
    }
}