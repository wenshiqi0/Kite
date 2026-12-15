import AppKit
import XCTest
@testable import Kite

final class HarnessIconTests: XCTestCase {
    func testNamesMatchProtocolProviders() {
        let names = [
            "codex": "Codex",
            "claude": "Claude",
            "antigravity": "Antigravity",
            "dsh": "DeepSeek",
            "ply": "Ply",
            "pi": "Pi"
        ]
        for (provider, name) in names {
            XCTAssertEqual(HarnessIcon.name(for: provider), name)
            XCTAssertEqual(HarnessIcon.name(for: " \(provider.uppercased())\n"), name)
        }
        XCTAssertEqual(providerLabel("antigravity"), "Antigravity")
        XCTAssertEqual(providerLabel("pi"), "Pi")
        XCTAssertEqual(providerLabel("PI"), "Pi")
        XCTAssertEqual(accountUsageProviderName("pi"), "Pi")
    }

    func testUnknownProviderKeepsItsName() {
        XCTAssertEqual(HarnessIcon.name(for: " custom-agent "), "custom-agent")
        XCTAssertEqual(HarnessIcon.name(for: " \t"), "Harness")
    }

    @MainActor
    func testAppBundlesAllHarnessIconsAndTheirLicense() {
        let assets = ["HarnessCodex", "HarnessClaude", "HarnessAntigravity", "HarnessDeepSeek", "HarnessPly", "HarnessPi"]
        for name in assets {
            XCTAssertNotNil(NSImage(named: NSImage.Name(name)), "Missing app asset \(name)")
        }
        XCTAssertNotNil(Bundle.main.url(forResource: "HarnessIcons-LICENSE", withExtension: "txt"))
    }
}
