import Foundation
import LogcatKit

enum SettingsKey {
    static let adbPath = "adbPath"
    static let maxEntries = "maxEntries"
    static let myPackages = "myPackages"
    static let fontSize = "fontSize"
    static let logcatBuffers = "logcatBuffers"
    static let filterHistory = "filterHistory"
    static let favoriteFilters = "favoriteFilters"
    static let autoOpenSessions = "autoOpenSessions"
    static let showSimulators = "showSimulators"
    /// Soft wrap for sessions opened from now on: each session wraps on its own, and the last value chosen
    /// with View > Soft Wrap (or the toolbar button) becomes the next session's starting point.
    static let wrapLines = "wrapLines"
    static let processMarkers = "processMarkers"
    static let recentWifiHosts = "recentWifiHosts"
    static let recordShowTouches = "recordShowTouches"
    static let filterPrecedenceChecked = "filterPrecedenceChecked"
    static let precedenceChangedFilters = "precedenceChangedFilters"
    /// Lines from the crashing process that Copy Crash Report includes before the crash.
    static let crashReportContextLines = "crashReportContextLines"
    /// An `Editor` raw value: where Open in Editor sends stack frames.
    static let editor = "editor"
    /// Folders searched for the files stack frames name, as paths.
    static let sourceRoots = "sourceRoots"
    /// The Custom editor's URL or command line, with `{file}` and `{line}` placeholders.
    static let customEditorTemplate = "customEditorTemplate"
    static let filterHistoryAutocomplete = "filterHistoryAutocomplete"
    static let ignoredTags = "ignoredTags"
    static let ignoredPackages = "ignoredPackages"
    /// Absent until the user edits it, so the default can follow "my packages".
    static let defaultFilter = "defaultFilter"
    static let mostRecentlyUsedFilterIsDefault = "mostRecentlyUsedFilterIsDefault"
    static let mostRecentlyUsedFilter = "mostRecentlyUsedFilter"
    /// Owned by `UpdateController`, which also reads when it last checked and which version was skipped.
    static let checkForUpdates = UpdateController.Keys.automaticChecks
    /// View options for sessions opened from now on, as `LogViewOptions` JSON. Empty means Standard.
    static let defaultViewOptions = "defaultViewOptions"
    /// The `LogSaveFormat` the Save panel last used. It has no settings UI: the panel remembers it.
    static let saveFormat = "saveFormat"
}

enum Defaults {
    static let maxEntries = 250_000
    static let fontSize = 12.0
    static let crashReportContextLines = 50

    static func register() {
        UserDefaults.standard.register(defaults: [
            SettingsKey.maxEntries: maxEntries,
            SettingsKey.fontSize: fontSize,
            SettingsKey.autoOpenSessions: true,
            SettingsKey.showSimulators: true,
            SettingsKey.wrapLines: false,
            SettingsKey.defaultViewOptions: "",
            SettingsKey.logcatBuffers: "",
            SettingsKey.processMarkers: ProcessMarkerScope.mine.rawValue,
            SettingsKey.recentWifiHosts: [String](),
            SettingsKey.filterPrecedenceChecked: false,
            SettingsKey.filterHistoryAutocomplete: false,
            SettingsKey.mostRecentlyUsedFilterIsDefault: false,
            SettingsKey.recordShowTouches: true,
            SettingsKey.checkForUpdates: true,
            SettingsKey.crashReportContextLines: crashReportContextLines,
            SettingsKey.editor: Editor.androidStudio.rawValue,
            SettingsKey.sourceRoots: [String](),
            SettingsKey.customEditorTemplate: "",
            SettingsKey.saveFormat: LogSaveFormat.logcat.rawValue,
        ])
    }

    static var myPackages: Set<String> {
        let raw = UserDefaults.standard.string(forKey: SettingsKey.myPackages) ?? ""
        return Set(raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init))
    }

    static var processMarkerScope: ProcessMarkerScope {
        ProcessMarkerScope(rawValue: UserDefaults.standard.string(forKey: SettingsKey.processMarkers) ?? "") ?? .mine
    }

    static var logcatBuffers: [String] {
        let raw = UserDefaults.standard.string(forKey: SettingsKey.logcatBuffers) ?? ""
        return raw.split(whereSeparator: { $0 == "," || $0.isWhitespace }).map(String.init)
    }

    static var crashReportContextLinesValue: Int {
        max(0, UserDefaults.standard.integer(forKey: SettingsKey.crashReportContextLines))
    }

    static var editor: Editor {
        UserDefaults.standard.string(forKey: SettingsKey.editor).flatMap(Editor.init(rawValue:)) ?? .androidStudio
    }

    static var customEditorTemplate: String {
        UserDefaults.standard.string(forKey: SettingsKey.customEditorTemplate) ?? ""
    }

    static var sourceRoots: [String] {
        UserDefaults.standard.stringArray(forKey: SettingsKey.sourceRoots) ?? []
    }

    static var maxEntriesValue: Int {
        max(10_000, UserDefaults.standard.integer(forKey: SettingsKey.maxEntries))
    }

    /// The view options new sessions start with: Standard unless the user saved something else.
    static var viewOptions: LogViewOptions {
        LogViewOptions(json: UserDefaults.standard.string(forKey: SettingsKey.defaultViewOptions) ?? "") ?? .standard
    }

    static func setViewOptions(_ options: LogViewOptions) {
        UserDefaults.standard.set(options.json, forKey: SettingsKey.defaultViewOptions)
    }

    /// The saved ignore lists, for code that has no `AppModel` (and for the `.logcat` metadata to read).
    static var ignoreList: IgnoreList {
        let defaults = UserDefaults.standard
        return IgnoreList(
            tags: defaults.stringArray(forKey: SettingsKey.ignoredTags) ?? [],
            packages: defaults.stringArray(forKey: SettingsKey.ignoredPackages) ?? []
        )
    }

    /// The query a new device session starts with.
    static var newSessionFilter: String {
        DefaultFilter.initialQuery(
            configured: UserDefaults.standard.string(forKey: SettingsKey.defaultFilter),
            mostRecentlyUsed: FilterLibrary.mostRecentlyUsed,
            useMostRecent: UserDefaults.standard.bool(forKey: SettingsKey.mostRecentlyUsedFilterIsDefault),
            myPackages: myPackages
        )
    }
}

extension LogViewOptions {
    /// The options as the JSON stored in Settings, with stable key order so equal options save equal text.
    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// Reads Settings JSON. Nil for empty or malformed text, which callers treat as Standard.
    init?(json: String) {
        guard !json.isEmpty, let options = try? JSONDecoder().decode(LogViewOptions.self, from: Data(json.utf8)) else { return nil }
        self = options
    }
}

/// Recent and favorite filter queries, shared by all sessions.
enum FilterLibrary {
    static let historyLimit = 30

    static var history: [String] {
        UserDefaults.standard.stringArray(forKey: SettingsKey.filterHistory) ?? []
    }

    static var favorites: [String] {
        UserDefaults.standard.stringArray(forKey: SettingsKey.favoriteFilters) ?? []
    }

    static func remember(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var items = history.filter { $0 != trimmed }
        items.insert(trimmed, at: 0)
        UserDefaults.standard.set(Array(items.prefix(historyLimit)), forKey: SettingsKey.filterHistory)
    }

    static func isFavorite(_ query: String) -> Bool {
        favorites.contains(query.trimmingCharacters(in: .whitespaces))
    }

    static func toggleFavorite(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var items = favorites
        if let index = items.firstIndex(of: trimmed) {
            items.remove(at: index)
        } else {
            items.append(trimmed)
        }
        UserDefaults.standard.set(items, forKey: SettingsKey.favoriteFilters)
    }

    /// The last query applied in any session, for "use the most recently used filter". Nil until one is applied.
    static var mostRecentlyUsed: String? {
        UserDefaults.standard.string(forKey: SettingsKey.mostRecentlyUsedFilter)
    }

    static func noteMostRecentlyUsed(_ query: String) {
        guard mostRecentlyUsed != query else { return }
        UserDefaults.standard.set(query, forKey: SettingsKey.mostRecentlyUsedFilter)
    }

    static func clearHistory() {
        UserDefaults.standard.removeObject(forKey: SettingsKey.filterHistory)
    }

    /// Marks saved queries whose meaning changed when whitespace got the lowest precedence (0.2). It runs once,
    /// so queries typed after the upgrade are never flagged.
    static func flagPrecedenceChangesOnce() {
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: SettingsKey.filterPrecedenceChecked) else { return }
        defaults.set(true, forKey: SettingsKey.filterPrecedenceChecked)
        let changed = Set(favorites + history).filter(LogFilter.meaningChangedByPrecedence).sorted()
        if !changed.isEmpty {
            defaults.set(changed, forKey: SettingsKey.precedenceChangedFilters)
        }
    }

    /// The flagged queries that are still saved, so removing a favorite or clearing recents drops its flag.
    static var precedenceChanged: Set<String> {
        let flagged = UserDefaults.standard.stringArray(forKey: SettingsKey.precedenceChangedFilters) ?? []
        guard !flagged.isEmpty else { return [] }
        return Set(flagged).intersection(favorites + history)
    }

    static func dismissPrecedenceWarnings() {
        UserDefaults.standard.removeObject(forKey: SettingsKey.precedenceChangedFilters)
    }
}

/// Hosts connected over Wi-Fi by address, newest first, so the Connect over Wi-Fi sheet can offer them again.
enum WirelessHosts {
    static let limit = 10

    static var recent: [String] {
        UserDefaults.standard.stringArray(forKey: SettingsKey.recentWifiHosts) ?? []
    }

    /// `host` is the normalized `host:port` that `adb connect` accepted.
    static func remember(_ host: String) {
        var items = recent.filter { $0 != host }
        items.insert(host, at: 0)
        UserDefaults.standard.set(Array(items.prefix(limit)), forKey: SettingsKey.recentWifiHosts)
    }

    static func forget(_ host: String) {
        UserDefaults.standard.set(recent.filter { $0 != host }, forKey: SettingsKey.recentWifiHosts)
    }
}
