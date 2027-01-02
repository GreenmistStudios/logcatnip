import AppKit
import Foundation
import LogcatKit
import Observation

/// One log view: a live logcat stream from a device, a simulator's `log stream`, or an imported file. Owns
/// the entry buffer, the filter, and the filtered rows the table shows.
@MainActor
@Observable
final class LogSession: Identifiable {
    enum Source: Equatable {
        /// `serial` is the adb transport now in use; it changes when the device reconnects on a new port or
        /// switches between USB and Wi-Fi. `identity` stays with the session.
        case device(serial: String, identity: DeviceIdentity)
        case simulator(udid: String)
        case file(URL)
    }

    enum Status: Equatable {
        case starting
        case streaming
        case disconnected
        case stopped
        case loading
        case loaded
        case failed(String)

        var label: String {
            switch self {
            case .starting: "Connecting…"
            case .streaming: "Live"
            case .disconnected: "Disconnected"
            case .stopped: "Stopped"
            case .loading: "Loading…"
            case .loaded: "File"
            case let .failed(message): "Error: \(message)"
            }
        }
    }

    /// One table row: a line of an entry's message. Multi-line messages (stack traces) take several rows,
    /// which keeps row heights fixed and scrolling fast. The span is computed once, when the row is built,
    /// so drawing and sizing a row never has to split or measure the message again.
    struct Row: Equatable {
        let entryID: Int
        let line: Int32
        let span: MessageLine
        let isMarker: Bool

        /// The row's line of `message`.
        func text(in message: String) -> String {
            span.text(in: message)
        }
    }

    enum RowsChange {
        case appended(Range<Int>)
        /// Rows were replaced. `removedFront` rows were dropped from the top (buffer trimming), so a
        /// scrolled-back view can keep its place.
        case reloaded(removedFront: Int)
        /// Rows are unchanged but cell contents may differ (process names resolved).
        case refreshVisible
    }

    let id = UUID()
    private(set) var source: Source
    /// Find-in-results for this session's rows.
    let find = FindController()
    /// Screenshots and screen recordings of the session's device.
    let capture = ScreenCaptureController()
    /// Which buffer of a file this session shows; bug reports open one session per buffer.
    var fileSection: LogFileSection = .main
    private(set) var fileInfo: LogFileInfo?
    /// Observed, so the status bar follows a load's progress.
    private(set) var fileLoader: FileLoader?
    /// The latest save, observed for the status bar.
    private(set) var fileSaver: FileSaver?
    private(set) var baseTitle = ""
    var title = ""
    private(set) var status: Status = .starting
    var isPaused = false {
        didSet { if oldValue && !isPaused { flushRows() } }
    }
    var autoScroll = true
    /// Wrap long lines inside the Message column instead of scrolling them sideways. Per session; a new
    /// session starts with the last value chosen. Set it through `setSoftWrap` to remember the choice.
    var softWrap = UserDefaults.standard.bool(forKey: SettingsKey.wrapLines)
    /// How this session's table looks: columns, timestamp style and so on. Per session; a new session starts
    /// with the default saved in Settings. A choice here changes nothing else.
    var viewOptions = Defaults.viewOptions
    /// Presents the Modify View sheet. Menus set it, so the sheet lives in the session's own view.
    var isModifyingView = false
    var filterQuery = "" {
        didSet { if filterQuery != oldValue { scheduleFilterUpdate() } }
    }
    var caseSensitive = false {
        didSet { if caseSensitive != oldValue { applyFilterNow() } }
    }
    private(set) var filter = LogFilter.everything
    private(set) var filterError: FilterError?
    private(set) var totalCount = 0
    private(set) var visibleCount = 0
    /// Entries that match the query but are hidden by the ignore lists, so it is how many rows `showIgnored`
    /// would add.
    private(set) var ignoredCount = 0
    /// Shows entries on the ignore lists in this session only. Temporary: new sessions start hiding them.
    var showIgnored = false {
        didSet { if showIgnored != oldValue { refilter() } }
    }
    /// Incremented to ask the filter field to take focus.
    var focusFilterRequest = 0
    /// Counts and groups of `signals`, reassigned only when the index changes so views aren't invalidated
    /// on every flush.
    private(set) var signalSummary = SignalSummary()
    /// Whether Next Crash / Next Error have somewhere to go. Assigned only when they flip, so the menu
    /// isn't rebuilt on every flush.
    private(set) var hasCrashTargets = false
    private(set) var hasErrorTargets = false
    /// Bumped when which occurrences the filter shows may have changed: a refilter, trim or clear, a signal
    /// change, or a flush that showed an anchor row. The popover reads it instead of `visibleCount`, which
    /// changes on every flush and misses refilters that keep the count.
    private(set) var visibilityGeneration = 0

    @ObservationIgnored private(set) var entries: [LogEntry] = []
    @ObservationIgnored private(set) var rows: [Row] = []
    /// The device a `.logcat` was saved with, or the live device as last seen in adb (kept current by
    /// `refreshBaseTitle()`), so saving after the device is gone still names it.
    @ObservationIgnored private(set) var fileDevice: LogcatFileDevice?
    private struct DeviceKey: Equatable {
        let serial: String
        let isOnline: Bool
        let properties: DeviceProperties
    }
    @ObservationIgnored private var rememberedDeviceKey: DeviceKey?
    /// Crashes, ANRs, leaks and warnings in `entries`. Keyed by entry, so refilters leave it alone.
    @ObservationIgnored private(set) var signals = SignalIndex()
    /// Rows of the visible error and assert entries, for scroller ticks and Next Error.
    @ObservationIgnored private(set) var errorRows = IncrementalRowIndex.errors
    /// Every entry that matched an anchor rule of a crash, native crash or ANR (all of a burst's reports, not
    /// just the first), so the table tints them with a set lookup. Kept from the index's changes.
    @ObservationIgnored private(set) var fatalAnchorIDs: Set<Int> = []
    /// The same for leaks, out of memory and jank.
    @ObservationIgnored private(set) var warningAnchorIDs: Set<Int> = []
    /// Rows of the visible entries in `fatalAnchorIDs` and `warningAnchorIDs`, for the scroller ticks and as
    /// the source of Next Crash. A burst can have several; ``visibleSignalRows(kinds:)`` keeps one per
    /// occurrence.
    @ObservationIgnored private(set) var fatalAnchorRows = IncrementalRowIndex()
    @ObservationIgnored private(set) var warningAnchorRows = IncrementalRowIndex()
    @ObservationIgnored var onRowsChanged: ((RowsChange) -> Void)?
    /// Display cells of the widest line among the rows, so the table can size its Message column before a
    /// line is ever drawn. Trimming leaves it alone: a column that is a little too wide beats one that jumps.
    @ObservationIgnored private(set) var widestLineCells = 0
    /// The table showing this session, for the debug summary.
    @ObservationIgnored weak var tableDebug: (any LogTableDebugging)?
    /// Timestamp of the first log entry received since the session opened or was last cleared: "since start"
    /// times count from it. For a live session it is the oldest line logcat replayed; for a file, its first.
    @ObservationIgnored private(set) var startTimestamp: Double?
    /// How many times buffer trimming dropped rows, for the debug summary.
    @ObservationIgnored private(set) var trimCount = 0

    @ObservationIgnored private let adb: ADB?
    @ObservationIgnored private let simctl: Simctl?
    @ObservationIgnored private weak var model: AppModel?
    @ObservationIgnored private var firstID = 0
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var lastFilteredID = -1
    /// Ids of the entries counted in `ignoredCount`, ascending like `rows`, so trimming the buffer can drop the
    /// ones that went away.
    @ObservationIgnored private var ignoredIDs: [Int] = []
    @ObservationIgnored private var filterGeneration = 0
    /// Bumped whenever `rows` changes, for caches of row indexes.
    @ObservationIgnored private var rowsGeneration = 0
    @ObservationIgnored private var signalDebugCheck: (key: [Int], verdict: String)?
    /// The `signals.generation` that `signalSummary` was built from, so flushes without signal changes
    /// don't rebuild and compare it.
    @ObservationIgnored private var signalSummaryGeneration = -1
    @ObservationIgnored private var refilterInFlight = false
    /// The latest refilter, so benchmarks can wait for it.
    @ObservationIgnored private(set) var refilterTask: Task<Void, Never>?
    @ObservationIgnored private var flushScheduled = false
    @ObservationIgnored private var filterDebounce: Task<Void, Never>?
    @ObservationIgnored private var ageRefresh: Task<PeriodicRefresh.Ending, Never>?

    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var streamToken: UUID?
    @ObservationIgnored private var lastTimestamp: Double?
    @ObservationIgnored private var resumeAfter: Double?
    /// Set when logcat itself reported that it has no `-v epoch` / `-v uid`; a transient failure never sets it.
    @ObservationIgnored private var legacyFormatDetected = false
    /// Whether the current stream passes `-v epoch -v uid`; read by the debug report.
    @ObservationIgnored private(set) var streamsModernFormat = true
    @ObservationIgnored private var restartAttempts = 0

    @ObservationIgnored private var processRefreshInFlight = false
    @ObservationIgnored private var processRefreshQueued = false
    @ObservationIgnored private var processRefreshForced = false
    @ObservationIgnored private var lastProcessRefresh = Date.distantPast
    @ObservationIgnored private var processResolver = ProcessNameResolver()
    @ObservationIgnored private var tagInterner = StringInterner()
    /// How many `ps` lookups this session ran. For debug output.
    @ObservationIgnored private(set) var processLookupCount = 0

    @ObservationIgnored private var packageTracker = PackageUIDTracker()
    @ObservationIgnored private var packageRefreshInFlight = false
    @ObservationIgnored private var packageRefreshQueued = false
    @ObservationIgnored private var packageRefreshForced = false
    @ObservationIgnored private var packageRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastPackageRefresh = Date.distantPast
    /// How many `pm list packages` reads this session ran. For debug output.
    @ObservationIgnored private(set) var packageLookupCount = 0

    @ObservationIgnored private var markerTracker = ProcessMarkerTracker()
    /// How many process markers this session inserted. For debug output.
    @ObservationIgnored private(set) var processMarkerCount = 0
    private static let debugMarkers = ProcessInfo.processInfo.environment["LOGCATNIP_DEBUG"] == "1"

    /// How long a new pid waits for ActivityManager's `Start proc` line before `ps` is asked about it, so
    /// processes announced in the stream never cost a `ps`.
    private static let processStartGrace = 0.3
    /// `dumpsys package` results by package (a nil version when the device doesn't have it), so repeated copies
    /// don't wait on adb. They expire after `appVersionLifetime` and on clear, since the app may be reinstalled.
    @ObservationIgnored private var appVersions: [String: (version: AppVersion?, fetched: ContinuousClock.Instant)] = [:]
    private static let appVersionLifetime: Duration = .seconds(30)

    @ObservationIgnored private var jdwpTask: Task<Void, Never>?
    @ObservationIgnored private var jdwpPids = JDWPProcessSet()
    /// How many debuggable processes `adb track-jdwp` listed last; nil when it is not running. For debug output.
    @ObservationIgnored private(set) var jdwpPidCount: Int?

    /// How long a jdwp report waits: an end for ActivityManager's line, which says why and arrives through
    /// logcat, and a start for the app to rename itself before `ps` looks.
    private static let jdwpGrace = 1.0
    /// `track-jdwp` runs that delivered no list before it is given up on until the next `start()`.
    private static let jdwpMaxIdleRuns = 3

    init(source: Source, adb: ADB? = nil, simctl: Simctl? = nil, model: AppModel) {
        self.source = source
        self.adb = adb
        self.simctl = simctl
        self.model = model
        find.session = self
        capture.session = self
    }

    /// The online device to take screenshots and recordings from.
    var captureTarget: ScreenCaptureController.Target? {
        guard let serial, let adb, let device = model?.device(serial: serial), device.isOnline else { return nil }
        return .init(adb: adb, serial: serial, isEmulator: device.descriptor.isEmulator, deviceName: device.displayName)
    }

    /// The adb serial of an Android device session.
    var serial: String? {
        if case let .device(serial, _) = source { serial } else { nil }
    }

    var identity: DeviceIdentity? {
        if case let .device(_, identity) = source { identity } else { nil }
    }

    /// The UDID of a simulator session.
    var udid: String? {
        if case let .simulator(udid) = source { udid } else { nil }
    }

    /// Whether logs stream from a device or simulator, as opposed to a file.
    var isStreamSource: Bool { serial != nil || udid != nil }

    /// The command that produces the logs, for menus and markers.
    var streamName: String { udid != nil ? "log stream" : "logcat" }

    private var isSourceOnline: Bool {
        switch source {
        case let .device(serial, _): model?.device(serial: serial)?.isOnline ?? false
        case let .simulator(udid): model?.simulator(udid: udid) != nil
        case .file: false
        }
    }

    var isLive: Bool { status == .streaming || status == .starting }

    func refreshBaseTitle() {
        switch source {
        case let .device(serial, _):
            // A device that went away keeps its name while the session waits for it to come back.
            if let device = model?.device(serial: serial) {
                baseTitle = device.displayName
                rememberDevice()
            } else if baseTitle.isEmpty {
                baseTitle = serial
            }
        case let .simulator(udid):
            if let simulator = model?.simulator(udid: udid) {
                baseTitle = simulator.name
            } else if baseTitle.isEmpty {
                // Keep the name once the simulator shuts down.
                baseTitle = udid
            }
        case let .file(url):
            baseTitle = fileSection.title.map { "\(url.lastPathComponent) · \($0)" } ?? url.lastPathComponent
        }
    }

    // MARK: Lookup

    func entry(for row: Row) -> LogEntry? {
        entry(id: row.entryID)
    }

    func entry(id: Int) -> LogEntry? {
        let index = id - firstID
        guard index >= 0, index < entries.count else { return nil }
        return entries[index]
    }

    /// Turns soft wrap on or off for this session and remembers the choice for sessions opened later.
    func setSoftWrap(_ on: Bool) {
        softWrap = on
        UserDefaults.standard.set(on, forKey: SettingsKey.wrapLines)
    }

    /// Open in Editor, shared by every session.
    var sourceOpener: SourceOpener? { model?.sourceOpener }

    /// Id of the oldest entry still in the buffer. Entries are indexed by `id - firstEntryID`.
    var firstEntryID: Int { firstID }

    /// Index of `row` in `rows`, or nil when it is gone (trimmed, or filtered out).
    func rowIndex(of row: Row) -> Int? {
        let index = Self.firstIndex(in: rows, atOrAfter: row.entryID, by: \.entryID) + Int(row.line)
        guard index < rows.count, rows[index] == row else { return nil }
        return index
    }

    /// Index of the first row of entry `entryID`, or nil when the entry has no rows.
    func firstRowIndex(ofEntry entryID: Int) -> Int? {
        let index = Self.firstIndex(in: rows, atOrAfter: entryID, by: \.entryID)
        guard index < rows.count, rows[index].entryID == entryID else { return nil }
        return index
    }

    /// Names are stamped on entries at ingestion or when a `ps` snapshot resolves them. There is no
    /// pid-map fallback: a reused pid would rename the unresolved entries of the process that died.
    func processName(for entry: LogEntry) -> String? {
        entry.processName
    }

    /// How many pids the resolver knows, is waiting on, or gave up on. For debug output.
    var processNameStats: ProcessNameResolver.Stats { processResolver.stats }

    /// The entry of the visible row above `index`: what "hide repeated" and delta time compare with. It is
    /// the row, not the previous entry in the buffer, so filtering and trimming cannot leave a stale answer.
    func previousEntry(beforeRow index: Int) -> LogEntry? {
        guard index > 0, index <= rows.count else { return nil }
        return entry(for: rows[index - 1])
    }

    /// The package for an entry: its process name's, else the packages that own its uid.
    func resolvedPackage(for entry: LogEntry) -> ResolvedPackage? {
        packageTracker.map.resolvedPackage(for: entry)
    }

    /// The owners of the entry's uid, without building a `ResolvedPackage`, for the table's per-row path.
    func packageOwner(for entry: LogEntry) -> PackageUIDMap.Owner? {
        packageTracker.map.owner(for: entry)
    }

    /// How many app ids have a known owner. For debug output.
    var packageOwnerCount: Int { packageTracker.map.count }

    // MARK: Streaming

    func start() {
        let stream: AsyncStream<LogStreamEvent>
        switch source {
        case let .device(serial, _):
            guard let adb else { return }
            let api = model?.device(serial: serial)?.properties?.apiLevel
            let modern = !legacyFormatDetected && ADB.LogcatOptions.modernFormatSupported(apiLevel: api)
            streamsModernFormat = modern
            let options = ADB.LogcatOptions(buffers: Defaults.logcatBuffers, since: resumeAfter, modernFormat: modern)
            stream = adb.logcat(serial: serial, options: options)
        case let .simulator(udid):
            guard let simctl else { return }
            stream = simctl.logStream(udid: udid)
        case .file:
            return
        }
        streamTask?.cancel()
        status = .starting
        let token = UUID()
        streamToken = token
        startJDWPTracking(token: token)
        requestProcessNames(force: true)
        cancelScheduledPackageRefresh()
        packageTracker.reset()
        requestPackages(force: true)

        streamTask = Task { [weak self] in
            var receivedAny = false
            self?.status = .streaming
            for await event in stream {
                guard let self, self.streamToken == token else { return }
                switch event {
                case let .entries(batch):
                    if !receivedAny {
                        receivedAny = true
                        self.restartAttempts = 0
                    }
                    self.ingest(batch)
                case let .ended(exit):
                    self.logcatEnded(exit)
                }
            }
        }
    }

    func stop() {
        // Closing the Events or Radio session of a bug report shouldn't abandon the system log still loading.
        if fileSection == .main { fileLoader?.cancel() }
        streamToken = nil
        cancelScheduledPackageRefresh()
        streamTask?.cancel()
        streamTask = nil
        stopJDWPTracking()
        stopAgeRefresh()
        if isLive { status = .stopped }
    }

    /// Clears the view and starts the stream again: logcat from the start of the device buffer, a simulator's
    /// `log stream` from now.
    func restart() {
        stop()
        clear()
        resumeAfter = nil
        lastTimestamp = nil
        // The buffer is replayed from the start, so the tracker must not remember the previous replay.
        markerTracker = ProcessMarkerTracker()
        processMarkerCount = 0
        legacyFormatDetected = false
        restartAttempts = 0
        start()
        // stop() ended the age: refresh along with the stream; the filter is unchanged, so start it again.
        scheduleAgeRefresh()
    }

    func deviceWentOffline() {
        guard isStreamSource, status != .disconnected, status != .stopped else { return }
        streamToken = nil
        cancelScheduledPackageRefresh()
        streamTask?.cancel()
        stopJDWPTracking()
        status = .disconnected
        appendMarker(disconnectedText)
    }

    /// Replaces the identity once it is known, for a session opened before getprop answered.
    func adopt(identity: DeviceIdentity) {
        guard case let .device(serial, _) = source else { return }
        source = .device(serial: serial, identity: identity)
    }

    /// Streams from `newSerial` from now on: the device came back, maybe on a new port or transport, or a
    /// better transport of the same device appeared. Resumes after the last entry, so nothing repeats or
    /// goes missing beyond what the device's buffer has already dropped.
    func reattach(serial newSerial: String, transport: DeviceTransport) {
        guard case let .device(_, identity) = source, status != .stopped else { return }
        let reconnected = status == .disconnected
        streamToken = nil
        streamTask?.cancel()
        streamTask = nil
        source = .device(serial: newSerial, identity: identity)
        let via = transport == .emulator ? newSerial : transport.label
        appendMarker(reconnected ? "Device reconnected (\(via))" : "Switched to \(via)")
        resumeAfter = lastTimestamp
        restartAttempts = 0
        start()
    }

    /// Resumes a simulator session after the simulator boots again. Its UDID never changes, so unlike
    /// `reattach` there is no transport to switch to.
    func simulatorBooted() {
        guard udid != nil, status == .disconnected else { return }
        appendMarker("Simulator booted")
        resumeAfter = lastTimestamp
        restartAttempts = 0
        start()
    }

    private func logcatEnded(_ exit: LogcatExit) {
        streamToken = nil
        stopJDWPTracking()
        switch exit.recovery(restartAttempts: restartAttempts, deviceOnline: isSourceOnline) {
        case .useLegacyFormat:
            legacyFormatDetected = true
            appendMarker("logcat doesn't support -v epoch or -v uid; using the legacy format")
            start()
        case .restart:
            restartAttempts += 1
            appendMarker("\(streamName) exited\(exit.detail.map { ": \($0)" } ?? " (\(exit.status))"); restarting")
            resumeAfter = lastTimestamp
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.streamToken == nil, self.isLive else { return }
                self.start()
            }
        case .waitForDevice:
            status = .disconnected
            appendMarker(disconnectedText)
        case let .fail(message):
            status = .failed(message)
            appendMarker("\(streamName) failed: \(message)")
        }
    }

    private var disconnectedText: String {
        udid != nil ? "Simulator shut down" : "Device disconnected"
    }

    // MARK: File loading

    func beginLoading(_ loader: FileLoader) {
        fileLoader = loader
        status = .loading
    }

    func ingestLoaded(_ batch: [LogEntry]) {
        ingest(batch)
    }

    func setFileInfo(_ info: LogFileInfo) {
        fileInfo = info
    }

    /// A bug report's `ps` section names its processes once, for the whole file. There's no live device to
    /// ask again, so names go straight onto the unnamed entries instead of through the resolver's lookups.
    func adoptProcessNames(_ names: [Int32: String]) {
        let assignments = names.mapValues { ProcessNameResolver.Assignment(name: $0, firstSeq: firstID) }
        let update = ProcessNameResolver.Update(assignments: assignments)
        guard update.apply(to: &entries, scanLimit: entries.count) > 0 else { return }
        if filter.dependsOnProcessNames {
            refilter()
        } else {
            onRowsChanged?(.refreshVisible)
        }
    }

    /// A `.logcat` file carries the filter it was saved with, and Android Studio applies it on open; so do we.
    func applyFileMetadata(_ metadata: LogcatFileMetadata) {
        fileDevice = metadata.device
        if let device = metadata.device { fileInfo = LogFileInfo(device: device) }
        let query = metadata.filter(forMyPackages: Defaults.myPackages).trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return }
        filterQuery = query
        applyFilterNow()
    }

    func finishLoading(delivered: Int, state: FileLoader.State, fraction: Double?) {
        switch state {
        case .running:
            return
        case .finished:
            status = .loaded
        case .cancelled:
            appendMarker("Stopped loading at \(Int((fraction ?? 0) * 100))%")
            status = .stopped
        case let .failed(message):
            status = .failed(message)
        }
        let kept = entries.lazy.filter { $0.kind == .log }.count
        if delivered > kept {
            appendMarker("Showing the newest \(kept.formatted()) of \(delivered.formatted()) entries. "
                + "Raise Settings › Logcat › Keep up to for more.")
        }
    }

    // MARK: jdwp

    /// Follows `adb track-jdwp` for the life of the logcat stream. It ends the markers of debuggable apps as
    /// soon as their process goes away, which neither `ps` (polled on demand) nor logcat (when its buffers
    /// lack ActivityManager's lines) can do. Restarts when adb drops it, and gives up after a few runs that
    /// never delivered a list, so a device that lacks the service costs nothing.
    private func startJDWPTracking(token: UUID) {
        jdwpTask?.cancel()
        jdwpTask = nil
        jdwpPids = JDWPProcessSet()
        jdwpPidCount = nil
        guard let serial, let adb else { return }
        jdwpTask = Task { [weak self] in
            var idleRuns = 0
            while !Task.isCancelled, idleRuns < Self.jdwpMaxIdleRuns {
                var received = false
                for await event in adb.trackJDWP(serial: serial) {
                    guard let self, self.streamToken == token else { return }
                    if case let .pids(list) = event {
                        received = true
                        self.applyJDWP(list, token: token)
                    }
                }
                guard let self, self.streamToken == token, !Task.isCancelled else { return }
                // A new run starts with a new baseline: what changed while adb was away is not known.
                self.jdwpPids = JDWPProcessSet()
                self.jdwpPidCount = nil
                idleRuns = received ? 0 : idleRuns + 1
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    private func stopJDWPTracking() {
        jdwpTask?.cancel()
        jdwpTask = nil
        jdwpPidCount = nil
    }

    /// A new debuggable pid asks `ps` for its name once the app has had time to rename itself; a pid that
    /// went away is ended after the grace period, unless an ActivityManager or events line reported it first.
    private func applyJDWP(_ list: Set<Int32>, token: UUID) {
        let change = jdwpPids.apply(list)
        jdwpPidCount = jdwpPids.pids.count
        if !change.added.isEmpty {
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(Self.jdwpGrace))
                guard let self, self.streamToken == token else { return }
                self.requestProcessNames(force: true)
            }
        }
        guard !change.removed.isEmpty else { return }
        let observed = nextID
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.jdwpGrace))
            guard let self, self.streamToken == token else { return }
            self.jdwpEnded(change.removed, observedAt: observed)
        }
    }

    private func jdwpEnded(_ pids: [Int32], observedAt: Int) {
        var markers: [ProcessMarkerTracker.Marker] = []
        for pid in pids {
            processResolver.processEnded(pid: pid, seq: observedAt)
            // `observedAt` keeps a pid that was reused during the grace period from being ended.
            if let marker = markerTracker.ended(
                pid: pid, process: nil, reason: nil, seq: nextID, observedAt: observedAt) {
                markers.append(marker)
            }
        }
        appendProcessMarkers(markers, at: lastTimestamp ?? Date().timeIntervalSince1970, source: "jdwp")
    }

    // MARK: Ingestion

    /// Shows a fixed set of entries, as if loaded from a file, and filters them right away instead of on
    /// the next flush. Screenshot tests use it to render the table without adb.
    func show(_ batch: [LogEntry], status: Status = .loaded) {
        ingest(batch)
        self.status = status
        flushRows()
    }

    private func ingest(_ batch: [LogEntry]) {
        let now = ProcessInfo.processInfo.systemUptime
        let start = entries.count
        var named = ProcessNameResolver.Update()
        var events: [Int: ProcessEvent] = [:]
        for index in batch.indices {
            if let event = ProcessEvent(batch[index]) { events[index] = event }
        }
        let hoisted = events.isEmpty ? [:] : ProcessMarkerTracker.hoistedStarts(in: batch, events: events)
        for index in batch.indices {
            var entry = batch[index]
            if let resumeAfter {
                if entry.timestamp < resumeAfter { continue }
                if entry.timestamp == resumeAfter, alreadyHave(entry) { continue }
                if entry.timestamp > resumeAfter { self.resumeAfter = nil }
            }
            // The child logs before system_server writes its `Start proc` line; the marker goes above them.
            if let startIndex = hoisted[index], case let .started(pid, process, uid)? = events[startIndex] {
                appendProcessMarkers(
                    markerTracker.started(pid: pid, process: process, uid: uid, seq: nextID), at: entry.timestamp,
                    source: batch[startIndex].tag)
            }
            entry.id = nextID
            nextID += 1
            entry.tag = tagInterner.intern(entry.tag)
            processResolver.stamp(&entry, now: now)
            packageTracker.map.stamp(&entry)
            if entry.processName == nil, let uid = PackageUIDMap.uid(fromLogcat: entry.uid) {
                packageTracker.note(uid: uid)
            }
            lastTimestamp = entry.timestamp
            if startTimestamp == nil { startTimestamp = entry.timestamp }
            entries.append(entry)
            markerTracker.note(entry)
            if let event = events[index] { apply(event, entry: entry, to: &named) }
            noteForCompletion(entry)
        }
        if !named.isEmpty { applyNameUpdate(named) }
        applySignalChanges(signals.ingest(entries[start...]))
        trimIfNeeded()
        updateSignalSummary()
        if processResolver.needsLookup { requestProcessNames() }
        if packageTracker.needsRefresh { requestPackages() }
        scheduleFlush()
    }

    /// Binds pids named by ActivityManager (or the events buffer) and inserts the process markers they call for.
    /// The update fills in entries the pid logged before its start line (the child logs a few lines before
    /// system_server writes the event). Markers follow the line that reported them, after any crash entry that
    /// came first.
    private func apply(_ event: ProcessEvent, entry: LogEntry, to update: inout ProcessNameResolver.Update) {
        switch event {
        case let .started(pid, process, uid):
            update.merge(processResolver.processStarted(pid: pid, name: process, seq: entry.id))
            if let uid { packageTracker.processStarted(uid: uid, process: process) }
        case let .ended(pid, _, _):
            processResolver.processEnded(pid: pid, seq: entry.id)
        case .crashed:
            break
        }
        // Empty for a start whose marker was already placed above the pid's first lines, and for a source that
        // reports a transition another one already did.
        appendProcessMarkers(markerTracker.apply(event, seq: entry.id), at: entry.timestamp, source: entry.tag)
    }

    /// Appends marker rows. They are generated for every process; the scope setting only decides which show.
    /// `source` says which report produced them, for debug output.
    private func appendProcessMarkers(_ markers: [ProcessMarkerTracker.Marker], at timestamp: Double, source: String) {
        guard !markers.isEmpty else { return }
        let context = Self.debugMarkers ? filterContext() : nil
        for marker in markers {
            var entry = marker.entry(at: timestamp)
            entry.id = nextID
            nextID += 1
            entries.append(entry)
            processMarkerCount += 1
            if let context { debugPrint(marker: entry, source: source, context: context) }
        }
        scheduleFlush()
    }

    /// Debug output for `LOGCATNIP_DEBUG=1`: the marker, whether the current filter shows it, and the newest
    /// earlier entry of the same pid, so ordering against crash entries can be read from a terminal.
    private func debugPrint(marker: LogEntry, source: String, context: FilterContext) {
        let visible = filter.matches(marker, context: context)
        let after = entries.suffix(2000).last { $0.kind == .log && $0.pid == marker.pid }
        let anchor = after.map { "#\($0.id) \($0.tag)/\($0.level.letter)" } ?? "-"
        let line = "[logcatnip]   \(title): marker #\(marker.id) \"\(marker.message)\" source=\(source) visible=\(visible) after=\(anchor)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }

    private func alreadyHave(_ entry: LogEntry) -> Bool {
        entries.suffix(128).contains {
            $0.timestamp == entry.timestamp && $0.pid == entry.pid && $0.tid == entry.tid
                && $0.tag == entry.tag && $0.message == entry.message
        }
    }

    private func appendMarker(_ text: String) {
        var marker = LogEntry.marker(text, at: lastTimestamp ?? Date().timeIntervalSince1970)
        marker.id = nextID
        nextID += 1
        entries.append(marker)
        scheduleFlush()
    }

    private func trimIfNeeded() {
        let limit = Defaults.maxEntriesValue
        guard entries.count > limit else { return }
        let drop = entries.count - limit * 9 / 10
        entries.removeFirst(drop)
        firstID += drop
        applySignalChanges(signals.removeEntries(before: firstID, remaining: entries))
        let removedIgnored = Self.firstIndex(in: ignoredIDs, atOrAfter: firstID, by: \.self)
        if removedIgnored > 0 {
            ignoredIDs.removeFirst(removedIgnored)
            ignoredCount = ignoredIDs.count
        }
        let removedRows = Self.firstIndex(in: rows, atOrAfter: firstID, by: \.entryID)
        guard removedRows > 0 else { return }
        var removedEntries = 0
        var lastID = -1
        for row in rows[..<removedRows] where row.entryID != lastID {
            lastID = row.entryID
            removedEntries += 1
        }
        visibleCount = max(0, visibleCount - removedEntries)
        trimCount += 1
        rows.removeFirst(removedRows)
        rowsGeneration += 1
        errorRows.removeFront(removedRows)
        fatalAnchorRows.removeFront(removedRows)
        warningAnchorRows.removeFront(removedRows)
        visibilityGeneration += 1
        find.rowsRemovedFront(removedRows)
        updateNavigationTargets()
        onRowsChanged?(.reloaded(removedFront: removedRows))
    }

    /// Binary search over elements sorted by entry id (`rows`, `ignoredIDs`).
    private static func firstIndex<Element>(in elements: [Element], atOrAfter entryID: Int, by id: (Element) -> Int) -> Int {
        var low = 0
        var high = elements.count
        while low < high {
            let mid = (low + high) / 2
            if id(elements[mid]) < entryID { low = mid + 1 } else { high = mid }
        }
        return low
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            self.flushScheduled = false
            self.flushRows()
        }
    }

    /// Filters entries that arrived since the last flush and appends their rows.
    private func flushRows() {
        totalCount = entries.count
        guard !isPaused, !refilterInFlight else { return }
        let startID = max(lastFilteredID + 1, firstID)
        let startIndex = startID - firstID
        guard startIndex < entries.count else { return }
        var newRows: [Row] = []
        let start = rows.count
        let anchorRowCount = fatalAnchorRows.count + warningAnchorRows.count
        let hasAnchors = !fatalAnchorIDs.isEmpty || !warningAnchorIDs.isEmpty
        var widest = widestLineCells
        let matched = Self.collect(
            entries[startIndex...], filter: filter, context: filterContext(), showIgnored: showIgnored,
            rows: &newRows, ignoredIDs: &ignoredIDs, widest: &widest
        ) { entry, newRow in
            let row = start + newRow
            errorRows.note(entry, firstRow: row)
            if hasAnchors { noteAnchor(entry.id, row: row) }
        }
        lastFilteredID = nextID - 1
        if ignoredCount != ignoredIDs.count { ignoredCount = ignoredIDs.count }
        guard !newRows.isEmpty else { return }
        rows.append(contentsOf: newRows)
        widestLineCells = widest
        rowsGeneration += 1
        visibleCount += matched
        if fatalAnchorRows.count + warningAnchorRows.count != anchorRowCount { visibilityGeneration += 1 }
        find.rowsAppended()
        updateNavigationTargets()
        onRowsChanged?(.appended(start..<rows.count))
    }

    /// Runs the filter over `entries`, appending the rows of those to show and the ids of those the ignore lists
    /// hide. Returns how many entries were shown. Shared by the incremental flush and the full refilter.
    /// `noteShown` gets each shown entry and the index in `rows` of its first row, before the rows are appended.
    /// `widest` grows to the widest line shown.
    nonisolated private static func collect(
        _ entries: ArraySlice<LogEntry>,
        filter: LogFilter,
        context: FilterContext,
        showIgnored: Bool,
        rows: inout [Row],
        ignoredIDs: inout [Int],
        widest: inout Int,
        noteShown: (LogEntry, Int) -> Void
    ) -> Int {
        var shown = 0
        for entry in entries {
            switch filter.evaluate(entry, context: context) {
            case .shown:
                shown += 1
                noteShown(entry, rows.count)
                appendRows(for: entry, to: &rows, widest: &widest)
            case .ignored:
                ignoredIDs.append(entry.id)
                if showIgnored {
                    shown += 1
                    noteShown(entry, rows.count)
                    appendRows(for: entry, to: &rows, widest: &widest)
                }
            case .filteredOut:
                break
            }
        }
        return shown
    }

    /// One row per line of the message, with each line's span. `widest` grows to the widest line seen.
    nonisolated private static func appendRows(for entry: LogEntry, to rows: inout [Row], widest: inout Int) {
        let isMarker = entry.isMarker
        var line: Int32 = 0
        MessageLines.forEach(in: entry.message) { span in
            rows.append(Row(entryID: entry.id, line: line, span: span, isMarker: isMarker))
            widest = max(widest, Int(span.cells))
            line += 1
        }
    }

    // MARK: Signals

    private func updateSignalSummary() {
        guard signals.generation != signalSummaryGeneration else { return }
        signalSummaryGeneration = signals.generation
        let summary = SignalSummary(signals)
        if summary != signalSummary { signalSummary = summary }
        visibilityGeneration += 1
        updateNavigationTargets()
    }

    /// Keeps the anchor sets and rows in step with what the index added and trimmed, so no flush walks the
    /// occurrences. Promotions move an occurrence's id but not its anchor entries, so they change nothing here.
    private func applySignalChanges(_ changes: SignalIndexChanges) {
        for anchor in changes.removedAnchors {
            // Their rows were trimmed from the front with the entries, and `removeFront` drops them.
            if anchor.kind.isFatal { fatalAnchorIDs.remove(anchor.entryID) } else { warningAnchorIDs.remove(anchor.entryID) }
        }
        for anchor in changes.addedAnchors {
            if anchor.kind.isFatal { fatalAnchorIDs.insert(anchor.entryID) } else { warningAnchorIDs.insert(anchor.entryID) }
            // The index reports anchors as their entries arrive, so `flushRows` notes their rows. An entry that
            // already has a row joins in order instead. A refilter in flight is fine either way: it took its
            // snapshot of the sets with the entries, and flushes what came after.
            if anchor.entryID <= lastFilteredID, !refilterInFlight,
               let row = firstRowIndex(ofEntry: anchor.entryID) {
                if anchor.kind.isFatal { fatalAnchorRows.insert(row) } else { warningAnchorRows.insert(row) }
            }
        }
    }

    private func noteAnchor(_ entryID: Int, row: Int) {
        if fatalAnchorIDs.contains(entryID) {
            fatalAnchorRows.insert(row)
        } else if warningAnchorIDs.contains(entryID) {
            warningAnchorRows.insert(row)
        }
    }

    /// Ascending rows, one per occurrence of `kinds` the filter shows: the first visible row among its anchor
    /// entries, so a filter that hides one report of a burst (InputDispatcher's) still finds another
    /// (ActivityManager's). Built from the anchor rows when asked, for navigation, so it costs the visible
    /// anchor rows of `kinds` and flushes never pay for it.
    func visibleSignalRows(kinds: Set<SignalKind>) -> [Int] {
        let fatal = kinds.isDisjoint(with: SignalKind.fatal) ? [] : fatalAnchorRows.rows
        let warnings = kinds.isDisjoint(with: SignalKind.warnings) ? [] : warningAnchorRows.rows
        let candidates = fatal.isEmpty ? warnings : warnings.isEmpty ? fatal : (fatal + warnings).sorted()
        var seen = Set<Int>()
        var result: [Int] = []
        for row in candidates where row < rows.count {
            guard let id = signals.occurrenceID(forEntryID: rows[row].entryID), seen.insert(id).inserted,
                  let occurrence = signals.occurrence(id: id), kinds.contains(occurrence.kind)
            else { continue }
            result.append(row)
        }
        return result
    }

    /// The occurrence's first visible row among its anchor entries, or nil when the filter hides them all.
    func visibleRow(ofOccurrence id: Int) -> Int? {
        guard let occurrence = signals.occurrence(id: id) else { return nil }
        for anchor in occurrence.anchorEntryIDs {
            if let row = firstRowIndex(ofEntry: anchor) { return row }
        }
        return nil
    }

    /// Whether the filter shows any of the occurrence's anchor entries.
    func occurrenceIsVisible(_ occurrence: SignalOccurrence) -> Bool {
        occurrenceIsVisible(id: occurrence.id)
    }

    func occurrenceIsVisible(id: Int) -> Bool {
        visibleRow(ofOccurrence: id) != nil
    }

    /// Whether `entryID` reported a crash, native crash or ANR, for the row tint.
    func isFatalAnchor(_ entryID: Int) -> Bool {
        fatalAnchorIDs.contains(entryID)
    }

    private func updateNavigationTargets() {
        // Every anchor belongs to an occurrence, so any visible one is somewhere to go.
        let crashes = !fatalAnchorRows.isEmpty
        if crashes != hasCrashTargets { hasCrashTargets = crashes }
        let errors = !errorRows.isEmpty
        if errors != hasErrorTargets { hasErrorTargets = errors }
    }

    // MARK: Navigation

    /// Selects and reveals the next or previous visible occurrence of `kinds`, wrapping around, from the
    /// selection or the visible rows. Leaves the filter alone and stops following new logs, as find does.
    func navigateSignal(_ direction: FindDirection, kinds: Set<SignalKind>) {
        reveal(FindResults.target(in: visibleSignalRows(kinds: kinds), direction, from: navigationAnchor))
    }

    /// Selects and reveals the next or previous visible error or assert entry.
    func navigateError(_ direction: FindDirection) {
        reveal(errorRows.target(direction, from: navigationAnchor))
    }

    /// Jumps to one occurrence, for the signals popover. Beeps when the filter hides it.
    func revealOccurrence(id: Int) {
        reveal(visibleRow(ofOccurrence: id))
    }

    private var navigationAnchor: FindAnchor {
        find.table?.findAnchor ?? .none
    }

    private func reveal(_ row: Int?) {
        guard let row, let table = find.table else {
            NSSound.beep()
            return
        }
        table.revealFindMatch(row: row, highlight: nil)
    }

    /// One line for `LOGCATNIP_DEBUG`. Rebuilds the index from the buffer and compares occurrence and anchor
    /// ids, so it shows whether incremental ingest and trims kept it exact (see ``SignalIndex`` for when a trim
    /// through a burst can't). Rebuilt once per state.
    func signalDebugSummary() -> String {
        let key = [signals.generation, firstID, entries.count]
        if signalDebugCheck?.key != key {
            var expected = SignalIndex()
            expected.ingest(entries)
            let actualIDs = signals.occurrences.map(\.anchorEntryIDs)
            let expectedIDs = expected.occurrences.map(\.anchorEntryIDs)
            let verdict = actualIDs == expectedIDs ? "ok" : "MISMATCH(\(expectedIDs.count) vs \(actualIDs.count))"
            signalDebugCheck = (key, verdict)
        }
        let counts: [(String, SignalKind)] = [
            ("crash", .crash), ("native", .nativeCrash), ("anr", .anr), ("leak", .leak), ("oom", .outOfMemory),
            ("jank", .performance),
        ]
        let text = counts.map { "\($0.0)=\(signals.count(of: $0.1))" }.joined(separator: " ")
        return "signals: \(text) groups=\(signals.groups.count) check=\(signalDebugCheck?.verdict ?? "-")"
    }

    // MARK: Filtering

    private func filterContext() -> FilterContext {
        FilterContext(
            myPackages: Defaults.myPackages,
            now: Date().timeIntervalSince1970,
            packages: packageTracker.map,
            processMarkers: Defaults.processMarkerScope,
            ignoreList: ignoreList
        )
    }

    /// The lists shared by every session; empty once the app model is gone.
    var ignoreList: IgnoreList { model?.ignoreList ?? IgnoreList() }

    /// Called by the app model after a list changed. Every session refilters, as Android Studio reloads its tabs.
    func ignoreListDidChange() { refilter() }

    func ignoreTagEverywhere(_ tag: String) { model?.ignoreTag(tag) }
    func ignorePackageEverywhere(_ package: String) { model?.ignorePackage(package) }
    func stopIgnoringTag(_ tag: String) { model?.unignoreTag(tag) }
    func stopIgnoringPackage(_ package: String) { model?.unignorePackage(package) }

    private func scheduleFilterUpdate() {
        filterDebounce?.cancel()
        filterDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            self?.applyFilterNow()
        }
    }

    /// Parses the query and refilters. An invalid query keeps the previous filter and reports the error.
    func applyFilterNow() {
        filterDebounce?.cancel()
        do {
            filter = try LogFilter(filterQuery, caseSensitive: caseSensitive)
            filterError = nil
        } catch {
            filterError = error
            return
        }
        // Only valid queries, so a session opened from the most recently used filter never starts with an error.
        FilterLibrary.noteMostRecentlyUsed(filterQuery)
        refilter()
        scheduleAgeRefresh()
    }

    /// Recomputes all rows off the main thread.
    func refilter() {
        filterGeneration += 1
        let generation = filterGeneration
        let snapshot = entries
        let filter = filter
        let context = filterContext()
        let showIgnored = showIgnored
        let lastID = nextID - 1
        let fatalIDs = fatalAnchorIDs
        let warningIDs = warningAnchorIDs
        refilterInFlight = true

        refilterTask = Task { [weak self] in
            let (rows, visible, ignored, widest, errorRows, fatalRows, warningRows) = await Task.detached(
                priority: .userInitiated
            ) {
                var errors = IncrementalRowIndex.errors
                var fatalRows = IncrementalRowIndex()
                var warningRows = IncrementalRowIndex()
                let hasAnchors = !fatalIDs.isEmpty || !warningIDs.isEmpty
                var rows: [Row] = []
                var ignored: [Int] = []
                var widest = 0
                let visible = LogSession.collect(
                    snapshot[...], filter: filter, context: context, showIgnored: showIgnored,
                    rows: &rows, ignoredIDs: &ignored, widest: &widest
                ) { entry, row in
                    errors.note(entry, firstRow: row)
                    if hasAnchors {
                        if fatalIDs.contains(entry.id) {
                            fatalRows.insert(row)
                        } else if warningIDs.contains(entry.id) {
                            warningRows.insert(row)
                        }
                    }
                }
                return (rows, visible, ignored, widest, errors, fatalRows, warningRows)
            }.value
            guard let self, generation == self.filterGeneration else { return }
            self.refilterInFlight = false
            // Entries may have been trimmed while filtering.
            let firstValid = rows.firstIndex { $0.entryID >= self.firstID } ?? rows.count
            self.rows = firstValid == 0 ? rows : Array(rows[firstValid...])
            self.rowsGeneration += 1
            self.errorRows = errorRows
            self.errorRows.removeFront(firstValid)
            self.fatalAnchorRows = fatalRows
            self.fatalAnchorRows.removeFront(firstValid)
            self.warningAnchorRows = warningRows
            self.warningAnchorRows.removeFront(firstValid)
            self.visibilityGeneration += 1
            self.visibleCount = firstValid == 0 ? visible : Set(self.rows.map(\.entryID)).count
            self.widestLineCells = widest
            let firstIgnored = Self.firstIndex(in: ignored, atOrAfter: self.firstID, by: \.self)
            self.ignoredIDs = firstIgnored == 0 ? ignored : Array(ignored[firstIgnored...])
            self.ignoredCount = self.ignoredIDs.count
            self.lastFilteredID = lastID
            self.find.rowsReplaced()
            self.updateNavigationTargets()
            self.onRowsChanged?(.reloaded(removedFront: 0))
            self.flushRows()
        }
    }

    /// `age:` results change as time passes, so refilter periodically while such a filter is active.
    private func scheduleAgeRefresh() {
        stopAgeRefresh()
        guard filter.dependsOnTime else { return }
        let task = PeriodicRefresh.start(every: .seconds(5), owner: self) { session in
            guard session.filter.dependsOnTime, !session.isPaused else { return }
            session.refilter()
        }
        ageRefresh = task
        if Self.debugLogging {
            let title = title
            Task {
                let ending = await task.value
                FileHandle.standardError.write(Data("[logcatnip] age refresh ended (\(ending)) for \(title)\n".utf8))
            }
        }
    }

    /// Whether the `age:` refresh loop is scheduled, for the debug output.
    var isRefreshingAge: Bool { ageRefresh != nil }

    private static let debugLogging = ProcessInfo.processInfo.environment["LOGCATNIP_DEBUG"] == "1"

    private func stopAgeRefresh() {
        ageRefresh?.cancel()
        ageRefresh = nil
    }

    func clear() {
        entries.removeAll(keepingCapacity: true)
        rows.removeAll(keepingCapacity: true)
        widestLineCells = 0
        startTimestamp = nil
        ignoredIDs.removeAll(keepingCapacity: true)
        resetCompletionStats()
        rowsGeneration += 1
        errorRows.reset()
        fatalAnchorRows.reset()
        warningAnchorRows.reset()
        fatalAnchorIDs.removeAll()
        warningAnchorIDs.removeAll()
        visibilityGeneration += 1
        signals.reset()
        updateSignalSummary()
        appVersions.removeAll()
        firstID = nextID
        lastFilteredID = nextID - 1
        filterGeneration += 1
        refilterInFlight = false
        totalCount = 0
        visibleCount = 0
        ignoredCount = 0
        find.rowsReplaced()
        updateNavigationTargets()
        onRowsChanged?(.reloaded(removedFront: 0))
    }

    /// Clears the device's log buffer as well as the view.
    func clearDeviceBuffer() {
        guard let serial, let adb else {
            clear()
            return
        }
        clear()
        Task {
            try? await adb.clearLogcat(serial: serial, buffers: Defaults.logcatBuffers)
        }
    }

    // MARK: Process names

    /// Asks for a `ps` snapshot when entries wait for a name. `force` skips the grace period for a pid that a
    /// process-start event may still name; lookups are never closer together than 1.5 s.
    private func requestProcessNames(force: Bool = false) {
        if force { processRefreshForced = true }
        guard serial != nil, adb != nil else { return }
        if processRefreshInFlight {
            processRefreshQueued = true
            return
        }
        guard !processRefreshQueued else { return }
        let throttle = 1.5 - Date().timeIntervalSince(lastProcessRefresh)
        let wait = max(throttle, processRefreshForced ? 0 : Self.processStartGrace)
        guard wait > 0 else {
            runProcessLookup()
            return
        }
        processRefreshQueued = true
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard let self else { return }
            self.processRefreshQueued = false
            // A process-start event may have named the waiting pids in the meantime.
            if self.processRefreshForced || self.processResolver.needsLookup { self.runProcessLookup() }
        }
    }

    private func runProcessLookup() {
        guard let serial, let adb, !processRefreshInFlight else { return }
        processRefreshForced = false
        processRefreshInFlight = true
        lastProcessRefresh = Date()
        processLookupCount += 1
        let lookup = processResolver.beginLookup(seq: nextID)
        Task { [weak self] in
            let names = try? await adb.processes(serial: serial)
            guard let self else { return }
            self.processRefreshInFlight = false
            if let names {
                self.applyProcessNames(names, from: lookup)
            } else {
                self.processResolver.cancelLookup(lookup)
            }
            // After a failure, retry only when asked again, so an unreachable device is not polled.
            let again = self.processRefreshQueued || (names != nil && self.processResolver.needsLookup)
            self.processRefreshQueued = false
            if again { self.requestProcessNames() }
        }
    }

    private func applyProcessNames(_ names: [Int32: String], from lookup: ProcessNameResolver.Lookup) {
        applyNameUpdate(processResolver.applySnapshot(names, from: lookup, now: ProcessInfo.processInfo.systemUptime))
        // `ps` also lists daemons, so only the user's packages get markers from it.
        let mine = Defaults.myPackages
        appendProcessMarkers(
            markerTracker.applySnapshot(names, lookupStartSeq: lookup.startSeq) { mine.contains($0) },
            at: lastTimestamp ?? Date().timeIntervalSince1970, source: "ps")
    }

    /// Stamps names from a snapshot or an event on the entries that waited for them, and refreshes what the
    /// table shows.
    private func applyNameUpdate(_ update: ProcessNameResolver.Update) {
        // Cells only change when entries got a name, so skip the refresh otherwise.
        guard update.apply(to: &entries) > 0 else { return }
        // An in-flight snapshot may already contain these entries even though lastFilteredID has not
        // advanced. Restart it so its stale names cannot become the final filtering result.
        guard refilterInFlight || update.assignments.values.contains(where: { $0.firstSeq <= lastFilteredID }) else {
            return
        }
        if filter.dependsOnProcessNames || !ignoreList.packages.isEmpty {
            refilter()
        } else {
            onRowsChanged?(.refreshVisible)
        }
    }

    // MARK: Packages by uid

    private func cancelScheduledPackageRefresh() {
        packageRefreshTask?.cancel()
        packageRefreshTask = nil
        packageRefreshQueued = false
        packageRefreshForced = false
    }

    /// Reads `pm list packages -U` at stream start, for missing uids and conflicting start identities
    /// (see `PackageUIDTracker`). Entries whose process was never seen can then
    /// still be attributed to their app. Lookups are at least 2 s apart.
    private func requestPackages(force: Bool = false) {
        guard let serial, adb != nil, let token = streamToken else { return }
        // `pm list packages -U` needs Android 8.0. Start proc events cover older releases.
        if let api = model?.device(serial: serial)?.properties?.apiLevel, api < 26 { return }
        if force { packageRefreshForced = true }
        guard packageRefreshForced || packageTracker.needsRefresh else { return }
        if packageRefreshInFlight {
            packageRefreshQueued = true
            return
        }
        guard !packageRefreshQueued else { return }
        let wait = 2 - Date().timeIntervalSince(lastPackageRefresh)
        guard wait > 0 else {
            runPackageLookup()
            return
        }
        packageRefreshQueued = true
        packageRefreshTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait))
            guard !Task.isCancelled, let self, self.streamToken == token else { return }
            self.packageRefreshQueued = false
            self.packageRefreshTask = nil
            if self.packageRefreshForced || self.packageTracker.needsRefresh { self.runPackageLookup() }
        }
    }

    private func runPackageLookup() {
        guard let serial, let adb, let token = streamToken, !packageRefreshInFlight else { return }
        packageRefreshForced = false
        packageRefreshInFlight = true
        lastPackageRefresh = Date()
        packageLookupCount += 1
        let refresh = packageTracker.beginRefresh()
        Task { [weak self] in
            let map = try? await adb.packagesByUID(serial: serial)
            guard let self else { return }
            self.packageRefreshInFlight = false
            guard self.streamToken == token else {
                self.packageRefreshQueued = false
                if self.streamToken != nil { self.requestPackages(force: true) }
                return
            }
            // A device with apps never lists none, so an empty list is an error message, not an answer.
            if let map, map.count > 0 {
                self.packageTracker.map.stamp(&self.entries)
                let changed = self.packageTracker.finishRefresh(refresh, with: map)
                self.packageTracker.map.stamp(&self.entries)
                if changed { self.packagesChanged() }
            } else {
                self.packageTracker.failRefresh(refresh)
            }
            if self.packageRefreshQueued || self.packageTracker.needsRefresh {
                self.packageRefreshQueued = false
                self.requestPackages()
            }
        }
    }

    /// New owners can change which entries `package:` terms match and what the Package cells show.
    private func packagesChanged() {
        if filter.dependsOnProcessNames || !ignoreList.packages.isEmpty {
            refilter()
        } else {
            onRowsChanged?(.refreshVisible)
        }
    }

    // MARK: Query editing

    /// Kept so the table's context menu keeps building its terms the same way.
    static func quoted(_ value: String) -> String { FilterQueryEditor.quoted(value) }

    /// Adds a term such as `tag=:Foo` or `-tag=:Foo` to the whole query and applies it immediately.
    func addTerm(_ term: String) {
        filterQuery = FilterQueryEditor.adding(term, to: filterQuery)
        applyFilterNow()
        FilterLibrary.remember(filterQuery)
    }

    /// What the level picker shows, from the applied filter rather than the query text. While the field holds an
    /// invalid query this is the level of the filter that is actually applied.
    var levelSelection: LevelSelection { filter.levelSelection }

    /// Replaces the query's top-level level terms, or removes them for `nil`.
    func setMinimumLevel(_ level: LogLevel?) {
        filterQuery = FilterQueryEditor.settingMinimumLevel(level, in: filterQuery)
        applyFilterNow()
    }

    // MARK: Completion

    /// How active a pid has been and its latest entry, so a pid's process name can be looked up when the user
    /// asks for suggestions instead of being kept for every entry.
    private struct PidActivity {
        var count: Int
        var lastID: Int
    }

    /// Entries seen per tag and per pid. They describe the session, so they survive buffer trimming and reset
    /// with Clear and Restart.
    @ObservationIgnored private var tagCounts: [String: Int] = [:]
    @ObservationIgnored private var pidActivity: [Int32: PidActivity] = [:]

    /// One dictionary update per tag and pid per entry; nothing here touches the table path.
    private func noteForCompletion(_ entry: LogEntry) {
        guard entry.kind == .log else { return }
        if !entry.tag.isEmpty { tagCounts[entry.tag, default: 0] += 1 }
        if entry.pid > 0 {
            var activity = pidActivity[entry.pid] ?? PidActivity(count: 0, lastID: entry.id)
            activity.count += 1
            activity.lastID = entry.id
            pidActivity[entry.pid] = activity
        }
    }

    private func resetCompletionStats() {
        tagCounts.removeAll()
        pidActivity.removeAll()
    }

    /// The entry with this sequence number, if it is still in the buffer.
    private func entry(withID id: Int) -> LogEntry? {
        let index = id - firstID
        guard index >= 0, index < entries.count else { return nil }
        return entries[index]
    }

    /// Distinct tags seen, for the debug output.
    var distinctTagCount: Int { tagCounts.count }

    func completionSource() -> FilterCompletionSource {
        var processCounts: [String: Int] = [:]
        var uidPackageCounts: [String: Int] = [:]
        var pids: [FilterPidInfo] = []
        pids.reserveCapacity(pidActivity.count)
        for (pid, activity) in pidActivity {
            let last = entry(withID: activity.lastID)
            let name = last.flatMap(processName(for:))
            if let name {
                processCounts[name, default: 0] += activity.count
            } else if let owner = last.flatMap(packageOwner(for:)) {
                for package in owner.packages { uidPackageCounts[package, default: 0] += activity.count }
            }
            pids.append(FilterPidInfo(pid: pid, count: activity.count, processName: name))
        }
        return FilterCompletionSource(
            tagCounts: tagCounts,
            processCounts: processCounts,
            uidPackageCounts: uidPackageCounts,
            runningProcesses: Array(processResolver.runningNames),
            pids: pids,
            myPackages: Defaults.myPackages.sorted(),
            history: UserDefaults.standard.bool(forKey: SettingsKey.filterHistoryAutocomplete)
                ? FilterLibrary.favorites + FilterLibrary.history : []
        )
    }

    func completionSuggestions(query: String, cursor: Int) -> [FilterSuggestion] {
        FilterCompletion.suggestions(query: query, cursor: cursor, source: completionSource())
    }

    // MARK: Text output

    /// Text for the given rows, one line per entry (a multi-line message is copied once, in full), in the
    /// format the table shows: `columns` are the visible ones in table order.
    func text(forRows rowIndexes: IndexSet, columns: [LogColumn], formatter: LogLineFormatter) -> String {
        var seen = Set<Int>()
        var lines: [String] = []
        for index in rowIndexes where index < rows.count {
            let row = rows[index]
            guard seen.insert(row.entryID).inserted, let entry = entry(for: row) else { continue }
            // An entry's rows are contiguous, so its first row is `index - row.line`.
            lines.append(formatter.copyLine(
                for: entry,
                previous: previousEntry(beforeRow: index - Int(row.line)),
                sessionStart: startTimestamp,
                processName: { processName(for: $0) },
                packageOwner: { packageOwner(for: $0)?.label },
                columns: columns
            ))
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Crash reports

    /// The crash, native crash or ANR the Copy Crash Report command means: the selected row's, otherwise the
    /// newest one before the selection, otherwise the newest in the buffer. Leaks, out of memory and jank are
    /// copied from their row or popover menus (Copy Report), so the command title always fits.
    func reportOccurrenceID(nearRow rowIndex: Int?) -> Int? {
        guard let rowIndex, rowIndex < rows.count else {
            return signals.occurrence(atOrBefore: Int.max, kinds: SignalKind.fatal)?.id
        }
        let entryID = rows[rowIndex].entryID
        if let id = signals.occurrenceID(forEntryID: entryID), signals.occurrence(id: id)?.kind.isFatal == true {
            return id
        }
        return (signals.occurrence(atOrBefore: entryID, kinds: SignalKind.fatal)
            ?? signals.occurrence(atOrBefore: Int.max, kinds: SignalKind.fatal))?.id
    }

    /// Markdown for one occurrence, with the device's model and build and the app's installed version. The
    /// version comes from the device, so it's the one installed now; it's looked up once per package.
    func crashReport(for occurrenceID: Int) async -> String? {
        guard let occurrence = signals.occurrence(id: occurrenceID) else { return nil }
        let context = CrashReport.contextEntries(
            for: occurrence, in: entries, firstID: firstID, lines: Defaults.crashReportContextLinesValue
        )
        let anchor = context.first { $0.id == occurrence.id }
        let uidOwner = anchor.flatMap { $0.processName == nil ? packageOwner(for: $0) : nil }
        let package = occurrence.package ?? anchor?.processName.map(LogEntry.packageName(forProcess:))
            ?? uidOwner.flatMap { $0.packages.count == 1 ? $0.packages[0] : nil }
        var device: DeviceInfo?
        var source: String?
        switch self.source {
        case let .device(serial, _):
            device = model?.device(serial: serial)?.properties.map(DeviceInfo.init(properties:)) ?? DeviceInfo()
        case let .file(url):
            source = url.lastPathComponent
        case .simulator:
            source = baseTitle
        }
        let app = await appVersion(of: package)
        return CrashReport(
            occurrence: occurrence, device: device, source: source, app: app, package: package, uidOwner: uidOwner,
            context: context
        ).markdown()
    }

    func copyCrashReport(for occurrenceID: Int) {
        Task {
            guard let report = await crashReport(for: occurrenceID) else {
                NSSound.beep()
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(report, forType: .string)
        }
    }

    private func appVersion(of package: String?) async -> AppVersion? {
        // The name goes into a shell command, so only package-name characters are let through.
        guard let package, let serial, let adb, !package.isEmpty,
              package.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_") })
        else { return nil }
        if let cached = appVersions[package], cached.fetched.duration(to: .now) < Self.appVersionLifetime {
            return cached.version
        }
        let output = try? await adb.shell(serial: serial, "dumpsys package \(package)", timeout: .seconds(2))
        let version = output.flatMap { AppVersion.parse(dumpsysPackage: $0) }
        // A timeout or adb error is tried again next time; a package the device doesn't know isn't, until it expires.
        if output != nil { appVersions[package] = (version, .now) }
        return version
    }

    // MARK: Saving

    var isSaving: Bool { fileSaver?.state == .running }

    var isLoading: Bool { fileLoader?.state == .running }

    /// Saving mid-load would write a partial buffer, possibly over the very file being read.
    var canSave: Bool { !isSaving && !isLoading }

    /// Cancels work that must not outlive the session, such as a save still writing. Not part of `stop()`, because
    /// `restart()` stops too and a save works from its own snapshot.
    func close() {
        fileSaver?.cancel()
        stop()
    }

    /// Saves what the table shows (`visibleOnly`) or the whole buffer, in the background. Taking the snapshot is
    /// cheap: the buffer is copy-on-write, and only the row ids are copied. Process names travel on the entries,
    /// which `ProcessNameResolver` stamps per process lifetime; a pid map would rename entries of a reused pid.
    func save(to url: URL, format: LogSaveFormat, visibleOnly: Bool) {
        guard canSave else { return }
        let request = LogSaveRequest(
            format: format, entries: entries, onlyEntryIDs: visibleOnly ? rows.map(\.entryID) : nil,
            metadata: saveMetadata()
        )
        let saver = FileSaver(url: url, format: format, visibleOnly: visibleOnly)
        fileSaver = saver
        saver.start(request)
    }

    /// What a `.logcat` records besides the messages, as Android Studio's Save does: the device, the filter as typed,
    /// My packages (its "project application ids") and the ignore lists.
    func saveMetadata() -> LogcatFileMetadata {
        let ignoreList = ignoreList
        return LogcatFileMetadata(
            device: saveDevice(), filter: filterQuery, projectApplicationIds: Defaults.myPackages.sorted(),
            ignoredTags: ignoreList.tags, ignoredPackages: ignoreList.packages
        )
    }

    private func saveDevice() -> LogcatFileDevice? {
        guard case .device = source else {
            return fileDevice ?? fileInfo.flatMap(LogcatFileDevice.init(info:))
        }
        rememberDevice()
        return fileDevice
    }

    /// Caches the live device's description while adb still lists it, so a save after it vanished still names it.
    /// Skips the AVD lookup (a filesystem hit) when nothing it depends on changed.
    private func rememberDevice() {
        guard case let .device(serial, _) = source,
              let device = model?.device(serial: serial), let properties = device.properties else { return }
        let key = DeviceKey(serial: serial, isOnline: device.isOnline, properties: properties)
        guard key != rememberedDeviceKey else { return }
        rememberedDeviceKey = key
        let avdPath = properties.avdName.flatMap {
            AvdLocator.path(
                forAvdName: $0, environment: ProcessInfo.processInfo.environment,
                home: FileManager.default.homeDirectoryForCurrentUser
            )
        }
        fileDevice = LogcatFileDevice(properties: properties, serial: serial, isOnline: device.isOnline, avdPath: avdPath)
    }
}
