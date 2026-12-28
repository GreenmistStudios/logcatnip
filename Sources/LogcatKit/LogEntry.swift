import Foundation

/// One logcat record.
public struct LogEntry: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// A record read from logcat.
        case log
        /// A marker the app inserts (device disconnected, logcat restarted, ...). Always passes filters.
        case marker
        /// PROCESS STARTED / ENDED. `pid`, `processName` and `uid` describe the process; filters match it on
        /// package, process and pid only.
        case process(ProcessMarker)
    }

    /// Monotonic sequence number within a session. Assigned by the owner of the buffer; parsers leave it at 0.
    public var id: Int
    public var kind: Kind
    /// Seconds since 1970 (device clock).
    public var timestamp: Double
    /// The uid column printed by `-v uid`: numeric (`10388`) or a name (`shell`, `system`).
    public var uid: String?
    public var pid: Int32
    public var tid: Int32
    public var level: LogLevel
    public var tag: String
    public var message: String
    /// Full process name (`com.example.app:remote`) when known at ingestion time.
    public var processName: String?
    /// Captured once, so a later install reusing this uid cannot rename buffered entries.
    public var uidOwner: PackageUIDMap.Owner?

    public init(
        id: Int = 0,
        kind: Kind = .log,
        timestamp: Double,
        uid: String? = nil,
        pid: Int32,
        tid: Int32,
        level: LogLevel,
        tag: String,
        message: String,
        processName: String? = nil
    ) {
        self.id = id
        self.kind = kind
        self.timestamp = timestamp
        self.uid = uid
        self.pid = pid
        self.tid = tid
        self.level = level
        self.tag = tag
        self.message = message
        self.processName = processName
    }

    /// True for entries the app inserted rather than read from logcat.
    public var isMarker: Bool { kind != .log }

    public static func marker(_ text: String, at timestamp: Double = Date().timeIntervalSince1970) -> LogEntry {
        LogEntry(kind: .marker, timestamp: timestamp, pid: 0, tid: 0, level: .info, tag: "", message: text)
    }
}

extension LogEntry {
    /// The Android package for a process name: the part before `:` (`com.foo:remote` -> `com.foo`).
    public static func packageName(forProcess process: String) -> String {
        if let colon = process.firstIndex(of: ":") {
            return String(process[..<colon])
        }
        return process
    }
}

extension LogEntry {
    /// The line Copy puts on the pasteboard, Android Studio style: `time pid-tid tag process level  message`.
    /// Crash reports reuse it so pasted logs look the same wherever they came from.
    public func formattedLine(timeZone: TimeZone = .current) -> String {
        if isMarker {
            return "--------- \(message)"
        }
        let time = LogcatTime.format(timestamp, timeZone: timeZone)
        return "\(time) \(pid)-\(tid) \(tag) \(processName ?? "?") \(level.letter)  \(message)"
    }
}
