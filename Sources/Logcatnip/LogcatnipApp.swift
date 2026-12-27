import AppKit
import LogcatKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct LogcatnipApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    @State private var updater = UpdateController.forApp()

    init() {
        Defaults.register()
        FilterLibrary.flagPrecedenceChangesOnce()
    }

    var body: some Scene {
        Window("Logcatnip", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 500)
                .modifier(UpdatePresenter(updater: updater))
                .task {
                    appDelegate.model = model
                    model.start()
                    updater.startSchedule()
                }
        }
        .commands {
            LogcatCommands(model: model)
            UpdateCommands(updater: updater)
        }

        Window("Software Update", id: UpdateView.windowID) {
            UpdateView()
                .environment(updater)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Settings {
            SettingsView()
                .environment(model)
                .environment(updater)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    @MainActor weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Needed when launched as a bare executable (`swift run`) rather than from the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        // Recording cleanup is async and can't run here; applicationShouldTerminate cancels recordings
        // first when there are any.
        model?.shutdown()
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Quitting mid-recording would leave Show Taps on and an emulator recording running until its
        // time limit; cancel() restores the setting and stops the recorder. Best-effort with a five-second
        // budget, then the app quits either way.
        guard let model, model.hasActiveRecording else { return .terminateNow }
        let work = model.cancelActiveRecordings()
        Task { @MainActor in
            let timeout = Task { @MainActor in
                try? await Task.sleep(for: .seconds(5))
                work.cancel()
            }
            await work.value
            timeout.cancel()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

struct FocusedSessionKey: FocusedValueKey {
    typealias Value = LogSession
}

extension FocusedValues {
    var session: LogSession? {
        get { self[FocusedSessionKey.self] }
        set { self[FocusedSessionKey.self] = newValue }
    }
}

struct LogcatCommands: Commands {
    let model: AppModel
    @FocusedValue(\.session) private var session

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Menu("New Session") {
                let online = model.deviceGroups.filter(\.isOnline)
                ForEach(online) { group in
                    Button(group.displayName) { model.openSession(serial: group.primary.serial) }
                }
                ForEach(model.simulators) { simulator in
                    Button("\(simulator.name) (\(simulator.runtimeName) Simulator)") { model.openSession(simulator: simulator.udid) }
                }
                if online.isEmpty && model.simulators.isEmpty {
                    Text("No devices connected")
                }
            }
            Button("Connect over Wi-Fi…") { model.wireless.presentSheet(tab: .qrCode) }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.adb == nil)
            Button("Open Log File…") { FilePanels.openLogFile(model: model) }
                .keyboardShortcut("o")
            Divider()
            Button("Close Session") {
                if let session { model.close(session) }
            }
            .keyboardShortcut("w", modifiers: [.command, .shift])
            .disabled(session == nil)
        }
        CommandGroup(after: .saveItem) {
            Button("Export Visible Logs…") {
                if let session { FilePanels.export(session, visibleOnly: true) }
            }
            .keyboardShortcut("s")
            .disabled(session == nil)
            Button("Export All Logs…") {
                if let session { FilePanels.export(session, visibleOnly: false) }
            }
            .keyboardShortcut("s", modifiers: [.command, .shift])
            .disabled(session == nil)
        }
        CommandGroup(after: .toolbar) {
            Toggle("Soft Wrap", isOn: Binding(get: { session?.softWrap ?? false }, set: { session?.setSoftWrap($0) }))
                .keyboardShortcut("l", modifiers: [.command, .control])
                .disabled(session == nil || session?.viewOptions.layout == .cards)
            CardLayoutToggle(session: session)
                .disabled(session == nil)
            Menu("Presets") {
                ViewPresetMenuItems(session: session)
            }
            .disabled(session == nil)
            Button("Modify View…") { session?.isModifyingView = true }
                .disabled(session == nil)
        }
        CommandMenu("Logcat") {
            Button(session?.isPaused == true ? "Resume" : "Pause") { session?.isPaused.toggle() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
                .disabled(session == nil)
            Button("Clear") { session?.clear() }
                .keyboardShortcut("k")
                .disabled(session == nil)
            Button("Clear Device Log Buffer") { session?.clearDeviceBuffer() }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(session?.serial == nil)
            Button(session?.udid != nil ? "Restart Log Stream" : "Restart Logcat") { session?.restart() }
                .keyboardShortcut("r")
                .disabled(session?.isStreamSource != true)
            Divider()
            Button("Take Screenshot") { session?.capture.takeScreenshot() }
                .keyboardShortcut("s", modifiers: [.command, .option])
                .disabled(session?.capture.canCapture != true)
            Button(session?.capture.isRecording == true ? "Stop Screen Recording" : "Start Screen Recording") {
                session?.capture.toggleRecording()
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(session?.capture.canCapture != true)
            Divider()
            Button("Filter…") { session?.focusFilterRequest += 1 }
                .keyboardShortcut("l")
                .disabled(session == nil)
            Button("Find…") { session?.find.show() }
                .keyboardShortcut("f")
                .disabled(session == nil)
            Button("Find Next") { session?.find.navigate(.next) }
                .keyboardShortcut("g")
                .disabled(session?.find.query.isEmpty ?? true)
            Button("Find Previous") { session?.find.navigate(.previous) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(session?.find.query.isEmpty ?? true)
            Button("Use Selection for Find") { session?.find.useSelectionForFind() }
                .keyboardShortcut("e")
                .disabled(session == nil)
            Divider()
            // Xcode's Jump to Next/Previous Issue keys. ⇧⌘[ and ⇧⌘] stay free for window tabs.
            Button("Next Crash") { session?.navigateSignal(.next, kinds: SignalKind.fatal) }
                .keyboardShortcut("'")
                .disabled(session?.hasCrashTargets != true)
            Button("Previous Crash") { session?.navigateSignal(.previous, kinds: SignalKind.fatal) }
                .keyboardShortcut("'", modifiers: [.command, .shift])
                .disabled(session?.hasCrashTargets != true)
            Button("Next Error") { session?.navigateError(.next) }
                .keyboardShortcut("]")
                .disabled(session?.hasErrorTargets != true)
            Button("Previous Error") { session?.navigateError(.previous) }
                .keyboardShortcut("[")
                .disabled(session?.hasErrorTargets != true)
            Divider()
            Button("Scroll to End") { session?.autoScroll = true }
                .keyboardShortcut(.downArrow, modifiers: [.command])
                .disabled(session == nil)
            Divider()
            Menu("Minimum Level") {
                Button("Any") { session?.setMinimumLevel(nil) }
                ForEach(LogLevel.allCases, id: \.self) { level in
                    Button(level.name.capitalized) { session?.setMinimumLevel(level) }
                }
            }
            .disabled(session == nil)
        }
    }
}

@MainActor
enum FilePanels {
    static func openLogFile(model: AppModel) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.plainText, .log, .data]
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            model.openFile(url)
        }
    }

    static func export(_ session: LogSession, visibleOnly: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.plainText]
        let stamp = LogcatTime.format(Date().timeIntervalSince1970).replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(session.baseTitle) \(stamp).logcat.txt"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let text = session.exportText(visibleOnly: visibleOnly)
        do {
            try text.write(to: url, atomically: true, encoding: .utf8)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

extension UTType {
    static let log = UTType(filenameExtension: "log") ?? .plainText
}
