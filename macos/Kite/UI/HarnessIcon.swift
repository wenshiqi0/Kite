import SwiftUI

struct HarnessIcon: View {
    let provider: String
    let size: CGFloat

    var body: some View {
        let style = Self.styles[Self.normalizedID(provider)] ?? Self.fallback
        let tile = RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)

        ZStack {
            tile.fill(LinearGradient(
                colors: style.background,
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ))
            tile.strokeBorder(.white.opacity(0.24), lineWidth: min(0.75, size * 0.045))
            if let asset = style.asset {
                Image(asset)
                    .renderingMode(.original)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * style.markScale, height: size * style.markScale)
            } else {
                Image(systemName: "cpu")
                    .font(.system(size: size * style.markScale, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    static func name(for provider: String) -> String {
        let id = provider.trimmingCharacters(in: .whitespacesAndNewlines)
        return styles[id.lowercased()]?.name ?? (id.isEmpty ? fallback.name : id)
    }

    static func tint(for provider: String) -> Color {
        styles[normalizedID(provider)]?.tint ?? fallback.tint
    }

    private static func normalizedID(_ provider: String) -> String {
        provider.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private struct Style {
        let name: String
        let asset: String?
        let tint: Color
        let background: [Color]
        let markScale: CGFloat
    }

    private static let styles: [String: Style] = [
        "codex": Style(
            name: "Codex", asset: "HarnessCodex", tint: color(0xA9B7FF),
            background: [color(0xF8F9FF), color(0xDDE4FF)], markScale: 0.77
        ),
        "claude": Style(
            name: "Claude", asset: "HarnessClaude", tint: color(0xEEAB83),
            background: [color(0xDB8E6C), color(0xBD5C40)], markScale: 0.74
        ),
        "antigravity": Style(
            name: "Antigravity", asset: "HarnessAntigravity", tint: color(0x8EC6FC),
            background: [color(0xFFFFFF), color(0xE6ECF7)], markScale: 0.72
        ),
        "dsh": Style(
            name: "DeepSeek", asset: "HarnessDeepSeek", tint: color(0x91B1FF),
            background: [color(0xF5FAFF), color(0xDBEAFF)], markScale: 0.79
        ),
        "ply": Style(
            name: "Ply", asset: "HarnessPly", tint: color(0x78D6C2),
            background: [color(0x217E72), color(0x14534F)], markScale: 0.77
        ),
        "pi": Style(
            name: "Pi", asset: "HarnessPi", tint: color(0xC4ADFF),
            background: [color(0x6246E5), color(0x3D259E)], markScale: 0.74
        )
    ]

    private static let fallback = Style(
        name: "Harness", asset: nil, tint: .secondary,
        background: [color(0x717B8A), color(0x485361)], markScale: 0.55
    )

    private static func color(_ rgb: UInt32) -> Color {
        Color(
            red: Double((rgb >> 16) & 0xFF) / 255,
            green: Double((rgb >> 8) & 0xFF) / 255,
            blue: Double(rgb & 0xFF) / 255
        )
    }
}
