import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// The sidebar's Discovered and Sessions sections, and what the window shows without a session.
/// `SimulatorScreenshotTests` covers the device rows.
@MainActor
@Suite(.serialized)
struct SidebarScreenshotTests {
    @Test func sessionsAndDiscoveredDevices() async throws {
        let model = AppModel(wireless: WirelessModel(services: [WirelessFixtures.connectable], recentHosts: []))
        func addSession(_ name: String, status: LogSession.Status) -> LogSession {
            let session = model.addFileSession(url: URL(fileURLWithPath: "/tmp/\(name)"), section: .main)
            session.show(Fixtures.entries, status: status)
            return session
        }
        _ = addSession("live.logcat", status: .streaming)
        addSession("paused.logcat", status: .streaming).isPaused = true
        addSession("crash.logcat", status: .loaded).filterQuery = "is:crash"
        _ = addSession("broken.logcat", status: .failed("Not a log file"))
        try await Snapshot.assertSnapshot(
            of: SidebarView().environment(model),
            named: "sidebar-sessions",
            size: CGSize(width: 260, height: 360)
        )
    }

    @Test func noDevices() async throws {
        try await Snapshot.assertSnapshot(
            of: EmptyStateView().environment(AppModel()),
            named: "empty-no-devices",
            size: CGSize(width: 600, height: 300)
        )
    }

    @Test func noSessionSelected() async throws {
        let model = AppModel()
        model.updateSimulators([SimulatorFixtures.simulator])
        try await Snapshot.assertSnapshot(
            of: EmptyStateView().environment(model),
            named: "empty-no-session",
            size: CGSize(width: 600, height: 300)
        )
    }
}
