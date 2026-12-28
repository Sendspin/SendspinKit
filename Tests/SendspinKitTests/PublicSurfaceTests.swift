import Foundation
@testable import SendspinKit
import Testing

@Suite("Public pairing surface")
struct PublicSurfaceTests {
    @Test("attempt-targeted window contract is absent from production sources")
    func obsoleteWindowContractIsAbsent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let directory = root.appendingPathComponent("Sources/SendspinKit/Client")
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        let forbidden = [
            "ConnectionPairingWindowSnapshot",
            "connectionPairingWindow",
            "pairingWindowChanged",
            "func openPairingWindow(for",
            "var pairingWindowOpen",
            "func closePairingWindow"
        ]
        for file in files where file.pathExtension == "swift" {
            let source = try String(contentsOf: file, encoding: .utf8)
            for declaration in forbidden {
                #expect(!source.contains(declaration), "Removed contract found in \(file.lastPathComponent): \(declaration)")
            }
        }
    }

    @Test("host-local pairing configuration and pairing window APIs remain public")
    @MainActor
    func pairingSurfaceCompiles() async throws {
        let pairingPsk = Psk.generate()
        let configuration = PairingManagementConfiguration(
            pairingPsk: pairingPsk,
            pairingPskEnabled: true,
            unpairedAccessEnabled: true
        )
        let runtime = PairingConfigurationRuntime(configuration: configuration)
        try await runtime.update(configuration)
        #expect(await runtime.snapshot() == configuration)

        let client = try SendspinClient(
            identity: .generate(),
            name: "Public Surface",
            roles: [],
            pairing: PairingConfiguration(pairingPsk: pairingPsk)
        )
        let window = try await client.openPairingWindow()
        #expect(await client.pairingWindow?.id == window)
        try await client.cancelPairingWindow(window)
        #expect(await client.pairingWindow == nil)
        await client.close()
    }
}
