# AGENTS.md

Guidance for coding agents working on Logcatnip, a native macOS (SwiftUI + AppKit) viewer for Android
logcat. Read `README.md` for user-facing features and the filter reference.

## Commands

```sh
swift build                                  # debug build
swift run Logcatnip                          # run from the terminal
swift test                                   # parser, filter and screenshot tests (what CI runs)
LOGCATNIP_DEVICE_TESTS=1 swift test          # also run device tests; needs adb and an online device
LOGCATNIP_SIMULATOR_TESTS=1 swift test       # also run simulator tests; needs Xcode and a booted simulator
LOGCATNIP_RECORD_SNAPSHOTS=1 swift test      # rewrite the screenshot references
scripts/build-app.sh                         # build build/Logcatnip.app (release, ad-hoc signed)
CONFIG=debug scripts/build-app.sh            # debug app bundle
VERSION=1.2.3 scripts/build-app.sh           # set the bundle version (default: newest vX.Y.Z tag, else 0.0.0)
UNIVERSAL=1 scripts/build-app.sh             # arm64 + x86_64, as the release workflow builds it
SIGN_IDENTITY="Developer ID Application: …" scripts/build-app.sh   # Developer ID + hardened runtime, as releases sign
VERSION=1.2.3 SIGN_IDENTITY=… NOTARY_PROFILE=… scripts/package-release.sh   # notarized DMG + zip (SKIP_NOTARIZE=1 to try)
LOGCATNIP_SIGNING_IDENTITY="Developer ID Application: …" swift test   # also test team pinning with a real certificate
scripts/next-version.sh [--bump auto|patch|minor|major]   # the version the next release would get
```

Debug helpers: `LOGCATNIP_DEBUG=1` prints device and session state to stderr every few seconds;
`LOGCATNIP_FILTER='level:WARN'` sets the filter of new sessions, overriding the default filter. The debug output includes the ignore lists and each session's `ignored=` count.
`LOGCATNIP_FIND='text'` opens the find bar
with that query (the debug output then includes `find=... check=ok|MISMATCH`, a recount from scratch);
`LOGCATNIP_OPEN=/path/a.txt:/path/b.txt` opens log files at launch; the debug report then prints each file's
first and last times as displayed and as saved in `logcat -v long` format (`long=`). `LOGCATNIP_PERF_TESTS=1 swift test
--filter FindPerformance` runs the opt-in find timings on 500,000 rows (`--filter WrapPerformance` times the
line spans). `LOGCATNIP_PERF_TESTS=1 swift test -c release -Xswiftc -enable-testing --filter ScalePerformance` reports
ingest rate, the longest ingest, footprint and refilter times at 1M entries (`ParserPerformance` times `-v long`
parsing); debug builds are too slow to compare, and CI's `benchmarks` job runs every `Performance` suite this way,
report-only. `LOGCATNIP_WIFI_SHEET=qr|code|ip`,
`LOGCATNIP_WIFI_CONNECT=host:port|discovered` and `LOGCATNIP_WIFI_PAIR="host:port|discovered CODE"` drive the
Connect over Wi-Fi flows without clicking; the debug report has a `wireless:` line. With `LOGCATNIP_DEBUG=1` each
session also prints a `table:` line (soft wrap state, the Message
column, the selection, `clipped` and `truncated` counts); `LOGCATNIP_WRAP_TOGGLE=<seconds>` toggles soft wrap
four times and prints it after each (`LOGCATNIP_WRAP_SELECT=middle|end|none|<row>`, `LOGCATNIP_WRAP_RESIZE=<points>`
and `LOGCATNIP_WRAP_KEYS=1` add a selection, a window resize and the arrow keys; `LOGCATNIP_WRAP_KEYS=1`
also prints a `message-scroll` line ending in `pinned=ok`, and `LOGCATNIP_WINDOW_WIDTH=<points>` sets the
window width, since the Message column needs room beside the other columns), and
`LOGCATNIP_SCROLL_BENCH=<pages>` times scrolling in each mode. Use them to check wrapping from a terminal,
since screenshots of the Mac are off limits. `LOGCATNIP_VIEW=standard|compact|cards|<json>` sets the view options
of new sessions and `LOGCATNIP_VIEW_CYCLE=<seconds>` steps the selected session through every style (the card
layout included); `LOGCATNIP_LAYOUT_TOGGLE=1` makes `LOGCATNIP_WRAP_TOGGLE` switch between table and cards;
`LOGCATNIP_CARD_KEYS=1` sends the arrow keys to the table in each layout and prints `card-keys ... check=ok`. With
`LOGCATNIP_DEBUG=1` each session prints its options and the table a `view:` line (column order, `header=`,
on-screen cells or `cards=[...]`, and `check=ok`, a recount of every visible cell, and in cards every row's
height, against the formatter). JSON launch arguments must be
quoted as plist strings: `-defaultViewOptions '"{\"timestampStyle\":\"time\"}"'`.
`LOGCATNIP_UPDATE_CHECK=1` runs Check for Updates… at launch and `LOGCATNIP_UPDATE_INSTALL=1` installs what it finds
without clicking; `LOGCATNIP_UPDATE_FEED=/path/release.json|URL` and `LOGCATNIP_UPDATE_VERSION=0.1.0` point it at a
local feed and fake the running version. With `LOGCATNIP_DEBUG=1` each step logs an `update:` line.
`LOGCATNIP_COMPLETE='tag:Net'` (with
`LOGCATNIP_DEBUG=1`) also prints the suggestions for that query. With `LOGCATNIP_DEBUG=1`,
`LOGCATNIP_RESTART_AFTER=<seconds>` restarts every device session once and `LOGCATNIP_CLOSE_AFTER=<seconds>`
closes every session (both counted from launch); each session line shows `ageRefresh=`, and an
`age refresh ended (<reason>)` line is printed when a session's `age:` refresh stops.
The debug report also has a `file:` line per opened file (format, load progress, first process, device) and
`mainLagMax`, the longest main-thread stall since the last report.
`LOGCATNIP_SAVE=/path/out.logcat` saves the selected session once after `LOGCATNIP_SAVE_DELAY` seconds (default 5),
with `LOGCATNIP_SAVE_FORMAT=logcat|long|threadtime|plainText` and `LOGCATNIP_SAVE_SCOPE=all|visible`; the debug
report then has a `save:` line (format, scope, progress, entries, bytes).

CI (`.github/workflows/ci.yml`, `macos-15`, Xcode 16.4) runs `swift build`, `swift test` and
`scripts/build-app.sh` (universal), and uploads the zipped app as an artifact; on pull requests from this
repository a second job comments the download link. Run all three before you call a change done.
The Screenshots workflow (`.github/workflows/screenshots.yml`, the `xcode-27` runner) compares the screenshot tests with
the `macOS-27` references; a mismatch or a missing reference fails it and uploads `screenshot-differences`.

Releases (`.github/workflows/release.yml`) run on every push to `main`: `scripts/next-version.sh` picks the bump
from the conventional commits since the last `vX.Y.Z` tag (breaking → major, minor before 1.0; `feat` → minor;
`fix`/`perf`/`refactor`/`revert` → patch; anything else → no release), then the workflow tests, builds with
`VERSION` and the Developer ID from the repository secrets, notarizes with `scripts/package-release.sh`, and
publishes a GitHub release with `Logcatnip-X.Y.Z.dmg`, `Logcatnip-X.Y.Z.zip` and a `.sha256` for each. The updater
only reads the zip. Tags are the only version
record; nothing is committed back. The commit type you choose therefore decides the release, so pick it with care.
A Developer ID build only accepts updates signed by its own team (`UpdateInstaller.signingTeam`), so never publish
an ad-hoc signed release once signed ones exist.

## Requirements

- macOS 14+, Swift 6 toolchain (`swift-tools-version: 6.0`, Swift 6 language mode with strict concurrency).
- `adb` is needed only to run the app or the device tests, not to build or run the unit tests.

## Layout

- `Sources/LogcatKit/`: UI-free library. Keep AppKit and SwiftUI out of it.
  - `ADB.swift`: locating adb, `StreamingProcess` (child processes under an `sh` watchdog so they die
    with the app), device tracking, logcat streaming.
  - `Devices.swift`: `adb track-devices` decoding and device properties.
  - `DeviceIdentity.swift`: device identity (serial number, AVD name, mDNS serial), transport kind, and
    matching sessions to transports.
  - `Simctl.swift`, `Simulators.swift`: finding `simctl` without triggering the Xcode install prompt, polling
    booted simulators, and streaming `log stream` from one.
  - `UnifiedLogParser.swift`: `log stream --style ndjson` parsing into `LogEntry`.
  - `Wireless.swift`: mDNS service parsing and tracking (`adb mdns`), the QR pairing payload, `adb pair`,
    `connect` and `disconnect` output, and matching discovered services to devices.
  - `ScreenCapture.swift`: `screencap` screenshots, and screen recordings: WebM through the emulator console
    (`adb emu screenrecord`) or MP4 with `screenrecord` on a device, stopped with SIGINT and pulled, with Show
    Taps restored afterwards.
  - `LogcatParser.swift`, `LogcatTime.swift`: `logcat -v long` and threadtime parsing, and the line
    joining (`RecordMerger`, `LineSplitter`) the chunked reader uses.
  - `LogcatBriefFormat.swift`: `-v brief`, `-v time` and Firebase `L/Tag(pid): message` lines.
  - `LogFileFormat.swift`: file format detection, like Android Studio's `getLogcatFileType`.
  - `LogFileReader.swift`: reads a file in chunks off the main actor and hands it over as events, with
    progress and cancellation.
  - `LogcatFile.swift`: Android Studio `.logcat` JSON (device, filter, messages) and `safeGetFilter`.
  - `LogcatFileWriter.swift`: Gson-exact `.logcat` writing, device descriptions for saving, AVD lookup. Its
    tests compare against files Android Studio itself wrote.
  - `LogSaveFormat.swift`: the save formats, threadtime and plain text lines, suggested file names.
  - `LogFileWriter.swift`: streaming save off the main actor with progress and cancellation.
  - `Bugreport.swift`: bug report text split into system, event and radio logs, and the `adb bugreport`
    zip (extracted with `/usr/bin/unzip`).
  - `LogFileInfo.swift`: device, build and capture time of a saved log, for the status bar.
  - `LogFilter.swift`: the Android Studio filter language (tokenizer, parser, compiled predicates).
  - `FilterQueryEditor.swift`: structural edits for the context menu and level picker (a new term ANDs with the
    whole query), and `LogFilter.levelSelection`, the picker's value read from the parsed filter.
  - `FilterSyntax.swift`: highlighting spans for the filter field (from a lexer that keeps going past errors) and
    `FilterTextOffsets`, which maps `Character` offsets to the UTF-16 offsets AppKit uses.
  - `FilterCompletion.swift`: `completionContext(query:cursor:)` and the suggestions for keys, values and history.
  - `IgnoreList.swift`: `IgnoreList` (global ignored tags and packages), `FilterOutcome` (shown, ignored or filtered
    out, so the status bar can count what the lists hide) and `DefaultFilter` (the query new sessions start with).
  - `PeriodicRefresh.swift`: a main-actor loop for state that goes stale with time (`age:` filters), held weakly
    so it ends with its owner.
  - `ProcessNameResolver.swift`: pid -> process name from `ps` snapshots (and later process start/death
    events), keyed by ingestion order so reused pids and processes that start mid-lookup resolve correctly.
  - `StringInterner.swift`: one shared copy of each long tag, so a million entries don't each allocate theirs.
  - `ProcessEvents.swift`: ActivityManager `Start proc`, `Killing` and `has died` lines and the events
    buffer's `am_proc_start`, `am_proc_died`, `am_kill` and `am_crash` entries, which name a pid before `ps`
    can and mark where processes end.
  - `JDWP.swift`: `adb track-jdwp` decoding and stream: debuggable pids, whose disappearance ends their
    process markers.
  - `ProcessMarkers.swift`: PROCESS STARTED / ENDED markers: which to insert from ActivityManager events,
    crash lines and `ps` snapshot diffs, and the marker filter scope.
  - `PackageUIDs.swift`: `pm list packages -U` parsing, uid -> package map and when to refresh it.
  - `LogEntry.swift`, `LogLevel.swift`, `LogClassifier.swift`: the model, levels, crash and stack trace
    detection.
  - `LogSignal.swift`, `CrashSignature.swift`: signal rules (crashes, native crashes, ANRs, out of memory, leaks,
    jank) as data, and the signatures that group identical occurrences.
  - `SignalIndex.swift`: a session's signal occurrences and groups, kept across appends and front trims, with
    native crash and ANR bursts collapsed into one occurrence.
  - `CrashReport.swift`: the Markdown report Copy Crash Report writes (heading, app and device table, log
    context), and which entries lead up to an occurrence.
  - `AppVersion.swift`: `dumpsys package` parsing for the report's version, target SDK and installer.
  - `LogFinder.swift`: find-in-results queries (plain, regex, whole word) and the rows they match.
  - `FindResults.swift`: matching row indexes kept across appends, front trims and resets, and the
    next/previous jump targets.
  - `IncrementalRowIndex.swift`: row indexes of the entries a predicate picks (errors) or the caller inserts
    (signal anchors), kept across appends, front trims and refilters.
  - `SourceLocator.swift`: Open in Editor's file lookup (source folders indexed by file name, ranked by package
    path) and the launch URL or command for each editor.
  - `ScrollMarkerLayout.swift`: pixel runs for scroller tick marks (find, errors and signals).
  - `MessageLines.swift`: per-line spans and display widths of a message, computed once per row so the
    table sizes wrapped rows and the Message column without touching the text.
  - `ViewportAnchor.swift`: which row to hold still, and where to scroll, when row heights change.
  - `MessageScroll.swift`: the Message column's sideways offset and the per-gesture axis lock, so only the
    message scrolls sideways while the other columns stay in place.
  - `LogViewOptions.swift`: a session's view (columns, timestamp and PID style, widths, hide repeated, tag
    colors, table or card layout), the Standard and Compact presets (which ignore the layout), and lenient
    JSON for the saved default. `LogcatTime` formats the timestamp styles.
  - `LogLineFormatter.swift`: the text of every cell, of a copied line and of a card for a set of view
    options, so the table, Copy and the card layout agree.
  - `LogCardLayout.swift`: card geometry (row heights, wrap width) as plain arithmetic.
  - `CardNavigation.swift`: which rows ↑/↓ select in the card layout (whole entries).
  - `SoftwareUpdate.swift`: `SemanticVersion`, the GitHub Releases feed, and the updater's download, SHA-256 and
    bundle checks, and the shell that swaps the app after it quits.
  - `UpdateController.swift`: the update flow (check, skip, daily schedule, download, install) as a
    `@MainActor @Observable` state machine over `UpdateServices`, so tests drive it with fakes.
- `Sources/Logcatnip/`: the app.
  - `AppModel.swift`: `@MainActor @Observable` root state: adb, devices, sessions.
  - `LogSession.swift`: one logcat stream per session: buffer, filter, pause state.
  - `FilterField.swift`: the filter field, a single-line `NSTextView` (TextKit 1) that colors the query, underlines
    the failing token and drives completion from the keyboard. `CompletionPanel.swift` is its suggestion popup.
  - `FileLoader.swift`: loads one log file into its sessions (one per bug report buffer) and exposes
    progress and Cancel for the status bar.
  - `FileSaver.swift`: one save of a session to a file, with the same progress and Cancel.
  - `LogTableView.swift`: `NSViewRepresentable` around `NSTableView`. The table is AppKit on purpose,
    because SwiftUI lists do not scroll smoothly with hundreds of thousands of rows. Its card layout code
    sits in the `// MARK: Cards` section.
  - `LogCardViews.swift`: the card layout's cell view (header, message, footer) and row view (the card
    background across the rows of one entry).
  - `FindController.swift`, `FindBar.swift`: the find bar, its state, and incremental off-main scans.
  - `ScrollMarkers.swift`: the tick marks drawn over the table's vertical scroller, one layer per kind of
    mark. `LogScrollView` also places the Message column's scroller.
  - `MessageScroller.swift`: the clipping Message cell and the Message column's own horizontal scroller.
  - `SignalsPopover.swift`: the status bar's crash badge, its popover of signal groups, and the occurrence
    context menu (`SignalOccurrenceMenu`).
  - `SourceOpener.swift`: the source folders, their `SourceLocator`, and launching the chosen editor.
  - `LogColors.swift`: level and per-tag colors, close to Android Studio's, for light and dark mode.
  - `WirelessModel.swift`, `WirelessConnectView.swift`, `QRCodeImage.swift`: the Connect over Wi-Fi sheet,
    its QR code, and the sidebar's Discovered list.
  - `ScreenCaptureController.swift`, `ScreenCaptureViews.swift`: a session's Screenshot and Screen Record
    buttons, the screenshot preview sheet, the status bar's recording timer, and the save panels.
  - `Settings.swift`, `SettingsView.swift`: `SettingsKey` / `Defaults` (UserDefaults) and the settings UI.
  - `ViewOptionsView.swift`: the Modify View form and sheet, the preset picker and menu items.
  - `Updater.swift`: wires `UpdateController` to the bundle and the `LOGCATNIP_UPDATE_*` hooks, the Software Update
    window and the Check for Updates… command.
- `Tests/LogcatKitTests/`: Swift Testing (`import Testing`, `@Suite`, `@Test`, `#expect`). `Fixtures/` holds
  `-v long -v epoch -v uid` logs in real device wording, loaded with `Bundle.module`. Device tests
  are gated on `LOGCATNIP_DEVICE_TESTS=1`. Update tests never touch the network: `UpdateTestSupport.swift` has a
  `MockURLProtocol` (one host per test, so parallel suites don't collide) and builds signed fake app bundles.
- `Tests/LogcatnipTests/`: screenshot tests of the app (it `@testable import`s the executable target).
  `Snapshot.swift` renders a SwiftUI view in an offscreen window at 2x and compares it with
  `__Snapshots__/macOS-<major>/<name>.png`; mismatches write `.actual.png` and `.diff.png` files to
  `.build/snapshot-failures/`. `SessionScreenshotTests.swift` holds the fixture log;
  the other suites cover the filter field, sidebar, Wi-Fi sheet, updates, settings and screen capture.
- `scripts/install.sh`: the `curl | bash` installer in the README. It installs the latest (or `LOGCATNIP_VERSION`)
  release without quarantine, so Gatekeeper doesn't block it (that matters for the ad-hoc releases before 0.4).
  Keep it working with macOS's bash 3.2 and the release asset names in `release.yml`; CI installs the latest
  release with it.
- `scripts/next-version.sh`: the next release version from conventional commits, for the release workflow.
- `scripts/build-app.sh`: assembles the `.app` bundle and writes `Info.plist` inline (bundle id
  `studio.greenmist.logcatnip`). Add new bundle resources, such as an app icon, here. With `SIGN_IDENTITY` it signs
  with the hardened runtime; if the app ever needs an entitlement, pass `--entitlements` here.
- `scripts/package-release.sh`: checks a Developer ID build, makes the DMG (app + Applications link), notarizes it
  with `notarytool`, staples the DMG and the app, and zips the stapled app for the updater.
- `design/`: the app icon. `render-icons.swift` draws the concepts into `icons/` and the chosen one into
  `AppIcon.png`, which `scripts/build-app.sh` turns into `AppIcon.icns` with `sips` and `iconutil`. To
  change the icon, edit the script, run `swift design/render-icons.swift`, and commit the PNGs.

## Conventions

- Parsing, filtering and adb logic go in `LogcatKit` with unit tests. The app target only has screenshot
  tests, so keep logic out of views where you can.
- For a visible UI change, add or update a screenshot test, open the recorded PNG and check it before you
  commit it. References are per macOS major version: a missing one is recorded and fails the test once
  (CI only records). Re-record intended changes with `LOGCATNIP_RECORD_SNAPSHOTS=1` and review the PNG diff.
  Views rendered in tests take settings as values (see `SessionContent`) rather than reading
  `@AppStorage`. Blur materials, such as the table header's, are not captured, so size views so the
  table does not scroll.
- Testing UI changes: before you push a change to views, the table or anything they draw, run the
  screenshot tests the way the Screenshots workflow does, `env -u CI swift test --filter LogcatnipTests`
  (with `CI` set, a missing reference records and passes). Open every PNG you recorded and check that the
  first rows are visible below the header and that no rows overlap. A scrolled or half-laid-out render
  passes on your Mac and then fails on the runner by a few hundred pixels. Work a view defers on purpose,
  such as the wrapped table's 250 ms height pass, needs `settle:` in `Snapshot.assertSnapshot`. After
  pushing, check the Screenshots run with `gh pr checks`; if it fails, download `screenshot-differences`
  (`gh run download <run-id>`) and read the `.diff.png` before re-recording. A failure the PR didn't cause
  usually means a flaky test; fix it rather than re-recording it to match the runner.
- Use Swift Testing for new tests, not XCTest. Write a failing test first for parser and filter bugs.
- Mark public `LogcatKit` types `Sendable`. Use `@unchecked Sendable` only for lock-guarded boxes, and
  explain the locking in a comment.
- UI state is `@MainActor @Observable`. Use `@ObservationIgnored` for tasks and caches.
- Long-running child processes must use `StreamingProcess(..., stopsWithParent: true)` so they do not
  outlive the app.
- New settings get a key in `SettingsKey` and a default in `Defaults.register()`; read them with
  `@AppStorage` in views.
- The filter language must match Android Studio's Logcat behavior. When you change it, update the
  filter reference table in `README.md` and add tests in `FilterTests.swift`.
- Keep the table fast: avoid per-row allocations and work in `tableView(_:viewFor:row:)` and
  `heightOfRow`, and test with large buffers (`maxEntries` defaults to 250,000).
- Write doc comments that explain why, not what. Match the existing style: short `///` summaries and no
  banner comments.
- Avoid new dependencies. The package has none.

## Git

- Default branch: `main`. Remote: `GreenmistStudios/logcatnip`; use the `geoff-powell` gh account.
- Commit subjects use conventional commits: `feat: ...`, `fix: ...`, lowercase and imperative. Reference
  issues in the body (`Fixes #8.`).
- Other agents may have uncommitted work in the tree. Stage only your own files.
- Pull requests that change visible UI include screenshots in the description, before and after when
  something existing changed. The screenshot test PNGs in `Tests/LogcatnipTests/__Snapshots__/` work for
  this. Skip it for changes with nothing to see.
