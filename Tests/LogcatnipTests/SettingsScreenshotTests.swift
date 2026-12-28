import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// Sections of Settings that take their values as arguments.
@MainActor
@Suite struct SettingsScreenshotTests {
    /// The custom editor is selected so its template field shows.
    @Test func sourceCodeSettings() async throws {
        let view = Form {
            SourceCodeSettings(
                editor: .constant(.custom),
                customTemplate: .constant("zed {file}:{line}"),
                roots: ["/Users/me/AndroidStudioProjects/Logcatnip Sample", "/Users/me/src/aosp/frameworks/base"],
                add: {},
                remove: { _ in }
            )
        }
        .formStyle(.grouped)
        .frame(width: 520)
        try await Snapshot.assertSnapshot(
            of: view,
            named: "settings-source-code",
            size: CGSize(width: 520, height: 400)
        )
    }

    @Test func ignoreLists() async throws {
        let view = Form {
            Section("Filtering") {
                IgnoreListEditor(
                    title: "Ignored tags", prompt: "Add a tag", values: ["Choreographer", "OkHttp"], onChange: { _ in }
                )
                IgnoreListEditor(title: "Ignored packages", prompt: "Add a package", values: [], onChange: { _ in })
            }
        }
        .formStyle(.grouped)
        .frame(width: 520)
        try await Snapshot.assertSnapshot(
            of: view,
            named: "settings-ignore-lists",
            size: CGSize(width: 520, height: 300)
        )
    }
}
