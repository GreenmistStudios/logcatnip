import LogcatKit
import SwiftUI

struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(UpdateController.self) private var updater
    @AppStorage(SettingsKey.adbPath) private var adbPath = ""
    @AppStorage(SettingsKey.myPackages) private var myPackages = ""
    @AppStorage(SettingsKey.maxEntries) private var maxEntries = Defaults.maxEntries
    @AppStorage(SettingsKey.fontSize) private var fontSize = Defaults.fontSize
    @AppStorage(SettingsKey.logcatBuffers) private var logcatBuffers = ""
    @AppStorage(SettingsKey.autoOpenSessions) private var autoOpenSessions = true
    @AppStorage(SettingsKey.defaultViewOptions) private var viewOptionsJSON = ""
    @State private var customizingView = false
    @AppStorage(SettingsKey.processMarkers) private var processMarkers = ProcessMarkerScope.mine.rawValue
    @AppStorage(SettingsKey.filterHistoryAutocomplete) private var filterHistoryAutocomplete = false
    @AppStorage(SettingsKey.defaultFilter) private var defaultFilter: String?
    @AppStorage(SettingsKey.mostRecentlyUsedFilterIsDefault) private var mostRecentlyUsedFilterIsDefault = false
    @AppStorage(SettingsKey.showSimulators) private var showSimulators = true
    @AppStorage(SettingsKey.checkForUpdates) private var checkForUpdates = true
    @AppStorage(SettingsKey.crashReportContextLines) private var crashReportContextLines = Defaults.crashReportContextLines
    @AppStorage(SettingsKey.editor) private var editor = Editor.androidStudio
    @AppStorage(SettingsKey.customEditorTemplate) private var customEditorTemplate = ""

    var body: some View {
        Form {
            Section("adb") {
                TextField("adb path", text: $adbPath, prompt: Text("Detect automatically"))
                    .onSubmit { model.connectADB() }
                HStack {
                    Text(model.adb?.executable.path ?? "Not found")
                        .font(.caption)
                        .foregroundStyle(model.adb == nil ? .red : .secondary)
                        .textSelection(.enabled)
                    Spacer()
                    Button("Reconnect") { model.connectADB() }
                }
                Toggle("Open a session when a device connects", isOn: $autoOpenSessions)
            }

            Section("iOS Simulators") {
                Toggle("Show booted simulators", isOn: $showSimulators)
                    .onChange(of: showSimulators) { model.connectSimulators() }
                if showSimulators {
                    if let error = model.simctlError {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .textSelection(.enabled)
                    } else {
                        Text(model.simctl?.executable.path ?? "Looking for Xcode…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                Text("Streams each simulator's unified log with simctl, which comes with Xcode. Android devices work without Xcode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Filtering") {
                TextField("My packages", text: $myPackages, prompt: Text("com.example.app, com.example.debug"))
                Text("Used by the package:mine filter. Separate with commas or spaces. When empty, package:mine shows everything.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Process markers", selection: $processMarkers) {
                    Text("My packages only").tag(ProcessMarkerScope.mine.rawValue)
                    Text("All apps").tag(ProcessMarkerScope.all.rawValue)
                }
                Text("PROCESS STARTED and PROCESS ENDED rows. My packages only shows none until you list your packages.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                defaultFilterEditor
                Toggle("Use the most recently used filter", isOn: $mostRecentlyUsedFilterIsDefault)
                Text("New sessions start with the last filter applied in any session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                IgnoreListEditor(
                    title: "Ignored tags",
                    prompt: "Add a tag",
                    values: model.ignoreList.tags,
                    onChange: model.setIgnoredTags
                )
                IgnoreListEditor(
                    title: "Ignored packages",
                    prompt: "Add a package",
                    values: model.ignoreList.packages,
                    onChange: model.setIgnoredPackages
                )
                Text("Hidden in every session before the filter applies. Exact, case-sensitive match on the tag or package. Right-click a log line to ignore its tag or package; click “N ignored” in the status bar to show them in one session.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Include filter history in autocomplete", isOn: $filterHistoryAutocomplete)
                Text("Suggests favorite and recent filters while you type, like Android Studio's \"Add filters from history to autocomplete\".")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Logcat") {
                TextField("Buffers", text: $logcatBuffers, prompt: Text("main, system, crash (logcat default)"))
                Text(
                    "Passed to logcat -b, e.g. main,system,crash,events or all. With events, process markers also "
                        + "read ActivityManager's am_proc_start, am_proc_died and am_kill events. "
                        + "Applies to new and restarted sessions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Keep up to", selection: $maxEntries) {
                    ForEach([50_000, 100_000, 250_000, 500_000, 1_000_000], id: \.self) { count in
                        Text("\(count.formatted()) entries").tag(count)
                    }
                }
                Stepper(value: $crashReportContextLines, in: 0...500, step: 10) {
                    Text("Crash report context: \(crashReportContextLines) lines")
                }
            }

            SourceCodeSettings(
                editor: $editor,
                customTemplate: $customEditorTemplate,
                roots: model.sourceOpener.roots,
                add: addSourceRoots,
                remove: { model.sourceOpener.removeRoots($0) }
            )

            Section("Appearance") {
                Stepper(value: $fontSize, in: 9...20, step: 1) {
                    Text("Font size: \(Int(fontSize)) pt")
                }
            }

            Section("Log View") {
                PresetPicker(title: "New sessions", options: defaultViewOptions)
                    .pickerStyle(.menu)
                Button("Customize…") { customizingView = true }
                Text("The view a session starts with, as a table or as cards. Each session can change its own with View › Modify View….")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Updates") {
                Toggle("Check for updates automatically", isOn: $checkForUpdates)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(updater.versionDescription)
                        if let lastChecked = updater.lastChecked {
                            Text("Last checked \(lastChecked.formatted(.relative(presentation: .named)))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Check Now") { updater.check(userInitiated: true) }
                    .disabled(updater.isBusy)
                }
                if let blocker = updater.installBlocker {
                    Text(blocker)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: processMarkers) {
            for session in model.sessions { session.refilter() }
        }
        .frame(width: 520)
        .padding(.vertical)
        .sheet(isPresented: $customizingView) {
            VStack(spacing: 0) {
                ViewOptionsForm(options: defaultViewOptions)
                Divider()
                HStack {
                    Spacer()
                    Button("Done") { customizingView = false }
                        .keyboardShortcut(.defaultAction)
                }
                .padding(12)
            }
            .frame(width: 460, height: 620)
        }
    }

    /// The saved default, as options. Standard is stored as nothing, which is also the registered default.
    private var defaultViewOptions: Binding<LogViewOptions> {
        Binding(
            get: { LogViewOptions(json: viewOptionsJSON) ?? .standard },
            set: { viewOptionsJSON = $0 == .standard ? "" : $0.json }
        )
    }

    private func addSourceRoots() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose the folders of your Android projects."
        guard panel.runModal() == .OK else { return }
        model.sourceOpener.addRoots(panel.urls)
    }

    /// What the field shows: the saved default, or the one the app would use until the user sets one.
    private var defaultFilterText: String {
        defaultFilter ?? DefaultFilter.fallback(myPackages: Defaults.myPackages)
    }

    private var defaultFilterError: FilterError? {
        do {
            _ = try LogFilter(defaultFilterText)
            return nil
        } catch {
            return error
        }
    }

    @ViewBuilder
    private var defaultFilterEditor: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Default filter")
            FilterField(
                text: Binding(get: { defaultFilterText }, set: { defaultFilter = $0 }),
                placeholder: "Empty: new sessions show everything",
                focusRequest: 0,
                suggestions: { query, cursor in
                    model.selectedSession?.completionSuggestions(query: query, cursor: cursor)
                        ?? FilterCompletion.suggestions(
                            query: query, cursor: cursor,
                            source: FilterCompletionSource(myPackages: Defaults.myPackages.sorted())
                        )
                },
                onSubmit: {},
                isEditable: !mostRecentlyUsedFilterIsDefault
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(defaultFilterError == nil ? Color(nsColor: .separatorColor) : .red, lineWidth: 1)
            )
        }
        if let error = defaultFilterError {
            Text(error.message)
                .font(.caption)
                .foregroundStyle(.red)
        }
        HStack {
            Text("New device sessions start with this filter. Until you change it, it is package:mine when My packages is set. Opened files start unfiltered.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if defaultFilter != nil {
                Spacer()
                Button("Use Default") { defaultFilter = nil }
            }
        }
    }
}

/// A list of values with a remove button each and a field to add one.
private struct IgnoreListEditor: View {
    let title: String
    let prompt: String
    let values: [String]
    let onChange: ([String]) -> Void
    @State private var draft = ""

    private var newValue: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
            if values.isEmpty {
                Text("None")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(values, id: \.self) { value in
                HStack {
                    Text(value)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        onChange(values.filter { $0 != value })
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Stop ignoring \(value)")
                }
            }
            HStack {
                TextField(title, text: $draft, prompt: Text(prompt))
                    .labelsHidden()
                    .onSubmit(add)
                Button("Add", action: add)
                    .disabled(newValue.isEmpty)
            }
        }
    }

    private func add() {
        guard !newValue.isEmpty else { return }
        onChange(values + [newValue])
        draft = ""
    }
}

/// Open in Editor settings. Takes its values as arguments so screenshot tests can render it.
struct SourceCodeSettings: View {
    @Binding var editor: Editor
    @Binding var customTemplate: String
    let roots: [String]
    let add: () -> Void
    let remove: (Set<String>) -> Void
    @State private var selection: Set<String> = []

    var body: some View {
        Section("Source Code") {
            Picker("Open stack frames in", selection: $editor) {
                ForEach(Editor.allCases) { editor in
                    Text(editor.title).tag(editor)
                }
            }
            if editor == .custom {
                TextField("Command or URL", text: $customTemplate, prompt: Text("zed {file}:{line}"))
                Text("{file} and {line} are replaced with the path and line. A command is run without a shell; a URL such as subl://open?url=file://{file}&line={line} is opened.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Source folders")
                List(roots, id: \.self, selection: $selection) { root in
                    Text(root)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(root)
                }
                .frame(height: 90)
                .overlay {
                    if roots.isEmpty {
                        Text("No folders")
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button("Add…", action: add)
                    Button("Remove") {
                        remove(selection)
                        selection = []
                    }
                    .disabled(selection.isEmpty)
                }
            }
            Text("Right-click a stack frame to open its file. Folders are searched for the file at its package path; build output is skipped.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
