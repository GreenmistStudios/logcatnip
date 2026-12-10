import Foundation
import Testing
@testable import LogcatKit

/// Talks to a real device. Run with `LOGCATNIP_DEVICE_TESTS=1 swift test` with a device attached.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LOGCATNIP_DEVICE_TESTS"] == "1"))
struct DeviceIntegrationTests {
    /// `ANDROID_SERIAL` picks the device when several are attached, as it does for adb.
    private func firstOnlineSerial(_ adb: ADB) async throws -> String {
        let output = try await adb.run(["devices", "-l"]).output
        let devices = output.split(separator: "\n").dropFirst().compactMap { DeviceDescriptor.parse(line: $0) }
        let wanted = ProcessInfo.processInfo.environment["ANDROID_SERIAL"]
        return try #require(devices.first { $0.isOnline && (wanted == nil || $0.serial == wanted) }?.serial, "No online device")
    }

    @Test func tracksDevices() async throws {
        let adb = try #require(ADB.locate())
        for await event in adb.trackDevices() {
            if case let .devices(devices) = event, !devices.isEmpty {
                #expect(devices.contains { $0.isOnline })
                return
            }
        }
    }

    @Test func readsPropertiesAndProcesses() async throws {
        let adb = try #require(ADB.locate())
        let serial = try await firstOnlineSerial(adb)
        let properties = try await adb.properties(serial: serial)
        #expect((properties.apiLevel ?? 0) > 0)
        let processes = try await adb.processes(serial: serial)
        #expect(processes.values.contains("system_server"))
    }

    @Test func streamsAndFiltersLogcat() async throws {
        let adb = try #require(ADB.locate())
        let serial = try await firstOnlineSerial(adb)
        var entries: [LogEntry] = []
        let deadline = Date().addingTimeInterval(5)
        for await event in adb.logcat(serial: serial) {
            if case let .entries(batch) = event { entries += batch }
            if entries.count > 2000 || Date() > deadline { break }
        }
        #expect(!entries.isEmpty)
        #expect(entries.contains { $0.uid != nil })

        let processes = try await adb.processes(serial: serial)
        let filter = try LogFilter("level:INFO -tag:nonexistent")
        let context = FilterContext(processNames: processes)
        let matched = entries.filter { filter.matches($0, context: context) }
        #expect(matched.allSatisfy { $0.level >= .info })
        print("streamed \(entries.count) entries; \(matched.count) at INFO+; resolved \(entries.filter { processes[$0.pid] != nil }.count) process names")
    }

    @Test func reportsUnknownBuffer() async throws {
        let adb = try #require(ADB.locate())
        let serial = try await firstOnlineSerial(adb)
        var entries: [LogEntry] = []
        var exit: LogcatExit?
        for await event in adb.logcat(serial: serial, options: .init(buffers: ["logcatnip-bogus"])) {
            switch event {
            case let .entries(batch): entries += batch
            case let .ended(ended): exit = ended
            }
        }
        let ended = try #require(exit)
        #expect(entries.isEmpty)
        guard case let .invalidOption(line) = ended.failure else {
            Issue.record("expected an invalid option, got \(ended.failure) (stderr: \(ended.stderr))")
            return
        }
        #expect(line.contains("logcatnip-bogus"))
        guard case .fail = ended.recovery(restartAttempts: 0, deviceOnline: true) else {
            Issue.record("expected the session to fail without restarting")
            return
        }
    }

    @Test func takesAScreenshot() async throws {
        let adb = try #require(ADB.locate())
        let serial = try await firstOnlineSerial(adb)
        let png = try await adb.screenshot(serial: serial)
        #expect(ScreenCapture.isPNG(png))
    }

    /// Records a few seconds, emulators as WebM through the console and devices as MP4, and leaves
    /// `show_touches` as it was.
    @Test func recordsTheScreen() async throws {
        let adb = try #require(ADB.locate())
        let serial = try await firstOnlineSerial(adb)
        let isEmulator = serial.hasPrefix("emulator-")
        let showTouchesBefore = try await adb.shell(serial: serial, "settings get system show_touches")
        let directory = FileManager.default.temporaryDirectory.appending(path: "logcatnip-record-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }

        let recording = try await adb.startScreenRecording(
            serial: serial, isEmulator: isEmulator, options: ScreenRecordOptions(showTouches: true, timeLimit: 30),
            directory: directory
        )
        #expect(try await adb.shell(serial: serial, "settings get system show_touches").contains("1"))
        try await Task.sleep(for: .seconds(3))
        let file = try await recording.stop()
        let data = try Data(contentsOf: file)
        #expect(data.count > 1000)
        if isEmulator {
            // EBML header.
            #expect(data.starts(with: [0x1A, 0x45, 0xDF, 0xA3]))
        } else {
            #expect(data.dropFirst(4).starts(with: Data("ftyp".utf8)))
        }
        #expect(try await adb.shell(serial: serial, "settings get system show_touches") == showTouchesBefore)
        print("recorded \(data.count) bytes to \(file.lastPathComponent)")
    }
}
