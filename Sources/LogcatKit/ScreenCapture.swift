import Foundation

/// What a screen recording is saved as. Emulators record WebM on the host through their console, like Android
/// Studio's emulator recording; hardware records MP4 on the device with `screenrecord`.
public enum ScreenRecordingFormat: String, Sendable {
    case webm
    case mp4

    public var fileExtension: String { rawValue }
}

public struct ScreenRecordOptions: Sendable, Equatable {
    /// Both `screenrecord` and the emulator console stop at three minutes.
    public static let maxTimeLimit = 180

    /// Turns on Settings › Developer options › Show taps while recording.
    public var showTouches: Bool
    /// Bits per second; nil keeps the recorder's default.
    public var bitRate: Int?
    /// Seconds, at most `maxTimeLimit`.
    public var timeLimit: Int

    public init(showTouches: Bool = false, bitRate: Int? = nil, timeLimit: Int = maxTimeLimit) {
        self.showTouches = showTouches
        self.bitRate = bitRate
        self.timeLimit = min(max(1, timeLimit), Self.maxTimeLimit)
    }
}

/// Screenshots and screen recordings, done the way Android Studio's Logcat toolbar does them.
public enum ScreenCapture {
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func isPNG(_ data: Data) -> Bool {
        data.starts(with: pngSignature)
    }

    /// Android Studio's names: `Screenshot_20261210_101530.png`, `Screen_recording_20261210_101530.webm`.
    public static func fileName(prefix: String, date: Date, fileExtension: String, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return "\(prefix)_\(formatter.string(from: date)).\(fileExtension)"
    }

    /// The device shell command. `echo $$` before `exec` prints the pid `screenrecord` will run as, so stopping
    /// it signals this recording and not another tool's.
    public static func screenrecordCommand(remotePath: String, options: ScreenRecordOptions) -> String {
        var command = "echo $$; exec screenrecord --time-limit \(options.timeLimit)"
        if let bitRate = options.bitRate {
            command += " --bit-rate \(bitRate)"
        }
        return command + " " + shellQuote(remotePath)
    }

    /// `adb emu` passes the words to the emulator console, which writes the WebM to `localPath` on this Mac.
    public static func emulatorStartArguments(serial: String, localPath: String, options: ScreenRecordOptions) -> [String] {
        var arguments = ["-s", serial, "emu", "screenrecord", "start", "--time-limit", "\(options.timeLimit)"]
        if let bitRate = options.bitRate {
            arguments += ["--bit-rate", "\(bitRate)"]
        }
        return arguments + [localPath]
    }

    /// The emulator console answers `OK` or `KO: reason`, and `adb emu` exits 0 either way.
    public static func consoleError(_ output: String) -> String? {
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("KO") {
                let reason = trimmed.dropFirst(2).trimmingCharacters(in: CharacterSet(charactersIn: ": "))
                return reason.isEmpty ? "The emulator refused the command" : reason
            }
        }
        return nil
    }

    /// The pid from the first line of `screenrecordCommand`'s output.
    public static func parsePID(_ output: String) -> Int32? {
        guard let line = output.split(whereSeparator: \.isNewline).first else { return nil }
        return Int32(line.trimmingCharacters(in: .whitespaces))
    }

    /// The written recording, when `url` holds a non-empty file: the emulator can answer `KO` to a stop
    /// after the time limit even though it wrote the WebM, and a complete file beats the console's error.
    /// `nil` when the file is missing or empty, and the caller discards it.
    static func keepIfWritten(_ url: URL) -> URL? {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 0
        else { return nil }
        return url
    }

    static func shellQuote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

extension ADB {
    /// A PNG of the device's screen, from `screencap -p`.
    public func screenshot(serial: String) async throws -> Data {
        let result = try await run(["-s", serial, "exec-out", "screencap", "-p"], timeout: .seconds(20))
        guard result.status == 0, ScreenCapture.isPNG(result.stdout) else {
            let reason = result.stderr.isEmpty ? result.output.prefix(200) : Substring(result.stderr)
            throw ADBError(result.timedOut ? "screencap timed out" : (reason.isEmpty ? "screencap failed" : String(reason)))
        }
        return result.stdout
    }

    /// Starts recording the screen. Emulators (`emulator-NNNN` serials, which have a console) record WebM,
    /// everything else MP4. Call `stop()` on the result to get the file. The recording turns `show_touches`
    /// on when `options.showTouches` and restores it in `stop()` and `cancel()`; callers must keep one
    /// recording per device so the saved and restored values stay the device's real state.
    public func startScreenRecording(
        serial: String, isEmulator: Bool, options: ScreenRecordOptions, directory: URL
    ) async throws -> ScreenRecording {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let format: ScreenRecordingFormat = isEmulator ? .webm : .mp4
        let localURL = directory.appending(path: "\(UUID().uuidString).\(format.fileExtension)")
        let previousShowTouches = options.showTouches ? try? await setShowTouches(serial: serial, true) : nil

        do {
            if isEmulator {
                let result = try await run(ScreenCapture.emulatorStartArguments(serial: serial, localPath: localURL.path, options: options))
                if let error = ScreenCapture.consoleError(result.output) ?? (result.status == 0 ? nil : result.stderr) {
                    throw ADBError(error.isEmpty ? "The emulator could not start recording" : error)
                }
                return ScreenRecording(
                    adb: self, serial: serial, format: format, localURL: localURL, options: options,
                    previousShowTouches: previousShowTouches, device: nil
                )
            }
            let remotePath = "/sdcard/logcatnip-\(UUID().uuidString.prefix(8)).mp4"
            let process = StreamingProcess(
                executable: executable,
                arguments: ["-s", serial, "shell", ScreenCapture.screenrecordCommand(remotePath: remotePath, options: options)],
                stopsWithParent: true
            )
            let device = ScreenRecording.DeviceProcess(process: process, remotePath: remotePath)
            try device.start()
            return ScreenRecording(
                adb: self, serial: serial, format: format, localURL: localURL, options: options,
                previousShowTouches: previousShowTouches, device: device
            )
        } catch {
            if let previousShowTouches { _ = try? await restoreShowTouches(serial: serial, previousShowTouches) }
            throw error
        }
    }

    /// Sets `show_touches` and returns its previous raw value (`null` when it was never set).
    func setShowTouches(serial: String, _ on: Bool) async throws -> String {
        let old = try await shell(serial: serial, "settings get system show_touches")
        _ = try await shell(serial: serial, "settings put system show_touches \(on ? 1 : 0)")
        return old.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func restoreShowTouches(serial: String, _ value: String) async throws {
        if value == "null" || value.isEmpty {
            _ = try await shell(serial: serial, "settings delete system show_touches")
        } else {
            _ = try await shell(serial: serial, "settings put system show_touches \(ScreenCapture.shellQuote(value))")
        }
    }
}

/// A screen recording in progress.
public final class ScreenRecording: Sendable {
    public let serial: String
    public let format: ScreenRecordingFormat
    public let options: ScreenRecordOptions
    private let adb: ADB
    private let localURL: URL
    private let previousShowTouches: String?
    private let device: DeviceProcess?

    init(
        adb: ADB, serial: String, format: ScreenRecordingFormat, localURL: URL, options: ScreenRecordOptions,
        previousShowTouches: String?, device: DeviceProcess?
    ) {
        self.adb = adb
        self.serial = serial
        self.format = format
        self.localURL = localURL
        self.options = options
        self.previousShowTouches = previousShowTouches
        self.device = device
    }

    /// Returns when the recorder stops on its own: the time limit, or on a device, `screenrecord` exiting early
    /// (an error, or the device going away). The emulator doesn't report its end, so that waits out the limit.
    public func waitForEnd() async {
        if let device {
            _ = await device.waitForExit()
        } else {
            try? await Task.sleep(for: .seconds(options.timeLimit))
        }
    }

    /// Stops recording and returns the finished file in the temporary directory. Throws, after cleaning up,
    /// when there is no usable file; `screenrecord`'s own message is the error when it gave one. A failed
    /// pull keeps the recording on the device, and says so in the error.
    public func stop() async throws -> URL {
        let result: Result<URL, Error>
        do {
            if let device {
                result = .success(try await stopDevice(device))
            } else {
                result = .success(try await stopEmulator())
            }
        } catch {
            result = .failure(error)
        }
        await restoreShowTouches()
        return try result.get()
    }

    /// Discards the recording, for a session closed mid-recording.
    public func cancel() async {
        if let device {
            await device.interrupt(adb: adb, serial: serial)
            device.terminate()
            await removeRemoteFile(device)
        } else {
            _ = try? await adb.run(["-s", serial, "emu", "screenrecord", "stop"])
            try? await Task.sleep(for: .seconds(2))
            try? FileManager.default.removeItem(at: localURL)
        }
        await restoreShowTouches()
    }

    private func restoreShowTouches() async {
        if let previousShowTouches { _ = try? await adb.restoreShowTouches(serial: serial, previousShowTouches) }
    }

    private func removeRemoteFile(_ device: DeviceProcess) async {
        _ = try? await adb.shell(serial: serial, "rm -f \(ScreenCapture.shellQuote(device.remotePath))")
    }

    private func stopEmulator() async throws -> URL {
        let result = try await adb.run(["-s", serial, "emu", "screenrecord", "stop"])
        let consoleFailure = ScreenCapture.consoleError(result.output)
        if let consoleFailure {
            // The console can answer `KO` after the time limit even though the emulator wrote the WebM.
            // A complete file beats the console's error; an empty one throws like before.
            if let kept = ScreenCapture.keepIfWritten(localURL) { return kept }
            try? FileManager.default.removeItem(at: localURL)
            throw ADBError(consoleFailure)
        }
        do {
            try await waitUntilWritten(localURL)
        } catch {
            try? FileManager.default.removeItem(at: localURL)
            throw error
        }
        return localURL
    }

    private func stopDevice(_ device: DeviceProcess) async throws -> URL {
        // SIGINT makes screenrecord finish the MP4 before it exits; killing adb would leave it truncated.
        // A recording that already ended on its own needs no signal, and signalling then could hit a pid
        // another process has since reused.
        if device.isRunning() {
            await device.interrupt(adb: adb, serial: serial)
        }
        let exit = await withTaskGroup(of: DeviceProcess.Exit?.self) { group in
            group.addTask { await device.waitForExit() }
            group.addTask {
                try? await Task.sleep(for: .seconds(15))
                // The group waits for both tasks, so the exit task only returns once the process is gone.
                if !Task.isCancelled { device.terminate() }
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let pull = try? await adb.run(["-s", serial, "pull", device.remotePath, localURL.path], timeout: .seconds(300))
        guard let pull, pull.status == 0, FileManager.default.fileExists(atPath: localURL.path) else {
            // Keep the remote file so a failed pull doesn't lose the only copy.
            try? FileManager.default.removeItem(at: localURL)
            let message = exit?.message ?? pull.map(\.stderr).flatMap { $0.isEmpty ? nil : $0 }
                ?? "Could not copy the recording from the device"
            let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ADBError("\(text) (the recording is still on the device at \(device.remotePath))")
        }
        await removeRemoteFile(device)
        return localURL
    }

    /// The emulator finishes the WebM after the console answers `stop`, so wait until the file stops growing.
    private func waitUntilWritten(_ url: URL) async throws {
        var lastSize = -1
        var stableChecks = 0
        for _ in 0..<60 {
            try await Task.sleep(for: .milliseconds(250))
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
            guard let size = attributes?[.size] as? Int, size > 0 else { continue }
            stableChecks = size == lastSize ? stableChecks + 1 : 0
            lastSize = size
            if stableChecks >= 3 { return }
        }
        if lastSize <= 0 { throw ADBError("The emulator did not write the recording") }
    }

    /// `adb shell screenrecord …` and what it printed. Lock-guarded: the readability and exit queues write,
    /// the main actor reads.
    final class DeviceProcess: @unchecked Sendable {
        struct Exit: Sendable {
            var status: Int32
            /// What screenrecord printed besides its pid, when it failed.
            var message: String?
        }

        let process: StreamingProcess
        let remotePath: String
        private let lock = NSLock()
        private var output = Data()
        private var finished: Exit?
        private var waiters: [CheckedContinuation<Exit, Never>] = []

        init(process: StreamingProcess, remotePath: String) {
            self.process = process
            self.remotePath = remotePath
        }

        func start() throws {
            try process.start(
                onData: { [self] data in lock.withLock { output.append(data) } },
                onExit: { [self] status, stderr in
                    let (waiting, exit): ([CheckedContinuation<Exit, Never>], Exit) = lock.withLock {
                        let printed = String(decoding: output, as: UTF8.self)
                            .split(whereSeparator: \.isNewline).dropFirst().joined(separator: "\n")
                        let text = [printed, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                        let exit = Exit(status: status, message: status == 0 || text.isEmpty ? nil : text)
                        finished = exit
                        defer { waiters = [] }
                        return (waiters, exit)
                    }
                    for waiter in waiting { waiter.resume(returning: exit) }
                }
            )
        }

        var pid: Int32? {
            lock.withLock { ScreenCapture.parsePID(String(decoding: output, as: UTF8.self)) }
        }

        func waitForExit() async -> Exit {
            await withCheckedContinuation { continuation in
                let done: Exit? = lock.withLock {
                    if let finished { return finished }
                    waiters.append(continuation)
                    return nil
                }
                if let done { continuation.resume(returning: done) }
            }
        }

        /// Whether screenrecord is still running. The end watcher stops a recording the moment it exits;
        /// signalling then could hit a pid the kernel has already reused, so callers skip the signal.
        func isRunning() -> Bool {
            lock.withLock { finished == nil }
        }

        /// Signals this recording's own `screenrecord` with SIGINT so it finishes the file. The pid prints
        /// first, but reading it can take a moment: wait briefly for it instead of `pkill`-ing every
        /// `screenrecord` on the device, which would hit other sessions' recordings too. A recorder that
        /// exits while waiting is skipped, so the signal can't land on a reused pid.
        func interrupt(adb: ADB, serial: String) async {
            // 3 s is far more than the pid needs; a recorder that never printed one is left to `terminate`.
            for attempt in 0..<30 {
                guard isRunning() else { return }
                if let pid {
                    _ = try? await adb.shell(serial: serial, "kill -INT \(pid)")
                    return
                }
                if attempt < 29 { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }

        func terminate() {
            process.terminate()
        }
    }
}
