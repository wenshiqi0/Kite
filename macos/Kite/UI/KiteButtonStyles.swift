import SwiftUI

struct KitePrimaryButtonStyle: ButtonStyle {
    var minHeight: CGFloat = 28
    var horizontalPadding: CGFloat = 14
    var cornerRadius: CGFloat = 8
    var keyboardFocused: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            minHeight: minHeight,
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius,
            keyboardFocused: keyboardFocused
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let minHeight: CGFloat
        let horizontalPadding: CGFloat
        let cornerRadius: CGFloat
        let keyboardFocused: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let fill: Color = if !isEnabled {
                KitePalette.field
            } else if configuration.isPressed {
                KitePalette.actionPressed
            } else if hovering {
                KitePalette.actionHover
            } else {
                KitePalette.action
            }
            let foreground = isEnabled ? KitePalette.onAction : KitePalette.muted

            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(foreground)
                .padding(.horizontal, horizontalPadding)
                .frame(minHeight: minHeight)
                .background(fill, in: shape)
                .contentShape(shape)
                .focusEffectDisabled()
                .kiteFocusRing(active: keyboardFocused && isEnabled, cornerRadius: cornerRadius, lineWidth: 1.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}

struct KiteSecondaryButtonStyle: ButtonStyle {
    var minHeight: CGFloat = 28
    var horizontalPadding: CGFloat = 12
    var cornerRadius: CGFloat = 8
    var keyboardFocused: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            minHeight: minHeight,
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius,
            keyboardFocused: keyboardFocused
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let minHeight: CGFloat
        let horizontalPadding: CGFloat
        let cornerRadius: CGFloat
        let keyboardFocused: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let fill: Color = if !isEnabled {
                KitePalette.field
            } else if configuration.isPressed {
                KitePalette.selected
            } else if hovering {
                KitePalette.secondaryHover
            } else {
                KitePalette.field
            }
            let border = isEnabled ? KitePalette.outline : KitePalette.line
            let foreground = isEnabled ? KitePalette.text : KitePalette.muted

            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, horizontalPadding)
                .frame(minHeight: minHeight)
                .background(fill, in: shape)
                .overlay {
                    shape.strokeBorder(border, lineWidth: 1).allowsHitTesting(false)
                }
                .contentShape(shape)
                .focusEffectDisabled()
                .kiteFocusRing(active: keyboardFocused && isEnabled, cornerRadius: cornerRadius, lineWidth: 1.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}

struct KiteDestructiveButtonStyle: ButtonStyle {
    var prominent: Bool = false
    var minHeight: CGFloat = 28
    var horizontalPadding: CGFloat = 14
    var cornerRadius: CGFloat = 8
    var keyboardFocused: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            prominent: prominent,
            minHeight: minHeight,
            horizontalPadding: horizontalPadding,
            cornerRadius: cornerRadius,
            keyboardFocused: keyboardFocused
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let prominent: Bool
        let minHeight: CGFloat
        let horizontalPadding: CGFloat
        let cornerRadius: CGFloat
        let keyboardFocused: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        private static let prominentHover = Color(.sRGB, red: 1.0, green: 162.0 / 255.0, blue: 160.0 / 255.0, opacity: 1.0)
        private static let prominentPressed = Color(.sRGB, red: 230.0 / 255.0, green: 126.0 / 255.0, blue: 124.0 / 255.0, opacity: 1.0)

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let fill: Color = if !isEnabled {
                KitePalette.field
            } else if prominent {
                if configuration.isPressed {
                    Self.prominentPressed
                } else if hovering {
                    Self.prominentHover
                } else {
                    KitePalette.error
                }
            } else {
                if configuration.isPressed || hovering {
                    KitePalette.errorCapsule
                } else {
                    KitePalette.surface
                }
            }
            let foreground: Color = if !isEnabled {
                KitePalette.muted
            } else if prominent {
                KitePalette.onError
            } else {
                KitePalette.error
            }

            configuration.label
                .font(.system(size: 13, weight: prominent ? .semibold : .medium))
                .foregroundStyle(foreground)
                .padding(.horizontal, horizontalPadding)
                .frame(minHeight: minHeight)
                .background(fill, in: shape)
                .overlay {
                    if !prominent {
                        shape.strokeBorder(
                            isEnabled ? KitePalette.error : KitePalette.line,
                            lineWidth: configuration.isPressed && isEnabled ? 1.5 : 1
                        )
                        .allowsHitTesting(false)
                    }
                }
                .contentShape(shape)
                .focusEffectDisabled()
                .kiteFocusRing(active: keyboardFocused && isEnabled, cornerRadius: cornerRadius, lineWidth: 1.5)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}

struct KiteTextFieldStyle: TextFieldStyle {
    var focused: Bool? = nil
    var minHeight: CGFloat = 28
    var cornerRadius: CGFloat = 8

    func _body(configuration: TextField<Self._Label>) -> some View {
        BodyView(
            configuration: configuration,
            externalFocused: focused,
            minHeight: minHeight,
            cornerRadius: cornerRadius
        )
    }

    private struct BodyView<Label: View>: View {
        let configuration: TextField<Label>
        let externalFocused: Bool?
        let minHeight: CGFloat
        let cornerRadius: CGFloat
        @Environment(\.isEnabled) private var isEnabled
        @FocusState private var internalFocused: Bool

        private var isFocused: Bool {
            externalFocused ?? internalFocused
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            let borderColor: Color = if !isEnabled {
                KitePalette.line
            } else if isFocused {
                KitePalette.focus
            } else {
                KitePalette.outline
            }
            let lineWidth: CGFloat = isFocused && isEnabled ? 1.5 : 1

            fieldContent
                .font(.system(size: 13))
                .foregroundStyle(isEnabled ? KitePalette.text : KitePalette.muted)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .frame(minHeight: minHeight)
                .background(KitePalette.field, in: shape)
                .overlay {
                    shape.strokeBorder(borderColor, lineWidth: lineWidth)
                        .allowsHitTesting(false)
                }
                .focusEffectDisabled()
        }

        @ViewBuilder
        private var fieldContent: some View {
            if externalFocused != nil {
                configuration.textFieldStyle(.plain)
            } else {
                configuration.textFieldStyle(.plain).focused($internalFocused)
            }
        }
    }
}

struct KiteSendButtonStyle: ButtonStyle {
    var size: CGFloat = 36
    var hitSize: CGFloat = 44
    var keyboardFocused: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(
            configuration: configuration,
            size: size,
            hitSize: hitSize,
            keyboardFocused: keyboardFocused
        )
    }

    private struct BodyView: View {
        let configuration: Configuration
        let size: CGFloat
        let hitSize: CGFloat
        let keyboardFocused: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            let fill: Color = if !isEnabled {
                KitePalette.field
            } else if configuration.isPressed {
                KitePalette.actionPressed
            } else if hovering {
                KitePalette.actionHover
            } else {
                KitePalette.action
            }
            let foreground = isEnabled ? KitePalette.onAction : KitePalette.muted
            let hitInset = -max(0, (hitSize - size) / 2)

            configuration.label
                .foregroundStyle(foreground)
                .frame(width: size, height: size)
                .background(fill, in: Circle())
                .overlay {
                    if !isEnabled {
                        Circle()
                            .strokeBorder(KitePalette.outline, lineWidth: 1)
                            .allowsHitTesting(false)
                    }
                    if keyboardFocused && isEnabled {
                        Circle()
                            .strokeBorder(KitePalette.focus, lineWidth: 2)
                            .padding(-2)
                            .allowsHitTesting(false)
                    }
                }
                .contentShape(Circle().inset(by: hitInset))
                .focusEffectDisabled()
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = isEnabled && $0 }
        }
    }
}
