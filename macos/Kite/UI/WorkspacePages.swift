import SwiftUI

struct WorkspacePanelSize: Equatable {
    var width: CGFloat? = nil
    var height: CGFloat? = nil
}

enum WorkspacePage: Identifiable {
    case newSession
    case controlRoom
    case associatedTasks(AssociatedTaskSelection)
    case handoff(WorkspaceSessionKey)
    case resources(WorkspaceHostTarget)
    case releaseArchived(WorkspaceHostTarget)
    case delete(WorkspaceSessionDeletion)
    case terminal(WorkspaceTerminalTarget)
    case swarm(WorkspaceSessionKey)
    case diagnostic(ClientDiagnostic)
    case forgetHost(WorkspaceHostTarget)
    case reading(ChatReadingPage)

    enum ID: Hashable {
        case newSession, controlRoom
        case associatedTasks(WorkspaceSessionKey, String?)
        case handoff(WorkspaceSessionKey)
        case resources(String), releaseArchived(String), forgetHost(String)
        case delete(WorkspaceSessionKey), terminal(WorkspaceSessionKey), swarm(WorkspaceSessionKey)
        case diagnostic(ClientDiagnostic)
        case reading(UUID)
    }

    var id: ID {
        switch self {
        case .newSession: .newSession
        case .controlRoom: .controlRoom
        case .associatedTasks(let selection): .associatedTasks(selection.parent, selection.childID)
        case .handoff(let key): .handoff(key)
        case .resources(let host): .resources(host.id)
        case .releaseArchived(let host): .releaseArchived(host.id)
        case .delete(let target): .delete(target.key)
        case .terminal(let target): .terminal(target.session)
        case .swarm(let key): .swarm(key)
        case .diagnostic(let diagnostic): .diagnostic(diagnostic)
        case .forgetHost(let host): .forgetHost(host.id)
        case .reading(let page): .reading(page.id)
        }
    }

    var size: WorkspacePanelSize {
        switch self {
        case .newSession: .init(height: 336)
        case .controlRoom: .init(width: 780, height: 640)
        case .associatedTasks: .init(height: 540)
        case .handoff: .init(height: 620)
        case .resources: .init(height: 550)
        case .releaseArchived, .delete, .forgetHost: .init(height: 255)
        case .terminal: .init(height: 500)
        case .swarm: .init(width: 960, height: 640)
        case .diagnostic: .init(height: 360)
        case .reading(let page): .init(width: page.preferredWidth, height: page.preferredWidth == nil ? 480 : 640)
        }
    }
}

struct WorkspaceNavigation {
    private(set) var pages: [WorkspacePage] = []
    var top: WorkspacePage? { pages.last }

    mutating func open(_ page: WorkspacePage) {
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

    mutating func discardSwarm(for selection: WorkspaceSessionKey?) {
        guard let index = pages.firstIndex(where: {
            if case .swarm(let key) = $0 { return key != selection }
            return false
        }) else { return }
        pages.remove(at: index)
    }

    static func swarmChatWidth(in width: CGFloat) -> CGFloat? {
        width >= 840 ? min(444, floor(width / 2)) : nil
    }
}

extension EnvironmentValues {
    @Entry var workspacePageActive = true
    @Entry var workspaceIsland: SessionIslandControls? = nil
}

struct WorkspaceDetailPage<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    var backLabel = tr("workspace_back")
    var backEnabled = true
    let onBack: () -> Void
    @ViewBuilder var content: Content

    @Environment(\.workspacePageActive) private var active
    @Environment(\.workspaceIsland) private var island

    var body: some View {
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
                        .foregroundStyle(SessionIslandStyle.text)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(SessionIslandStyle.secondaryText)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: IconControl.hitSize, alignment: .leading)
                .background { if island != nil { SessionIslandDragHandle() } }
                WorkspaceIslandButtons(island: island)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider().overlay(SessionIslandStyle.border)
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .background(SessionIslandStyle.background)
    }
}

struct WorkspaceIslandButtons: View {
    let island: SessionIslandControls?

    var body: some View {
        if let island {
            let pinLabel = tr(island.isPinned ? "session_island_unpin" : "session_island_pin")
            Button(action: island.togglePin) {
                Image(systemName: island.isPinned ? "pin.fill" : "pin")
                    .foregroundStyle(island.isPinned ? SessionIslandStyle.running : SessionIslandStyle.secondaryText)
                    .font(.system(size: 13, weight: .medium))
                    .iconHitArea()
            }
            .buttonStyle(.plain)
            .help(pinLabel)
            .accessibilityLabel(pinLabel)
            .accessibilityIdentifier("workspace-island-pin")
            Button(action: island.collapse) {
                Image(systemName: "chevron.up")
                    .foregroundStyle(SessionIslandStyle.secondaryText)
                    .font(.system(size: 12, weight: .semibold))
                    .iconHitArea()
            }
            .buttonStyle(.plain)
            .help(tr("session_island_collapse"))
            .accessibilityLabel(tr("session_island_collapse"))
            .accessibilityIdentifier("workspace-island-collapse")
        }
    }
}
