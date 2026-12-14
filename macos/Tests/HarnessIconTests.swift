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
            "ply": "Ply"
        ]
        for (provider, name) in names {
            XCTAssertEqual(HarnessIcon.name(for: provider), name)
            XCTAssertEqual(HarnessIcon.name(for: " \(provider.uppercased())\n"), name)
        }
    }

    func testUnknownProviderKeepsItsName() {
        XCTAssertEqual(HarnessIcon.name(for: " custom-agent "), "custom-agent")
        XCTAssertEqual(HarnessIcon.name(for: " \t"), "Harness")
    }

    @MainActor
    func testAppBundlesAllHarnessIconsAndTheirLicense() {
        let assets = ["HarnessCodex", "HarnessClaude", "HarnessAntigravity", "HarnessDeepSeek", "HarnessPly"]
        for name in assets {
            XCTAssertNotNil(NSImage(named: NSImage.Name(name)), "Missing app asset \(name)")
        }
        XCTAssertNotNil(Bundle.main.url(forResource: "HarnessIcons-LICENSE", withExtension: "txt"))
    }
}
