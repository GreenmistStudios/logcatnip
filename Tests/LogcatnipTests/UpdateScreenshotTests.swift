import AppKit
import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// The Software Update window, driven by fake services.
@MainActor
@Suite(.serialized)
struct UpdateScreenshotTests {
    @Test func updateAvailable() async throws {
        try await withController { updater in
            #expect(updater.phase == .available(FakeUpdateServices.release))
            try await assertWindow(updater, named: "update-available", height: 360)
        }
    }

    @Test func updateReadyToInstall() async throws {
        try await withController { updater in
            updater.download()
            await updater.waitUntilIdle()
            #expect(updater.phase == .ready(FakeUpdateServices.release, app: FakeUpdateServices.app))
            try await assertWindow(updater, named: "update-ready", height: 180)
        }
    }

    private func assertWindow(_ updater: UpdateController, named name: String, height: CGFloat) async throws {
        // The test runner's own icon depends on the toolchain.
        NSApplication.shared.applicationIconImage = NSImage(
            contentsOf: Snapshot.packageRoot.appending(path: "design/AppIcon.png")
        )
        try await Snapshot.assertSnapshot(
            of: UpdateView().environment(updater),
            named: name,
            size: CGSize(width: 520, height: height)
        )
    }

    /// Runs `body` with a controller that has checked and found the release, on its own defaults.
    private func withController(_ body: (UpdateController) async throws -> Void) async throws {
        let suite = "logcatnip-update-screenshots-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let updater = UpdateController(
            currentVersion: SemanticVersion("0.4.0"), installBlocker: nil, services: FakeUpdateServices(), defaults: defaults
        )
        updater.check(userInitiated: true)
        await updater.waitUntilIdle()
        try await body(updater)
    }
}

private struct FakeUpdateServices: UpdateServices {
    static let app = URL(fileURLWithPath: "/tmp/Logcatnip.app")
    static let release = UpdateRelease(
        version: SemanticVersion(major: 0, minor: 5, patch: 0), tag: "v0.5.0", title: "Logcatnip 0.5.0",
        notes: """
        ## What's Changed
        * feat: open stack frame sources in **Android Studio** or another editor
        * fix: keep `age:` filters refreshing after Restart Logcat
        """,
        pageURL: URL(string: "https://github.com/GreenmistStudios/logcatnip/releases/tag/v0.5.0")!, publishedAt: nil,
        asset: .init(name: "Logcatnip-0.5.0.zip", url: URL(string: "https://example.com/Logcatnip-0.5.0.zip")!, size: 1)
    )

    func newestRelease(newerThan current: SemanticVersion) async throws -> UpdateRelease? { Self.release }
    func prepare(_ release: UpdateRelease, progress: @escaping @Sendable (Double) -> Void) async throws -> URL { Self.app }
    @MainActor func startInstall(of app: URL) throws {}
    func discard(_ app: URL) {}
}
