import AppKit
import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// Screenshots of the session view: filter bar, log table and status bar. See `Snapshot` for how
/// references are recorded and compared.
@MainActor
@Suite(.serialized)
final class SessionScreenshotTests {
    private let size = CGSize(width: 1000, height: 460)
    /// Sessions hold their model weakly, and the ignore lists live in it.
    private var model: AppModel?

    init() {
        // The table autosaves column widths and visibility; start every test from the defaults.
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasSuffix("LogTable") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func session(appearance: NSAppearance.Name) async throws {
        let session = makeSession()
        try await Snapshot.assertSnapshot(
            of: content(session),
            named: appearance == .aqua ? "session-light" : "session-dark",
            size: size,
            appearance: appearance
        )
    }

    @Test func wrappedLines() async throws {
        let session = makeSession()
        try await Snapshot.assertSnapshot(
            of: content(session, wrapLines: true),
            named: "session-wrapped",
            // Wide enough that wrapped messages stay a few lines, and tall enough not to scroll: rows under the
            // header would show through, because its blur material is not captured.
            size: CGSize(width: 1200, height: 580),
            // Past the table's 250 ms height pass for rows that were offscreen when the width settled.
            settle: .milliseconds(500)
        )
    }

    @Test func dateAndLargerFont() async throws {
        let session = makeSession()
        try await Snapshot.assertSnapshot(
            of: content(session, fontSize: 14, showDate: true),
            named: "session-date-14pt",
            size: CGSize(width: 1000, height: 540)
        )
    }

    @Test func filtered() async throws {
        let session = makeSession()
        session.filterQuery = "level:WARN"
        session.applyFilterNow()
        // Warn, error and assert entries, plus the marker, which passes every filter.
        try await waitUntil { session.visibleCount == 6 }
        try await Snapshot.assertSnapshot(of: content(session), named: "session-filtered", size: size)
    }

    @Test func invalidFilter() async throws {
        let session = makeSession()
        session.filterQuery = "tag:Net & (level:WARN"
        session.applyFilterNow()
        #expect(session.filterError != nil)
        try await Snapshot.assertSnapshot(of: content(session), named: "session-filter-error", size: size)
    }

    @Test func pausedLiveSession() async throws {
        let session = makeSession(status: .streaming)
        session.isPaused = true
        try await Snapshot.assertSnapshot(of: content(session), named: "session-paused", size: size)
    }

    /// Keys, operators, quoted text and a regular expression each get their own color.
    @Test func highlightedFilter() async throws {
        let session = makeSession()
        session.filterQuery = #"(tag~:^Ok.* | message:"Bowl is empty") & -level:ASSERT"#
        session.applyFilterNow()
        #expect(session.filterError == nil)
        try await waitUntil { session.visibleCount == 4 }
        try await Snapshot.assertSnapshot(of: content(session), named: "session-filter-highlighted", size: size)
    }

    @Test func fileInfo() async throws {
        let session = makeSession()
        session.setFileInfo(LogFileInfo(deviceName: "Google Pixel 9", release: "16", apiLevel: 36))
        try await Snapshot.assertSnapshot(of: content(session), named: "session-file-info", size: size)
    }

    // MARK: Find

    /// Every match is highlighted, the first one as the current match.
    @Test func find() async throws {
        let session = makeSession()
        openFind(session, query: "bowl")
        try await waitUntil { session.find.matchCount == 4 }
        session.find.navigate(.next)
        #expect(session.find.currentIndex == 0)
        try await Snapshot.assertSnapshot(of: content(session), named: "session-find", size: findSize)
    }

    @Test func findWithInvalidRegex() async throws {
        let session = makeSession()
        session.find.regex = true
        openFind(session, query: "Bowl(")
        #expect(session.find.error != nil)
        try await Snapshot.assertSnapshot(of: content(session), named: "session-find-error", size: findSize)
    }

    /// Taller by the find bar, so the table does not scroll.
    private var findSize: CGSize { CGSize(width: size.width, height: size.height + 40) }

    /// Unlike `show()`, leaves the focus alone: a blinking caret would change the picture.
    private func openFind(_ session: LogSession, query: String) {
        session.find.isVisible = true
        session.find.query = query
        session.find.applyNow()
    }

    // MARK: Ignore lists

    @Test func ignoredEntries() async throws {
        let session = makeSession(ignoring: ["Choreographer", "OkHttp"])
        #expect(session.ignoredCount == 3)
        try await Snapshot.assertSnapshot(of: content(session), named: "session-ignored", size: size)
    }

    @Test func showingIgnoredEntries() async throws {
        let session = makeSession(ignoring: ["Choreographer", "OkHttp"])
        session.showIgnored = true
        try await waitUntil { session.visibleCount == Fixtures.entries.count }
        try await Snapshot.assertSnapshot(of: content(session), named: "session-showing-ignored", size: size)
    }

    // MARK: Signals

    // `session-light` already shows the badge, the tinted crash rows and the scroller ticks (errors, the jank
    // warning, crashes and ANR).

    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func signalsPopover(appearance: NSAppearance.Name) async throws {
        let session = makeSession()
        #expect(session.signalSummary.fatalText == "2 crashes · 1 ANR")
        #expect(session.signalSummary.warningText == "1 warning")
        try await Snapshot.assertSnapshot(
            of: SignalsPopover(session: session, expanded: [try crashGroupID(session)]),
            named: appearance == .aqua ? "signals-popover-light" : "signals-popover-dark",
            size: SignalsPopover.size,
            appearance: appearance
        )
    }

    /// The filter hides the first crash: its tick and tint go, and the popover greys it out.
    @Test func signalsFiltered() async throws {
        let session = makeSession()
        let groupID = try crashGroupID(session)
        session.filterQuery = "-pid:1234"
        session.applyFilterNow()
        try await waitUntil { session.visibleCount == 6 }
        #expect(session.visibleSignalRows(kinds: SignalKind.fatal).count == 2)
        let view = HStack(spacing: 0) {
            content(session)
                .frame(width: size.width)
            Divider()
            SignalsPopover(session: session, expanded: [groupID])
                .frame(maxHeight: .infinity, alignment: .top)
        }
        try await Snapshot.assertSnapshot(
            of: view,
            named: "session-signals-filtered",
            size: CGSize(width: size.width + 1 + SignalsPopover.size.width, height: size.height)
        )
    }

    /// Process markers: STARTED in the secondary color, a crashed ENDED in red, with only the time beside them.
    @Test func processMarkers() async throws {
        let defaults = UserDefaults.standard
        let saved = defaults.string(forKey: SettingsKey.processMarkers)
        defaults.set(ProcessMarkerScope.all.rawValue, forKey: SettingsKey.processMarkers)
        defer { defaults.set(saved, forKey: SettingsKey.processMarkers) }

        func marker(_ kind: ProcessMarker, _ second: Int) -> LogEntry {
            ProcessMarkerTracker.Marker(pid: 4321, process: Fixtures.app, uid: 10388, marker: kind)
                .entry(at: Fixtures.time(9, 41, second, 0))
        }
        let session = LogSession(source: .file(URL(fileURLWithPath: "/tmp/sample.logcat.txt")), adb: nil, model: AppModel())
        session.show([
            marker(.started, 1),
            Fixtures.entries[4],
            Fixtures.entries[9],
            marker(.ended(.crashed), 4),
            marker(.ended(.forceStopped), 5),
        ], status: .loaded)
        try await waitUntil { session.visibleCount == 5 }
        var options = LogViewOptions.standard
        options.timestampStyle = .time
        try await Snapshot.assertSnapshot(
            of: SessionContent(session: session, fontSize: 12, viewOptions: options, wrapLines: false),
            named: "session-process-markers",
            size: CGSize(width: 1000, height: 260)
        )
    }

    private func crashGroupID(_ session: LogSession) throws -> String {
        try #require(session.signalSummary.groups.first { $0.kind == .crash && $0.count == 2 }).id
    }

    // MARK: Helpers

    private func content(
        _ session: LogSession,
        fontSize: Double = 12,
        showDate: Bool = false,
        wrapLines: Bool = false
    ) -> some View {
        var options = LogViewOptions.standard
        options.timestampStyle = showDate ? .dateTime : .time
        return SessionContent(session: session, fontSize: fontSize, viewOptions: options, wrapLines: wrapLines)
    }

    private func makeSession(status: LogSession.Status = .loaded) -> LogSession {
        makeSession(status: status, model: AppModel())
    }

    private func makeSession(ignoring tags: [String]) -> LogSession {
        let model = AppModel()
        self.model = model
        model.setIgnoredTags(tags)
        // The model keeps the list. Drop the saved copy before anything awaits, so no other test's model reads it.
        UserDefaults.standard.removeObject(forKey: SettingsKey.ignoredTags)
        return makeSession(status: .loaded, model: model)
    }

    private func makeSession(status: LogSession.Status, model: AppModel) -> LogSession {
        let session = LogSession(source: .file(URL(fileURLWithPath: "/tmp/sample.logcat.txt")), adb: nil, model: model)
        session.show(Fixtures.entries, status: status)
        return session
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("Timed out waiting for the session to update")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// A short log covering each level, a stack trace, a marker, an unknown process and a long line, plus
/// signals: skipped frames, an ANR and the same crash twice.
enum Fixtures {
    /// Built in the local time zone so the rendered times are the same on every machine.
    static func time(_ hour: Int, _ minute: Int, _ second: Int, _ millis: Int) -> Double {
        let components = DateComponents(year: 2026, month: 11, day: 10, hour: hour, minute: minute, second: second)
        let date = Calendar(identifier: .gregorian).date(from: components)!
        return date.timeIntervalSince1970 + Double(millis) / 1000
    }

    static let app = "com.example.catnip"

    static let entries: [LogEntry] = [
        LogEntry(timestamp: time(9, 41, 0, 12), pid: 1234, tid: 1234, level: .verbose, tag: "Choreographer",
                 message: "Frame time 16.6 ms", processName: app),
        LogEntry(timestamp: time(9, 41, 0, 105), pid: 1234, tid: 1251, level: .debug, tag: "OkHttp",
                 message: "--> GET https://api.example.com/v1/cats?page=2", processName: app),
        LogEntry(timestamp: time(9, 41, 0, 230), pid: 1234, tid: 1234, level: .info, tag: "ActivityManager",
                 message: "Displayed com.example.catnip/.MainActivity: +412ms", processName: app),
        LogEntry(timestamp: time(9, 41, 1, 7), pid: 812, tid: 840, level: .warn, tag: "PackageManager",
                 message: "Not granting permission android.permission.POST_NOTIFICATIONS", processName: "system_server"),
        LogEntry(timestamp: time(9, 41, 1, 500), pid: 4321, tid: 4321, level: .info, tag: "Zygote",
                 message: "Process 4321 started"),
        LogEntry(timestamp: time(9, 41, 2, 333), pid: 1234, tid: 1251, level: .debug, tag: "CatRepository",
                 message: "Loaded 24 cats from cache in 3 ms; refreshing from the network because the cache is older than 15 minutes and the user pulled to refresh",
                 processName: app),
        LogEntry(timestamp: time(9, 41, 2, 871), pid: 1234, tid: 1234, level: .info, tag: "Choreographer",
                 message: "Skipped 42 frames!  The application may be doing too much work on its main thread.",
                 processName: app),
        LogEntry(timestamp: time(9, 41, 3, 900), pid: 1234, tid: 1234, level: .error, tag: "AndroidRuntime",
                 message: """
                 FATAL EXCEPTION: main
                 java.lang.IllegalStateException: Bowl is empty
                 \tat com.example.catnip.Bowl.serve(Bowl.kt:42)
                 \tat com.example.catnip.MainActivity.onCreate(MainActivity.kt:18)
                 """,
                 processName: app),
        LogEntry(timestamp: time(9, 41, 3, 920), pid: 812, tid: 836, level: .error, tag: "ActivityManager",
                 message: """
                 ANR in com.example.catnip (com.example.catnip/.MainActivity)
                 PID: 1234
                 Reason: Input dispatching timed out (Waiting to send non-key event because the touched window has not finished processing certain input events that were delivered to it over 500.0ms ago.)
                 """,
                 processName: "system_server"),
        LogEntry(timestamp: time(9, 41, 3, 990), pid: 4321, tid: 4321, level: .error, tag: "AndroidRuntime",
                 message: """
                 FATAL EXCEPTION: main
                 java.lang.IllegalStateException: Bowl is empty
                 \tat com.example.catnip.Bowl.serve(Bowl.kt:42)
                 \tat com.example.catnip.MainActivity.onCreate(MainActivity.kt:18)
                 """,
                 processName: app),
        LogEntry.marker("Device disconnected", at: time(9, 41, 4, 0)),
        LogEntry(timestamp: time(9, 41, 9, 450), pid: 1, tid: 1, level: .assert, tag: "init",
                 message: "Reboot requested", processName: "init"),
    ]
}
