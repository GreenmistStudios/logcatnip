import LogcatKit
import SwiftUI

struct SessionView: View {
    @Bindable var session: LogSession
    @AppStorage(SettingsKey.fontSize) private var fontSize = Defaults.fontSize

    var body: some View {
        SessionContent(session: session, fontSize: fontSize, viewOptions: session.viewOptions, wrapLines: session.softWrap)
            .focusedSceneValue(\.session, session)
            .toolbar { SessionToolbar(session: session) }
            .sheet(isPresented: $session.isModifyingView) { ModifyViewSheet(session: session) }
            .modifier(ScreenCapturePresenter(capture: session.capture))
    }
}

/// The filter bar, table and status bar. Takes the display settings as values rather than reading
/// them from user defaults, so screenshot tests can render it with fixed settings.
struct SessionContent: View {
    let session: LogSession
    var fontSize: Double
    var viewOptions: LogViewOptions
    var wrapLines: Bool

    var body: some View {
        VStack(spacing: 0) {
            FilterBar(session: session)
            Divider()
            if session.find.isVisible {
                FindBar(find: session.find)
                Divider()
            }
            LogTableView(session: session, fontSize: fontSize, viewOptions: viewOptions, wrapLines: wrapLines)
            Divider()
            StatusBar(session: session)
        }
    }
}

private struct SessionToolbar: ToolbarContent {
    @Bindable var session: LogSession

    var body: some ToolbarContent {
        ToolbarItemGroup {
            Toggle(isOn: Binding(get: { session.softWrap }, set: { session.setSoftWrap($0) })) {
                Label("Soft Wrap", systemImage: "arrow.turn.down.left")
            }
            .disabled(session.viewOptions.layout == .cards)
            .help(
                session.viewOptions.layout == .cards
                    ? "Cards always wrap"
                    : session.softWrap ? "Stop wrapping long lines (⌃⌘L)" : "Wrap long lines in the Message column (⌃⌘L)"
            )

            Button {
                session.isPaused.toggle()
            } label: {
                Label(session.isPaused ? "Resume" : "Pause", systemImage: session.isPaused ? "play.fill" : "pause.fill")
            }
            .help(session.isPaused ? "Resume (⇧⌘P)" : "Pause (⇧⌘P)")

            Button {
                session.autoScroll = true
            } label: {
                Label("Scroll to End", systemImage: session.autoScroll ? "arrow.down.to.line.compact" : "arrow.down.to.line")
            }
            .help("Scroll to the end and follow new logs (⌘↓)")
            .disabled(session.autoScroll)

            Menu {
                Button("Clear View") { session.clear() }
                Button("Clear Device Log Buffer") { session.clearDeviceBuffer() }
                    .disabled(session.serial == nil)
            } label: {
                Label("Clear", systemImage: "trash")
            } primaryAction: {
                session.clear()
            }
            .help("Clear the view (⌘K). Hold for more options.")

            if session.isStreamSource {
                Button {
                    session.restart()
                } label: {
                    Label("Restart", systemImage: "arrow.clockwise")
                }
                .help("Restart \(session.streamName) (⌘R)")
            }

            if session.serial != nil {
                ScreenCaptureButtons(capture: session.capture)
            }

            Menu {
                Section("View") {
                    ViewPresetMenuItems(session: session)
                    CardLayoutToggle(session: session)
                    Button("Modify View…") { session.isModifyingView = true }
                }
                Divider()
                Button("Save Visible Logs As…") { FilePanels.save(session, visibleOnly: true) }
                    .disabled(!session.canSave)
                Button("Save All Logs As…") { FilePanels.save(session, visibleOnly: false) }
                    .disabled(!session.canSave)
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
        }
    }
}

struct FilterBar: View {
    @Bindable var session: LogSession
    @State private var showingHelp = false
    @State private var libraryVersion = 0

    var body: some View {
        HStack(spacing: 6) {
            Menu {
                filterLibraryMenu
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Favorite and recent filters")

            FilterField(
                text: $session.filterQuery,
                placeholder: "Filter: tag:MyTag level:WARN package:mine is:crash -tag:Noisy … (⌃Space for suggestions)",
                focusRequest: session.focusFilterRequest,
                suggestions: { session.completionSuggestions(query: $0, cursor: $1) },
                onSubmit: {
                    session.applyFilterNow()
                    FilterLibrary.remember(session.filterQuery)
                    libraryVersion += 1
                }
            )
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(
                RoundedRectangle(cornerRadius: 5)
                    .strokeBorder(session.filterError == nil ? Color(nsColor: .separatorColor) : .red, lineWidth: 1)
            )

            if !session.filterQuery.isEmpty {
                Button {
                    session.filterQuery = ""
                    session.applyFilterNow()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .help("Clear filter")
            }

            Button {
                FilterLibrary.toggleFavorite(session.filterQuery)
                libraryVersion += 1
            } label: {
                Image(systemName: isFavorite ? "star.fill" : "star")
                    .foregroundStyle(isFavorite ? .yellow : .secondary)
            }
            .buttonStyle(.borderless)
            .disabled(session.filterQuery.trimmingCharacters(in: .whitespaces).isEmpty)
            .help("Save filter as favorite")

            Toggle(isOn: $session.caseSensitive) {
                Text("Aa")
                    .font(.system(.body, design: .monospaced))
            }
            .toggleStyle(.button)
            .help("Match case")

            Picker("Level", selection: levelBinding) {
                Text("Any Level").tag(LevelSelection.any)
                Divider()
                ForEach(LogLevel.allCases, id: \.self) { level in
                    Text(level.name.capitalized).tag(LevelSelection.minimum(level))
                }
                // Without a matching tag the pop-up would show nothing for a level the picker cannot express.
                if session.levelSelection == .mixed {
                    Divider()
                    Text("Mixed").tag(LevelSelection.mixed)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("Minimum log level (edits the top-level level: term; Mixed when the level comes from is: or a group)")

            Button {
                showingHelp.toggle()
            } label: {
                Image(systemName: "questionmark.circle")
            }
            .buttonStyle(.borderless)
            .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                FilterHelpView()
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private var isFavorite: Bool {
        _ = libraryVersion
        return FilterLibrary.isFavorite(session.filterQuery)
    }

    private var levelBinding: Binding<LevelSelection> {
        Binding(
            get: { session.levelSelection },
            set: { selection in
                switch selection {
                case .any: session.setMinimumLevel(nil)
                case let .minimum(level): session.setMinimumLevel(level)
                case .mixed: break
                }
            }
        )
    }

    @ViewBuilder
    private var filterLibraryMenu: some View {
        let _ = libraryVersion
        let favorites = FilterLibrary.favorites
        let history = FilterLibrary.history
        let flagged = FilterLibrary.precedenceChanged
        if !favorites.isEmpty {
            Section("Favorites") {
                ForEach(favorites, id: \.self) { query in
                    Button(flagged.contains(query) ? "⚠︎ \(query)" : query) { use(query) }
                }
            }
        }
        if !history.isEmpty {
            Section("Recent") {
                ForEach(history, id: \.self) { query in
                    Button(flagged.contains(query) ? "⚠︎ \(query)" : query) { use(query) }
                }
            }
            Divider()
            Button("Clear Recent Filters") {
                FilterLibrary.clearHistory()
                libraryVersion += 1
            }
        }
        if favorites.isEmpty && history.isEmpty {
            Text("No saved filters")
        }
        if !flagged.isEmpty {
            Divider()
            Text("⚠︎ Meaning changed: spaces now bind looser than & and |")
            Button("Dismiss ⚠︎ Warnings") {
                FilterLibrary.dismissPrecedenceWarnings()
                libraryVersion += 1
            }
        }
        Divider()
        Section("Examples") {
            ForEach(FilterHelpView.examples, id: \.query) { example in
                Button("\(example.query)  —  \(example.description)") { use(example.query) }
            }
        }
    }

    private func use(_ query: String) {
        session.filterQuery = query
        session.applyFilterNow()
        FilterLibrary.remember(query)
        libraryVersion += 1
    }
}

struct StatusBar: View {
    let session: LogSession

    var body: some View {
        HStack(spacing: 12) {
            if let error = session.filterError {
                Label(error.message, systemImage: "exclamationmark.circle.fill")
                    .foregroundStyle(.red)
                    .lineLimit(1)
            } else if let name = session.filter.name {
                Label(name, systemImage: "line.3.horizontal.decrease")
                    .foregroundStyle(.secondary)
            } else if let info = session.fileInfo, !info.summary.isEmpty {
                Text(info.summary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(info.details)
            }
            if !session.signalSummary.isEmpty {
                SignalsBadge(session: session)
            }
            Spacer()
            if case let .recording(startedAt, _) = session.capture.recordingState {
                TimelineView(.periodic(from: startedAt, by: 1)) { context in
                    RecordingIndicator(elapsed: context.date.timeIntervalSince(startedAt)) {
                        session.capture.stopRecording()
                    }
                }
            } else if session.capture.recordingState == .finishing {
                Text("Saving recording…")
                    .foregroundStyle(.secondary)
            }
            if session.isPaused {
                Label("Paused", systemImage: "pause.circle.fill")
                    .foregroundStyle(.orange)
            } else if !session.autoScroll {
                Text("Not following")
                    .foregroundStyle(.secondary)
            }
            if session.ignoredCount > 0 || session.showIgnored {
                ignoredButton
            }
            statusText
            Text(countText)
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    /// Shows or hides the entries on the ignore lists in this session only.
    private var ignoredButton: some View {
        let count = session.ignoredCount.formatted()
        return Button {
            session.showIgnored.toggle()
        } label: {
            Label(
                session.showIgnored ? "Showing \(count) ignored" : "\(count) ignored",
                systemImage: session.showIgnored ? "eye" : "eye.slash"
            )
        }
        .buttonStyle(.borderless)
        .foregroundStyle(session.showIgnored ? Color.orange : Color.secondary)
        .help(session.showIgnored
            ? "Hide entries on the ignore lists again"
            : "Entries hidden by the ignore lists in Settings › Filtering. Click to show them in this session.")
    }

    /// The status, or while a file loads or a save runs, how far it has got, with a progress bar and Cancel for big files.
    @ViewBuilder
    private var statusText: some View {
        if let saver = session.fileSaver, saver.state == .running {
            if saver.showsProgress {
                ProgressView(value: saver.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 120)
                Button("Cancel") { saver.cancel() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            Text("Saving… \(Int(saver.fraction * 100))%")
                .foregroundStyle(.secondary)
        } else if let saver = session.fileSaver, saver.showsSavedNotice {
            Text("Saved “\(saver.url.lastPathComponent)”")
                .foregroundStyle(.secondary)
                .help(saver.url.path)
        } else if let loader = session.fileLoader, loader.state == .running {
            if loader.showsProgress {
                ProgressView(value: loader.progress?.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 120)
                Button("Cancel") { loader.cancel() }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
            }
            Text(loadingText(loader.progress))
                .foregroundStyle(.secondary)
        } else {
            Text(session.status.label)
                .foregroundStyle(statusColor)
        }
    }

    private func loadingText(_ progress: LogFileProgress?) -> String {
        if progress?.phase == .extracting { return "Extracting…" }
        guard let fraction = progress?.fraction else { return "Loading…" }
        return "Loading… \(Int(fraction * 100))%"
    }

    private var countText: String {
        let total = session.totalCount.formatted()
        if session.filter.matchesEverything, session.ignoredCount == 0 || session.showIgnored {
            return "\(total) entries"
        }
        return "\(session.visibleCount.formatted()) of \(total) entries"
    }

    private var statusColor: Color {
        switch session.status {
        case .streaming: .green
        case .disconnected, .failed: .red
        default: .secondary
        }
    }
}

struct FilterHelpView: View {
    struct Example {
        let query: String
        let description: String
    }

    static let examples: [Example] = [
        Example(query: "package:mine", description: "your app's packages (set in Settings)"),
        Example(query: "level:WARN", description: "warnings and above"),
        Example(query: "is:crash", description: "crashes and ANRs"),
        Example(query: "is:stacktrace", description: "entries with stack traces"),
        Example(query: "is:anr is:leak", description: "ANRs and leaks"),
        Example(query: "tag:Activity -tag=:ActivityTaskManager", description: "tag contains / not equal"),
        Example(query: "tag~:^(Okhttp|Retrofit)", description: "tag regex"),
        Example(query: "age:5m", description: "logged in the last 5 minutes"),
        Example(query: "(tag:Net | tag:Http) & level:ERROR", description: "operators and grouping"),
        Example(query: "level:ERROR tag:Net | tag:Http", description: "errors from either tag"),
    ]

    private let rows: [(String, String)] = [
        ("tag:foo", "Tag contains foo"),
        ("tag=:foo", "Tag is exactly foo"),
        ("tag~:fo+", "Tag matches a regular expression"),
        ("-tag:foo", "Negate any term with a leading -"),
        ("package: process:", "Package (process name before :, or the app that owns the uid) or full process name"),
        ("message: line:", "Message, or the whole line"),
        ("package:mine", "Packages listed in Settings"),
        ("level:WARN", "WARN and above (V, D, I, W, E, A also work)"),
        ("age:30s age:5m age:2h age:1d", "Recent entries only"),
        ("is:crash  is:stacktrace", "Crashes / entries containing stack traces"),
        ("is:anr  is:leak  is:jank", "ANRs / leaks / skipped frames and slow work"),
        ("is:error  is:firebase", "Exactly one level / Firebase SDK tags"),
        ("pid:123  tid:456", "Process or thread id"),
        ("name:\"My filter\"", "Names the filter"),
        ("foo bar  \"foo bar\"", "Free text anywhere in the line"),
        ("&  |  ( )", "AND, OR and grouping; & binds tighter than |, spaces loosest"),
        ("⌃Space  ⌥Esc", "Suggest keys and values; ↑↓ choose, Tab or Return accept"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Filter Syntax")
                .font(.headline)
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                ForEach(rows, id: \.0) { row in
                    GridRow {
                        Text(row.0).font(.system(.body, design: .monospaced))
                        Text(row.1).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Spaces separate terms with the lowest precedence: `foo bar tag:a | tag:b` means `\"foo bar\" & (tag:a | tag:b)`. Among them, terms with the same key are ORed and the rest ANDed: `tag:a tag:b level:W` means `(tag:a | tag:b) & level:W`. Quote values that contain spaces, & or |. Right-click a log line to show only or hide its tag, package or process; the new term applies to the whole query. Ignore Tag or Package Everywhere hides it in every session; manage the lists in Settings › Filtering.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding()
        .frame(width: 560)
    }
}
