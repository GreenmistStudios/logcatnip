import Foundation
import LogcatKit
import Testing
@testable import Logcatnip

/// The save-panel move and the one-recording-per-device guard, neither of which needs a device.
@MainActor
@Suite(.serialized)
struct ScreenCaptureSaveTests {
    private func tempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appending(path: "logcatnip-save-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test func replacingADestinationKeepsItWhenTheMoveFails() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.mp4")
        let destination = directory.appending(path: "destination.mp4")
        try Data("new recording".utf8).write(to: source)
        try Data("old recording".utf8).write(to: destination)

        try CapturePanels.placeRecording(source, at: destination)

        #expect(try Data(contentsOf: destination) == Data("new recording".utf8))
        #expect(!FileManager.default.fileExists(atPath: source.path))
    }

    @Test func movingWithNoDestinationJustMoves() throws {
        let directory = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appending(path: "source.webm")
        let destination = directory.appending(path: "elsewhere.webm")
        try Data("recording".utf8).write(to: source)

        try CapturePanels.placeRecording(source, at: destination)

        #expect(try Data(contentsOf: destination) == Data("recording".utf8))
    }
}

/// One recording per device across sessions: a second recording would save the first one's `show_touches`
/// change as the original and leave taps on when it ends.
@MainActor
@Suite(.serialized)
struct ScreenCaptureDeviceGuardTests {
    @Test func theSecondRecordingOfADeviceIsRefused() {
        let serial = "test-device-\(UUID().uuidString)"
        #expect(ScreenCaptureController.beginRecording(on: serial))
        #expect(!ScreenCaptureController.beginRecording(on: serial))
        ScreenCaptureController.endRecording(on: serial)
        #expect(ScreenCaptureController.beginRecording(on: serial))
        ScreenCaptureController.endRecording(on: serial)
    }

    @Test func otherDevicesAreUnaffected() {
        let first = "test-device-\(UUID().uuidString)"
        let second = "test-device-\(UUID().uuidString)"
        #expect(ScreenCaptureController.beginRecording(on: first))
        #expect(ScreenCaptureController.beginRecording(on: second))
        ScreenCaptureController.endRecording(on: first)
        ScreenCaptureController.endRecording(on: second)
    }
}
