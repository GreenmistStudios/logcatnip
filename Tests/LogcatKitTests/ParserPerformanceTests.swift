import Foundation
import Testing
@testable import LogcatKit

/// `logcat -v long` parsing throughput. Run with `LOGCATNIP_PERF_TESTS=1 swift test --filter ParserPerformance`.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LOGCATNIP_PERF_TESTS"] == "1"))
struct ParserPerformanceTests {
    @Test func parse1MRecords() {
        var text = ""
        text.reserveCapacity(200_000_000)
        for index in 0..<1_000_000 {
            let pid = Int32(1000 + index % 50)
            let message = index % 20 == 0
                ? "java.lang.IllegalStateException: request \(index) failed\n\tat com.example.net.Client.send(Client.kt:\(index % 300))"
                : "request \(index) took \(index % 900) ms for https://api.example.com/v2/items?page=\(index % 97)&user=42"
            text += LogcatLongFormat.format(LogEntry(
                timestamp: 1_700_000_000 + Double(index) / 1000, uid: "10\(pid % 1000)", pid: pid, tid: pid,
                level: .info, tag: "Tag\(index % 40)", message: message
            ))
        }
        let data = Data(text.utf8)
        var parser = LogcatLongParser()
        var parsed = 0
        let chunk = 64 * 1024
        let duration = ContinuousClock().measure {
            var offset = 0
            while offset < data.count {
                let end = min(offset + chunk, data.count)
                parsed += parser.feed(data[offset..<end]).count
                offset = end
            }
            parsed += parser.finish().count
        }
        let seconds = Double(duration / .microseconds(1)) / 1_000_000
        print("[perf] parse 1M -v long records (\(data.count / 1_048_576) MB): \(Int(Double(parsed) / seconds)) entries/s")
        #expect(parsed == 1_000_000)
    }
}
