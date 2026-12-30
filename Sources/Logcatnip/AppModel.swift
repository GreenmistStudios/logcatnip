import AppKit
import Foundation
import LogcatKit
import Observation

/// A device known to adb, with the properties read from it once it came online.
struct Device: Identifiable, Hashable {
    var descriptor: DeviceDescriptor
    var properties: DeviceProperties?
    /// True once getprop has been tried for this transport, whether or not it succeeded. Identity is unknown
    /// until then, so a reused serial cannot be mistaken for the device that had it before.
    var propertiesLoaded = false
    /// What this device is after `AppModel` resolved conflicts between transports; nil until `propertiesLoaded`.
    var identity: DeviceIdentity?

    var id: String { descriptor.serial }
    var serial: String { descriptor.serial }
    var isOnline: Bool { descriptor.isOnline }
    var transport: DeviceTransport { DeviceTransport(descriptor: descriptor, properties: properties) }

    /// The identity this transport reports on its own, before conflicts with other transports are resolved.
    var baseIdentity: DeviceIdentity? {
        propertiesLoaded ? DeviceIdentity(descriptor: descriptor, properties: properties) : nil
    }

    var rawState: TransportState {
        TransportState(serial: serial, transport: transport, identity: baseIdentity, isOnline: isOnline)
    }

    var resolvedState: TransportState {
        TransportState(serial: serial, transport: transport, identity: identity, isOnline: isOnline)
    }

    var displayName: String {
        if let avd = properties?.avdName, !avd.isEmpty {
            return avd.replacingOccurrences(of: "_", with: " ")
        }
        if let model = properties?.model {
            if let manufacturer = properties?.manufacturer, !model.lowercased().hasPrefix(manufacturer.lowercased()) {
                return "\(manufacturer.capitalized) \(model)"
            }
            return model
        }
        return descriptor.model ?? serial
    }

    var subtitle: String {
        var parts: [String] = []
        if let release = properties?.release, let api = properties?.apiLevel {
            parts.append("Android \(release), API \(api)")
        }
        if !isOnline {
            parts.append(descriptor.state.description)
        }
        parts.append(serial)
        return parts.joined(separator: " · ")
    }
}

/// One physical device, with every adb transport it is currently reachable through (USB, Wi-Fi, ...).
struct DeviceGroup: Identifiable {
    /// Preferred transport first: online, then USB before emulator before Wi-Fi.
    let transports: [Device]
    let identity: DeviceIdentity?

    var primary: Device { transports[0] }
    var id: String { identity?.description ?? "transport:" + primary.serial }
    var displayName: String { primary.displayName }
    var isOnline: Bool { transports.contains(where: \.isOnline) }

    var subtitle: String {
        var parts: [String] = []
        if let described = transports.first(where: { $0.properties?.release != nil && $0.properties?.apiLevel != nil }),
           let release = described.properties?.release, let api = described.properties?.apiLevel {
            parts.append("Android \(release), API \(api)")
        }
        let online = transports.filter(\.isOnline)
        if online.isEmpty {
            parts.append(primary.descriptor.state.description)
        }
        if online.count > 1 {
            parts.append(online.map { $0.transport.label }.joined(separator: " + "))
        } else {
            parts.append(primary.serial)
        }
        return parts.joined(separator: " · ")
    }
}

@MainActor
@Observable
final class AppModel {
    private(set) var adb: ADB?
    private(set) var adbError: String?
    private(set) var devices: [Device] = []
    private(set) var simctl: Simctl?
    /// Why simulators aren't listed (no Xcode, or simctl failing). Shown in Settings, not the sidebar, because
    /// Android-only users don't need Xcode.
    private(set) var simctlError: String?
    /// Booted simulators.
    private(set) var simulators: [SimulatorDevice] = []
    private(set) var sessions: [LogSession] = []
    var selectedSessionID: LogSession.ID?
    /// Tags and packages hidden in every session. Exposed with their order so exports can describe what was hidden.
    private(set) var ignoreList = Defaults.ignoreList
    let wireless: WirelessModel
    let sourceOpener = SourceOpener()

    @ObservationIgnored private var trackingTask: Task<Void, Never>?
    /// In-flight getprop requests by serial. The token lets a request that was overtaken (the transport went
    /// away and came back) be ignored when it finally completes.
    @ObservationIgnored private var propertyRequests: [String: UUID] = [:]
    @ObservationIgnored private var simulatorTask: Task<Void, Never>?
    @ObservationIgnored private var autoOpenedIdentities: Set<DeviceIdentity> = []
    @ObservationIgnored private var autoOpenedSimulators: Set<String> = []
    /// The longest the main actor was stuck since the last debug report; see `startDebugReporting`.
    @ObservationIgnored private var mainLagMax: Duration = .zero

    init(wireless: WirelessModel = WirelessModel()) {
        self.wireless = wireless
    }

    /// Devices grouped by identity, one entry per physical device.
    var deviceGroups: [DeviceGroup] {
        let byIdentity = Dictionary(devices.map { ($0.serial, $0) }, uniquingKeysWith: { first, _ in first })
        return DeviceMatching.groups(devices.map(\.resolvedState))
            .map { group in
                let members = group.compactMap { byIdentity[$0.serial] }
                return DeviceGroup(transports: members, identity: group[0].identity)
            }
            .filter { !$0.transports.isEmpty }
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    var selectedSession: LogSession? {
        sessions.first { $0.id == selectedSessionID }
    }

    func start() {
        guard trackingTask == nil else { return }
        connectADB()
        connectSimulators()
        wireless.runLaunchHooks(environment: ProcessInfo.processInfo.environment)
        if ProcessInfo.processInfo.environment["LOGCATNIP_DEBUG"] == "1" {
            startDebugReporting()
            startDebugSessionActions()
        }
        if let raw = ProcessInfo.processInfo.environment["LOGCATNIP_WRAP_TOGGLE"], let period = Double(raw) {
            startDebugWrapToggle(period: period)
        }
        if let raw = ProcessInfo.processInfo.environment["LOGCATNIP_VIEW_CYCLE"], let period = Double(raw) {
            startDebugViewCycle(period: period)
        }
        if ProcessInfo.processInfo.environment["LOGCATNIP_CARD_KEYS"] == "1" {
            startDebugCardKeys()
        }
        // Debug helper: open log files at launch, `LOGCATNIP_OPEN=/path/a.txt:/path/b.txt`.
        if let paths = ProcessInfo.processInfo.environment["LOGCATNIP_OPEN"] {
            for path in paths.split(separator: ":") {
                openFile(URL(fileURLWithPath: String(path)))
            }
        }
        // Debug helper: save the selected session once, `LOGCATNIP_SAVE=/path/out.logcat`, optionally with
        // LOGCATNIP_SAVE_FORMAT=logcat|long|threadtime|plainText, LOGCATNIP_SAVE_SCOPE=all|visible and
        // LOGCATNIP_SAVE_DELAY=<seconds before saving, default 5>. It waits for a file to finish loading first.
        if let path = ProcessInfo.processInfo.environment["LOGCATNIP_SAVE"] {
            runSaveHook(path: path, environment: ProcessInfo.processInfo.environment)
        }
    }

    private func runSaveHook(path: String, environment: [String: String]) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Double(environment["LOGCATNIP_SAVE_DELAY"] ?? "") ?? 5))
            // A live session may not exist yet, and a file may still be loading; wait for both (for up to a minute).
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(60)
            while let self, clock.now < deadline {
                let session = self.selectedSession ?? self.sessions.first
                if session != nil, session?.canSave == true { break }
                try? await Task.sleep(for: .milliseconds(200))
            }
            guard let self, let session = self.selectedSession ?? self.sessions.first else {
                FileHandle.standardError.write(Data("[logcatnip] save: no session\n".utf8))
                return
            }
            // Unlike the Save panel, this never writes the `saveFormat` default.
            let format = LogSaveFormat(rawValue: environment["LOGCATNIP_SAVE_FORMAT"] ?? "") ?? .logcat
            session.save(
                to: URL(fileURLWithPath: path), format: format, visibleOnly: environment["LOGCATNIP_SAVE_SCOPE"] == "visible"
            )
        }
    }

    /// Stops every adb child process. Called on quit, when tasks no longer get a chance to run.
    func shutdown() {
        trackingTask?.cancel()
        trackingTask = nil
        simulatorTask?.cancel()
        simulatorTask = nil
        wireless.stop()
        for session in sessions {
            session.stop()
        }
    }

    /// Prints session state to stderr every few seconds, for diagnosing the app from a terminal.
    private func startDebugReporting() {
        // `LOGCATNIP_COMPLETE='tag:Net'` also prints the suggestions for that query, with the cursor at its end.
        let completeQuery = ProcessInfo.processInfo.environment["LOGCATNIP_COMPLETE"]
        // A 50 ms timer on the main actor that notices when it fires late: that delay is how long the main thread
        // was busy, which is what "the UI stays responsive" means while a big file loads.
        Task { [weak self] in
            let clock = ContinuousClock()
            while let self {
                let start = clock.now
                try? await Task.sleep(for: .milliseconds(50))
                let lag = clock.now - start - .milliseconds(50)
                if lag > self.mainLagMax { self.mainLagMax = lag }
            }
        }
        Task { [weak self] in
            while let self {
                let ignored = "ignoredTags=\(self.ignoreList.tags) ignoredPackages=\(self.ignoreList.packages)"
                let devices = self.devices.map {
                    "\($0.serial)[\($0.descriptor.state.description),\($0.transport.rawValue),\($0.identity?.description ?? "?")]"
                }.joined(separator: ",")
                let simulators = self.simulators.map(\.name).joined(separator: ",")
                let header = "[logcatnip] devices=\(devices) groups=\(self.deviceGroups.count) simulators=\(simulators) "
                    + "sessions=\(self.sessions.count) \(ignored)\n"
                FileHandle.standardError.write(Data(header.utf8))
                let lagMilliseconds = Int(self.mainLagMax.components.seconds * 1000
                    + self.mainLagMax.components.attoseconds / 1_000_000_000_000_000)
                FileHandle.standardError.write(Data("[logcatnip] mainLagMax=\(lagMilliseconds)ms\n".utf8))
                self.mainLagMax = .zero
                FileHandle.standardError.write(Data("[logcatnip] \(self.wireless.debugSummary)\n".utf8))
                for session in self.sessions {
                    let stats = session.processNameStats
                    let markers = session.entries.filter { $0.kind == .marker }
                    let line = "[logcatnip]   \(session.title): status=\(session.status.label) format=\(session.streamsModernFormat ? "modern" : "legacy") paused=\(session.isPaused) "
                        + "ageRefresh=\(session.isRefreshingAge) "
                        + "follow=\(session.autoScroll) total=\(session.totalCount) visible=\(session.visibleCount) "
                        + "ignored=\(session.ignoredCount) showIgnored=\(session.showIgnored) rows=\(session.rows.count) processes=\(stats.running) pending=\(stats.pending) "
                        + "unresolved=\(stats.unresolvable) "
                        + "ps=\(session.processLookupCount) pm=\(session.packageLookupCount) "
                        + "packages=\(session.packageOwnerCount) processMarkers=\(session.processMarkerCount) "
                        + "jdwp=\(session.jdwpPidCount.map(String.init) ?? "-") "
                        + "filter=\"\(session.filterQuery)\" error=\(session.filterError?.message ?? "-") "
                        + "serial=\(session.serial ?? "-") identity=\(session.identity?.description ?? "-") "
                        + "markers=\(markers.count) lastMarker=\"\(markers.last?.message ?? "-")\" "
                        + "dups=\(Self.duplicateCount(in: session))\n"
                    FileHandle.standardError.write(Data(line.utf8))
                    FileHandle.standardError.write(Data("[logcatnip]     options: \(session.viewOptions.summary)\n".utf8))
                    FileHandle.standardError.write(Data("[logcatnip]     \(session.signalDebugSummary())\n".utf8))
                    if session.find.isVisible {
                        FileHandle.standardError.write(Data("[logcatnip]     \(session.find.debugSummary())\n".utf8))
                    }
                    if let table = session.tableDebug {
                        FileHandle.standardError.write(Data("[logcatnip]     table: \(table.debugSummary())\n".utf8))
                        FileHandle.standardError.write(Data("[logcatnip]     \(table.debugViewSummary())\n".utf8))
                    }
                }
                if let completeQuery {
                    for session in self.sessions {
                        let suggestions = session.completionSuggestions(query: completeQuery, cursor: completeQuery.count)
                        let line = "[logcatnip]   complete \"\(completeQuery)\" tags=\(session.distinctTagCount) -> "
                            + "\(Array(suggestions.prefix(15).map(\.insertion)))\n"
                        FileHandle.standardError.write(Data(line.utf8))
                    }
                }
                for session in self.sessions {
                    guard let times = Self.fileTimesLine(for: session) else { continue }
                    FileHandle.standardError.write(Data(times.utf8))
                }
                for session in self.sessions {
                    guard let load = Self.fileLoadLine(for: session) else { continue }
                    FileHandle.standardError.write(Data(load.utf8))
                }
                for session in self.sessions {
                    guard let save = Self.fileSaveLine(for: session) else { continue }
                    FileHandle.standardError.write(Data(save.utf8))
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// Debug helper: `LOGCATNIP_WRAP_TOGGLE=<seconds>` waits for the selected session to have rows, selects a
    /// row (`LOGCATNIP_WRAP_SELECT`: `middle`, the default, `end`, `none` or a row number), then toggles soft wrap four times,
    /// `<seconds>` apart, printing the table's state after each. `LOGCATNIP_SCROLL_BENCH=<pages>` adds a scroll
    /// timing for each mode, and `LOGCATNIP_WRAP_RESIZE=<points>` ends with a window resize,
    /// `LOGCATNIP_WINDOW_WIDTH=<points>` sets the window's width first, `LOGCATNIP_FIND_JUMP=1` jumps to the
    /// first find match,
    /// and `LOGCATNIP_WRAP_KEYS=1` sends the arrow keys, and sideways scroll gestures, to the table in each
    /// mode (`arrow-keys` and `message-scroll` lines that end in `pinned=ok` while the other columns stay
    /// put). `LOGCATNIP_LAYOUT_TOGGLE=1` toggles the table and card layouts instead of soft wrap and prints
    /// `layout-toggle:` lines.
    /// It bypasses `setSoftWrap` and the saved default, so it never changes what a new session starts with.
    private func startDebugWrapToggle(period: Double) {
        let environment = ProcessInfo.processInfo.environment
        let pages = environment["LOGCATNIP_SCROLL_BENCH"].flatMap(Int.init)
        Task { [weak self] in
            func say(_ text: String) {
                FileHandle.standardError.write(Data("[logcatnip] \(text)\n".utf8))
            }
            @MainActor func sayKeys(_ table: any LogTableDebugging) {
                say(table.debugPressArrowKeys())
                say(table.debugMessageScroll())
            }
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if let session = self.selectedSession, !session.rows.isEmpty, session.status != .loading, session.status != .starting {
                    break
                }
            }
            // `LOGCATNIP_WINDOW_WIDTH=<points>` sets the window's width first (the Message column needs room
            // beside the other columns to be pinned), and the helper puts it back when it is done.
            let window = NSApp.windows.first(where: \.isVisible)
            let originalWidth = window?.frame.width
            if let width = environment["LOGCATNIP_WINDOW_WIDTH"].flatMap(Double.init), let window {
                var frame = window.frame
                frame.size.width = width
                window.setFrame(frame, display: true)
            }
            try? await Task.sleep(for: .seconds(2))
            guard let self, let session = self.selectedSession, let table = session.tableDebug else { return }
            // `LOGCATNIP_FIND_JUMP=1` goes to the first find match, as Find Next does, and prints where the
            // message text ended up (with `LOGCATNIP_FIND` for the query).
            if environment["LOGCATNIP_FIND_JUMP"] == "1" {
                session.find.navigate(.next)
                try? await Task.sleep(for: .seconds(1))
                say("find-jump: \(session.find.debugSummary())")
                say("find-jump: \(table.debugSummary()) \(table.debugPinned())")
            }
            if let pages { say(table.debugScrollBenchmark(pages: pages)) }
            let pressKeys = environment["LOGCATNIP_WRAP_KEYS"] == "1"
            if pressKeys { sayKeys(table) }
            let last = session.rows.count - 1
            let select = environment["LOGCATNIP_WRAP_SELECT"] ?? "middle"
            switch select {
            case "none": break
            case "end": table.debugSelect(row: last, at: 1, following: true)
            default: table.debugSelect(row: Int(select) ?? last / 2, at: 0.8, following: false)
            }
            let toggleLayout = environment["LOGCATNIP_LAYOUT_TOGGLE"] == "1"
            for _ in 0..<4 {
                try? await Task.sleep(for: .seconds(period))
                if toggleLayout {
                    session.viewOptions.layout = session.viewOptions.layout == .cards ? .table : .cards
                } else {
                    session.softWrap.toggle()
                }
                try? await Task.sleep(for: .seconds(1))
                say("\(toggleLayout ? "layout-toggle" : "wrap-toggle"): \(table.debugSummary())")
                if toggleLayout { say(table.debugViewSummary()) }
                if pressKeys { sayKeys(table) }
                if let pages { say(table.debugScrollBenchmark(pages: pages)) }
            }
            // `LOGCATNIP_WRAP_RESIZE=<points>` then narrows the window by that much and widens it again, which
            // re-wraps the rows the way a drag of the window edge does.
            if let delta = environment["LOGCATNIP_WRAP_RESIZE"].flatMap(Double.init),
               let window = NSApp.windows.first(where: \.isVisible)
            {
                for change in [-delta, delta] {
                    var frame = window.frame
                    frame.size.width += change
                    window.setFrame(frame, display: true)
                    try? await Task.sleep(for: .seconds(1))
                    say("wrap-resize: \(table.debugSummary())")
                    if pressKeys { sayKeys(table) }
                }
            }
            if let window, let originalWidth, window.frame.width != originalWidth {
                var frame = window.frame
                frame.size.width = originalWidth
                window.setFrame(frame, display: true)
            }
        }
    }

    /// Debug helper: `LOGCATNIP_CARD_KEYS=1` waits for the selected session to have rows, then sends the arrow
    /// keys to the table from a multi-row entry and prints a `card-keys` line (`check=ok` when the selection
    /// moved as expected): in the session's layout, in the other one a second later, and in the first again.
    /// It sets the session's options directly, so it never changes the saved default.
    private func startDebugCardKeys() {
        Task { [weak self] in
            func say(_ text: String) {
                FileHandle.standardError.write(Data("[logcatnip] \(text)\n".utf8))
            }
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if let session = self.selectedSession, !session.rows.isEmpty, session.status != .loading, session.status != .starting {
                    break
                }
            }
            try? await Task.sleep(for: .seconds(2))
            guard let self, let session = self.selectedSession, let table = session.tableDebug else { return }
            say(table.debugPressCardKeys())
            for _ in 0..<2 {
                session.viewOptions.layout = session.viewOptions.layout == .cards ? .table : .cards
                try? await Task.sleep(for: .seconds(1))
                say(table.debugPressCardKeys())
            }
        }
    }

    /// Debug helper: `LOGCATNIP_VIEW_CYCLE=<seconds>` waits for the selected session to have rows, then steps
    /// through the view options, `<seconds>` apart, each step building on the last: Standard, Compact,
    /// Standard with the time only, epoch, since start, delta, date and time in UTC, PID only, the Process
    /// column, hide repeated, no tag colors, and Standard again (which must print `preset=standard`), then the
    /// card layout: cards, Compact in cards (`preset=compact`, still cards), cards with delta time and no PID,
    /// cards with the Process column, and back to the table (`preset=standard layout=table header=yes`). After
    /// each step it prints the table's `view:` line and what Copy would paste for the last three entries.
    /// It sets the session's options directly, so it never changes the saved default.
    private func startDebugViewCycle(period: Double) {
        Task { [weak self] in
            func say(_ text: String) {
                FileHandle.standardError.write(Data("[logcatnip] \(text)\n".utf8))
            }
            while true {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                if let session = self.selectedSession, !session.rows.isEmpty, session.status != .loading, session.status != .starting {
                    break
                }
            }
            try? await Task.sleep(for: .seconds(2))
            guard let self, let session = self.selectedSession, let table = session.tableDebug else { return }
            var options = session.viewOptions
            let steps: [(String, (inout LogViewOptions) -> Void)] = [
                ("standard", { $0 = .standard }),
                ("compact", { $0 = .compact }),
                ("standard+time", { $0 = .standard; $0.timestampStyle = .time }),
                ("epoch", { $0.timestampStyle = .epoch }),
                ("sinceStart", { $0.timestampStyle = .sinceStart }),
                ("delta", { $0.timestampStyle = .delta }),
                ("dateTime+utc", { $0.timestampStyle = .dateTime; $0.timeZone = .utc }),
                ("pid", { $0.pidStyle = .pid }),
                ("process", { $0.setVisible(.process, true) }),
                ("hideRepeated", { $0.hideRepeatedTags = true; $0.hideRepeatedPackages = true; $0.hideRepeatedProcesses = true }),
                ("noTagColors", { $0.colorTags = false }),
                ("standard again", { $0 = .standard }),
                ("cards", { $0.layout = .cards }),
                ("cards+compact", { $0.apply(.compact) }),
                ("cards+delta+noFooter", { $0.timestampStyle = .delta; $0.setVisible(.pid, false) }),
                ("cards+process", { $0.apply(.standard); $0.setVisible(.process, true) }),
                ("table", { $0 = .standard }),
            ]
            for (index, step) in steps.enumerated() {
                step.1(&options)
                session.viewOptions = options
                try? await Task.sleep(for: .seconds(period))
                say("view-cycle \(index + 1) \(step.0): \(table.debugViewSummary())")
                say("copy: \(table.debugCopyText(entries: 3))")
            }
        }
    }

    /// Debug helper: `LOGCATNIP_VIEW=standard|compact|cards|<json>` sets the view options of new sessions, next
    /// to `LOGCATNIP_FILTER` (`cards` is Standard in the card layout). It does not touch the saved default.
    private func applyDebugView(to session: LogSession) {
        guard let raw = ProcessInfo.processInfo.environment["LOGCATNIP_VIEW"] else { return }
        switch raw.lowercased() {
        case "standard": session.viewOptions = .standard
        case "compact": session.viewOptions = .compact
        case "cards":
            session.viewOptions = .standard
            session.viewOptions.layout = .cards
        default: if let options = LogViewOptions(json: raw) { session.viewOptions = options }
        }
    }

    /// Debug helpers, with `LOGCATNIP_DEBUG=1`: `LOGCATNIP_RESTART_AFTER=<seconds>` restarts every device session once
    /// and `LOGCATNIP_CLOSE_AFTER=<seconds>` closes every session, both counted from launch, so Restart Logcat and
    /// Close Session can be checked from a terminal.
    private func startDebugSessionActions() {
        let environment = ProcessInfo.processInfo.environment
        func say(_ text: String) {
            FileHandle.standardError.write(Data("[logcatnip] \(text)\n".utf8))
        }
        if let delay = environment["LOGCATNIP_RESTART_AFTER"].flatMap(Double.init) {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                for session in self.sessions where session.serial != nil {
                    say("debug restart: \(session.title)")
                    session.restart()
                }
            }
        }
        if let delay = environment["LOGCATNIP_CLOSE_AFTER"].flatMap(Double.init) {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard let self else { return }
                for session in self.sessions {
                    say("debug close: \(session.title)")
                    self.close(session)
                }
            }
        }
    }

    /// Compare the first and last log times in the table and a `logcat -v long` save to check
    /// the imported year and millisecond precision from a terminal.
    private static func fileTimesLine(for session: LogSession) -> String? {
        guard case .file = session.source,
              let first = session.entries.first(where: { $0.kind == .log }),
              let last = session.entries.last(where: { $0.kind == .log })
        else { return nil }
        return "[logcatnip]   \(session.title) times: "
            + "first=\"\(LogcatTime.format(first.timestamp))\" long=\(LogcatTime.formatEpoch(first.timestamp)) "
            + "last=\"\(LogcatTime.format(last.timestamp))\" long=\(LogcatTime.formatEpoch(last.timestamp))\n"
    }

    /// How a file session's load is going and what it found: the format, progress, the device and the process name
    /// of its first entry, to check an import from a terminal.
    private static func fileLoadLine(for session: LogSession) -> String? {
        guard case .file = session.source, let loader = session.fileLoader else { return nil }
        let percent = Int((loader.progress?.fraction ?? 0) * 100)
        let loadText: String
        switch loader.state {
        case .running: loadText = loader.progress?.phase == .extracting ? "extracting" : "running \(percent)%"
        case .finished: loadText = "done " + String(format: "%.1fs", loader.elapsed ?? 0)
        case .cancelled: loadText = "stopped \(percent)%"
        case let .failed(message): loadText = "failed \(message)"
        }
        let firstProcess = session.entries.first { $0.kind == .log }.flatMap { session.processName(for: $0) }
        return "[logcatnip]   \(session.title) file: format=\(loader.format?.rawValue ?? "?") "
            + "section=\(session.fileSection.rawValue) load=\(loadText) "
            + "delivered=\(loader.delivered[session.fileSection] ?? 0) firstProcess=\(firstProcess ?? "-") "
            + "info=\"\(session.fileInfo?.summary ?? "-")\"\n"
    }

    /// How a session's latest save is going, to check a save from a terminal: the format and scope, the progress or
    /// outcome, and what was written.
    private static func fileSaveLine(for session: LogSession) -> String? {
        guard let saver = session.fileSaver else { return nil }
        let stateText: String
        switch saver.state {
        case .running: stateText = "running \(Int(saver.fraction * 100))%"
        case .finished: stateText = "done " + String(format: "%.1fs", saver.elapsed ?? 0)
        case .cancelled: stateText = "cancelled"
        case let .failed(message): stateText = "failed \(message)"
        }
        return "[logcatnip]   \(session.title) save: format=\(saver.format.rawValue) "
            + "scope=\(saver.visibleOnly ? "visible" : "all") state=\(stateText) "
            + "entries=\(saver.result?.entries ?? 0) bytes=\(saver.result?.bytes ?? 0) "
            + "progressUI=\(saver.showsProgress ? "yes" : "no") path=\(saver.url.path)\n"
    }

    private struct EntryKey: Hashable {
        let timestamp: Double
        let pid: Int32
        let tid: Int32
        let tag: String
        let message: String
    }

    /// Visible log entries (last 20,000 rows) that repeat an earlier one: what a reattach must not produce.
    private static func duplicateCount(in session: LogSession) -> Int {
        var seenIDs = Set<Int>()
        var seen = Set<EntryKey>()
        var duplicates = 0
        for row in session.rows.suffix(20_000) {
            guard seenIDs.insert(row.entryID).inserted, let entry = session.entry(for: row), entry.kind == .log else { continue }
            let key = EntryKey(timestamp: entry.timestamp, pid: entry.pid, tid: entry.tid, tag: entry.tag, message: entry.message)
            if !seen.insert(key).inserted { duplicates += 1 }
        }
        return duplicates
    }

    /// (Re)locates adb using the current settings and restarts device tracking.
    func connectADB() {
        trackingTask?.cancel()
        let override = UserDefaults.standard.string(forKey: SettingsKey.adbPath)
        guard let adb = ADB.locate(overridePath: override) else {
            self.adb = nil
            wireless.stop()
            adbError = "adb not found. Install the Android SDK platform-tools or set the adb path in Settings."
            return
        }
        self.adb = adb
        adbError = nil
        wireless.start(adb: adb, app: self)
        trackingTask = Task { [weak self] in
            for await event in adb.trackDevices() {
                guard let self else { return }
                switch event {
                case let .devices(descriptors):
                    self.adbError = nil
                    self.updateDevices(descriptors)
                case let .failed(message):
                    self.adbError = message.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }

    /// Locates simctl and follows booted simulators, or stops when the setting is off.
    func connectSimulators() {
        simulatorTask?.cancel()
        simulatorTask = nil
        guard UserDefaults.standard.bool(forKey: SettingsKey.showSimulators) else {
            simctl = nil
            simctlError = nil
            updateSimulators([])
            return
        }
        simulatorTask = Task { [weak self] in
            let located = await Simctl.locate()
            guard let self, !Task.isCancelled else { return }
            switch located {
            case let .unavailable(message):
                self.simctl = nil
                self.simctlError = message
                self.updateSimulators([])
            case let .found(simctl):
                self.simctl = simctl
                self.simctlError = nil
                for await event in simctl.trackBootedDevices() {
                    guard !Task.isCancelled else { return }
                    switch event {
                    case let .devices(booted):
                        self.simctlError = nil
                        self.updateSimulators(booted)
                    case let .failed(message):
                        self.simctlError = message.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
            }
        }
    }

    func simulator(udid: String) -> SimulatorDevice? {
        simulators.first { $0.udid == udid }
    }

    func updateSimulators(_ booted: [SimulatorDevice]) {
        let before = Set(simulators.map(\.udid))
        simulators = booted
        let after = Set(booted.map(\.udid))
        for udid in before.subtracting(after) {
            for session in sessions where session.udid == udid {
                session.deviceWentOffline()
            }
        }
        for udid in after.subtracting(before) {
            for session in sessions where session.udid == udid {
                session.simulatorBooted()
            }
        }
        refreshTitles()
        for udid in after.subtracting(before) {
            autoOpenIfNeeded(simulator: udid)
        }
    }

    func device(serial: String) -> Device? {
        devices.first { $0.serial == serial }
    }

    func updateDevices(_ descriptors: [DeviceDescriptor]) {
        let previous = Dictionary(uniqueKeysWithValues: devices.map { ($0.serial, $0) })
        devices = descriptors.map { descriptor in
            var device = Device(descriptor: descriptor)
            if let old = previous[descriptor.serial] {
                device.properties = old.properties
                device.propertiesLoaded = old.propertiesLoaded
                // A serial can be reused by another device (emulator-5554 running a different AVD), so read
                // the properties again whenever a transport comes online instead of trusting the old ones.
                if descriptor.isOnline, !old.isOnline { device.propertiesLoaded = false }
            }
            if !descriptor.isOnline { propertyRequests[descriptor.serial] = nil }
            return device
        }.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        for serial in propertyRequests.keys where !descriptors.contains(where: { $0.serial == serial }) {
            propertyRequests[serial] = nil
        }

        resolveIdentities()
        for device in devices where device.isOnline && (!device.propertiesLoaded || device.properties == nil) {
            loadProperties(serial: device.serial)
        }
        reconcileSessions()
    }

    private func loadProperties(serial: String) {
        guard let adb, propertyRequests[serial] == nil else { return }
        let token = UUID()
        propertyRequests[serial] = token
        Task { [weak self] in
            let properties = try? await adb.properties(serial: serial)
            guard let self, self.propertyRequests[serial] == token else { return }
            self.propertyRequests[serial] = nil
            if let index = self.devices.firstIndex(where: { $0.serial == serial }) {
                if let properties {
                    self.devices[index].properties = properties
                } else if !self.devices[index].propertiesLoaded {
                    // The old properties may belong to whatever used this serial before; don't derive an
                    // identity from them.
                    self.devices[index].properties = nil
                }
                self.devices[index].propertiesLoaded = true
            }
            self.resolveIdentities()
            self.reconcileSessions()
            self.autoOpenIfNeeded(serial: serial)
        }
    }

    /// Gives every transport its identity, keeping two transports that would claim the same one apart.
    private func resolveIdentities() {
        let resolved = DeviceMatching.resolveConflicts(devices.map(\.rawState))
        for (index, state) in resolved.enumerated() where devices[index].identity != state.identity {
            devices[index].identity = state.identity
        }
    }

    /// Brings every device session in line with the transports adb reports. Called whenever the transports or
    /// their identities change, so it must be idempotent. This is where a session follows its device to a new
    /// serial: a Wi-Fi port, an emulator port, or USB versus Wi-Fi.
    private func reconcileSessions() {
        let states = devices.map(\.resolvedState)
        for session in sessions {
            guard let serial = session.serial, var identity = session.identity, session.status != .stopped else { continue }
            // A session opened before getprop answered only knows its transport serial.
            if identity.kind == .transport, identity.value == serial,
               let known = device(serial: serial)?.identity, known.isStable {
                session.adopt(identity: known)
                identity = known
            }
            guard let target = DeviceMatching.preferredTransport(for: identity, current: serial, in: states) else {
                // Still online with an unknown identity means getprop has not answered yet: wait for it.
                if device(serial: serial)?.isOnline != true { session.deviceWentOffline() }
                continue
            }
            if session.status == .disconnected || target.serial != serial {
                session.reattach(serial: target.serial, transport: target.transport)
            }
        }
        refreshTitles()
    }

    /// Opens a session for the first device that shows up, so a fresh window starts showing logs. Each device
    /// is opened automatically once, so closing its session doesn't bring it back.
    private func autoOpenIfNeeded(serial: String) {
        guard autoOpenEnabled,
              let device = device(serial: serial), device.isOnline, let identity = device.identity,
              !autoOpenedIdentities.contains(identity),
              !sessions.contains(where: { $0.identity == identity })
        else { return }
        autoOpenedIdentities.insert(identity)
        if sessions.isEmpty {
            openSession(serial: serial)
        }
    }

    // MARK: Ignore lists

    func ignoreTag(_ tag: String) { updateIgnoreList(ignoreList.addingTag(tag)) }
    func ignorePackage(_ package: String) { updateIgnoreList(ignoreList.addingPackage(package)) }
    func unignoreTag(_ tag: String) { updateIgnoreList(ignoreList.removingTag(tag)) }
    func unignorePackage(_ package: String) { updateIgnoreList(ignoreList.removingPackage(package)) }

    func setIgnoredTags(_ tags: [String]) {
        updateIgnoreList(IgnoreList(tags: tags, packages: ignoreList.packages))
    }

    func setIgnoredPackages(_ packages: [String]) {
        updateIgnoreList(IgnoreList(tags: ignoreList.tags, packages: packages))
    }

    /// Saves the lists and refilters every open session, like Android Studio reloading all Logcat tabs.
    private func updateIgnoreList(_ list: IgnoreList) {
        guard list != ignoreList else { return }
        ignoreList = list
        let defaults = UserDefaults.standard
        for (key, values) in [(SettingsKey.ignoredTags, list.tags), (SettingsKey.ignoredPackages, list.packages)] {
            if values.isEmpty {
                defaults.removeObject(forKey: key)
            } else {
                defaults.set(values, forKey: key)
            }
        }
        for session in sessions {
            session.ignoreListDidChange()
        }
    }

    /// The simulator counterpart of `autoOpenIfNeeded(serial:)`. A UDID is stable, so it is the identity.
    private func autoOpenIfNeeded(simulator udid: String) {
        guard autoOpenEnabled,
              !autoOpenedSimulators.contains(udid),
              !sessions.contains(where: { $0.udid == udid })
        else { return }
        autoOpenedSimulators.insert(udid)
        if sessions.isEmpty {
            openSession(simulator: udid)
        }
    }

    private var autoOpenEnabled: Bool {
        UserDefaults.standard.bool(forKey: SettingsKey.autoOpenSessions)
    }

    // MARK: Sessions

    @discardableResult
    func openSession(serial: String) -> LogSession? {
        guard let adb else { return nil }
        let identity = device(serial: serial)?.identity ?? DeviceIdentity(kind: .transport, value: serial)
        var chosen = serial
        if identity.isStable,
           let preferred = DeviceMatching.preferredTransport(for: identity, current: serial, in: devices.map(\.resolvedState)) {
            chosen = preferred.serial
        }
        autoOpenedIdentities.insert(identity)
        return openStreamingSession(LogSession(source: .device(serial: chosen, identity: identity), adb: adb, model: self))
    }

    @discardableResult
    func openSession(simulator udid: String) -> LogSession? {
        guard let simctl else { return nil }
        autoOpenedSimulators.insert(udid)
        return openStreamingSession(LogSession(source: .simulator(udid: udid), simctl: simctl, model: self))
    }

    private func openStreamingSession(_ session: LogSession) -> LogSession {
        sessions.append(session)
        selectedSessionID = session.id
        refreshTitles()
        // The environment variable still wins, so scripted runs and tests do not depend on the saved default.
        let initialFilter = ProcessInfo.processInfo.environment["LOGCATNIP_FILTER"] ?? Defaults.newSessionFilter
        if !initialFilter.isEmpty {
            session.filterQuery = initialFilter
            session.applyFilterNow()
        }
        applyDebugView(to: session)
        applyDebugFind(to: session)
        session.start()
        return session
    }

    /// Debug helper: `LOGCATNIP_FIND='text'` opens the find bar with that query in new sessions.
    private func applyDebugFind(to session: LogSession) {
        guard let query = ProcessInfo.processInfo.environment["LOGCATNIP_FIND"] else { return }
        session.find.query = query
        session.find.isVisible = true
        session.find.applyNow()
    }

    /// Selects an existing session for the device, or opens one. A session counts if it follows the same
    /// device, even when it currently streams over another transport.
    func showDevice(serial: String) {
        let identity = device(serial: serial)?.identity
        if let existing = sessions.first(where: { $0.serial == serial || (identity != nil && $0.identity == identity) }) {
            selectedSessionID = existing.id
        } else {
            openSession(serial: serial)
        }
    }

    /// Selects an existing session for the simulator, or opens one.
    func showSimulator(udid: String) {
        if let existing = sessions.first(where: { $0.udid == udid }) {
            selectedSessionID = existing.id
        } else {
            openSession(simulator: udid)
        }
    }

    func openFile(_ url: URL) {
        let session = addFileSession(url: url, section: .main)
        selectedSessionID = session.id
        FileLoader(url: url, primary: session, model: self).start()
    }

    /// A session for a file. Bug reports add one per extra buffer while they load.
    @discardableResult
    func addFileSession(url: URL, section: LogFileSection) -> LogSession {
        let session = LogSession(source: .file(url), adb: adb, model: self)
        session.fileSection = section
        sessions.append(session)
        refreshTitles()
        if let initialFilter = ProcessInfo.processInfo.environment["LOGCATNIP_FILTER"] {
            session.filterQuery = initialFilter
            session.applyFilterNow()
        }
        applyDebugView(to: session)
        applyDebugFind(to: session)
        return session
    }

    var hasActiveRecording: Bool { sessions.contains { $0.capture.isRecording } }

    /// Cancels every active recording, for app quit: the recordings stop and Show Taps is restored.
    /// The task ends when each cancel finishes, so quitting can wait for it.
    func cancelActiveRecordings() -> Task<Void, Never> {
        let controllers = sessions.map(\.capture)
        return Task {
            for controller in controllers { await controller.cancelRecording() }
        }
    }

    func close(_ session: LogSession) {
        session.close()
        session.capture.discard()
        guard let index = sessions.firstIndex(where: { $0.id == session.id }) else { return }
        sessions.remove(at: index)
        if selectedSessionID == session.id {
            selectedSessionID = sessions.isEmpty ? nil : sessions[min(index, sessions.count - 1)].id
        }
        refreshTitles()
    }

    private func refreshTitles() {
        for session in sessions {
            session.refreshBaseTitle()
        }
        for session in sessions {
            session.title = uniqueTitle(session.baseTitle, for: session)
        }
    }

    /// A title for a new session that is unique among open sessions.
    func uniqueTitle(_ base: String, for session: LogSession) -> String {
        let same = sessions.filter { $0.baseTitle == base }
        guard same.count > 1, let position = same.firstIndex(where: { $0.id == session.id }) else { return base }
        return position == 0 ? base : "\(base) #\(position + 1)"
    }
}
