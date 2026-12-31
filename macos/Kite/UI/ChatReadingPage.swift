import SwiftUI

struct ChatReadingPage: Identifiable {
    let id = UUID()
    let title: String
    let preferredWidth: CGFloat?
    let sizing: WorkspacePageSizing
    let accessory: AnyView?
    let content: AnyView

    init<Content: View>(
        title: String,
        preferredWidth: CGFloat? = nil,
        fitsContent: Bool = false,
        fitRange: ClosedRange<CGFloat> = 220...560,
        accessory: AnyView? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.preferredWidth = preferredWidth
        self.sizing = if let preferredWidth {
            .fixed(.init(width: preferredWidth, height: 640))
        } else if fitsContent {
            .fit(min: fitRange.lowerBound, max: fitRange.upperBound)
        } else {
            .fixed(.init(height: 480))
        }
        self.accessory = accessory
        self.content = AnyView(content())
    }
}

private struct OpenChatReadingPageKey: EnvironmentKey {
    static let defaultValue: @MainActor (ChatReadingPage) -> Void = { _ in }
}

private struct CloseChatReadingPageKey: EnvironmentKey {
    static let defaultValue: @MainActor () -> Void = {}
}

extension EnvironmentValues {
    var openChatReadingPage: @MainActor (ChatReadingPage) -> Void {
        get { self[OpenChatReadingPageKey.self] }
        set { self[OpenChatReadingPageKey.self] = newValue }
    }

    var closeChatReadingPage: @MainActor () -> Void {
        get { self[CloseChatReadingPageKey.self] }
        set { self[CloseChatReadingPageKey.self] = newValue }
    }
}

func copyChatText(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}
