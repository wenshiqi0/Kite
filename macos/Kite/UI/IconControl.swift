import AppKit
import SwiftUI

enum IconControl {
    static let hitSize: CGFloat = 34
}

extension View {
    func iconHitArea(_ size: CGFloat = IconControl.hitSize) -> some View {
        frame(width: size, height: size)
            .contentShape(Rectangle())
    }

    func kiteFocusRing(
        active: Bool,
        cornerRadius: CGFloat = 8,
        lineWidth: CGFloat = 1.5,
        inset: CGFloat = 0
    ) -> some View {
        modifier(KiteFocusRing(active: active, cornerRadius: cornerRadius, lineWidth: lineWidth, inset: inset))
    }
}

struct KiteFocusRing: ViewModifier {
    let active: Bool
    var cornerRadius: CGFloat = 8
    var lineWidth: CGFloat = 1.5
    var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content.overlay {
            if active {
                RoundedRectangle(cornerRadius: max(0, cornerRadius - inset), style: .continuous)
                    .strokeBorder(KitePalette.focus, lineWidth: lineWidth)
                    .padding(inset)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct KiteIconButtonStyle: ButtonStyle {
    var active: Bool = false
    var keyboardFocused: Bool = false
    var hitSize: CGFloat = IconControl.hitSize
    var visualSize: CGFloat = 28
    var cornerRadius: CGFloat = 8

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            active: active,
            keyboardFocused: keyboardFocused,
            hitSize: hitSize,
            visualSize: visualSize,
            cornerRadius: cornerRadius
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let active: Bool
        let keyboardFocused: Bool
        let hitSize: CGFloat
        let visualSize: CGFloat
        let cornerRadius: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let pillShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let pillFill: Color = if !isEnabled {
                .clear
            } else if configuration.isPressed || active {
                KitePalette.selected
            } else if hovering {
                KitePalette.iconHover
            } else {
                .clear
            }
            let foreground: Color = if !isEnabled {
                KitePalette.muted
            } else if active {
                KitePalette.link
            } else if hovering || configuration.isPressed {
                KitePalette.text
            } else {
                KitePalette.muted
            }

            configuration.label
                .foregroundStyle(foreground)
                .opacity(isEnabled ? 1 : 0.45)
                .frame(width: visualSize, height: visualSize)
                .background(pillFill, in: pillShape)
                .kiteFocusRing(active: keyboardFocused && isEnabled, cornerRadius: cornerRadius, lineWidth: 1.5)
                .frame(width: hitSize, height: hitSize)
                .contentShape(Rectangle())
                .focusEffectDisabled()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}

struct FullWidthDisclosureStyle: DisclosureGroupStyle {
    var horizontalPadding: CGFloat = 0
    var minHeight: CGFloat = IconControl.hitSize

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            horizontalPadding: horizontalPadding,
            minHeight: minHeight
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let horizontalPadding: CGFloat
        let minHeight: CGFloat
        @Environment(\.kiteMotion) private var motion

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(motion.page) {
                        configuration.isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(KitePalette.muted)
                            .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                            .animation(motion.micro, value: configuration.isExpanded)
                            .frame(width: 10)
                            .accessibilityHidden(true)
                        configuration.label
                    }
                    .padding(.horizontal, horizontalPadding)
                    .frame(maxWidth: .infinity, minHeight: minHeight, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(tr(configuration.isExpanded ? "disclosure_expanded" : "disclosure_collapsed"))

                if configuration.isExpanded {
                    configuration.content
                        .transition(motion.offsets ? .opacity.combined(with: .offset(y: -4)) : .opacity)
                }
            }
            .clipped()
        }
    }
}

struct IconMenuLabel: View {
    static let sessionSort = IconMenuLabel("line.3.horizontal.decrease", textStyle: .body, color: KitePalette.linkNS)
    static let addToMessage = IconMenuLabel("plus.circle", textStyle: .title3, color: KitePalette.mutedNS)

    private let image: NSImage

    private init(_ systemName: String, textStyle: NSFont.TextStyle, color: NSColor = KitePalette.mutedNS) {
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
