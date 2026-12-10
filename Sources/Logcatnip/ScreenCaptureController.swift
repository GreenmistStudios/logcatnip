import AppKit
import LogcatKit
import Observation
import UniformTypeIdentifiers

/// The session's Screenshot and Screen Record buttons, like the ones in Android Studio's Logcat toolbar.
@MainActor
@Observable
final class ScreenCaptureController {
    struct Target {
        let adb: ADB
        let serial: String
        let isEmulator: Bool
        let deviceName: String
    }

    enum RecordingState: Equatable {
        case idle
        case starting
        case recording(startedAt: Date, format: ScreenRecordingFormat)
        /// Stopping, pulling the file off the device, or waiting for the emulator to finish writing it.
        case finishing
    }

    struct Screenshot: Identifiable {
        let id = UUID()
        let image: NSImage
        let data: Data
        let deviceName: String
        let fileName: String

        init(image: NSImage, data: Data, date: Date, deviceName: String, timeZone: TimeZone = .current) {
            self.image = image
            self.data = data
            self.deviceName = deviceName
            fileName = ScreenCapture.fileName(prefix: "Screenshot", date: date, fileExtension: "png", timeZone: timeZone)
        }
    }

    @ObservationIgnored weak var session: LogSession?
    private(set) var recordingState: RecordingState = .idle
    private(set) var isTakingScreenshot = false
    /// Shown in a sheet until saved, copied or dismissed.
    var screenshot: Screenshot?
    var errorMessage: String?

    @ObservationIgnored private var recording: ScreenRecording?
    @ObservationIgnored private var recordingName = ""
    @ObservationIgnored private var endWatcher: Task<Void, Never>?

    var isRecording: Bool { recordingState != .idle }

    var canStopRecording: Bool {
        if case .recording = recordingState { true } else { false }
    }

    var canCapture: Bool { session?.captureTarget != nil }

    func takeScreenshot() {
        guard !isTakingScreenshot, let target = session?.captureTarget else { return }
        isTakingScreenshot = true
        Task {
            defer { isTakingScreenshot = false }
            do {
                let data = try await target.adb.screenshot(serial: target.serial)
                guard let image = NSImage(data: data) else { throw ADBError("The screenshot is not a readable image") }
                screenshot = Screenshot(image: image, data: data, date: Date(), deviceName: target.deviceName)
            } catch {
                errorMessage = "Could not take a screenshot: \(error)"
            }
        }
    }

    func startRecording() {
        guard recordingState == .idle, let target = session?.captureTarget else { return }
        recordingState = .starting
        let options = ScreenRecordOptions(showTouches: UserDefaults.standard.bool(forKey: SettingsKey.recordShowTouches))
        Task {
            do {
                let recording = try await target.adb.startScreenRecording(
                    serial: target.serial, isEmulator: target.isEmulator, options: options,
                    directory: FileManager.default.temporaryDirectory.appending(path: "Logcatnip")
                )
                self.recording = recording
                recordingName = target.deviceName
                recordingState = .recording(startedAt: Date(), format: recording.format)
                endWatcher = Task { [weak self] in
                    await recording.waitForEnd()
                    guard !Task.isCancelled else { return }
                    self?.stopRecording()
                }
            } catch {
                recordingState = .idle
                errorMessage = "Could not start recording: \(error)"
            }
        }
    }

    func toggleRecording() {
        switch recordingState {
        case .idle: startRecording()
        case .recording: stopRecording()
        case .starting, .finishing: break
        }
    }

    func stopRecording() {
        guard case let .recording(startedAt, format) = recordingState, let recording else { return }
        recordingState = .finishing
        endWatcher?.cancel()
        endWatcher = nil
        self.recording = nil
        Task {
            defer { recordingState = .idle }
            do {
                let file = try await recording.stop()
                let name = ScreenCapture.fileName(prefix: "Screen_recording", date: startedAt, fileExtension: format.fileExtension)
                CapturePanels.saveRecording(file, suggestedName: name, format: format)
            } catch {
                errorMessage = "Could not save the recording: \(error)"
            }
        }
    }

    /// Stops and throws away a recording, for a session that is closing.
    func discard() {
        endWatcher?.cancel()
        endWatcher = nil
        guard let recording else { return }
        self.recording = nil
        recordingState = .idle
        Task { await recording.cancel() }
    }
}

@MainActor
enum CapturePanels {
    static func saveScreenshot(_ screenshot: ScreenCaptureController.Screenshot) -> Bool {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = screenshot.fileName
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try screenshot.data.write(to: url)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    static func copy(_ screenshot: ScreenCaptureController.Screenshot) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setData(screenshot.data, forType: .png)
    }

    /// Asks where to keep the recording, moves it there and shows it in Finder. Cancelling deletes it.
    static func saveRecording(_ file: URL, suggestedName: String, format: ScreenRecordingFormat) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .movie]
        panel.nameFieldStringValue = suggestedName
        defer { try? FileManager.default.removeItem(at: file) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            // The panel already asked whether to replace an existing file.
            try? FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: file, to: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}
