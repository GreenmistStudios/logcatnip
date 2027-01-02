import Darwin
import Foundation
import LogcatKit
import Testing
@testable import Logcatnip

/// Timings for the #32 targets at 1M entries. Run with
/// `LOGCATNIP_PERF_TESTS=1 swift test --filter ScalePerformance`. Report-only: the numbers go to stdout.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["LOGCATNIP_PERF_TESTS"] == "1"))
struct ScalePerformanceTests {
    static let batchSize = 500

    /// Tag names of real-world lengths; many are longer than the 15 bytes a Swift string stores inline.
    static let tags = (0..<40).map { ["ActivityTaskManager", "OkHttp", "Choreographer", "NetworkScheduler.Service"][$0 % 4] + "\($0)" }
    /// The resolver stamps one shared name per process, so entries share the storage.
    static let processNames = (0..<50).map { "com.example.app\($0)" }

    /// About 100-byte messages over 40 tags and 50 pids; one in 20 is a three-line stack trace. Tags are fresh
    /// strings per entry, as the parsers make them.
    static func syntheticEntries(_ count: Int, startingAt first: Int = 0) -> [LogEntry] {
        let levels: [LogLevel] = [.verbose, .debug, .info, .info, .info, .warn, .error]
        var entries: [LogEntry] = []
        entries.reserveCapacity(count)
        for index in first..<(first + count) {
            let pid = Int32(1000 + index % 50)
            let message = index % 20 == 0
                ? "java.lang.IllegalStateException: request \(index) failed\n\tat com.example.net.Client.send(Client.kt:\(index % 300))\n\tat com.example.net.Queue.run(Queue.kt:88)"
                : "request \(index) took \(index % 900) ms for https://api.example.com/v2/items?page=\(index % 97)&user=42"
            entries.append(LogEntry(
                timestamp: 1_700_000_000 + Double(index) / 1000, uid: "10\(pid % 1000)", pid: pid, tid: pid + Int32(index % 4),
                level: levels[index % levels.count], tag: String(decoding: Array(tags[index % 40].utf8), as: UTF8.self),
                message: message, processName: processNames[Int(pid) % 50]
            ))
        }
        return entries
    }

    private static func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private static func milliseconds(_ duration: Duration) -> String {
        String(format: "%.1f ms", Double(duration / .microseconds(1)) / 1000)
    }

    private func withMaxEntries<T>(_ limit: Int, _ body: () async throws -> T) async rethrows -> T {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: SettingsKey.maxEntries)
        defaults.set(limit, forKey: SettingsKey.maxEntries)
        defer { defaults.set(previous, forKey: SettingsKey.maxEntries) }
        return try await body()
    }

    /// Feeds `total` entries in adb-sized batches and returns the longest single ingest (a main-thread stall).
    private func ingest(_ session: LogSession, total: Int) -> (elapsed: Duration, longest: Duration) {
        let clock = ContinuousClock()
        var longest = Duration.zero
        var elapsed = Duration.zero
        var next = 0
        while next < total {
            let batch = Self.syntheticEntries(min(Self.batchSize, total - next), startingAt: next)
            next += batch.count
            // The app returns to the run loop between batches, which drains autoreleased objects.
            let duration = clock.measure { autoreleasepool { session.show(batch, status: .streaming) } }
            elapsed += duration
            longest = max(longest, duration)
        }
        return (elapsed, longest)
    }

    private func makeSession() -> LogSession {
        LogSession(source: .file(URL(fileURLWithPath: "/tmp/scale.logcat")), adb: nil, model: AppModel())
    }

    @Test func ingestAndRefilter1M() async throws {
        try await withMaxEntries(1_000_000) {
            let session = makeSession()
            let before = Self.footprintMB()
            let (elapsed, longest) = ingest(session, total: 1_000_000)
            let after = Self.footprintMB()
            let rate = 1_000_000 / (Double(elapsed / .microseconds(1)) / 1_000_000)
            print("[perf] ingest 1M: \(Int(rate)) entries/s, longest batch \(Self.milliseconds(longest))")
            print("[perf] footprint for 1M entries: \(Int(after - before)) MB (\(session.rows.count) rows)")
            #expect(session.entries.count == 1_000_000)

            for query in ["tag:OkHttp", "level:ERROR", "message~:took.1[0-9][0-9].ms", ""] {
                session.filterQuery = query
                let clock = ContinuousClock()
                let started = clock.now
                session.applyFilterNow()
                try #require(session.filterError == nil)
                await session.refilterTask?.value
                let label = query.isEmpty ? "(none)" : query
                print("[perf] refilter 1M with \(label): \(Self.milliseconds(clock.now - started)), \(session.visibleCount) shown")
            }

            // A refilter holds a snapshot of the entries while logs keep arriving.
            session.filterQuery = "level:WARN"
            session.applyFilterNow()
            let batch = Self.syntheticEntries(Self.batchSize, startingAt: 1_000_000)
            let duringRefilter = ContinuousClock().measure { autoreleasepool { session.show(batch, status: .streaming) } }
            await session.refilterTask?.value
            print("[perf] first batch during a refilter of 1M: \(Self.milliseconds(duringRefilter))")
        }
    }

    @Test func trimAtTheLimit() async {
        await withMaxEntries(1_000_000) {
            let session = makeSession()
            _ = ingest(session, total: 1_000_000)
            let (_, longest) = ingest(session, total: 200_000)
            print("[perf] ingest past a 1M limit: longest batch (with trims) \(Self.milliseconds(longest))")
            #expect(session.entries.count <= 1_000_000)
        }
    }
}
