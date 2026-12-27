import AppKit
import Foundation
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

    /// Devices with a recording running, across every session. Each recording saves and restores the
    /// device-wide `show_touches`: with two at once, the second saves `1` as the original and the device
    /// ends with taps on. One recording per device keeps the pair honest. A lock guards the static so
    /// tests can claim and release from anywhere; the app only touches it from the main actor.
    private static let lock = NSLock()
    private static var deviceRecordings: [String: Int] = [:]

    /// Claims `serial` for a recording; false when it already has one running.
    static func beginRecording(on serial: String) -> Bool {
        lock.withLock {
            guard deviceRecordings[serial] == nil else { return false }
            deviceRecordings[serial] = 1
            return true
        }
    }

    /// Frees `serial`. Only the controller that claimed it calls this.
    static func endRecording(on serial: String) {
        lock.withLock { deviceRecordings[serial] = nil }
    }

    @ObservationIgnored weak var session: LogSession?
    private(set) var recordingState: RecordingState = .idle
    private(set) var isTakingScreenshot = false
    /// Shown in a sheet until saved, copied or dismissed.
    var screenshot: Screenshot?
    var errorMessage: String?

    @ObservationIgnored private var recording: ScreenRecording?
    /// The device this controller's recording holds, claimed until the recording (or its start) is done.
    @ObservationIgnored private var recordingSerial: String?
    @ObservationIgnored private var endWatcher: Task<Void, Never>?
    /// The start task. `discard()` awaits it, so a recording still starting is cancelled before it runs.
    @ObservationIgnored private var startTask: Task<Void, Never>?
    /// The stop task, awaited by `discard()` and the app-quit cancel so nothing outlives them.
    @ObservationIgnored private var stopTask: Task<Void, Never>?
    /// Set when the session closed while a recording was starting: the start task throws the recording
    /// away instead of running it with no session.
    @ObservationIgnored private var discardWhileStarting = false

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
        guard Self.beginRecording(on: target.serial) else {
            errorMessage = "This device is already recording from another session."
            return
        }
        recordingSerial = target.serial
        recordingState = .starting
        discardWhileStarting = false
        let options = ScreenRecordOptions(showTouches: UserDefaults.standard.bool(forKey: SettingsKey.recordShowTouches))
        startTask = Task { [weak self] in
            do {
                let recording = try await target.adb.startScreenRecording(
                    serial: target.serial, isEmulator: target.isEmulator, options: options,
                    directory: FileManager.default.temporaryDirectory.appending(path: "Logcatnip")
                )
                guard let self else { return }
                if self.discardWhileStarting {
                    // The session closed while this was starting: take the recording straight back down.
                    self.startTask = nil
                    await recording.cancel()
                    self.releaseDevice()
                    return
                }
                self.recording = recording
                self.recordingState = .recording(startedAt: Date(), format: recording.format)
                self.startTask = nil
                self.endWatcher = Task { [weak self, recording] in
                    await recording.waitForEnd()
                    guard !Task.isCancelled else { return }
                    self?.stopRecording()
                }
            } catch {
                guard let self else { return }
                // A start that fails owns no recording: free the device either way, and only show the
                // error while the session is still open.
                self.startTask = nil
                self.releaseDevice()
                if !self.discardWhileStarting {
                    self.errorMessage = "Could not start recording: \(error)"
                }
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
        stopTask = Task { [weak self] in
            defer {
                self?.stopTask = nil
                self?.releaseDevice()
            }
            do {
                let file = try await recording.stop()
                let name = ScreenCapture.fileName(prefix: "Screen_recording", date: startedAt, fileExtension: format.fileExtension)
                CapturePanels.saveRecording(file, suggestedName: name, format: format)
            } catch {
                self?.errorMessage = "Could not save the recording: \(error)"
            }
        }
    }

    /// Stops and throws away a recording, for a session that is closing. A recording still starting is
    /// cancelled by its own start task once it exists; this waits for that and for any stop in flight.
    func discard() {
        endWatcher?.cancel()
        endWatcher = nil
        discardWhileStarting = true
        recordingState = .idle
        let starting = startTask
        startTask = nil
        stopTask?.cancel()
        let stopping = stopTask
        stopTask = nil
        let recording = self.recording
        self.recording = nil
        Task {
            await starting?.value
            await stopping?.value
            await recording?.cancel()
            self.releaseDevice()
        }
    }

    /// Cancels an active recording and waits for it, for app quit: the start and stop tasks too, so a
    /// recording still starting or stopping cannot slip out afterwards.
    func cancelRecording() async {
        endWatcher?.cancel()
        endWatcher = nil
        discardWhileStarting = true
        recordingState = .idle
        let starting = startTask
        let stopping = stopTask
        startTask = nil
        stopTask = nil
        stopping?.cancel()
        let recording = self.recording
        self.recording = nil
        await starting?.value
        await stopping?.value
        await recording?.cancel()
        releaseDevice()
    }

    /// Frees the device slot once no part of this controller's recording is running.
    private func releaseDevice() {
        guard let serial = recordingSerial, recording == nil, startTask == nil else { return }
        recordingSerial = nil
        Self.endRecording(on: serial)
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

    /// Asks where to keep the recording, moves it there and shows it in Finder. Cancelling the panel
    /// deletes the temp file; when the move fails it stays, because the device's copy is already gone.
    static func saveRecording(_ file: URL, suggestedName: String, format: ScreenRecordingFormat) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.fileExtension) ?? .movie]
        panel.nameFieldStringValue = suggestedName
        guard panel.runModal() == .OK, let url = panel.url else {
            try? FileManager.default.removeItem(at: file)
            return
        }
        do {
            try Self.placeRecording(file, at: url)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let alert = NSAlert(error: error)
            alert.informativeText = "The recording is kept at \(file.path)."
            alert.runModal()
        }
    }

    /// Moves `file` to `url`, atomically replacing an existing item: the panel already asked about
    /// replacing, and on failure the caller keeps `file` instead of deleting the destination first.
    static func placeRecording(_ file: URL, at url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: file)
        } else {
            try FileManager.default.moveItem(at: file, to: url)
        }
    }
}
