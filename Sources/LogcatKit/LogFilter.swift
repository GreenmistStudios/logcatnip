import Foundation

/// A parsed logcat filter query, using the Android Studio Logcat query syntax.
///
/// Supported terms:
///
/// | Term | Matches |
/// | --- | --- |
/// | `tag:foo` | tag contains `foo` |
/// | `tag=:foo` | tag equals `foo` |
/// | `tag~:fo+` | tag matches the regular expression |
/// | `-tag:foo`, `-tag=:foo`, `-tag~:foo` | negations of the above |
/// | `package:`, `process:`, `message:`, `line:` | same operators, on the package, process name, message, or whole line |
/// | `package:mine` | the packages configured as "my packages" |
/// | `level:WARN` | level is WARN or higher (`V D I W E A` or the full names) |
/// | `age:5m` | logged in the last 5 minutes (`s`, `m`, `h`, `d`) |
/// | `is:crash`, `is:stacktrace` | crash records, records containing a stack trace |
/// | `is:anr`, `is:leak`, `is:jank` | ANRs, leaks (LeakCanary, StrictMode, leaked windows), jank and slow work |
/// | `is:error` (any level name) | exactly that level, where `level:` means that level and above |
/// | `is:firebase` | tag is one of Android Studio's Firebase SDK tags (exact, case-sensitive) |
/// | `pid:123`, `tid:123` | process or thread id |
/// | `name:"My filter"` | names the filter; matches everything |
/// | `foo`, `"foo bar"`, `-foo` | free text: contained (or not) anywhere in the line |
///
/// Precedence follows Android Studio. Whitespace separates terms with the lowest precedence and ANDs them,
/// so `foo bar tag:a | tag:b` means `"foo bar" & (tag:a | tag:b)`. Each whitespace-separated element is an
/// `|`-expression of `&`-expressions (`&` binds tighter than `|`), and parentheses may hold a whole
/// sequence. Among the elements, lone non-negated terms with the same key are ORed: `tag:a tag:b level:W`
/// means `(tag:a | tag:b) & level:W`. `level:` and `is:<level>` share a key, `is:crash`, `is:stacktrace`,
/// `is:anr`, `is:leak` and `is:jank` share one, and `is:firebase` groups with `tag:`. Everything else is ANDed, including negated terms and
/// `package:mine`. Adjacent free-text words join into one phrase: `foo bar` matches `foo bar`. Unquoted
/// values end at whitespace, `&` or `|` (regex values only at whitespace, since `|` is alternation).
public struct LogFilter: Sendable {
    public let query: String
    public let caseSensitive: Bool
    /// The value of a `name:` term, if any.
    public let name: String?
    let root: FilterNode?

    /// Whether any term reads the process or package name, so results can change when names resolve.
    public var dependsOnProcessNames: Bool { root?.dependsOnProcessNames ?? false }
    /// Whether an `age:` term is present, so results change over time.
    public var dependsOnTime: Bool { root?.dependsOnTime ?? false }
    /// True for an empty query.
    public var matchesEverything: Bool { root == nil }

    public init(_ query: String, caseSensitive: Bool = false) throws(FilterError) {
        self.query = query
        self.caseSensitive = caseSensitive
        var parser = FilterParser(located: try FilterLexer.locatedTokens(query), caseSensitive: caseSensitive)
        let parsed = try parser.parse()
        self.root = parsed.root
        self.name = parsed.name
    }

    public static let everything = try! LogFilter("")

    /// Whether `query` filters differently now that whitespace has the lowest precedence. Logcatnip before 0.2
    /// bound whitespace tighter than `&` and `|`, so saved queries that mix them can change meaning.
    /// False for queries that do not parse under the old grammar.
    public static func meaningChangedByPrecedence(_ query: String) -> Bool {
        guard let tokens = try? FilterLexer.tokenize(query) else { return false }
        var legacy = FilterParser(tokens: tokens, caseSensitive: false, grammar: .legacy)
        guard let before = try? legacy.parse() else { return false }
        var current = FilterParser(tokens: tokens, caseSensitive: false, grammar: .androidStudio)
        guard let after = try? current.parse() else { return true }
        return before.root?.canonical != after.root?.canonical
    }

    public func matches(_ entry: LogEntry, context: FilterContext) -> Bool {
        evaluate(entry, context: context) == .shown
    }

    /// Ignore lists apply before the query, but ignored entries are still checked against it so the "N ignored"
    /// count is what showing them would add.
    public func evaluate(_ entry: LogEntry, context: FilterContext) -> FilterOutcome {
        switch entry.kind {
        case .log: break
        case .marker: return .shown
        case .process: return evaluateProcessMarker(entry, context: context)
        }
        // The common case of no query and no lists should not pay for building a subject per entry.
        if root == nil, context.ignoreList.isEmpty { return .shown }
        var subject = FilterSubject(entry: entry, context: context)
        let ignored = subject.isIgnored()
        if let root, !root.evaluate(&subject) { return .filteredOut }
        return ignored ? .ignored : .shown
    }

    /// A process marker answers only to `package:`, `process:` and `pid:` terms, so `-tag:Noisy` or `level:E`
    /// never hides one. The scope setting decides first whether other apps' markers show at all, and an ignored
    /// package's markers are ignored with its lines.
    private func evaluateProcessMarker(_ entry: LogEntry, context: FilterContext) -> FilterOutcome {
        if context.processMarkers == .mine,
           !context.myPackages.contains(LogEntry.packageName(forProcess: entry.processName ?? "")) {
            return .filteredOut
        }
        if root == nil, context.ignoreList.isEmpty { return .shown }
        var subject = FilterSubject(entry: entry, context: context)
        let ignored = subject.isIgnored()
        if let root, !(root.evaluateForProcessMarker(&subject) ?? true) { return .filteredOut }
        return ignored ? .ignored : .shown
    }
}

/// Information a filter needs beyond the entry itself.
public struct FilterContext: Sendable {
    /// pid -> full process name, for entries whose process was not known at ingestion.
    public var processNames: [Int32: String]
    /// Packages that `package:mine` matches. Empty means `package:mine` matches everything.
    public var myPackages: Set<String>
    /// Reference time for `age:`, seconds since 1970.
    public var now: Double
    /// Owners of app uids, for entries whose process was never named.
    public var packages: PackageUIDMap
    /// Which apps' process markers pass. `.mine` with no packages hides them all.
    public var processMarkers: ProcessMarkerScope
    /// Tags and packages hidden before the query applies.
    public var ignoreList: IgnoreList

    public init(
        processNames: [Int32: String] = [:],
        myPackages: Set<String> = [],
        now: Double = Date().timeIntervalSince1970,
        packages: PackageUIDMap = PackageUIDMap(),
        processMarkers: ProcessMarkerScope = .all,
        ignoreList: IgnoreList = IgnoreList()
    ) {
        self.processNames = processNames
        self.myPackages = myPackages
        self.now = now
        self.packages = packages
        self.processMarkers = processMarkers
        self.ignoreList = ignoreList
    }
}

public struct FilterError: Error, Sendable, Equatable, CustomStringConvertible {
    public let message: String
    /// Character offset into the query where the problem starts, when known. Equal to `range?.lowerBound` when
    /// there is a range.
    public let offset: Int?
    /// The characters to underline: the bad value, the unbalanced parenthesis or the dangling operator. Character
    /// offsets, like `offset`; use `FilterTextOffsets` to get UTF-16 ranges for AppKit.
    public let range: Range<Int>?

    public init(_ message: String, offset: Int? = nil) {
        self.message = message
        self.offset = offset
        self.range = nil
    }

    public init(_ message: String, range: Range<Int>) {
        self.message = message
        self.offset = range.lowerBound
        self.range = range
    }

    public var description: String { message }
}

/// The keys a term can filter on.
public enum FilterKey: String, Sendable, CaseIterable {
    case tag
    case package
    case process
    case message
    case line
    case level
    case age
    case `is`
    case name
    case pid
    case tid

    /// Keys that take a text value and support `:`, `=:` and `~:`.
    var isText: Bool {
        switch self {
        case .tag, .package, .process, .message, .line: true
        default: false
        }
    }
}

// MARK: - Lexer

/// How a term compares its value: `tag:` contains, `tag=:` equals, `tag~:` matches a regular expression.
public enum FilterOperator: String, Sendable {
    case contains = ":"
    case exact = "=:"
    case regex = "~:"
}

enum FilterToken: Equatable {
    typealias Operator = FilterOperator

    case leftParen
    case rightParen
    case and
    case or
    case term(key: FilterKey, op: Operator, value: String, negated: Bool, offset: Int)
    case text(value: String, negated: Bool, quoted: Bool, offset: Int)
}

/// A token and the characters it came from, so edits can splice the original query.
struct LocatedToken: Equatable {
    let token: FilterToken
    /// Character offsets into the query, in the same units as `FilterToken` offsets and `FilterError.offset`.
    let range: Range<Int>
    /// For a term, the characters of its value including quotes. Empty for `tag:` with nothing after it.
    var valueRange: Range<Int>?
    /// False for a quoted value or quoted text whose closing quote is missing, so completion knows the cursor
    /// is still inside it.
    var terminated = true
}

/// What the lexer found, and the first problem it ran into.
struct ScanResult {
    var tokens: [LocatedToken]
    /// The first problem, which `FilterLexer.locatedTokens` throws.
    var error: FilterError?
}

enum FilterLexer {
    static func tokenize(_ query: String) throws(FilterError) -> [FilterToken] {
        try locatedTokens(query).map(\.token)
    }

    static func locatedTokens(_ query: String) throws(FilterError) -> [LocatedToken] {
        let result = scan(query)
        if let error = result.error { throw error }
        return result.tokens
    }

    /// Lexes the whole query, recording the first problem instead of stopping at it. Highlighting and completion
    /// need the tokens of a half-typed query, such as `tag:a level: "open`; the filter itself still rejects it.
    static func scan(_ query: String) -> ScanResult {
        let chars = Array(query)
        var tokens: [LocatedToken] = []
        var firstError: FilterError?
        var i = 0
        var openParens = 0

        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace {
                i += 1
                continue
            }
            switch c {
            case "(":
                tokens.append(LocatedToken(token: .leftParen, range: i..<i + 1))
                openParens += 1
                i += 1
                continue
            case ")":
                tokens.append(LocatedToken(token: .rightParen, range: i..<i + 1))
                openParens -= 1
                i += 1
                continue
            case "&":
                let length = (i + 1 < chars.count && chars[i + 1] == "&") ? 2 : 1
                tokens.append(LocatedToken(token: .and, range: i..<i + length))
                i += length
                continue
            case "|":
                let length = (i + 1 < chars.count && chars[i + 1] == "|") ? 2 : 1
                tokens.append(LocatedToken(token: .or, range: i..<i + length))
                i += length
                continue
            default:
                break
            }

            let start = i
            var negated = false
            if c == "-", i + 1 < chars.count, !chars[i + 1].isWhitespace {
                negated = true
                i += 1
            }

            if let (key, op, valueStart) = matchKey(chars, at: i) {
                i = valueStart
                let value: String
                var trailingParens = 0
                var terminated = true
                if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                    let quoteStart = i
                    (value, terminated) = readQuoted(chars, at: &i)
                    if !terminated, firstError == nil {
                        firstError = FilterError("Unterminated quote", range: quoteStart..<chars.count)
                    }
                } else {
                    // Regular expressions use `|` themselves, so only whitespace ends them.
                    let raw = readBare(chars, at: &i, stopAtOperators: op != .regex)
                    (value, trailingParens) = splitTrailingParens(raw, openParens: openParens)
                }
                if value.isEmpty, key != .name, firstError == nil {
                    // Underline the `key:` the user has to finish, including a leading `-`.
                    firstError = FilterError("Missing value for \(key.rawValue)", range: start..<valueStart)
                }
                let term = FilterToken.term(key: key, op: op, value: value, negated: negated, offset: start)
                tokens.append(LocatedToken(
                    token: term,
                    range: start..<i - trailingParens,
                    valueRange: valueStart..<i - trailingParens,
                    terminated: terminated
                ))
                appendRightParens(trailingParens, endingAt: i, to: &tokens, openParens: &openParens)
                continue
            }

            if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                let quoteStart = i
                let (value, terminated) = readQuoted(chars, at: &i)
                if !terminated, firstError == nil {
                    firstError = FilterError("Unterminated quote", range: quoteStart..<chars.count)
                }
                let text = FilterToken.text(value: value, negated: negated, quoted: true, offset: start)
                tokens.append(LocatedToken(token: text, range: start..<i, terminated: terminated))
                continue
            }
            let raw = readBare(chars, at: &i, stopAtOperators: true)
            let (value, trailingParens) = splitTrailingParens(raw, openParens: openParens)
            if !value.isEmpty {
                let text = FilterToken.text(value: value, negated: negated, quoted: false, offset: start)
                tokens.append(LocatedToken(token: text, range: start..<i - trailingParens))
            } else if negated {
                let text = FilterToken.text(value: "-", negated: false, quoted: false, offset: start)
                tokens.append(LocatedToken(token: text, range: start..<start + 1))
            }
            appendRightParens(trailingParens, endingAt: i, to: &tokens, openParens: &openParens)
        }
        return ScanResult(tokens: tokens, error: firstError)
    }

    /// Recognises `key:`, `key=:` and `key~:` at `index`. Returns the key, operator and where the value starts.
    private static func matchKey(_ chars: [Character], at index: Int) -> (FilterKey, FilterToken.Operator, Int)? {
        var j = index
        while j < chars.count, chars[j].isLetter {
            j += 1
        }
        guard j > index, j < chars.count,
              let key = FilterKey(rawValue: String(chars[index..<j]).lowercased())
        else { return nil }
        if chars[j] == ":" {
            return (key, .contains, j + 1)
        }
        if j + 1 < chars.count, chars[j + 1] == ":", key.isText {
            if chars[j] == "=" { return (key, .exact, j + 2) }
            if chars[j] == "~" { return (key, .regex, j + 2) }
        }
        return nil
    }

    /// Reads a quoted value. Without a closing quote it runs to the end of the query.
    private static func readQuoted(_ chars: [Character], at i: inout Int) -> (value: String, terminated: Bool) {
        let quote = chars[i]
        i += 1
        var value = ""
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                value.append(chars[i + 1])
                i += 2
                continue
            }
            if c == quote {
                i += 1
                return (value, true)
            }
            value.append(c)
            i += 1
        }
        return (value, false)
    }

    private static func readBare(_ chars: [Character], at i: inout Int, stopAtOperators: Bool) -> String {
        var value = ""
        while i < chars.count, !chars[i].isWhitespace {
            if stopAtOperators, chars[i] == "&" || chars[i] == "|" {
                break
            }
            if chars[i] == "\\", i + 1 < chars.count {
                value.append(chars[i + 1])
                i += 2
                continue
            }
            value.append(chars[i])
            i += 1
        }
        return value
    }

    /// An unquoted value runs to the next whitespace, so `(tag:a | tag:b)` would read `b)` as the value.
    /// Peel off trailing `)` that close a group opened earlier and are not balanced inside the value itself.
    private static func splitTrailingParens(_ raw: String, openParens: Int) -> (String, Int) {
        var value = Substring(raw)
        var count = 0
        while value.hasSuffix(")"), count < openParens {
            let opens = value.filter { $0 == "(" }.count
            let closes = value.filter { $0 == ")" }.count
            guard closes > opens else { break }
            value = value.dropLast()
            count += 1
        }
        return (String(value), count)
    }

    /// The peeled `)` are the last `count` characters before `end`. An escaped `\)` makes the value one
    /// character shorter than its source, so the spans can be off by one there, but they still end at `end`.
    private static func appendRightParens(_ count: Int, endingAt end: Int, to tokens: inout [LocatedToken], openParens: inout Int) {
        for index in 0..<count {
            let position = end - count + index
            tokens.append(LocatedToken(token: .rightParen, range: position..<position + 1))
            openParens -= 1
        }
    }
}

// MARK: - AST

struct CompiledRegex: @unchecked Sendable {
    // NSRegularExpression is immutable and thread-safe.
    let regex: NSRegularExpression

    func matches(_ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }
}

enum TextMatcher: Sendable {
    case contains(String, caseSensitive: Bool)
    case exact(String, caseSensitive: Bool)
    case regex(CompiledRegex)

    func matches(_ text: String) -> Bool {
        switch self {
        case let .contains(needle, caseSensitive):
            if caseSensitive { return text.contains(needle) }
            if let found = Self.asciiContains(text, needle) { return found }
            return text.range(of: needle, options: [.caseInsensitive, .literal]) != nil
        case let .exact(value, caseSensitive):
            return caseSensitive
                ? text == value
                : text.compare(value, options: [.caseInsensitive, .literal]) == .orderedSame
        case let .regex(regex):
            return regex.matches(text)
        }
    }

    /// Case-insensitive search over bytes. Foundation's costs about a microsecond a call, which dominates a
    /// `tag:` refilter of a million entries. Returns nil when the text or needle leaves ASCII before a match,
    /// so Unicode case folding stays Foundation's.
    static func asciiContains(_ text: String, _ needle: String) -> Bool? {
        var text = text
        var needle = needle
        return text.withUTF8 { haystack in
            needle.withUTF8 { needle -> Bool? in
                guard let first = needle.first else { return false }
                guard first < 0x80 else { return nil }
                let firstLower = lowered(first)
                let count = needle.count
                var index = 0
                while index < haystack.count {
                    let byte = haystack[index]
                    if byte >= 0x80 { return nil }
                    if lowered(byte) == firstLower, index + count <= haystack.count {
                        var offset = 1
                        while offset < count {
                            let expected = needle[offset]
                            if expected >= 0x80 { return nil }
                            let actual = haystack[index + offset]
                            if actual >= 0x80 { return nil }
                            if lowered(actual) != lowered(expected) { break }
                            offset += 1
                        }
                        if offset == count { return true }
                    }
                    index += 1
                }
                return needle.contains { $0 >= 0x80 } ? nil : false
            }
        }
    }

    @inline(__always)
    private static func lowered(_ byte: UInt8) -> UInt8 {
        byte &- 0x41 < 26 ? byte | 0x20 : byte
    }
}

enum TextField: Sendable {
    case tag, package, process, message, line
}

enum FilterPredicate: Sendable {
    case text(TextField, TextMatcher)
    case myPackages
    case minLevel(LogLevel)
    case exactLevel(LogLevel)
    case maxAge(seconds: Double)
    case crash
    case stacktrace
    case signal(SignalKind)
    case firebase
    case pid(Int32)
    case tid(Int32)
    case always

    /// Android Studio's `firebaseTags` (`LogcatFilterParser.kt`), which `is:firebase` matches exactly and
    /// case-sensitively whatever the match-case toggle says.
    static let firebaseTags: Set<String> = [
        "AppInstallOperation", "AppInviteActivity", "AppInviteAgent", "AppInviteAnalytics", "AppInviteLogger",
        "BackgroundTask", "ClassMapper", "Connection", "DataOperation", "EventRaiser", "FA", "FirebaseAppIndex",
        "FirebaseDatabase", "FirebaseInstanceId", "FirebaseMessaging", "FirebaseRemoteConfig", "NetworkRequest",
        "Persistence", "PersistentConnection", "RepoOperation", "RunLoop", "StorageTask", "SyncTree",
        "Transaction", "WebSocket",
    ]
}

indirect enum FilterNode: Sendable {
    case predicate(FilterPredicate)
    case not(FilterNode)
    case and([FilterNode])
    case or([FilterNode])

    var dependsOnProcessNames: Bool {
        switch self {
        case let .predicate(predicate):
            switch predicate {
            case .text(.package, _), .text(.process, _), .text(.line, _), .myPackages: true
            default: false
            }
        case let .not(node): node.dependsOnProcessNames
        case let .and(nodes), let .or(nodes): nodes.contains { $0.dependsOnProcessNames }
        }
    }

    var dependsOnTime: Bool {
        switch self {
        case let .predicate(predicate):
            if case .maxAge = predicate { true } else { false }
        case let .not(node): node.dependsOnTime
        case let .and(nodes), let .or(nodes): nodes.contains { $0.dependsOnTime }
        }
    }

    func evaluate(_ subject: inout FilterSubject) -> Bool {
        switch self {
        case let .predicate(predicate):
            return subject.matches(predicate)
        case let .not(node):
            return !node.evaluate(&subject)
        case let .and(nodes):
            for node in nodes where !node.evaluate(&subject) {
                return false
            }
            return true
        case let .or(nodes):
            for node in nodes where node.evaluate(&subject) {
                return true
            }
            return false
        }
    }

    /// A string that is equal for trees that differ only in how `&` and `|` operands are nested or ordered.
    /// It lets tests and `LogFilter.meaningChangedByPrecedence` compare two parses without evaluating entries.
    var canonical: String {
        switch self {
        case let .predicate(predicate):
            return predicate.canonical
        case let .not(node):
            return "!" + node.canonical
        case let .and(nodes):
            return Self.canonical(operator: "&", of: nodes)
        case let .or(nodes):
            return Self.canonical(operator: "|", of: nodes)
        }
    }

    private static func canonical(operator symbol: String, of nodes: [FilterNode]) -> String {
        var operands: [String] = []
        func collect(_ node: FilterNode) {
            switch (symbol, node) {
            case let ("&", .and(children)), let ("|", .or(children)):
                children.forEach(collect)
            default:
                operands.append(node.canonical)
            }
        }
        nodes.forEach(collect)
        let unique = Set(operands).sorted()
        return unique.count == 1 ? unique[0] : "\(symbol)(\(unique.joined(separator: ",")))"
    }
}

extension TextMatcher {
    var canonical: String {
        switch self {
        case let .contains(value, caseSensitive): "~\(caseSensitive ? "c" : "i"):\(value)"
        case let .exact(value, caseSensitive): "=\(caseSensitive ? "c" : "i"):\(value)"
        case let .regex(regex): "r:\(regex.regex.pattern)"
        }
    }
}

extension FilterPredicate {
    var canonical: String {
        switch self {
        case let .text(field, matcher): "\(field)\(matcher.canonical)"
        case .myPackages: "mine"
        case let .minLevel(level): "level>=\(level.letter)"
        case let .exactLevel(level): "level==\(level.letter)"
        case let .maxAge(seconds): "age<=\(seconds)"
        case .crash: "crash"
        case .stacktrace: "stacktrace"
        case let .signal(kind): "signal=\(kind.rawValue)"
        case .firebase: "firebase"
        case let .pid(pid): "pid=\(pid)"
        case let .tid(tid): "tid=\(tid)"
        case .always: "always"
        }
    }
}

/// Lazily computed views of one entry, so a filter pays only for the fields it reads.
struct FilterSubject {
    let entry: LogEntry
    let context: FilterContext
    private var cachedProcess: String??
    private var cachedLine: String?

    init(entry: LogEntry, context: FilterContext) {
        self.entry = entry
        self.context = context
    }

    mutating func process() -> String? {
        if let cachedProcess { return cachedProcess }
        let value = entry.processName ?? context.processNames[entry.pid]
        cachedProcess = .some(value)
        return value
    }

    /// Whether any package the entry may belong to passes `test`: its process name's package, or, when the
    /// process was never named, each package that owns its uid.
    mutating func anyPackage(_ test: (String) -> Bool) -> Bool {
        if let process = process() { return test(LogEntry.packageName(forProcess: process)) }
        guard let owner = context.packages.owner(for: entry) else { return false }
        return owner.packages.contains(where: test)
    }

    /// Whether the tag or package is on the ignore list. Tags are checked first because they need no lookup.
    mutating func isIgnored() -> Bool {
        let list = context.ignoreList
        if list.isEmpty { return false }
        if list.ignoresTag(entry.tag) { return true }
        guard list.hasPackages else { return false }
        return anyPackage(list.ignoresPackage)
    }

    mutating func line() -> String {
        if let cachedLine { return cachedLine }
        let line = "\(entry.pid)-\(entry.tid) \(entry.tag) \(process() ?? "") \(entry.level.letter) \(entry.message)"
        cachedLine = line
        return line
    }

    mutating func matches(_ predicate: FilterPredicate) -> Bool {
        switch predicate {
        case let .text(field, matcher):
            switch field {
            case .tag: return matcher.matches(entry.tag)
            case .message: return matcher.matches(entry.message)
            case .line: return matcher.matches(line())
            case .process: return process().map(matcher.matches) ?? false
            case .package: return anyPackage(matcher.matches)
            }
        case .myPackages:
            let mine = context.myPackages
            if mine.isEmpty { return true }
            return anyPackage { mine.contains($0) }
        case let .minLevel(level):
            return entry.level >= level
        case let .exactLevel(level):
            return entry.level == level
        case let .maxAge(seconds):
            return entry.timestamp >= context.now - seconds
        case .crash:
            return LogClassifier.isCrash(entry)
        case .stacktrace:
            return LogClassifier.containsStackTrace(entry.message)
        case let .signal(kind):
            guard let match = LogClassifier.signal(for: entry) else { return false }
            return match.kind == kind && match.isAnchor
        case .firebase:
            return FilterPredicate.firebaseTags.contains(entry.tag)
        case let .pid(pid):
            return entry.pid == pid
        case let .tid(tid):
            return entry.tid == tid
        case .always:
            return true
        }
    }
}

// MARK: - Parser

/// Which top-level terms Android Studio ORs together (`getFieldForImplicitOr` in `LogcatFilterParser.kt`).
enum ImplicitOrGroup: Hashable, Sendable {
    case field(TextField)
    case level
    case age
    case `is`
    case pid
    case tid
}

extension FilterPredicate {
    /// The implicit-OR group of a lone, non-negated term. `nil` terms are always ANDed with their neighbors.
    var implicitOrGroup: ImplicitOrGroup? {
        switch self {
        case let .text(field, _): .field(field)
        case .firebase: .field(.tag)
        case .minLevel, .exactLevel: .level
        case .maxAge: .age
        case .crash, .stacktrace, .signal: .is
        case .pid: .pid
        case .tid: .tid
        case .myPackages, .always: nil
        }
    }
}

struct FilterParser {
    /// Which precedence rules to apply.
    enum Grammar {
        /// Whitespace separates terms with the lowest precedence, as in Android Studio.
        case androidStudio
        /// The grammar before 0.2, where whitespace bound tighter than `&` and `|`. Kept only so saved queries
        /// whose meaning changed can be flagged.
        case legacy
    }

    private let tokens: [FilterToken]
    /// Where each token came from, so errors can point at it. Nil when the parser was built from bare tokens.
    private let locations: [LocatedToken]?
    private let caseSensitive: Bool
    private let grammar: Grammar
    private var position = 0
    private(set) var name: String?

    init(tokens: [FilterToken], caseSensitive: Bool, grammar: Grammar = .androidStudio) {
        self.tokens = tokens
        self.locations = nil
        self.caseSensitive = caseSensitive
        self.grammar = grammar
    }

    init(located: [LocatedToken], caseSensitive: Bool, grammar: Grammar = .androidStudio) {
        self.tokens = located.map(\.token)
        self.locations = located
        self.caseSensitive = caseSensitive
        self.grammar = grammar
    }

    /// An error that underlines the token at `index`, when the parser knows where its tokens came from.
    private func error(_ message: String, at index: Int) -> FilterError {
        guard let locations, locations.indices.contains(index) else { return FilterError(message) }
        return FilterError(message, range: locations[index].range)
    }

    /// An error that underlines a term's value, or the whole term when only its offset is known.
    private func valueError(_ message: String, offset: Int, valueRange: Range<Int>?) -> FilterError {
        guard let valueRange else { return FilterError(message, offset: offset) }
        return FilterError(message, range: valueRange)
    }

    mutating func parse() throws(FilterError) -> (root: FilterNode?, name: String?) {
        guard !tokens.isEmpty else { return (nil, nil) }
        switch grammar {
        case .androidStudio:
            let node = try parseQuery()
            // `parseQuery` only stops early at a `)` that closes nothing.
            if position < tokens.count { throw error("Unbalanced )", at: position) }
            return (node.flatMap(simplify), name)
        case .legacy:
            let node = try legacyParseOr()
            if position < tokens.count {
                throw FilterError(tokens[position] == .rightParen ? "Unbalanced )" : "Unexpected input")
            }
            return (simplify(node), name)
        }
    }

    private var current: FilterToken? { position < tokens.count ? tokens[position] : nil }

    // MARK: Android Studio grammar

    /// One parsed element or operand, with what the top level needs to combine it.
    struct Element {
        var node: FilterNode
        /// A lone unquoted, non-negated free-text word. Consecutive ones join into one phrase.
        var phraseWord: String?
        /// A lone non-negated key term. Elements in the same group are ORed, as in Android Studio.
        var orGroup: ImplicitOrGroup?
        /// A lone `name:` term, which names the filter and matches everything.
        var isName = false

        init(node: FilterNode, phraseWord: String? = nil, orGroup: ImplicitOrGroup? = nil, isName: Bool = false) {
            self.node = node
            self.phraseWord = phraseWord
            self.orGroup = orGroup
            self.isName = isName
        }
    }

    /// One whitespace-separated element at the top level of a query, which is what `FilterQueryEditor` replaces
    /// or keeps.
    struct TopLevelElement {
        let element: Element
        /// Indexes into the token array.
        let tokens: Range<Int>
    }

    /// Parses like `parse()` with the Android Studio grammar, but returns the top-level elements uncombined.
    /// An editor has to see them one by one to replace some and keep the rest in the user's own words.
    mutating func parseTopLevelElements() throws(FilterError) -> [TopLevelElement] {
        var result: [TopLevelElement] = []
        while let token = current, token != .rightParen {
            let start = position
            let element = try parseOrExpression()
            result.append(TopLevelElement(element: element, tokens: start..<position))
        }
        if position < tokens.count { throw error("Unbalanced )", at: position) }
        return result
    }

    /// Whitespace-separated elements up to a `)` or the end. Whitespace has the lowest precedence, so each
    /// element is a whole `|`-expression of `&`-expressions.
    private mutating func parseQuery() throws(FilterError) -> FilterNode? {
        var elements: [Element] = []
        while let token = current, token != .rightParen {
            elements.append(try parseOrExpression())
        }
        return combine(elements)
    }

    private mutating func parseOrExpression() throws(FilterError) -> Element {
        let first = try parseAndExpression()
        guard current == .or else { return first }
        var nodes = [first.node]
        while current == .or {
            position += 1
            nodes.append(try parseAndExpression().node)
        }
        return Element(node: .or(nodes))
    }

    private mutating func parseAndExpression() throws(FilterError) -> Element {
        let first = try parsePrimary()
        guard current == .and else { return first }
        var nodes = [first.node]
        while current == .and {
            position += 1
            nodes.append(try parsePrimary().node)
        }
        return Element(node: .and(nodes))
    }

    private mutating func parsePrimary() throws(FilterError) -> Element {
        // Past the end only happens after an operator was consumed, so the dangling one is the token before.
        guard let token = current else { throw error("Expected a term at the end", at: position - 1) }
        switch token {
        case .and, .or, .rightParen:
            throw error("Expected a term", at: position)
        case .leftParen:
            let open = position
            position += 1
            let inner = try parseQuery()
            guard current == .rightParen else { throw error("Missing )", at: open) }
            position += 1
            // `()` is Android Studio's EmptyFilter, which matches everything.
            return Element(node: inner ?? .predicate(.always))
        case let .text(value, negated, quoted, _):
            position += 1
            let contains = FilterNode.predicate(.text(.line, .contains(value, caseSensitive: caseSensitive)))
            if negated { return Element(node: .not(contains)) }
            return Element(node: contains, phraseWord: quoted ? nil : value)
        case let .term(key, op, value, negated, offset):
            let index = position
            position += 1
            if key == .name {
                name = value
                return Element(node: .predicate(.always), isName: true)
            }
            let node = try predicate(key: key, op: op, value: value, offset: offset, valueRange: locations?[index].valueRange)
            if negated { return Element(node: .not(node)) }
            guard case let .predicate(predicate) = node else { return Element(node: node) }
            return Element(node: node, orGroup: predicate.implicitOrGroup)
        }
    }

    /// ANDs the top-level elements the way Android Studio does: lone terms with the same key are ORed (at the
    /// position of the first), adjacent free-text words join into one phrase, and everything else is its own
    /// operand.
    func combine(_ elements: [Element]) -> FilterNode? {
        var slots: [[FilterNode]] = []
        var slotForGroup: [ImplicitOrGroup: Int] = [:]
        var pendingWords: [String] = []

        func flushWords() {
            guard !pendingWords.isEmpty else { return }
            let phrase = pendingWords.joined(separator: " ")
            slots.append([.predicate(.text(.line, .contains(phrase, caseSensitive: caseSensitive)))])
            pendingWords.removeAll()
        }

        for element in elements {
            if let word = element.phraseWord {
                pendingWords.append(word)
                continue
            }
            flushWords()
            if element.isName { continue }
            if let group = element.orGroup {
                if let index = slotForGroup[group] {
                    slots[index].append(element.node)
                } else {
                    slotForGroup[group] = slots.count
                    slots.append([element.node])
                }
            } else {
                slots.append([element.node])
            }
        }
        flushWords()

        let operands: [FilterNode] = slots.map { $0.count == 1 ? $0[0] : .or($0) }
        switch operands.count {
        case 0: return nil
        case 1: return operands[0]
        default: return .and(operands)
        }
    }

    // MARK: Legacy grammar

    private mutating func legacyParseOr() throws(FilterError) -> FilterNode {
        var nodes = [try legacyParseAnd()]
        while current == .or {
            position += 1
            nodes.append(try legacyParseAnd())
        }
        return nodes.count == 1 ? nodes[0] : .or(nodes)
    }

    private mutating func legacyParseAnd() throws(FilterError) -> FilterNode {
        var nodes = [try legacyParseSequence()]
        while current == .and {
            position += 1
            nodes.append(try legacyParseSequence())
        }
        return nodes.count == 1 ? nodes[0] : .and(nodes)
    }

    /// A run of terms with no explicit operator between them.
    private mutating func legacyParseSequence() throws(FilterError) -> FilterNode {
        var groups: [FilterKey: [FilterNode]] = [:]
        var groupOrder: [FilterKey] = []
        var others: [FilterNode] = []
        var pendingText: [String] = []

        func flushText() {
            guard !pendingText.isEmpty else { return }
            others.append(.predicate(.text(.line, .contains(pendingText.joined(separator: " "), caseSensitive: caseSensitive))))
            pendingText.removeAll()
        }

        var sawAny = false
        loop: while let token = current {
            switch token {
            case .or, .and, .rightParen:
                break loop
            case .leftParen:
                position += 1
                let inner = try legacyParseOr()
                guard current == .rightParen else { throw FilterError("Missing )") }
                position += 1
                flushText()
                others.append(inner)
            case let .text(value, negated, quoted, _):
                position += 1
                if negated {
                    flushText()
                    others.append(.not(.predicate(.text(.line, .contains(value, caseSensitive: caseSensitive)))))
                } else if quoted {
                    flushText()
                    others.append(.predicate(.text(.line, .contains(value, caseSensitive: caseSensitive))))
                } else {
                    pendingText.append(value)
                }
            case let .term(key, op, value, negated, offset):
                position += 1
                flushText()
                if key == .name {
                    name = value
                    sawAny = true
                    continue
                }
                let node = try predicate(key: key, op: op, value: value, offset: offset, valueRange: nil)
                if negated {
                    others.append(.not(node))
                } else {
                    if groups[key] == nil { groupOrder.append(key) }
                    groups[key, default: []].append(node)
                }
            }
            sawAny = true
        }
        flushText()

        var nodes: [FilterNode] = groupOrder.map { key in
            let group = groups[key]!
            return group.count == 1 ? group[0] : .or(group)
        }
        nodes += others
        if nodes.isEmpty {
            if sawAny { return .predicate(.always) }
            throw FilterError(current == nil ? "Expected a term at the end" : "Expected a term")
        }
        return nodes.count == 1 ? nodes[0] : .and(nodes)
    }

    private func predicate(
        key: FilterKey,
        op: FilterToken.Operator,
        value: String,
        offset: Int,
        valueRange: Range<Int>?
    ) throws(FilterError) -> FilterNode {
        switch key {
        case .tag, .package, .process, .message, .line:
            if key == .package, op == .contains, value == "mine" {
                return .predicate(.myPackages)
            }
            let field: TextField = switch key {
            case .tag: .tag
            case .package: .package
            case .process: .process
            case .message: .message
            default: .line
            }
            return .predicate(.text(field, try matcher(op: op, value: value, offset: offset, valueRange: valueRange)))
        case .level:
            guard let level = LogLevel(name: value) else {
                throw valueError("Unknown level \"\(value)\". Use VERBOSE, DEBUG, INFO, WARN, ERROR or ASSERT.", offset: offset, valueRange: valueRange)
            }
            return .predicate(.minLevel(level))
        case .age:
            guard let seconds = Self.parseAge(value) else {
                throw valueError("Invalid age \"\(value)\". Use a number followed by s, m, h or d, e.g. age:5m.", offset: offset, valueRange: valueRange)
            }
            return .predicate(.maxAge(seconds: seconds))
        case .is:
            switch value.lowercased() {
            case "crash": return .predicate(.crash)
            case "stacktrace": return .predicate(.stacktrace)
            case "anr": return .predicate(.signal(.anr))
            case "leak": return .predicate(.signal(.leak))
            case "jank": return .predicate(.signal(.performance))
            case "firebase": return .predicate(.firebase)
            default:
                guard let level = LogLevel(name: value) else {
                    throw valueError("Unknown is:\(value). Use is:crash, is:stacktrace, is:anr, is:leak, is:jank, is:firebase or a level such as is:error.", offset: offset, valueRange: valueRange)
                }
                return .predicate(.exactLevel(level))
            }
        case .pid, .tid:
            guard let number = Int32(value) else {
                throw valueError("\(key.rawValue): needs a number", offset: offset, valueRange: valueRange)
            }
            return .predicate(key == .pid ? .pid(number) : .tid(number))
        case .name:
            return .predicate(.always)
        }
    }

    private func matcher(op: FilterToken.Operator, value: String, offset: Int, valueRange: Range<Int>?) throws(FilterError) -> TextMatcher {
        switch op {
        case .contains:
            return .contains(value, caseSensitive: caseSensitive)
        case .exact:
            return .exact(value, caseSensitive: caseSensitive)
        case .regex:
            do {
                let regex = try NSRegularExpression(pattern: value, options: caseSensitive ? [] : [.caseInsensitive])
                return .regex(CompiledRegex(regex: regex))
            } catch {
                throw valueError("Invalid regular expression \"\(value)\"", offset: offset, valueRange: valueRange)
            }
        }
    }

    static func parseAge(_ text: String) -> Double? {
        guard let unit = text.last, let amount = Double(text.dropLast()), amount >= 0 else { return nil }
        switch unit {
        case "s": return amount
        case "m": return amount * 60
        case "h": return amount * 3600
        case "d": return amount * 86400
        default: return nil
        }
    }

    func simplify(_ node: FilterNode) -> FilterNode? {
        if case .predicate(.always) = node { return nil }
        return node
    }
}

// MARK: - Process markers

extension FilterNode {
    /// Evaluates a query against a process marker, which has no tag, message or level: only `package:`,
    /// `process:` and `pid:` terms (and `package:mine`) give an answer, and every other term is neutral (nil).
    /// `not` keeps neutral, `and` / `or` ignore neutral children, and a neutral query shows the marker.
    func evaluateForProcessMarker(_ subject: inout FilterSubject) -> Bool? {
        switch self {
        case let .predicate(predicate):
            switch predicate {
            case .text(.package, _), .text(.process, _), .myPackages, .pid:
                return subject.matches(predicate)
            default:
                return nil
            }
        case let .not(node):
            return node.evaluateForProcessMarker(&subject).map { !$0 }
        case let .and(nodes):
            let results = nodes.compactMap { $0.evaluateForProcessMarker(&subject) }
            return results.isEmpty ? nil : results.allSatisfy { $0 }
        case let .or(nodes):
            let results = nodes.compactMap { $0.evaluateForProcessMarker(&subject) }
            return results.isEmpty ? nil : results.contains(true)
        }
    }
}
