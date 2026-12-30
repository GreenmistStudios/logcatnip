import Foundation
import LogcatKit
import SwiftUI
import Testing
@testable import Logcatnip

/// Each tab of the Connect over Wi-Fi sheet, without adb.
@MainActor
@Suite(.serialized)
struct WirelessScreenshotTests {
    @Test func qrCode() async throws {
        try await assertSheet(tab: .qrCode, named: "wifi-qr-code")
    }

    /// A device offering to pair, and the error for a code that is too short.
    @Test func pairingCode() async throws {
        try await assertSheet(tab: .pairingCode, named: "wifi-pairing-code") { wireless in
            wireless.pair(code: "123", service: WirelessFixtures.pairing, manualAddress: "")
        }
    }

    @Test func ipAddress() async throws {
        try await assertSheet(tab: .ipAddress, named: "wifi-ip-address")
    }

    private func assertSheet(
        tab: WirelessModel.Tab, named name: String, prepare: (WirelessModel) -> Void = { _ in }
    ) async throws {
        let wireless = WirelessModel(
            services: [WirelessFixtures.pairing, WirelessFixtures.connectable],
            qrCode: QRPairingCode(serviceName: "studio-AbC123xyz0", password: "catnip123456"),
            recentHosts: ["192.168.1.20:5555", "10.0.0.7:37155"]
        )
        wireless.tab = tab
        prepare(wireless)
        try await Snapshot.assertSnapshot(
            of: WirelessConnectView().environment(AppModel(wireless: wireless)),
            named: name,
            size: CGSize(width: 520, height: 500)
        )
    }
}

enum WirelessFixtures {
    static let pairing = MdnsService(
        instance: "adb-35121FDJH000R8-xyMD0H", type: MdnsService.pairingType, ipv4: "192.168.1.20", port: 37155,
        givenName: "Pixel 9"
    )
    static let connectable = MdnsService(
        instance: "adb-R5CT1234ABC-a1B2c3", type: MdnsService.tlsConnectType, ipv4: "192.168.1.21", port: 41235,
        givenName: "Galaxy S24"
    )
}
