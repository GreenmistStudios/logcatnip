import LogcatKit
import SwiftUI

/// Screenshot and Screen Record toolbar buttons. Screen Record holds a menu with its options, like Clear.
struct ScreenCaptureButtons: View {
    let capture: ScreenCaptureController
    @AppStorage(SettingsKey.recordShowTouches) private var showTouches = true

    var body: some View {
        Button {
            capture.takeScreenshot()
        } label: {
            Label("Screenshot", systemImage: "camera")
        }
        .help("Take a screenshot of the device (⌥⌘S)")
        .disabled(capture.isTakingScreenshot || !capture.canCapture)

        if capture.isRecording {
            Button {
                capture.stopRecording()
            } label: {
                Label("Stop Recording", systemImage: "stop.circle.fill")
                    .foregroundStyle(.red)
            }
            .help("Stop recording and save the video (⌥⌘R)")
            .disabled(!capture.canStopRecording)
        } else {
            Menu {
                Toggle("Show Taps", isOn: $showTouches)
                Text("Emulators record WebM, devices MP4, up to 3 minutes")
            } label: {
                Label("Screen Record", systemImage: "record.circle")
            } primaryAction: {
                capture.startRecording()
            }
            .help("Record the device screen (⌥⌘R). Hold for options.")
            .disabled(!capture.canCapture)
        }
    }
}

/// The status bar's red dot and timer while recording.
struct RecordingIndicator: View {
    var elapsed: TimeInterval
    var limit = ScreenRecordOptions.maxTimeLimit
    var onStop: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "record.circle.fill")
                .foregroundStyle(.red)
            Text("Recording \(Self.format(elapsed)) / \(Self.format(TimeInterval(limit)))")
                .monospacedDigit()
            Button("Stop", action: onStop)
                .buttonStyle(.borderless)
                .controlSize(.small)
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

/// The screenshot preview, with Copy and Save, like Android Studio's screenshot dialog.
struct ScreenshotPreview: View {
    let screenshot: ScreenCaptureController.Screenshot
    var onCopy: () -> Void
    var onSave: () -> Void
    var onClose: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Text(screenshot.deviceName)
                    .font(.headline)
                Spacer()
                Text(pixelSize)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Image(nsImage: screenshot.image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fit)
                .overlay(Rectangle().strokeBorder(Color(nsColor: .separatorColor)))
                .frame(maxWidth: 640, maxHeight: 560)
            HStack {
                Text(screenshot.fileName)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Button("Close", action: onClose)
                    .keyboardShortcut(.cancelAction)
                Button("Copy", action: onCopy)
                Button("Save…", action: onSave)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 360)
    }

    private var pixelSize: String {
        let rep = screenshot.image.representations.first
        let width = rep?.pixelsWide ?? Int(screenshot.image.size.width)
        let height = rep?.pixelsHigh ?? Int(screenshot.image.size.height)
        return "\(width) × \(height)"
    }
}

/// Shows the screenshot sheet and capture errors for a session.
struct ScreenCapturePresenter: ViewModifier {
    @Bindable var capture: ScreenCaptureController

    func body(content: Content) -> some View {
        content
            .sheet(item: $capture.screenshot) { screenshot in
                ScreenshotPreview(
                    screenshot: screenshot,
                    onCopy: {
                        CapturePanels.copy(screenshot)
                        capture.screenshot = nil
                    },
                    onSave: {
                        if CapturePanels.saveScreenshot(screenshot) { capture.screenshot = nil }
                    },
                    onClose: { capture.screenshot = nil }
                )
            }
            .alert(
                "Screen Capture",
                isPresented: Binding(get: { capture.errorMessage != nil }, set: { if !$0 { capture.errorMessage = nil } }),
                presenting: capture.errorMessage
            ) { _ in
                Button("OK") {}
            } message: { message in
                Text(message)
            }
    }
}
