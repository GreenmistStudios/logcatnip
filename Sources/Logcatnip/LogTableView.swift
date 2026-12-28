import AppKit
import LogcatKit
import SwiftUI

/// The log table. AppKit's NSTableView keeps scrolling smooth with hundreds of thousands of rows, which
/// SwiftUI's Table does not.
struct LogTableView: NSViewRepresentable {
    let session: LogSession
    var fontSize: Double
    var showDate: Bool
    var wrapLines: Bool

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.makeScrollView()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(session: session, fontSize: fontSize, showDate: showDate, wrapLines: wrapLines)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.unbind()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
        enum Column: String, CaseIterable {
            case time, pid, uid, tag, package, process, level, message

            var title: String {
                switch self {
                case .time: "Time"
                case .pid: "PID-TID"
                case .uid: "UID"
                case .tag: "Tag"
                case .package: "Package"
                case .process: "Process"
                case .level: ""
                case .message: "Message"
                }
            }

            var menuTitle: String { self == .level ? "Level" : title }
            var identifier: NSUserInterfaceItemIdentifier { NSUserInterfaceItemIdentifier(rawValue) }
        }

        private var session: LogSession?
        private let tableView = LogNSTableView()
        private let scrollView = LogScrollView()
        private var font: NSFont?
        private var italicFont: NSFont?
        /// Advance of one character in the monospaced font, used to work out wrapped row heights without
        /// laying out text.
        private var charWidth: CGFloat = 7
        /// Height of one line of text in the font.
        private var textLineHeight: CGFloat = 15
        private var wrapLines = false
        /// Characters that fit on one wrapped line of the Message column; heights are recomputed when it changes.
        private var wrapColumns = 0
        private var heightUpdatePending = false
        private var showDate = false
        private var isProgrammaticScroll = false
        /// Width of the widest message line rendered so far; the Message column grows to fit it so long
        /// lines scroll horizontally instead of truncating.
        private var widestMessage: CGFloat = 0
        private var messageWidthUpdatePending = false
        /// Paragraph styles for highlighted (attributed) cells, matching the line breaking of plain cells.
        private let truncatingStyle: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byTruncatingTail
            return style
        }()
        private let wrappingStyle: NSParagraphStyle = {
            let style = NSMutableParagraphStyle()
            style.lineBreakMode = .byCharWrapping
            return style
        }()

        func makeScrollView() -> NSScrollView {
            for column in Column.allCases {
                let tableColumn = NSTableColumn(identifier: column.identifier)
                tableColumn.title = column.title
                tableColumn.headerToolTip = column.menuTitle
                switch column {
                case .time: tableColumn.width = 96
                case .pid: tableColumn.width = 90
                case .uid: tableColumn.width = 64
                case .tag: tableColumn.width = 150
                case .package: tableColumn.width = 190
                case .process: tableColumn.width = 190
                case .level:
                    tableColumn.width = 20
                    tableColumn.minWidth = 20
                    tableColumn.maxWidth = 20
                case .message:
                    tableColumn.width = 800
                    // Sized to its content (see updateMessageColumnWidth), so dragging it would be undone.
                    tableColumn.resizingMask = []
                }
                tableColumn.minWidth = min(tableColumn.minWidth, 20)
                // Hidden unless a saved layout (restored when autosaveName is set below) says otherwise, so
                // layouts saved before these columns existed do not suddenly show them. Android Studio also
                // hides the process column by default.
                if column == .uid || column == .process { tableColumn.isHidden = true }
                tableView.addTableColumn(tableColumn)
            }
            tableView.style = .plain
            tableView.usesAutomaticRowHeights = false
            tableView.allowsMultipleSelection = true
            tableView.allowsColumnReordering = true
            tableView.allowsColumnResizing = true
            tableView.columnAutoresizingStyle = .noColumnAutoresizing
            tableView.intercellSpacing = NSSize(width: 6, height: 0)
            tableView.gridStyleMask = []
            tableView.dataSource = self
            tableView.delegate = self
            tableView.autosaveName = "LogTable"
            tableView.autosaveTableColumns = true
            tableView.copyHandler = { [weak self] in self?.copySelection() }
            tableView.cancelHandler = { [weak self] in
                guard let find = self?.session?.find, find.isVisible else { return false }
                find.hide()
                return true
            }

            let menu = NSMenu()
            menu.delegate = self
            tableView.menu = menu

            let headerMenu = NSMenu()
            headerMenu.delegate = self
            tableView.headerView?.menu = headerMenu

            scrollView.documentView = tableView
            scrollView.hasVerticalScroller = true
            scrollView.hasHorizontalScroller = true
            scrollView.autohidesScrollers = true
            scrollView.borderType = .noBorder
            scrollView.contentView.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(boundsDidChange(_:)),
                name: NSView.boundsDidChangeNotification,
                object: scrollView.contentView
            )
            scrollView.contentView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(viewportDidResize(_:)),
                name: NSView.frameDidChangeNotification,
                object: scrollView.contentView
            )
            return scrollView
        }

        func update(session: LogSession, fontSize: Double, showDate: Bool, wrapLines: Bool) {
            var needsReload = false
            if self.session !== session {
                unbindSession()
                self.session = session
                session.onRowsChanged = { [weak self] change in self?.apply(change) }
                session.find.table = self
                session.find.onChange = { [weak self] change in self?.applyFind(change) }
                needsReload = true
            }
            if font.map({ Double($0.pointSize) }) != fontSize {
                let regular = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
                font = regular
                italicFont = NSFontManager.shared.convert(regular, toHaveTrait: .italicFontMask)
                tableView.rowHeight = ceil(fontSize * 1.5)
                charWidth = ("M" as NSString).size(withAttributes: [.font: regular]).width
                textLineHeight = Self.wrappedLineHeight(regular)
                needsReload = true
            }
            if self.wrapLines != wrapLines {
                self.wrapLines = wrapLines
                scrollView.hasHorizontalScroller = !wrapLines
                if wrapLines {
                    let clipView = scrollView.contentView
                    clipView.scroll(to: NSPoint(x: 0, y: clipView.bounds.origin.y))
                    scrollView.reflectScrolledClipView(clipView)
                }
                needsReload = true
            }
            if self.showDate != showDate {
                self.showDate = showDate
                tableView.tableColumn(withIdentifier: Column.time.identifier)?.width = showDate ? 175 : 96
                updateMessageColumnWidth()
                needsReload = true
            }
            if needsReload {
                resetMessageWidth()
                wrapColumns = currentWrapColumns()
                tableView.reloadData()
                updateMarkers()
                if session.autoScroll { scrollToEnd() }
            }
        }

        func unbind() {
            unbindSession()
            NotificationCenter.default.removeObserver(self)
        }

        private func unbindSession() {
            session?.onRowsChanged = nil
            session?.find.onChange = nil
            session?.find.table = nil
        }

        // MARK: Updates

        private func apply(_ change: LogSession.RowsChange) {
            guard let session else { return }
            switch change {
            case .appended:
                tableView.noteNumberOfRowsChanged()
                updateMarkers()
                if session.autoScroll { scrollToEnd() }
            case let .reloaded(removedFront):
                let selectedIDs = selectedEntryIDs()
                let firstVisible = tableView.rows(in: tableView.visibleRect).location
                // Trimming the front of the buffer keeps the width so the view doesn't jump; a new filter
                // or a clear measures again.
                if removedFront == 0 { resetMessageWidth() }
                tableView.reloadData()
                restoreSelection(selectedIDs)
                updateMarkers()
                if session.autoScroll {
                    scrollToEnd()
                } else if removedFront > 0 {
                    scroll(toRow: max(0, firstVisible - removedFront))
                } else if let firstSelected = tableView.selectedRowIndexes.first {
                    scroll(toRow: firstSelected)
                }
            case .refreshVisible:
                let visible = tableView.rows(in: tableView.visibleRect)
                guard visible.length > 0 else { return }
                tableView.reloadData(
                    forRowIndexes: IndexSet(integersIn: visible.location..<(visible.location + visible.length)),
                    columnIndexes: IndexSet(integersIn: 0..<tableView.numberOfColumns)
                )
            }
        }

        private func selectedEntryIDs() -> Set<Int> {
            guard let session else { return [] }
            var ids = Set<Int>()
            for index in tableView.selectedRowIndexes.prefix(5000) where index < session.rows.count {
                ids.insert(session.rows[index].entryID)
            }
            return ids
        }

        private func restoreSelection(_ ids: Set<Int>) {
            guard let session, !ids.isEmpty else { return }
            var indexes = IndexSet()
            for (index, row) in session.rows.enumerated() where ids.contains(row.entryID) {
                indexes.insert(index)
            }
            tableView.selectRowIndexes(indexes, byExtendingSelection: false)
        }

        func scrollToEnd() {
            let count = tableView.numberOfRows
            guard count > 0 else { return }
            scroll(toRow: count - 1)
        }

        /// Scrolls vertically only, keeping the horizontal offset the user chose.
        private func scroll(toRow row: Int) {
            isProgrammaticScroll = true
            let clipView = scrollView.contentView
            let x = clipView.bounds.origin.x
            tableView.scrollRowToVisible(row)
            if clipView.bounds.origin.x != x {
                clipView.scroll(to: NSPoint(x: x, y: clipView.bounds.origin.y))
                scrollView.reflectScrolledClipView(clipView)
            }
            isProgrammaticScroll = false
        }

        // MARK: Message column width

        private func resetMessageWidth() {
            widestMessage = 0
            updateMessageColumnWidth()
        }

        private func noteMessageWidth(of label: NSTextField) {
            guard !wrapLines else { return }
            let width = ceil(label.attributedStringValue.size().width)
            guard width > widestMessage else { return }
            widestMessage = width
            // Resizing a column while the table is asking for cell views would re-enter layout.
            guard !messageWidthUpdatePending else { return }
            messageWidthUpdatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                messageWidthUpdatePending = false
                updateMessageColumnWidth()
            }
        }

        /// Widens the Message column for a line that has not been rendered yet, using the monospaced advance.
        private func noteMessageWidth(ofLine line: String) {
            let width = ceil(charWidth * CGFloat(Self.columns(line)))
            guard width > widestMessage else { return }
            widestMessage = width
            updateMessageColumnWidth()
        }

        /// Makes the Message column as wide as its widest line, and at least wide enough to fill the view.
        private func updateMessageColumnWidth() {
            guard let message = tableView.tableColumn(withIdentifier: Column.message.identifier) else { return }
            let spacing = tableView.intercellSpacing.width
            let others = tableView.tableColumns.reduce(CGFloat(0)) { sum, column in
                column === message || column.isHidden ? sum : sum + column.width + spacing
            }
            let fill = scrollView.contentView.bounds.width - others - spacing
            // Text fields inset their text by a few points on each side.
            let width = wrapLines ? max(fill, 100) : max(widestMessage + 8, fill, 100)
            if abs(message.width - width) >= 0.5 {
                message.width = width
            }
            if wrapLines { wrapWidthDidChange() }
        }

        // MARK: Wrapping

        /// Characters per wrapped line. Rounds down and leaves room for the text field's insets, so a
        /// row may get a little spare space but its text is never clipped.
        private func currentWrapColumns() -> Int {
            guard let message = tableView.tableColumn(withIdentifier: Column.message.identifier) else { return 1 }
            return max(1, Int((message.width - 8) / charWidth))
        }

        /// Character cells the text takes. Scalars from Hangul Jamo up (CJK, emoji) render about twice as
        /// wide as Latin text, so they count as two; overestimating only leaves a little spare space.
        private static func columns(_ text: String) -> Int {
            var count = 0
            for scalar in text.unicodeScalars {
                count += scalar.value < 0x1100 ? 1 : 2
            }
            return count
        }

        /// Measures what one more line adds to a wrapping label, which can differ from the font's line height
        /// by a point after rounding.
        private static func wrappedLineHeight(_ font: NSFont) -> CGFloat {
            let label = NSTextField(wrappingLabelWithString: "")
            label.font = font
            let bounds = NSRect(x: 0, y: 0, width: 1000, height: 100_000)
            label.stringValue = "a"
            let one = label.cell?.cellSize(forBounds: bounds).height ?? 0
            label.stringValue = Array(repeating: "a", count: 11).joined(separator: "\n")
            let eleven = label.cell?.cellSize(forBounds: bounds).height ?? 0
            return max(1, ceil((eleven - one) / 10))
        }

        private func wrapWidthDidChange() {
            let columns = currentWrapColumns()
            guard columns != wrapColumns else { return }
            wrapColumns = columns
            // Coalesce: a live window resize changes the width many times per frame.
            guard !heightUpdatePending else { return }
            heightUpdatePending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                heightUpdatePending = false
                let count = tableView.numberOfRows
                guard wrapLines, count > 0 else { return }
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0
                    tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<count))
                }
                if session?.autoScroll == true { scrollToEnd() }
            }
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard wrapLines, let session, row < session.rows.count else { return tableView.rowHeight }
            let logRow = session.rows[row]
            guard let entry = session.entry(for: logRow) else { return tableView.rowHeight }
            // Markers add six characters of decoration around the message.
            let length = entry.isMarker
                ? Self.columns(entry.message) + 6
                : Self.columns(Self.line(Int(logRow.line), of: entry.message))
            let lines = max(1, (length + wrapColumns - 1) / wrapColumns)
            guard lines > 1 else { return tableView.rowHeight }
            return tableView.rowHeight + CGFloat(lines - 1) * textLineHeight
        }

        @objc private func viewportDidResize(_ notification: Notification) {
            updateMessageColumnWidth()
        }

        func tableViewColumnDidResize(_ notification: Notification) {
            guard let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn,
                  column.identifier != Column.message.identifier
            else { return }
            updateMessageColumnWidth()
        }

        /// Scrolling away from the bottom stops following new logs; scrolling back to it resumes.
        @objc private func boundsDidChange(_ notification: Notification) {
            guard !isProgrammaticScroll, let session, let document = scrollView.documentView else { return }
            let visible = scrollView.contentView.bounds
            let atBottom = visible.maxY >= document.frame.height - tableView.rowHeight * 1.5
            if session.autoScroll != atBottom {
                session.autoScroll = atBottom
            }
        }

        // MARK: Data source

        func numberOfRows(in tableView: NSTableView) -> Int {
            session?.rows.count ?? 0
        }

        /// Tints every line of an entry that reported a crash or ANR. A set lookup, so scrolling stays cheap.
        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let view = tableView.makeView(withIdentifier: LogRowView.identifier, owner: nil) as? LogRowView ?? LogRowView()
            view.identifier = LogRowView.identifier
            var tinted = false
            if let session, row < session.rows.count {
                tinted = session.isFatalAnchor(session.rows[row].entryID)
            }
            view.isFatal = tinted
            return view
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let session, let tableColumn, let column = Column(rawValue: tableColumn.identifier.rawValue),
                  row < session.rows.count
            else { return nil }
            let logRow = session.rows[row]
            guard let entry = session.entry(for: logRow) else { return nil }

            if entry.isMarker {
                let label = makeLabel(column.identifier)
                if column == .message {
                    setWrapping(label)
                    label.stringValue = "——— \(entry.message) ———"
                    label.font = italicFont ?? label.font
                    label.textColor = entry.kind == .process(.ended(.crashed))
                        ? LogColors.text(for: .error) : .secondaryLabelColor
                    noteMessageWidth(of: label)
                } else {
                    label.stringValue = column == .time ? LogcatTime.format(entry.timestamp, includeDate: showDate) : ""
                    label.textColor = .tertiaryLabelColor
                }
                return label
            }

            let isFirstLine = logRow.line == 0
            if column == .level {
                let cell = makeBadge()
                let badge = cell.badge
                if isFirstLine {
                    badge.isHidden = false
                    badge.stringValue = entry.level.letter
                    badge.backgroundColor = LogColors.badgeBackground(for: entry.level)
                    badge.textColor = LogColors.badgeText(for: entry.level)
                } else {
                    badge.isHidden = true
                }
                return cell
            }

            let label = makeLabel(column.identifier)
            label.toolTip = nil
            switch column {
            case .time:
                label.stringValue = isFirstLine ? LogcatTime.format(entry.timestamp, includeDate: showDate) : ""
                label.textColor = .secondaryLabelColor
            case .pid:
                label.stringValue = isFirstLine ? "\(entry.pid)-\(entry.tid)" : ""
                label.textColor = .secondaryLabelColor
            case .tag:
                label.stringValue = isFirstLine ? entry.tag : ""
                label.textColor = LogColors.tag(entry.tag)
                label.toolTip = isFirstLine ? entry.tag : nil
                if isFirstLine { highlightMatches(in: label, text: entry.tag, row: row, wrapped: false) }
            case .package:
                if isFirstLine { configurePackageCell(label, for: entry, in: session) } else { label.stringValue = "" }
            case .process:
                let process = isFirstLine ? session.processName(for: entry) : nil
                label.stringValue = process ?? ""
                label.textColor = .secondaryLabelColor
                label.toolTip = process
            case .uid:
                label.stringValue = isFirstLine ? entry.uid ?? "" : ""
                label.textColor = .secondaryLabelColor
            case .message:
                setWrapping(label)
                let text = Self.line(Int(logRow.line), of: entry.message)
                label.stringValue = text
                label.textColor = LogColors.text(for: entry.level)
                if !wrapLines, text.count > 120 { label.toolTip = text }
                highlightMatches(in: label, text: text, row: row, wrapped: wrapLines)
                noteMessageWidth(of: label)
            case .level:
                break
            }
            return label
        }

        /// The Package cell shows the app: the process name's package (the base package for a `:remote`
        /// process), else the packages that own the entry's uid, dimmed and in italics because the process
        /// was never seen. Entries nothing resolves keep `pid-N`. Reads the entry directly instead of going
        /// through `resolvedPackage(for:)`, which allocates, because this runs for every visible row.
        private func configurePackageCell(_ label: NSTextField, for entry: LogEntry, in session: LogSession) {
            if let process = session.processName(for: entry) {
                label.stringValue = LogEntry.packageName(forProcess: process)
                label.textColor = .secondaryLabelColor
                label.toolTip = process
            } else if let owner = session.packageOwner(for: entry) {
                label.stringValue = owner.label
                label.textColor = .tertiaryLabelColor
                if let italicFont { label.font = italicFont }
                label.toolTip = "\(owner.label) (via uid \(entry.uid ?? ""); the process was not seen)"
            } else {
                label.stringValue = entry.pid > 0 ? "pid-\(entry.pid)" : ""
                label.textColor = .tertiaryLabelColor
            }
        }

        static func line(_ index: Int, of message: String) -> String {
            if index == 0, !message.contains("\n") { return message }
            var current = 0
            for line in message.split(separator: "\n", omittingEmptySubsequences: false) {
                if current == index { return String(line) }
                current += 1
            }
            return ""
        }

        private func makeLabel(_ identifier: NSUserInterfaceItemIdentifier) -> NSTextField {
            let label: NSTextField
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NSTextField {
                label = reused
            } else {
                label = NSTextField(labelWithString: "")
                label.identifier = identifier
                label.lineBreakMode = .byTruncatingTail
                label.maximumNumberOfLines = 1
                label.cell?.truncatesLastVisibleLine = true
                label.isSelectable = false
            }
            if let font { label.font = font }
            return label
        }

        /// Message labels wrap by character in wrap mode, matching the heights from heightOfRow.
        private func setWrapping(_ label: NSTextField) {
            label.maximumNumberOfLines = wrapLines ? 0 : 1
            label.cell?.wraps = wrapLines
            label.lineBreakMode = wrapLines ? .byCharWrapping : .byTruncatingTail
        }

        private func makeBadge() -> BadgeCellView {
            let cell: BadgeCellView
            if let reused = tableView.makeView(withIdentifier: Column.level.identifier, owner: nil) as? BadgeCellView {
                cell = reused
            } else {
                cell = BadgeCellView()
                cell.identifier = Column.level.identifier
            }
            cell.badgeHeight = tableView.rowHeight
            cell.badge.font = NSFont.monospacedSystemFont(ofSize: (font?.pointSize ?? 12) - 1, weight: .bold)
            return cell
        }

        // MARK: Find

        /// Gives the label an attributed string with every match highlighted. Rows that do not match keep
        /// the plain string, so scrolling past them costs one binary search.
        private func highlightMatches(in label: NSTextField, text: String, row: Int, wrapped: Bool) {
            guard let isCurrent = session?.find.highlight(forRow: row),
                  let ranges = session?.find.ranges(in: text), !ranges.isEmpty
            else { return }
            let attributed = NSMutableAttributedString(string: text, attributes: [
                .font: label.font ?? NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                .foregroundColor: label.textColor ?? NSColor.labelColor,
                .paragraphStyle: wrapped ? wrappingStyle : truncatingStyle,
            ])
            let background = isCurrent ? LogColors.currentFindMatch : LogColors.findMatch
            for range in ranges {
                attributed.addAttributes([.backgroundColor: background, .foregroundColor: LogColors.findMatchText], range: range)
            }
            label.attributedStringValue = attributed
        }

        /// Redraws the visible cells after the matches changed.
        private func applyFind(_ change: FindChange) {
            let visible = tableView.rows(in: tableView.visibleRect)
            if visible.length > 0 {
                var rows = visible.location..<(visible.location + visible.length)
                if case let .rows(changed) = change { rows = rows.clamped(to: changed) }
                let columns = IndexSet([Column.tag, Column.message].map { tableView.column(withIdentifier: $0.identifier) }.filter { $0 >= 0 })
                if !rows.isEmpty, !columns.isEmpty {
                    tableView.reloadData(forRowIndexes: IndexSet(integersIn: rows), columnIndexes: columns)
                }
            }
            updateMarkers()
        }

        /// Refreshes every tick layer. Called whenever rows or find matches change; each source is cached
        /// or kept incrementally, so this costs a few array copies.
        private func updateMarkers() {
            guard let session else { return }
            let find = session.find
            let markers = scrollView.markers
            markers.rowCount = session.rows.count
            markers.setRows(session.errorRows.rows, for: .errors, style: LogColors.errorMarker)
            // Every visible report of a burst gets a tick (an ANR's InputDispatcher and ActivityManager lines),
            // which shows where each was logged and keeps this proportional to the new rows.
            markers.setRows(session.warningAnchorRows.rows, for: .warnings, style: LogColors.warningMarker)
            markers.setRows(session.fatalAnchorRows.rows, for: .fatal, style: LogColors.fatalMarker)
            markers.setRows(find.isActive ? find.results.rows : [], for: .findMatches, style: LogColors.findMarker)
            let current = find.currentRow.flatMap { find.isActive && find.results.contains($0) ? [$0] : nil } ?? []
            markers.setRows(current, for: .currentFindMatch, style: LogColors.currentFindMarker)
        }

        // MARK: Copy and menus

        func copySelection() {
            guard let session else { return }
            let indexes = tableView.selectedRowIndexes
            guard !indexes.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(session.text(forRows: indexes), forType: .string)
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            menu.removeAllItems()
            if menu === tableView.headerView?.menu {
                buildHeaderMenu(menu)
            } else {
                buildRowMenu(menu)
            }
        }

        private func buildHeaderMenu(_ menu: NSMenu) {
            for column in Column.allCases where column != .message {
                guard let tableColumn = tableView.tableColumn(withIdentifier: column.identifier) else { continue }
                let item = NSMenuItem(title: column.menuTitle, action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column.rawValue
                item.state = tableColumn.isHidden ? .off : .on
                menu.addItem(item)
            }
        }

        @objc private func toggleColumn(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? String,
                  let column = tableView.tableColumn(withIdentifier: NSUserInterfaceItemIdentifier(raw))
            else { return }
            column.isHidden.toggle()
            updateMessageColumnWidth()
        }

        private func buildRowMenu(_ menu: NSMenu) {
            guard let session else { return }
            let clicked = tableView.clickedRow
            guard clicked >= 0, clicked < session.rows.count,
                  let entry = session.entry(for: session.rows[clicked])
            else { return }
            if !tableView.selectedRowIndexes.contains(clicked) {
                tableView.selectRowIndexes(IndexSet(integer: clicked), byExtendingSelection: false)
            }

            menu.addItem(item("Copy", #selector(copyRows)))
            menu.addItem(item("Copy Message", #selector(copyMessage), entry.message))
            if let occurrenceID = session.signals.occurrenceID(forEntryID: entry.id),
               let occurrence = session.signals.occurrence(id: occurrenceID) {
                menu.addItem(item(occurrence.kind.copyReportTitle, #selector(copyCrashReport), occurrenceID))
            }
            if let openItem = openSourceItem(line: Self.line(Int(session.rows[clicked].line), of: entry.message)) {
                menu.addItem(.separator())
                menu.addItem(openItem)
            }
            guard entry.kind == .log else { return }

            menu.addItem(.separator())
            let tag = LogSession.quoted(entry.tag)
            menu.addItem(item("Show Only Tag “\(entry.tag)”", #selector(addTerm), "tag=:\(tag)"))
            menu.addItem(item("Hide Tag “\(entry.tag)”", #selector(addTerm), "-tag=:\(tag)"))
            if !entry.tag.isEmpty {
                if session.ignoreList.ignoresTag(entry.tag) {
                    menu.addItem(item("Stop Ignoring Tag “\(entry.tag)”", #selector(stopIgnoringTag), entry.tag))
                } else {
                    menu.addItem(item("Ignore Tag “\(entry.tag)” Everywhere", #selector(ignoreTag), entry.tag))
                }
            }
            if let resolved = session.resolvedPackage(for: entry) {
                for package in resolved.packages {
                    menu.addItem(item("Show Only Package “\(package)”", #selector(addTerm), "package=:\(LogSession.quoted(package))"))
                    menu.addItem(item("Hide Package “\(package)”", #selector(addTerm), "-package=:\(LogSession.quoted(package))"))
                    if session.ignoreList.ignoresPackage(package) {
                        menu.addItem(item("Stop Ignoring Package “\(package)”", #selector(stopIgnoringPackage), package))
                    } else {
                        menu.addItem(item("Ignore Package “\(package)” Everywhere", #selector(ignorePackage), package))
                    }
                }
            }
            menu.addItem(item("Show Only PID \(entry.pid)", #selector(addTerm), "pid:\(entry.pid)"))
            menu.addItem(item("Show Only TID \(entry.tid)", #selector(addTerm), "tid:\(entry.tid)"))
            menu.addItem(item("Show \(entry.level.name) and Above", #selector(setLevel), entry.level.rawValue))
        }

        /// Open in Editor for a stack frame line. Reads the source index as it is: before the first walk has
        /// finished the item resolves on click, and framework frames that aren't in a source folder get no item.
        private func openSourceItem(line: String) -> NSMenuItem? {
            guard let opener = session?.sourceOpener, LogClassifier.isStackFrame(line),
                  let reference = SourceReference(line: line)
            else { return nil }
            let editor = Defaults.editor
            let openTitle = "Open \(reference.displayName) in \(editor.menuName)"
            switch opener.lookup(reference) {
            case nil:
                return reference.isFramework ? nil : item("Set Source Folder…", #selector(showSourceSettings))
            case .pending:
                return item(openTitle, #selector(openSource), reference)
            case let .found(location):
                return item(openTitle, #selector(openSource), location)
            case .notFound:
                guard !reference.isFramework else { return nil }
                let missing = NSMenuItem(title: "\(reference.fileName) not found in source folders", action: nil, keyEquivalent: "")
                missing.isEnabled = false
                return missing
            }
        }

        private func item(_ title: String, _ action: Selector, _ value: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = value
            return item
        }

        @objc private func copyRows() {
            copySelection()
        }

        @objc private func copyMessage(_ sender: NSMenuItem) {
            guard let message = sender.representedObject as? String else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(message, forType: .string)
        }

        @objc private func copyCrashReport(_ sender: NSMenuItem) {
            guard let occurrenceID = sender.representedObject as? Int else { return }
            session?.copyCrashReport(for: occurrenceID)
        }

        @objc private func openSource(_ sender: NSMenuItem) {
            guard let opener = session?.sourceOpener else { return }
            if let location = sender.representedObject as? SourceLocation {
                opener.open(location)
            } else if let reference = sender.representedObject as? SourceReference {
                opener.open(reference)
            }
        }

        @objc private func showSourceSettings() {
            session?.sourceOpener?.showSettings()
        }

        @objc private func addTerm(_ sender: NSMenuItem) {
            guard let term = sender.representedObject as? String else { return }
            session?.addTerm(term)
        }

        @objc private func ignoreTag(_ sender: NSMenuItem) {
            guard let tag = sender.representedObject as? String else { return }
            session?.ignoreTagEverywhere(tag)
        }

        @objc private func stopIgnoringTag(_ sender: NSMenuItem) {
            guard let tag = sender.representedObject as? String else { return }
            session?.stopIgnoringTag(tag)
        }

        @objc private func ignorePackage(_ sender: NSMenuItem) {
            guard let package = sender.representedObject as? String else { return }
            session?.ignorePackageEverywhere(package)
        }

        @objc private func stopIgnoringPackage(_ sender: NSMenuItem) {
            guard let package = sender.representedObject as? String else { return }
            session?.stopIgnoringPackage(package)
        }

        @objc private func setLevel(_ sender: NSMenuItem) {
            guard let raw = sender.representedObject as? Int, let level = LogLevel(rawValue: raw) else { return }
            session?.setMinimumLevel(level)
        }
    }
}

/// Holds the level badge at the top of its row, one line tall, so wrapped rows don't stretch it.
final class BadgeCellView: NSView {
    let badge: NSTextField = {
        let badge = NSTextField(labelWithString: "")
        badge.alignment = .center
        badge.drawsBackground = true
        badge.isBezeled = false
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 3
        return badge
    }()

    var badgeHeight: CGFloat = 18 {
        didSet { if badgeHeight != oldValue { needsLayout = true } }
    }

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        addSubview(badge)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        badge.frame = NSRect(x: 0, y: 0, width: bounds.width, height: min(badgeHeight, bounds.height))
    }
}

/// A table row that can carry the fatal-signal tint under its cells.
final class LogRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("LogRow")

    var isFatal = false {
        didSet { if isFatal != oldValue { needsDisplay = true } }
    }

    override func drawBackground(in dirtyRect: NSRect) {
        super.drawBackground(in: dirtyRect)
        guard isFatal else { return }
        LogColors.fatalRowBackground.setFill()
        bounds.fill(using: .sourceOver)
    }
}

/// Routes Edit > Copy (⌘C) and Esc to the coordinator.
final class LogNSTableView: NSTableView {
    var copyHandler: (() -> Void)?
    /// Called on Esc; returns whether it handled the key (it closes the find bar).
    var cancelHandler: (() -> Bool)?

    override func cancelOperation(_ sender: Any?) {
        if cancelHandler?() == true { return }
        super.cancelOperation(sender)
    }

    @objc func copy(_ sender: Any?) {
        copyHandler?()
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return selectedRow >= 0
        }
        return super.validateUserInterfaceItem(item)
    }
}

extension LogTableView.Coordinator: FindTableNavigating {
    var findAnchor: FindAnchor {
        let selected = tableView.selectedRowIndexes
        if let first = selected.first, let last = selected.last { return .selection(first...last) }
        let visible = tableView.rows(in: tableView.visibleRect)
        if visible.length > 0 { return .viewport(visible.location...(visible.location + visible.length - 1)) }
        return .none
    }

    var selectedRowIndexes: IndexSet { tableView.selectedRowIndexes }

    /// Selects the row alone, stops following new logs, and scrolls it to the vertical centre unless it is
    /// fully visible already. Without wrapping, also scrolls sideways when the first highlight is out of
    /// sight.
    func revealFindMatch(row: Int, highlight: NSRange?) {
        guard let session, row >= 0, row < tableView.numberOfRows else { return }
        session.autoScroll = false
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)

        let clip = scrollView.contentView
        let bounds = clip.bounds
        let insets = clip.contentInsets
        let viewportTop = bounds.minY + insets.top
        let viewportBottom = bounds.maxY - insets.bottom
        let rowRect = tableView.rect(ofRow: row)
        var origin = bounds.origin
        if rowRect.minY < viewportTop || rowRect.maxY > viewportBottom {
            origin.y = rowRect.midY - (viewportBottom - viewportTop) / 2 - insets.top
        }
        if !wrapLines, let highlight, let line = currentMessageLine(row: row) {
            // The Message column is only as wide as the widest line rendered so far, and this line may not
            // have been rendered yet, so widen it first or the scroll would stop at the old edge.
            noteMessageWidth(ofLine: line)
            let column = tableView.column(withIdentifier: Column.message.identifier)
            if column >= 0 {
                let prefix = (line as NSString).substring(to: highlight.location)
                let matched = (line as NSString).substring(with: highlight)
                // The text starts a few points inside its cell.
                let x = tableView.rect(ofColumn: column).minX + 4 + charWidth * CGFloat(Self.columns(prefix))
                let width = charWidth * CGFloat(Self.columns(matched))
                if x < bounds.minX || x + width > bounds.maxX {
                    origin.x = max(0, x - 40)
                }
            }
        }
        guard origin != bounds.origin else { return }
        isProgrammaticScroll = true
        clip.scroll(to: clip.constrainBoundsRect(NSRect(origin: origin, size: bounds.size)).origin)
        scrollView.reflectScrolledClipView(clip)
        isProgrammaticScroll = false
    }

    private func currentMessageLine(row: Int) -> String? {
        guard let session, row < session.rows.count, let entry = session.entry(for: session.rows[row]) else { return nil }
        return Self.line(Int(session.rows[row].line), of: entry.message)
    }

    func focusTable() {
        tableView.window?.makeFirstResponder(tableView)
    }
}
