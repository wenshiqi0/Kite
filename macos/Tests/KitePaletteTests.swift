import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class KitePaletteTests: XCTestCase {
    func testPaletteMatchesSharedColorTokens() throws {
        let colorsURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("kite.colors.json")
        let data = try Data(contentsOf: colorsURL)
        let tokens = try JSONDecoder().decode([String: String].self, from: data)

        XCTAssertEqual(tokens.count, 24, "Expected 24 shared color tokens in kite.colors.json")
        XCTAssertEqual(Set(KitePalette.allRoleColors.keys), Set(tokens.keys))

        let tolerance: CGFloat = 0.5 / 255.0
        for (name, hex) in tokens.sorted(by: { $0.key < $1.key }) {
            let color = try XCTUnwrap(KitePalette.allRoleColors[name], "Missing KitePalette color for \(name)")
            let expected = try parseHexSRGB(hex, name: name)
            let actual = try XCTUnwrap(
                NSColor(color).usingColorSpace(.sRGB),
                "Unable to convert KitePalette.\(name) to sRGB"
            )
            XCTAssertEqual(actual.redComponent, expected.red, accuracy: tolerance, "\(name) red mismatch")
            XCTAssertEqual(actual.greenComponent, expected.green, accuracy: tolerance, "\(name) green mismatch")
            XCTAssertEqual(actual.blueComponent, expected.blue, accuracy: tolerance, "\(name) blue mismatch")
            XCTAssertEqual(actual.alphaComponent, 1.0, accuracy: tolerance, "\(name) should be opaque")
        }
    }

    private func parseHexSRGB(_ hex: String, name: String) throws -> (red: CGFloat, green: CGFloat, blue: CGFloat) {
        let trimmed = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        XCTAssertEqual(trimmed.count, 6, "Expected 6-digit hex for \(name), got \(hex)")
        let value = try XCTUnwrap(UInt32(trimmed, radix: 16), "Invalid hex \(hex) for \(name)")
        return (
            red: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0
        )
    }
}
