import Foundation
import Testing
@testable import LogcatKit

@Suite struct ScreenCaptureTests {
    @Test func recognizesPNG() {
        #expect(ScreenCapture.isPNG(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])))
        #expect(!ScreenCapture.isPNG(Data("error: device offline".utf8)))
        #expect(!ScreenCapture.isPNG(Data()))
    }

    @Test func namesFilesLikeAndroidStudio() {
        let date = Date(timeIntervalSince1970: 1_796_898_930) // 2026-12-10 10:35:30 UTC
        let utc = TimeZone(identifier: "UTC")!
        #expect(ScreenCapture.fileName(prefix: "Screenshot", date: date, fileExtension: "png", timeZone: utc)
            == "Screenshot_20261210_103530.png")
        #expect(ScreenCapture.fileName(prefix: "Screen_recording", date: date, fileExtension: "webm", timeZone: utc)
            == "Screen_recording_20261210_103530.webm")
    }

    @Test func screenrecordCommandPrintsItsPID() {
        let command = ScreenCapture.screenrecordCommand(
            remotePath: "/sdcard/logcatnip-1.mp4", options: ScreenRecordOptions(bitRate: 8_000_000, timeLimit: 30)
        )
        #expect(command == "echo $$; exec screenrecord --time-limit 30 --bit-rate 8000000 '/sdcard/logcatnip-1.mp4'")
    }

    @Test func clampsTheTimeLimit() {
        #expect(ScreenRecordOptions(timeLimit: 600).timeLimit == 180)
        #expect(ScreenRecordOptions(timeLimit: 0).timeLimit == 1)
        #expect(ScreenRecordOptions().timeLimit == 180)
    }

    @Test func emulatorRecordsThroughTheConsole() {
        let arguments = ScreenCapture.emulatorStartArguments(
            serial: "emulator-5554", localPath: "/tmp/a.webm", options: ScreenRecordOptions()
        )
        #expect(arguments == ["-s", "emulator-5554", "emu", "screenrecord", "start", "--time-limit", "180", "/tmp/a.webm"])
    }

    @Test func readsConsoleErrors() {
        #expect(ScreenCapture.consoleError("OK\r\n") == nil)
        #expect(ScreenCapture.consoleError("KO: Recording already in progress\r\n") == "Recording already in progress")
        #expect(ScreenCapture.consoleError("KO\n") == "The emulator refused the command")
    }

    @Test func parsesThePIDLine() {
        #expect(ScreenCapture.parsePID("1234\n") == 1234)
        #expect(ScreenCapture.parsePID("1234\r\nWARNING: something\n") == 1234)
        #expect(ScreenCapture.parsePID("/system/bin/sh: screenrecord: not found\n") == nil)
        #expect(ScreenCapture.parsePID("") == nil)
    }

    @Test func quotesRemotePaths() {
        #expect(ScreenCapture.shellQuote("it's") == "'it'\\''s'")
    }

    @Test func keepsWrittenRecordingsOnly() throws {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "keepIfWritten-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appending(path: "missing.webm")
        let empty = directory.appending(path: "empty.webm")
        let written = directory.appending(path: "written.webm")
        try Data().write(to: empty)
        try Data([0x1A, 0x45, 0xDF, 0xA3]).write(to: written)

        // The console can answer KO after the time limit even though the WebM is complete.
        #expect(ScreenCapture.keepIfWritten(missing) == nil)
        #expect(ScreenCapture.keepIfWritten(empty) == nil)
        #expect(ScreenCapture.keepIfWritten(written) == written)
    }
}

/// Runs a recording against a script that imitates adb, so the `show_touches` writes can be checked without a device.
@Suite struct ScreenRecordShowTouchesTests {
    static let script = """
    #!/bin/sh
    echo "$*" >> "$(dirname "$0")/calls.log"
    case "$*" in
    *"settings get system show_touches"*) echo 1 ;;
    esac
    exit 0
    """

    @Test func optionOffTurnsShowTouchesOffAndRestoresIt() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("adb")
        try Self.script.write(to: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        let adb = ADB(executable: path)

        let recording = try await adb.startScreenRecording(
            serial: "emulator-5554", isEmulator: true, options: ScreenRecordOptions(showTouches: false),
            directory: directory.appendingPathComponent("out")
        )
        await recording.cancel()

        let calls = try String(contentsOf: directory.appendingPathComponent("calls.log"), encoding: .utf8)
            .split(separator: "\n").filter { $0.contains("show_touches") }
        #expect(calls == [
            "-s emulator-5554 shell settings get system show_touches",
            "-s emulator-5554 shell settings put system show_touches 0",
            "-s emulator-5554 shell settings put system show_touches '1'",
        ])
    }
}
