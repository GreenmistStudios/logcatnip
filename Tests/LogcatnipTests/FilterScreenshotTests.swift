import AppKit
import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// The filter field's suggestion list and the syntax help.
@MainActor
@Suite(.serialized)
struct FilterScreenshotTests {
    @Test func filterHelp() async throws {
        try await Snapshot.assertSnapshot(
            of: FilterHelpView(),
            named: "filter-help",
            size: CGSize(width: 560, height: 640)
        )
    }

    @Test func keySuggestions() async throws {
        try await assertSuggestions(for: "", named: "completion-keys")
    }

    /// This session's tags, most frequent first.
    @Test func tagSuggestions() async throws {
        try await assertSuggestions(for: "tag:", named: "completion-tags")
    }

    private func assertSuggestions(for query: String, named name: String) async throws {
        let model = AppModel()
        let session = LogSession(source: .file(URL(fileURLWithPath: "/tmp/sample.logcat.txt")), adb: nil, model: model)
        session.show(Fixtures.entries)
        let suggestions = session.completionSuggestions(query: query, cursor: query.count)
        try #require(!suggestions.isEmpty)

        // The parent is never ordered in, so the panel fills its list without appearing on screen.
        let parent = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        parent.isReleasedWhenClosed = false
        let panel = CompletionPanel()
        panel.show(suggestions, below: .zero, in: parent)
        defer {
            panel.hide()
            panel.close()
            parent.close()
        }
        let size = panel.frame.size
        let list = try #require(panel.contentView)
        panel.contentView = nil
        // The selection is drawn with a material that is not captured and would black out the first row.
        let scrollView = try #require(list.subviews.first as? NSScrollView)
        let table = try #require(scrollView.documentView as? NSTableView)
        table.selectionHighlightStyle = .none
        try await Snapshot.assertSnapshot(of: HostedView(view: list), named: name, size: size)
    }
}

private struct HostedView: NSViewRepresentable {
    let view: NSView

    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}
