import SwiftUI

struct ChatReadingPage: Identifiable {
    let id = UUID()
    let title: String
    let preferredWidth: CGFloat?
    let content: AnyView

    init<Content: View>(title: String, preferredWidth: CGFloat? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.preferredWidth = preferredWidth
        self.content = AnyView(content())
    }
}

extension EnvironmentValues {
    @Entry var openChatReadingPage: @MainActor (ChatReadingPage) -> Void = { _ in }
    @Entry var closeChatReadingPage: @MainActor () -> Void = {}
}

func copyChatText(_ text: String) {
    let pasteboard = NSPasteboard.general
    pasteboard.clearContents()
    pasteboard.setString(text, forType: .string)
}
