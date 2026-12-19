import SwiftUI

struct SessionProjectGroup<Row>: Identifiable {
    let id: String
    let title: String
    let isGitRepo: Bool
    let rows: [Row]
}

enum SessionProjectGrouper {
    static func group<Row>(
        _ rows: [Row],
        otherTitle: String,
        workspaceOf: (Row) -> GitWorkspaceInfo?
    ) -> [SessionProjectGroup<Row>] {
        var order: [String] = []
        var titles: [String: String] = [:]
        var grouped: [String: [Row]] = [:]
        var ungrouped: [Row] = []

        for row in rows {
            if let ws = workspaceOf(row) {
                let key = ws.repoRoot.isEmpty ? ws.repoName : ws.repoRoot
                if grouped[key] == nil {
                    order.append(key)
                    titles[key] = ws.repoName.isEmpty ? ws.repoRoot : ws.repoName
                    grouped[key] = []
                }
                grouped[key, default: []].append(row)
            } else {
                ungrouped.append(row)
            }
        }

        var result: [SessionProjectGroup<Row>] = order.compactMap { key in
            guard let items = grouped[key], !items.isEmpty else { return nil }
            return SessionProjectGroup(id: "repo:\(key)", title: titles[key] ?? key, isGitRepo: true, rows: items)
        }
        if !ungrouped.isEmpty {
            result.append(SessionProjectGroup(id: "other", title: otherTitle, isGitRepo: false, rows: ungrouped))
        }
        return result
    }
}

enum WorktreeRemovalDecision: Equatable {
    case blockedMain
    case blockedActiveSessions(Int)
    case confirmDirty
    case confirmClean

    var canAttemptRemoval: Bool {
        switch self {
        case .confirmClean, .confirmDirty: true
        case .blockedMain, .blockedActiveSessions: false
        }
    }
}

enum WorktreeRemovalPolicy {
    static func evaluate(_ worktree: WorktreeInfo) -> WorktreeRemovalDecision {
        if !worktree.linked { return .blockedMain }
        if !worktree.activeSessionIds.isEmpty { return .blockedActiveSessions(worktree.activeSessionIds.count) }
        if worktree.dirty { return .confirmDirty }
        return .confirmClean
    }
}

// The scan stays attached to the form after first expansion, including
// while a user temporarily folds a still-loading picker.
enum WorktreeDisclosure {
    case unopened, expanded, collapsed

    mutating func toggle() { self = self == .expanded ? .collapsed : .expanded }

    func scanHost(_ hostId: String, collapsible: Bool) -> String? {
        guard !hostId.isEmpty, !collapsible || self != .unopened else { return nil }
        return hostId
    }
}

struct WorktreePickerSection: View {
    let model: ClientModel
    let hostId: String
    @Binding var selectedCwd: String
    @Environment(\.workspacePageActive) private var active

    var collapsible = false
    var onDisclosureChange: ((Bool) -> Void)? = nil
    @State private var disclosure = WorktreeDisclosure.unopened
    private var showingWorktrees: Bool { !collapsible || disclosure == .expanded }
    private var scanHost: String? { active ? disclosure.scanHost(hostId, collapsible: collapsible) : nil }

    @State private var inventory: WorktreeInventoryInfo?
    @State private var loading = false
    @State private var loadFailed = false
    @State private var creating = false
    @State private var showCreateForm = false
    @State private var createRepoRoot = ""
    @State private var newBranch = ""
    @State private var newBaseRef = ""
    @State private var createNewBranch = true
    @State private var actionError: String?
    @State private var removalTarget: WorktreeInfo?
    @State private var removingPath: String?
    @State private var activeHostId = ""
    @State private var loadGeneration: UInt64 = 0

    var body: some View {
        let containerShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                if collapsible {
                    Button {
                        disclosure.toggle()
                        onDisclosureChange?(showingWorktrees)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: showingWorktrees ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(KitePalette.muted)
                                .frame(width: 10)
                                .accessibilityHidden(true)
                            Text(tr("worktree_section_title"))
                                .font(.callout.weight(.medium))
                                .foregroundStyle(KitePalette.text)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(creating || removingPath != nil)
                    .accessibilityIdentifier("worktree-disclosure")
                } else {
                    Label(tr("worktree_section_title"), systemImage: "arrow.triangle.branch")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(KitePalette.muted)
                    Spacer()
                }
                if showingWorktrees { actions }
            }
            if showingWorktrees { details }
        }
        .padding(10)
        .background(KitePalette.surface, in: containerShape)
        .overlay { containerShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        .onChange(of: hostId, initial: true) { old, next in
            activeHostId = next
            if old != next {
                loadGeneration &+= 1
                creating = false
                removingPath = nil
                removalTarget = nil
            }
        }
        .onDisappear {
            activeHostId = ""
            loadGeneration &+= 1
        }
        .task(id: scanHost) {
            guard let scanHost else { return }
            activeHostId = scanHost
            if inventory?.hostId != scanHost { await load() }
        }
    }

    @ViewBuilder private var actions: some View {
        if loading {
            ProgressView().controlSize(.small).accessibilityLabel(tr("worktree_loading"))
        }
        if let repos = inventory?.repos, !repos.isEmpty {
            Button(tr("worktree_new_button")) {
                if createRepoRoot.isEmpty { createRepoRoot = repos.first?.repoRoot ?? "" }
                actionError = nil
                showCreateForm.toggle()
            }
            .buttonStyle(.link)
            .font(.caption.weight(.medium))
            .foregroundStyle(KitePalette.link)
            .disabled(creating || removingPath != nil || removalTarget != nil)
            .accessibilityIdentifier("worktree-new-toggle")
        }
        Button { Task { await load() } } label: {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .medium))
        }
        .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
        .help(tr("refresh"))
        .accessibilityLabel(tr("refresh"))
        .disabled(loading || hostId.isEmpty || creating || removingPath != nil || removalTarget != nil)
    }

    @ViewBuilder private var details: some View {
        if loadFailed {
            Text(tr("worktree_load_failed")).font(.caption).foregroundStyle(KitePalette.error)
        } else if let actionError {
            Text(actionError).font(.caption).foregroundStyle(KitePalette.error)
        }

        if let removalTarget {
            removalConfirmation(removalTarget)
        } else if showCreateForm, let repos = inventory?.repos, !repos.isEmpty {
            createWorktreeForm(repos: repos)
        }

        if let repos = inventory?.repos, !repos.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(repos, id: \.repoRoot) { repo in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(repo.repoName)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(KitePalette.muted)
                            ForEach(repo.worktrees, id: \.path) { worktree in
                                worktreeRow(worktree)
                            }
                        }
                    }
                }
            }
            .frame(maxHeight: 160)
            .disabled(removalTarget != nil || removingPath != nil)
        } else if !loading && !loadFailed && !hostId.isEmpty {
            Text(tr("worktree_empty")).font(.caption).foregroundStyle(KitePalette.muted)
        }
    }

    private func worktreeRow(_ worktree: WorktreeInfo) -> some View {
        let selected = selectedCwd == worktree.path
        let decision = WorktreeRemovalPolicy.evaluate(worktree)
        let rowShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 8) {
            Button {
                selectedCwd = worktree.path
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.caption)
                            .foregroundStyle(selected ? KitePalette.link : KitePalette.muted)
                        Text(worktree.branch.isEmpty ? worktree.headSha : worktree.branch)
                            .font(.caption.weight(selected ? .semibold : .medium))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                        Text(tr(worktree.linked ? "worktree_linked_badge" : "worktree_main_badge"))
                            .font(.caption2)
                            .foregroundStyle(worktree.linked ? KitePalette.link : KitePalette.muted)
                        if worktree.dirty {
                            Text(tr("worktree_dirty_badge"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(KitePalette.warning)
                        }
                        if worktree.writeLockedBy != nil {
                            Label(tr("worktree_write_locked_badge"), systemImage: "lock.fill")
                                .font(.caption2)
                                .foregroundStyle(KitePalette.warning)
                        }
                        if !worktree.activeSessionIds.isEmpty {
                            Text(String(format: tr("worktree_active_sessions_count"), worktree.activeSessionIds.count))
                                .font(.caption2)
                                .foregroundStyle(KitePalette.muted)
                        }
                    }
                    Text(worktree.path)
                        .font(.caption2.monospaced())
                        .foregroundStyle(KitePalette.mutedPreview)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if decision.canAttemptRemoval {
                Button(tr("worktree_remove_button")) {
                    removalTarget = worktree
                }
                .buttonStyle(.borderless)
                .font(.caption2.weight(.medium))
                .foregroundStyle(KitePalette.muted)
                .disabled(removingPath != nil || creating)
                .accessibilityIdentifier("worktree-remove-\(worktree.branch)")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            selected ? KitePalette.selected : KitePalette.toolSurface,
            in: rowShape
        )
        .overlay {
            rowShape.strokeBorder(selected ? KitePalette.outline : KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
    }

    private func removalConfirmation(_ worktree: WorktreeInfo) -> some View {
        let force = WorktreeRemovalPolicy.evaluate(worktree) == .confirmDirty
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 7) {
            Text(tr(force ? "worktree_remove_dirty_title" : "worktree_remove_title"))
                .font(.callout.weight(.semibold))
                .foregroundStyle(KitePalette.text)
            Text(worktree.path)
                .font(.caption.monospaced())
                .foregroundStyle(KitePalette.text)
                .textSelection(.enabled)
            Text(tr(force ? "worktree_remove_dirty_confirm" : "worktree_remove_confirm"))
                .font(.caption)
                .foregroundStyle(KitePalette.muted)
            HStack(spacing: 8) {
                Spacer()
                Button(tr("cancel")) { removalTarget = nil }
                    .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                Button(tr(force ? "worktree_remove_force" : "worktree_remove_button"), role: .destructive) {
                    removalTarget = nil
                    Task { await remove(worktree, force: force) }
                }
                .buttonStyle(KiteDestructiveButtonStyle(prominent: true, minHeight: 24, horizontalPadding: 10))
                .accessibilityIdentifier("worktree-remove-confirm")
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(KitePalette.toolSurface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.error, lineWidth: 1).allowsHitTesting(false) }
    }

    private func createWorktreeForm(repos: [WorktreeRepoInfo]) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            Picker(tr("worktree_repo_label"), selection: $createRepoRoot) {
                ForEach(repos, id: \.repoRoot) { repo in
                    Text(repo.repoName).tag(repo.repoRoot)
                }
            }
            .tint(KitePalette.link)
            TextField("", text: $newBranch, prompt: Text(tr("worktree_branch_placeholder")))
                .labelsHidden()
                .textFieldStyle(KiteTextFieldStyle(minHeight: 26))
                .accessibilityLabel(tr("worktree_branch_label"))
            TextField("", text: $newBaseRef, prompt: Text(tr("worktree_base_ref_label")))
                .labelsHidden()
                .textFieldStyle(KiteTextFieldStyle(minHeight: 26))
                .accessibilityLabel(tr("worktree_base_ref_label"))
            HStack(spacing: 8) {
                Toggle(tr("worktree_create_branch_toggle"), isOn: $createNewBranch)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .font(.caption)
                    .foregroundStyle(KitePalette.text)
                Spacer()
                if creating { ProgressView().controlSize(.small) }
                Button(tr("cancel")) {
                    showCreateForm = false
                    actionError = nil
                }
                .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                .disabled(creating)
                Button(tr("worktree_create_submit")) {
                    Task { await create() }
                }
                .buttonStyle(KitePrimaryButtonStyle(minHeight: 24, horizontalPadding: 12))
                .disabled(creating || createRepoRoot.isEmpty || newBranch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("worktree-create-submit")
            }
        }
        .padding(10)
        .background(KitePalette.toolSurface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private func load() async {
        let targetHost = hostId
        guard activeHostId == targetHost else { return }
        loadGeneration &+= 1
        let generation = loadGeneration
        inventory = nil
        loadFailed = false
        actionError = nil
        removalTarget = nil
        showCreateForm = false
        createRepoRoot = ""
        guard !targetHost.isEmpty else {
            loading = false
            return
        }
        loading = true
        defer {
            if activeHostId == targetHost && loadGeneration == generation {
                loading = false
            }
        }
        do {
            let result = try await model.listWorktrees(hostId: targetHost)
            guard !Task.isCancelled, activeHostId == targetHost, loadGeneration == generation else { return }
            inventory = result
            createRepoRoot = result.repos.first?.repoRoot ?? ""
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, activeHostId == targetHost, loadGeneration == generation else { return }
            loadFailed = true
        }
    }

    private func create() async {
        let targetHost = hostId
        let branch = newBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        let baseRef = newBaseRef.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetHost.isEmpty, activeHostId == targetHost, !createRepoRoot.isEmpty, !branch.isEmpty else { return }
        creating = true
        actionError = nil
        defer {
            if activeHostId == targetHost { creating = false }
        }
        do {
            let request = CreateWorktreeRequestInfo(
                repoRoot: createRepoRoot,
                branch: branch,
                baseRef: baseRef.isEmpty ? nil : baseRef,
                path: nil,
                createBranch: createNewBranch
            )
            let created = try await model.createWorktree(hostId: targetHost, request: request)
            guard activeHostId == targetHost else { return }
            selectedCwd = created.path
            newBranch = ""
            newBaseRef = ""
            showCreateForm = false
            await load()
        } catch is CancellationError {
            return
        } catch {
            guard activeHostId == targetHost else { return }
            actionError = tr("worktree_create_failed")
        }
    }

    private func remove(_ worktree: WorktreeInfo, force: Bool) async {
        let targetHost = hostId
        guard !targetHost.isEmpty, activeHostId == targetHost, removingPath == nil, !creating else { return }
        removingPath = worktree.path
        actionError = nil
        defer {
            if activeHostId == targetHost && removingPath == worktree.path {
                removingPath = nil
            }
        }
        do {
            try await model.removeWorktree(hostId: targetHost, path: worktree.path, force: force)
            guard activeHostId == targetHost else { return }
            if selectedCwd == worktree.path { selectedCwd = "" }
            await load()
        } catch is CancellationError {
            return
        } catch {
            guard activeHostId == targetHost else { return }
            actionError = tr("worktree_remove_failed")
        }
    }
}
