import AppKit
import SwiftUI

enum KitePalette {
    // kite.colors.json — 24 roles, opaque sRGB
    static let background = rgb(0x0C1420)
    static let surface = rgb(0x141F2F)
    static let assistantBubble = rgb(0x1C2A3D)
    static let userBubble = rgb(0x254E7D)
    static let toolSurface = rgb(0x152132)
    static let runningSurface = rgb(0x102B34)
    static let field = rgb(0x1D2D43)
    static let selected = rgb(0x203B5B)
    static let text = rgb(0xE9EFF8)
    static let onUserBubble = rgb(0xF2F7FF)
    static let muted = rgb(0xA5B6CB)
    static let link = rgb(0x92C6FF)
    static let code = rgb(0xD4C1FF)
    static let codeSurface = rgb(0x302E4B)
    static let line = rgb(0x2B3B50)
    static let outline = rgb(0x41526B)
    static let action = rgb(0xFFA35C)
    static let onAction = rgb(0x361B05)
    static let focus = rgb(0x7FB6ED)
    static let onWarning = rgb(0x261F10)
    static let running = rgb(0x55DFD0)
    static let success = rgb(0x96D9A3)
    static let warning = rgb(0xFFDA74)
    static let error = rgb(0xFF908E)

    // Pre-composited opaque hover, accent, and capsule helpers (sRGB)
    static let surfaceHover = rgb(0x18273C)
    static let iconHover = rgb(0x182B43)
    static let filterHover = rgb(0x142438)
    static let actionHover = rgb(0xFFAE70)
    static let actionPressed = rgb(0xF0954F)
    static let secondaryHover = rgb(0x243652)
    static let warningBorder = rgb(0x7E734E)
    static let onError = rgb(0x3B1111)
    static let mutedPreview = rgb(0x8E9EB3)

    // Capsule backgrounds (14% linear mix over Surface #141F2F)
    static let successCapsule = rgb(0x26393F)
    static let warningCapsule = rgb(0x353939)
    static let errorCapsule = rgb(0x352F3C)

    // AppKit NSColor mirrors (opaque sRGB)
    static let backgroundNS = nsRGB(0x0C1420)
    static let surfaceNS = nsRGB(0x141F2F)
    static let toolSurfaceNS = nsRGB(0x152132)
    static let fieldNS = nsRGB(0x1D2D43)
    static let selectedNS = nsRGB(0x203B5B)
    static let textNS = nsRGB(0xE9EFF8)
    static let mutedNS = nsRGB(0xA5B6CB)
    static let linkNS = nsRGB(0x92C6FF)
    static let lineNS = nsRGB(0x2B3B50)
    static let outlineNS = nsRGB(0x41526B)
    static let actionNS = nsRGB(0xFFA35C)
    static let onActionNS = nsRGB(0x361B05)
    static let focusNS = nsRGB(0x7FB6ED)
    static let runningNS = nsRGB(0x55DFD0)
    static let successNS = nsRGB(0x96D9A3)
    static let warningNS = nsRGB(0xFFDA74)
    static let errorNS = nsRGB(0xFF908E)
    static let iconHoverNS = nsRGB(0x182B43)

    static let allRoleColors: [String: Color] = [
        "Background": background,
        "Surface": surface,
        "AssistantBubble": assistantBubble,
        "UserBubble": userBubble,
        "ToolSurface": toolSurface,
        "RunningSurface": runningSurface,
        "Field": field,
        "Selected": selected,
        "Text": text,
        "OnUserBubble": onUserBubble,
        "Muted": muted,
        "Link": link,
        "Code": code,
        "CodeSurface": codeSurface,
        "Line": line,
        "Outline": outline,
        "Action": action,
        "OnAction": onAction,
        "Focus": focus,
        "OnWarning": onWarning,
        "Running": running,
        "Success": success,
        "Warning": warning,
        "Error": error
    ]

    private static func rgb(_ value: UInt32) -> Color {
        Color(
            .sRGB,
            red: Double((value >> 16) & 0xFF) / 255.0,
            green: Double((value >> 8) & 0xFF) / 255.0,
            blue: Double(value & 0xFF) / 255.0,
            opacity: 1.0
        )
    }

    private static func nsRGB(_ value: UInt32) -> NSColor {
        NSColor(
            srgbRed: CGFloat((value >> 16) & 0xFF) / 255.0,
            green: CGFloat((value >> 8) & 0xFF) / 255.0,
            blue: CGFloat(value & 0xFF) / 255.0,
            alpha: 1.0
        )
    }
}

enum KiteStatusTone: Equatable, Hashable, Sendable {
    case running
    case success
    case warning
    case error
    case idle
    case unread

    var foreground: Color {
        switch self {
        case .running: KitePalette.running
        case .success: KitePalette.success
        case .warning: KitePalette.warning
        case .error: KitePalette.error
        case .idle: KitePalette.muted
        case .unread: KitePalette.link
        }
    }

    var capsule: Color {
        switch self {
        case .running: KitePalette.runningSurface
        case .success: KitePalette.successCapsule
        case .warning: KitePalette.warningCapsule
        case .error: KitePalette.errorCapsule
        case .idle: KitePalette.field
        case .unread: KitePalette.selected
        }
    }
}

enum SessionIslandStyle {
    static let background = KitePalette.background
    static let surface = KitePalette.surface
    static let card = KitePalette.surface
    static let highlightedCard = KitePalette.surfaceHover
    static let selected = KitePalette.selected
    static let field = KitePalette.field
    static let border = KitePalette.line
    static let outline = KitePalette.outline
    static let text = KitePalette.text
    static let secondaryText = KitePalette.muted
    static let mutedText = KitePalette.muted
    static let running = KitePalette.running
    static let success = KitePalette.success
    static let pending = KitePalette.warning
    static let warning = KitePalette.warning
    static let error = KitePalette.error
    static let link = KitePalette.link
    static let action = KitePalette.action
    static let onAction = KitePalette.onAction
    static let focus = KitePalette.focus
}
