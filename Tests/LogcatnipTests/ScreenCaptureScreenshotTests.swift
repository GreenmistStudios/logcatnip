import AppKit
import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// The screenshot preview sheet and the recording timer in the status bar.
@MainActor
@Suite(.serialized)
struct ScreenCaptureScreenshotTests {
    @Test(arguments: [NSAppearance.Name.aqua, .darkAqua])
    func screenshotPreview(appearance: NSAppearance.Name) async throws {
        let screenshot = try makeScreenshot()
        try await Snapshot.assertSnapshot(
            of: ScreenshotPreview(screenshot: screenshot, onCopy: {}, onSave: {}, onClose: {}),
            named: appearance == .aqua ? "screenshot-preview-light" : "screenshot-preview-dark",
            size: CGSize(width: 480, height: 400),
            appearance: appearance
        )
    }

    @Test func recordingIndicator() async throws {
        #expect(RecordingIndicator.format(75.9) == "1:15")
        try await Snapshot.assertSnapshot(
            of: RecordingIndicator(elapsed: 75, onStop: {}).font(.caption).padding(6),
            named: "recording-indicator",
            size: CGSize(width: 220, height: 30)
        )
    }

    /// A phone-shaped 540×1080 PNG: a status bar, an app bar and a few list rows.
    private func makeScreenshot() throws -> ScreenCaptureController.Screenshot {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 540, pixelsHigh: 1080, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(srgbRed: 0.98, green: 0.98, blue: 1, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: 540, height: 1080).fill()
        NSColor(srgbRed: 0.24, green: 0.33, blue: 0.75, alpha: 1).setFill()
        NSRect(x: 0, y: 920, width: 540, height: 160).fill()
        NSColor(srgbRed: 0.85, green: 0.87, blue: 0.95, alpha: 1).setFill()
        for row in 0..<6 {
            NSBezierPath(roundedRect: NSRect(x: 24, y: 780 - row * 130, width: 492, height: 110), xRadius: 16, yRadius: 16).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        let data = try #require(rep.representation(using: .png, properties: [:]))
        let image = try #require(NSImage(data: data))
        return ScreenCaptureController.Screenshot(
            image: image, data: data, date: Date(timeIntervalSince1970: 1_796_898_930), deviceName: "Pixel 8 Pro",
            timeZone: try #require(TimeZone(identifier: "UTC"))
        )
    }
}
