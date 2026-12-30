import SwiftUI

struct WorkspacePanelSize: Equatable {
    var width: CGFloat? = nil
    var height: CGFloat? = nil
}

enum WorkspacePageSizing: Equatable {
    case fixed(WorkspacePanelSize)
    case fit(min: CGFloat, max: CGFloat, width: CGFloat? = nil)

    var isFit: Bool {
        if case .fit = self { return true }
        return false
    }
}

enum WorkspacePage: Identifiable {
    case newSession
    case controlRoom
    case associatedTasks(WorkspaceSessionKey)
    case handoff(WorkspaceSessionKey)
    case resources(WorkspaceHostTarget)
    case releaseArchived(WorkspaceHostTarget)
    case delete(WorkspaceSessionDeletion)
    case rename(WorkspaceSessionRename)
    case terminal(WorkspaceTerminalTarget)
    case swarm(WorkspaceSessionKey)
    case diagnostic(ClientDiagnostic)
    case forgetHost(WorkspaceHostTarget)
    case reading(ChatReadingPage)

    enum ID: Hashable {
        case newSession, controlRoom
        case associatedTasks(WorkspaceSessionKey)
        case handoff(WorkspaceSessionKey)
        case resources(String), releaseArchived(String), forgetHost(String)
        case delete(WorkspaceSessionKey), rename(WorkspaceSessionKey), terminal(WorkspaceSessionKey), swarm(WorkspaceSessionKey)
        case diagnostic(ClientDiagnostic)
        case reading(UUID)

        var panelSession: WorkspaceSessionKey? {
            switch self {
            case .associatedTasks(let key), .swarm(let key): key
            default: nil
            }
        }
    }

    var id: ID {
        switch self {
        case .newSession: .newSession
        case .controlRoom: .controlRoom
        case .associatedTasks(let key): .associatedTasks(key)
        case .handoff(let key): .handoff(key)
        case .resources(let host): .resources(host.id)
        case .releaseArchived(let host): .releaseArchived(host.id)
        case .delete(let target): .delete(target.key)
        case .rename(let target): .rename(target.key)
        case .terminal(let target): .terminal(target.session)
        case .swarm(let key): .swarm(key)
        case .diagnostic(let diagnostic): .diagnostic(diagnostic)
        case .forgetHost(let host): .forgetHost(host.id)
        case .reading(let page): .reading(page.id)
        }
    }

    var sizing: WorkspacePageSizing {
        switch self {
        case .newSession: .fixed(.init(height: 336))
        case .controlRoom: .fixed(.init(width: 780, height: 640))
        case .handoff: .fit(min: 320, max: 620)
        case .resources: .fit(min: 280, max: 550)
        case .releaseArchived, .delete, .rename, .forgetHost: .fit(min: 200, max: 360)
        case .terminal: .fixed(.init(height: 500))
        case .associatedTasks, .swarm: .fixed(.init(width: 960, height: 640))
        case .diagnostic: .fit(min: 220, max: 480)
        case .reading(let page): page.sizing
        }
    }

    var size: WorkspacePanelSize {
        switch sizing {
        case .fixed(let size): size
        case .fit(_, let max, let width): .init(width: width, height: max)
        }
    }
}

struct WorkspacePageFitHeight: PreferenceKey {
    static let defaultValue: [WorkspacePage.ID: CGFloat] = [:]

    static func reduce(value: inout [WorkspacePage.ID: CGFloat], nextValue: () -> [WorkspacePage.ID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: +)
    }
}

struct WorkspaceNavigation {
    private(set) var pages: [WorkspacePage] = []
    var top: WorkspacePage? { pages.last }

    mutating func open(_ page: WorkspacePage) {
        // Both header controls target one right pane. Back always returns to chat.
        if page.id.panelSession != nil {
            pages.removeAll { $0.id.panelSession != nil && $0.id != page.id }
        }
        if let index = pages.firstIndex(where: { $0.id == page.id }) {
            pages.removeSubrange(pages.index(after: index)..<pages.endIndex)
        } else {
            pages.append(page)
        }
    }

    mutating func back(from id: WorkspacePage.ID) {
        guard top?.id == id else { return }
        pages.removeLast()
    }

    mutating func reset() { pages.removeAll() }

    mutating func remove(_ id: WorkspacePage.ID) {
        pages.removeAll { $0.id == id }
    }

    mutating func discardPanels(for selection: WorkspaceSessionKey?) {
        pages.removeAll { page in
            guard let key = page.id.panelSession else { return false }
            return key != selection
        }
    }

    static func panelChatWidth(in width: CGFloat) -> CGFloat? {
        width >= 840 ? min(444, floor(width / 2)) : nil
    }
}

private struct WorkspacePageActiveKey: EnvironmentKey {
    static let defaultValue = true
}

private struct WorkspaceIslandKey: EnvironmentKey {
    static let defaultValue: SessionIslandControls? = nil
}

private struct WorkspacePageIDKey: EnvironmentKey {
    static let defaultValue: WorkspacePage.ID? = nil
}

extension EnvironmentValues {
    var workspacePageActive: Bool {
        get { self[WorkspacePageActiveKey.self] }
        set { self[WorkspacePageActiveKey.self] = newValue }
    }

    var workspaceIsland: SessionIslandControls? {
        get { self[WorkspaceIslandKey.self] }
        set { self[WorkspaceIslandKey.self] = newValue }
    }

    var workspacePageID: WorkspacePage.ID? {
        get { self[WorkspacePageIDKey.self] }
        set { self[WorkspacePageIDKey.self] = newValue }
    }
}

struct WorkspaceDetailPage<Accessory: View, Content: View, Footer: View>: View {
    let title: String
    var subtitle: String? = nil
    var backLabel = tr("workspace_back")
    var backEnabled = true
    var fitsContent = false
    let onBack: () -> Void
    @ViewBuilder var accessory: Accessory
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer

    @Environment(\.workspacePageActive) private var active
    @Environment(\.workspaceIsland) private var island
    @Environment(\.workspacePageID) private var pageID

    init(
        title: String,
        subtitle: String? = nil,
        backLabel: String = tr("workspace_back"),
        backEnabled: Bool = true,
        fitsContent: Bool = false,
        onBack: @escaping () -> Void,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.title = title
        self.subtitle = subtitle
        self.backLabel = backLabel
        self.backEnabled = backEnabled
        self.fitsContent = fitsContent
        self.onBack = onBack
        self.accessory = accessory()
        self.content = content()
        self.footer = footer()
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 0) {
                HStack(spacing: 6) {
                    PanelInboxBackButton(
                        label: backLabel, enabled: active && backEnabled,
                        autoFocus: active && backEnabled, identifier: "workspace-page-back", close: onBack
                    )
                    .frame(width: IconControl.hitSize, height: IconControl.hitSize)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(2)
                            .accessibilityAddTraits(.isHeader)
                        if let subtitle {
                            Text(subtitle)
                                .font(.caption)
                                .foregroundStyle(KitePalette.muted)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                    .background { if island != nil { SessionIslandDragHandle() } }
                    accessory
                        .environment(\.workspacePageID, nil)
                    WorkspaceIslandButtons(island: island)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                Divider().overlay(KitePalette.line)
            }
            .background { fitHeightReporter }
            .layoutPriority(1)

            if fitsContent {
                ScrollView(.vertical) {
                    content
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .environment(\.workspacePageID, nil)
                        .background { fitHeightReporter }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.automatic)
                .frame(minHeight: 0, maxHeight: .infinity)
            } else {
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .environment(\.workspacePageID, nil)
            }

            if Footer.self != EmptyView.self {
                VStack(spacing: 0) {
                    Divider().overlay(KitePalette.line)
                    footer
                        .padding(12)
                        .environment(\.workspacePageID, nil)
                }
                .background { fitHeightReporter }
                .layoutPriority(1)
            }
        }
        .background(KitePalette.background)
    }

    @ViewBuilder
    private var fitHeightReporter: some View {
        if fitsContent, let pageID {
            GeometryReader { geometry in
                Color.clear.preference(
                    key: WorkspacePageFitHeight.self,
                    value: geometry.size.height > 0 ? [pageID: geometry.size.height] : [:]
                )
            }
        }
    }
}

extension WorkspaceDetailPage where Accessory == EmptyView, Footer == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        backLabel: String = tr("workspace_back"),
        backEnabled: Bool = true,
        fitsContent: Bool = false,
        onBack: @escaping () -> Void,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            backLabel: backLabel,
            backEnabled: backEnabled,
            fitsContent: fitsContent,
            onBack: onBack,
            accessory: { EmptyView() },
            content: content,
            footer: { EmptyView() }
        )
    }
}

extension WorkspaceDetailPage where Footer == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        backLabel: String = tr("workspace_back"),
        backEnabled: Bool = true,
        fitsContent: Bool = false,
        onBack: @escaping () -> Void,
        @ViewBuilder accessory: () -> Accessory,
        @ViewBuilder content: () -> Content
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            backLabel: backLabel,
            backEnabled: backEnabled,
            fitsContent: fitsContent,
            onBack: onBack,
            accessory: accessory,
            content: content,
            footer: { EmptyView() }
        )
    }
}

extension WorkspaceDetailPage where Accessory == EmptyView {
    init(
        title: String,
        subtitle: String? = nil,
        backLabel: String = tr("workspace_back"),
        backEnabled: Bool = true,
        fitsContent: Bool = false,
        onBack: @escaping () -> Void,
        @ViewBuilder content: () -> Content,
        @ViewBuilder footer: () -> Footer
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            backLabel: backLabel,
            backEnabled: backEnabled,
            fitsContent: fitsContent,
            onBack: onBack,
            accessory: { EmptyView() },
            content: content,
            footer: footer
        )
    }
}

struct WorkspaceIslandButtons: View {
    let island: SessionIslandControls?

    var body: some View {
        if let island {
            let pinLabel = tr(island.isPinned ? "session_island_unpin" : "session_island_pin")
            Button(action: island.togglePin) {
                Image(systemName: island.isPinned ? "pin.fill" : "pin")
                    .font(.system(size: 13, weight: .medium))
            }
            .buttonStyle(KiteIconButtonStyle(active: island.isPinned))
            .help(pinLabel)
            .accessibilityLabel(pinLabel)
            .accessibilityIdentifier("workspace-island-pin")
            Button(action: island.collapse) {
                Image(systemName: "chevron.up")
                    .font(.system(size: 12, weight: .semibold))
            }
            .buttonStyle(KiteIconButtonStyle())
            .help(tr("session_island_collapse"))
            .accessibilityLabel(tr("session_island_collapse"))
            .accessibilityIdentifier("workspace-island-collapse")
        }
    }
}
