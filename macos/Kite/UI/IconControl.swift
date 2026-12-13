import SwiftUI

enum IconControl {
    static let hitSize: CGFloat = 34
}

extension View {
    func iconHitArea(_ size: CGFloat = IconControl.hitSize) -> some View {
        frame(width: size, height: size)
            .contentShape(Rectangle())
    }
}

struct FullWidthDisclosureStyle: DisclosureGroupStyle {
    var horizontalPadding: CGFloat = 0

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                configuration.isExpanded.toggle()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: configuration.isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold)).frame(width: 10)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .padding(.horizontal, horizontalPadding)
                .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(tr(configuration.isExpanded ? "disclosure_expanded" : "disclosure_collapsed"))

            if configuration.isExpanded {
                configuration.content
            }
        }
    }
}

struct IconMenuLabel: View {
    static let sessionSort = IconMenuLabel("line.3.horizontal.decrease", textStyle: .body, color: WorkspaceView.actionTint)
    static let moreActions = IconMenuLabel("ellipsis.circle", textStyle: .callout, color: WorkspaceView.actionTint)
    static let addToMessage = IconMenuLabel("plus.circle", textStyle: .title3)

    private let image: NSImage

    private init(_ systemName: String, textStyle: NSFont.TextStyle, color: NSColor = .labelColor) {
        // Borderless Menu uses the image's intrinsic size and draws its supplied colors.
        let font = NSFont.preferredFont(forTextStyle: textStyle, options: [:])
        let symbol = NSImage(systemSymbolName: systemName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: font.pointSize, weight: .regular))
        let side = IconControl.hitSize
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            guard let symbol else { return false }
            let origin = NSPoint(x: rect.midX - symbol.size.width / 2, y: rect.midY - symbol.size.height / 2)
            symbol.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
            color.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        self.image = image
    }

    var body: some View {
        Image(nsImage: image).renderingMode(.original).iconHitArea()
    }
}
