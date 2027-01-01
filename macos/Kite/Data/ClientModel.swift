import AppKit
import Observation
import UniformTypeIdentifiers

// Snapshots are cumulative. Keep at most one outstanding UI delivery when
// several hosts publish while the main actor is busy.
final class StateObserver: CoreObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var pending: CoreSnapshot?
    private let receive: @MainActor @Sendable (CoreSnapshot) -> Void

    init(receive: @escaping @MainActor @Sendable (CoreSnapshot) -> Void) {
        self.receive = receive
    }

    func stateChanged(snapshot: CoreSnapshot) {
        autoreleasepool {
            let schedule = lock.withLock {
                if let pending, pending.revision >= snapshot.revision { return false }
                let first = pending == nil
                pending = snapshot
                return first
            }
            if schedule {
                Task { @MainActor in
                    let latest = lock.withLock {
                        defer { pending = nil }
                        return pending
                    }
                    if let latest { receive(latest) }
                }
            }
        }
    }
}

struct Destination: Hashable {
    let host: String?
    let agent: String?
    let conversation: String
}

struct ChatRequestTarget: Hashable {
    let destination: Destination
    let request: String
}

struct ChatQuestionAnswerDraft {
    var selected: Set<String> = []
    var custom = ""

    mutating func select(_ option: String, multiSelect: Bool) {
        if multiSelect {
            if selected.remove(option) == nil { selected.insert(option) }
        } else {
            selected = [option]
            custom = ""
        }
    }

    mutating func setCustom(_ value: String, multiSelect: Bool) {
        custom = value
        if !multiSelect && !value.isEmpty { selected.removeAll() }
    }

    func value(for field: QuestionFieldInfo) -> String {
        let options = field.options.map(\.label).filter { selected.contains($0) }
        let trimmed = custom.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowsCustom = field.options.isEmpty || field.allowOther
        let typed = allowsCustom && !trimmed.isEmpty ? (field.secret ? custom : trimmed) : ""
        if !field.multiSelect { return options.first ?? typed }
        return (options + (typed.isEmpty ? [] : [typed])).joined(separator: "\n")
    }
}

struct ChatQuestionDraft {
    var page = 0
    var expanded = true
    var answers: [String: ChatQuestionAnswerDraft] = [:]

    func value(for field: QuestionFieldInfo) -> String { answers[field.id]?.value(for: field) ?? "" }
}

enum ChatAction: String {
    case sending = "chat_send_failed"
    case interrupting = "chat_interrupt_failed"
    case resuming = "chat_resume_failed"
    case answering = "chat_answer_failed"
    case approving = "chat_approval_failed"
}

enum ClientDiagnostic: Hashable, Identifiable {
    case native(id: UUID, details: String)
    case core(host: String?, failure: FailureInfo)

    var id: Self { self }
    var details: String {
        switch self {
        case .native(_, let details): details
        case .core(_, let failure): failure.details
        }
    }
}

struct ChatPaneState: Equatable {
    var destination = Destination(host: nil, agent: nil, conversation: "")
    var streamingMessageID: String?
    var canOpenDesktop = false
    var historyWaiting = false
    var historyLoading = false
    var hasOlderHistory = false
    var historyFailed = false
    var interiorGapFailed = false
    var interiorGapIndex: Int?
    var approval: ApprovalInfo?
    var question: QuestionInfo?
    var responsePhase: ResponsePhase = .idle
    var activeTool: ToolActivityInfo?
    var turnIntent: String?
    var failureDetails = ""
}

enum SessionOpenOutcome: Equatable, Sendable {
    case opened
    case missing
    case failed
    case superseded
    case timedOut
}

enum ArchiveSessionOutcome: Equatable, Sendable {
    case completed
    case ignored
    case timedOut
    case failed(String)
}

struct InboxNavigationRequest: Identifiable, Equatable {
    let id = UUID()
    let session: WorkspaceSessionKey
    let noticeId: String?
}

struct ChatConfirmedSendReturn: Equatable, Sendable {
    let id: UInt64
    let host: String?
    let conversation: String
    let destinationGeneration: UInt64
    let navigationGeneration: UInt64
}

@MainActor @Observable
final class ClientModel {
    private static let hostAliasesKey = "hostAliases"
    private static let notificationsEnabledKey = "notificationsEnabled"
    private static let groupByProjectKey = "groupByProject"
    @ObservationIgnored private let defaults: UserDefaults
    private var hostAliases: [String: String]
    private(set) var snapshot: CoreSnapshot?
    private(set) var notifications: [AgentNoticeInfo] = []
    private(set) var handoffInProgress = false
    private(set) var handoffNotice: String?
    private(set) var workspaceToast: String?
    private(set) var navigationRequest: InboxNavigationRequest?
    private(set) var showActiveConversationTrigger: UInt64 = 0
    private(set) var sessionHandoffRequestTrigger: UInt64 = 0
    private(set) var controlRoomRequestTrigger: UInt64 = 0
    private var transcript = ChatTimeline()
    private(set) var messageRevision: UInt64 = 0
    private(set) var chatPaneState = ChatPaneState()
    var chatEntries: [ChatEntry] { transcript.entries }
    var timelineVersion: ChatTimelineVersion { transcript.version }
    var lastTimelineChange: ChatTimelineChange { transcript.lastChange }
    var streamingMessageID: String? { chatPaneState.streamingMessageID }

    func timelineChange(since from: ChatTimelineVersion?) -> ChatTimelineChange {
        transcript.changeSince(from)
    }
    var pendingActions: [InboxPendingActionInfo] { snapshot?.pendingActions ?? [] }
    var pendingActionCount: Int { Int(snapshot?.pendingActionCount ?? 0) }
    /// Authoritative workspace unread total computed by Rust Core (U1–U3).
    var unreadTotal: Int { Int(snapshot?.unreadTotal ?? 0) }
    /// Inbox badge & chat-header Inbox visibility count pending actions only (§3.2 / U6).
    var inboxBadgeCount: Int { pendingActionCount }
    /// Collapsed Session Island retains pending-first, unread-fallback badge semantics (§3.2 / U3).
    var islandBadgeCount: Int { pendingActionCount > 0 ? pendingActionCount : unreadTotal }

    /// Authoritative top-left back-button unread count (§3.2 / U3):
    /// `snapshot.unreadTotal - (isViewingConversation ? visibleSession.unreadCount : 0)`,
    /// equal to the exact sum of row badges in the default unfiltered session list.
    static func topLeftUnreadCount(
        in snapshot: CoreSnapshot?,
        visibleSession: WorkspaceSessionKey?
    ) -> Int {
        guard let snapshot else { return 0 }
        let total = Int(snapshot.unreadTotal)
        guard let visibleSession,
              let session = visibleSession.session(in: snapshot),
              !session.archived,
              !session.delegatedChild else {
            return max(0, total)
        }
        return max(0, total - Int(session.unreadCount))
    }

    func otherSessionsUnreadCount(excluding openSession: WorkspaceSessionKey?) -> Int {
        Self.topLeftUnreadCount(
            in: snapshot,
            visibleSession: isViewingConversation ? openSession : nil
        )
    }
    private var nativeFailure: NativeFailure?
    private var dismissedNativeFailure: UUID?
    private var dismissedCoreFailure: ClientDiagnostic?
    var nativeError: String? { nativeFailure?.details }
    var diagnostic: ClientDiagnostic? {
        if let nativeFailure, nativeFailure.id != dismissedNativeFailure {
            return .native(id: nativeFailure.id, details: nativeFailure.details)
        }
        guard let failure = snapshot?.failure else { return nil }
        let diagnostic = ClientDiagnostic.core(host: snapshot?.selectedHost, failure: failure)
        return diagnostic == dismissedCoreFailure ? nil : diagnostic
    }
    private(set) var busy = false { didSet { refreshChatPaneState() } }
    private(set) var openGeneration: UInt64 = 0
    private(set) var activeOpeningSession: WorkspaceSessionKey?
    private(set) var archivingKeys: Set<WorkspaceSessionKey> = []
    private(set) var pendingArchiveOverrides: [WorkspaceSessionKey: Bool] = [:]
    private(set) var hostAliasesRevision: UInt64 = 0
    static let defaultOpenSessionTimeout: Duration = .seconds(15)
    static let defaultArchiveSessionTimeout: Duration = .seconds(30)
    @ObservationIgnored var openSessionTimeout: Duration = ClientModel.defaultOpenSessionTimeout
    @ObservationIgnored var archiveSessionTimeout: Duration = ClientModel.defaultArchiveSessionTimeout
    @ObservationIgnored private var activeOpenCancel: (() -> Void)?
    @ObservationIgnored private var activeArchiveCancels: [WorkspaceSessionKey: (UInt64, () -> Void)] = [:]
    @ObservationIgnored private var archiveMutationGenerations: [WorkspaceSessionKey: UInt64] = [:]
    @ObservationIgnored private var nextArchiveMutationGeneration: UInt64 = 0
    var draft = ""
    var showArchived = false
    var groupByProject: Bool { didSet { defaults.set(groupByProject, forKey: Self.groupByProjectKey) } }
    var clipboardEnabled: Bool {
        didSet {
            defaults.set(clipboardEnabled, forKey: "clipboardEnabled")
            if oldValue != clipboardEnabled { desktopClipboardPaste.invalidate() }
        }
    }
    var muted: Bool { didSet { media.audio.muted = muted; defaults.set(muted, forKey: "muted") } }
    var notificationsEnabled: Bool {
        didSet {
            defaults.set(notificationsEnabled, forKey: Self.notificationsEnabledKey)
            if notificationsEnabled {
                systemNotifications.requestAuthorizationIfNeeded()
                refreshNotifications()
            } else {
                systemNotifications.removeAllDelivered()
            }
        }
    }
    let media = MediaReceiver()
    @ObservationIgnored private var core: KiteCore?
    @ObservationIgnored private let systemNotifications: SystemNotificationDelivering
    @ObservationIgnored var onRequestFocusWorkspace: (() -> Void)?
    @ObservationIgnored var isWorkspaceSessionVisible: ((String, String) -> Bool)?
    @ObservationIgnored private(set) var isViewingConversation = false
    @ObservationIgnored private var lastNotificationRevision: UInt64?
    @ObservationIgnored private var refreshingNotifications = false
    @ObservationIgnored private var refreshNotificationsAgain = false
    @ObservationIgnored private var desiredViewingSession: WorkspaceSessionKey?
    @ObservationIgnored private var appliedViewingSession: WorkspaceSessionKey?
    @ObservationIgnored private var viewingSyncTask: Task<Void, Never>?
    private struct ConversationSyncTarget: Equatable {
        let host: String?
        let context: String
    }
    @ObservationIgnored private var appliedConversationHost: String?
    @ObservationIgnored private var appliedConversationContext: String?
    @ObservationIgnored private var requestedConversationTarget: ConversationSyncTarget?
    @ObservationIgnored private var requestedConversationIsReset = false
    @ObservationIgnored private var forceResetNextConversationSync = false
    @ObservationIgnored private var conversationSyncRetryAttempt = 0
    @ObservationIgnored private var conversationSyncRetryTask: Task<Void, Never>?
    @ObservationIgnored private var conversationSyncGeneration: UInt64 = 0
    @ObservationIgnored private var conversationSyncTask: Task<Void, Never>?
    @ObservationIgnored private var conversationSyncPending = false
    @ObservationIgnored private var workspaceToastTask: Task<Void, Never>?
    @ObservationIgnored private var handoffTempDirectories: [URL] = []
    @MainActor
    private final class InFlightAttachmentLoad {
        var task: Task<Data, Error>!
        var waiters: Set<UUID> = []
    }
    @ObservationIgnored private let chatAttachmentCache: NSCache<NSString, NSData> = {
        let cache = NSCache<NSString, NSData>()
        cache.totalCostLimit = 64 * 1024 * 1024
        cache.countLimit = 256
        return cache
    }()
    @ObservationIgnored private var activeAttachmentLoads: [String: InFlightAttachmentLoad] = [:]
    @ObservationIgnored private var initialization: Task<Void, Never>?
    @ObservationIgnored private var operation: Task<Void, Never>?
    @ObservationIgnored private var windowFocused = false
    @ObservationIgnored private let desktopClipboardPaste = DesktopClipboardPaste()
    @ObservationIgnored private var destinationGeneration: UInt64 = 0
    private var desktopOperationRequested = false
    private var desktopDiagnosticsVisible = false
    @ObservationIgnored private var draftContext: Destination?
    @ObservationIgnored private var drafts: [DestinationKey: String] = [:]
    private struct DestinationKey: Hashable {
        let host: String?
        let context: String
        init(_ target: Destination) {
            host = target.host
            context = target.conversation
        }
    }
    private var pendingChatActions: [DestinationKey: ChatAction] = [:]
    private var draftOperations: Set<DestinationKey> = []
    private var questionDrafts: [ChatRequestTarget: ChatQuestionDraft] = [:]
    private(set) var questionReopenTarget: ChatRequestTarget?
    private(set) var confirmedSendReturn: ChatConfirmedSendReturn?
    @ObservationIgnored private(set) var transcriptNavigationGeneration: UInt64 = 0
    @ObservationIgnored private var nextConfirmedSendReturnID: UInt64 = 0
    private static let attachmentLimit = 5

    private enum NativeFailureSource: Equatable {
        case workspace
        case initialization
        case connect(String)
        case conversation(Destination, ChatAction?)
    }

    private struct NativeFailure {
        let id = UUID()
        let source: NativeFailureSource
        let details: String
    }

    var destination: Destination { Destination(host: snapshot?.selectedHost, agent: snapshot?.selectedAgent, conversation: snapshot?.conversationContext ?? "") }
    var connected: Bool { snapshot?.connection == .connected }
    var pendingHostKey: HostKeyConfirmation? { snapshot?.pendingHostKey }
    var controlRoom: ControlRoomSummaryInfo? { snapshot?.controlRoom }
    func recommendSessionHost() -> String? { core?.recommendSessionHost() }

    func refreshSessionHostRecommendation() async -> String? {
        guard let core else { return nil }
        let recommended = await core.refreshSessionHostRecommendation()
        if let state = try? core.snapshot() { accept(state) }
        return recommended
    }
    func workspaceAccountUsage() async throws -> [HostAccountUsageInfo] {
        guard let core else { return [] }
        return try await core.workspaceAccountUsage()
    }
    func refreshControlRoom() async throws -> ControlRoomSummaryInfo? {
        guard let core else { return snapshot?.controlRoom }
        let summary = try await core.refreshControlRoom()
        if let latest = try? core.snapshot() { accept(latest) }
        return summary
    }
    func standaloneSettings(update: StandaloneDefaultsInfo? = nil) async throws -> StandaloneSettingsInfo {
        guard let core else { throw KiteError.InvalidState(details: "Core unavailable") }
        if let update { return try await core.setStandaloneDefaults(defaults: update) }
        return try await core.getStandaloneSettings()
    }
    func listWorktrees(hostId: String) async throws -> WorktreeInventoryInfo {
        guard let core else {
            return WorktreeInventoryInfo(hostId: hostId, roots: [], repos: [])
        }
        return try await core.listWorktrees(hostId: hostId)
    }
    func createWorktree(hostId: String, request: CreateWorktreeRequestInfo) async throws -> WorktreeInfo {
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("worktree_create_failed")])
        }
        return try await core.createWorktree(hostId: hostId, request: request)
    }
    func removeWorktree(hostId: String, path: String, force: Bool) async throws {
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("worktree_remove_failed")])
        }
        try await core.removeWorktree(hostId: hostId, path: path, force: force)
    }
    func prepareSessionHandoff(hostId: String, sessionId: String) async throws -> SessionHandoffBriefInfo {
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("session_handoff_load_failed")])
        }
        return try await core.prepareSessionHandoff(hostId: hostId, sessionId: sessionId)
    }
    func executeSessionHandoff(request: ExecuteSessionHandoffRequestInfo) async throws -> SessionHandoffResultInfo {
        guard !busy, let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("session_handoff_failed")])
        }
        busy = true
        defer { busy = false }
        let result = try await core.executeSessionHandoff(request: request)
        if let latest = try? core.snapshot() { accept(latest) }
        if !result.sent,
           !result.initialDraft.isEmpty,
           snapshot?.selectedHost == result.hostId,
           snapshot?.selectedSession == result.sessionId {
            draft = result.initialDraft
            handoffNotice = tr("session_handoff_draft_ready")
        }
        return result
    }
    var recovering: Bool { snapshot?.connection == .reconnecting }
    var desktopOperating: Bool { desktopOperationRequested && snapshot?.desktop.takeover == true }
    var selectedHost: HostRecord? { snapshot?.hosts.first { $0.id == snapshot?.selectedHost } }
    var selectedSessionKey: WorkspaceSessionKey? {
        guard let state = snapshot, let host = state.selectedHost, let session = state.selectedSession else { return nil }
        return WorkspaceSessionKey(hostId: host, sessionId: session)
    }
    var selectedSession: SessionInfo? { snapshot?.sessions.first { $0.id == snapshot?.selectedSession } }
    var currentDestinationGeneration: UInt64 { destinationGeneration }
    func isArchiving(_ key: WorkspaceSessionKey) -> Bool { archivingKeys.contains(key) }
    func effectiveArchived(for key: WorkspaceSessionKey, session: SessionInfo) -> Bool {
        pendingArchiveOverrides[key] ?? session.archived
    }
    var isSelectedSessionArchived: Bool {
        guard let session = selectedSession else { return false }
        if let key = selectedSessionKey, let override = pendingArchiveOverrides[key] {
            return override
        }
        return session.archived
    }

    private var selectedChatAgent: AgentInfo? { snapshot?.agents.first { $0.id == snapshot?.selectedAgent } }
    var composerProvider: ProviderInfo? { snapshot?.providers.first { $0.id == selectedChatAgent?.agent } }
    var sessionNeedingResume: SessionInfo? {
        guard let session = selectedSession,
              isSelectedSessionArchived || selectedChatAgent == nil || snapshot?.failure?.kind == .agentStart else { return nil }
        return session
    }
    var resumeProviderAvailable: Bool {
        guard let session = sessionNeedingResume else { return false }
        return snapshot?.providers.contains { $0.id == session.provider } == true
    }
    var canResumeSession: Bool { connected && destination.host != nil && resumeProviderAvailable && canStartChatAction }

    var composerIssue: String? {
        guard let state = snapshot, connected, state.selectedHost != nil else { return "disconnected" }
        if sessionNeedingResume != nil { return "chat_session_not_running" }
        guard let agent = selectedChatAgent else { return "chat_no_agent" }
        guard let provider = composerProvider else { return "chat_provider_unavailable" }
        if agent.launchPending { return "chat_session_starting" }
        if provider.managedChat && !state.composer.ready {
            return state.composer.loading ? "chat_session_starting" : "chat_backend_unavailable"
        }
        if state.agentPause == .paused { return "chat_agent_paused" }
        if state.agentPause != .running { return "chat_agent_checking" }
        if agent.status == "blocked" && state.question == nil && !responseInProgress {
            return selectedSession?.delegatedChild == true ? "phase_waiting_parent" : "chat_agent_blocked"
        }
        return nil
    }

    var canSend: Bool { canStartChatAction && promptReady && hasDraftContent(draft) }
    var showsInterrupt: Bool { !hasDraftContent(draft) && (interruptibleTurn || chatAction == .interrupting) }
    var canInterrupt: Bool { canStartChatAction && interruptibleTurn }
    var chatAction: ChatAction? { pendingChatActions[DestinationKey(destination)] }
    var attachmentSlots: Int { max(0, Self.attachmentLimit - (snapshot?.composer.uploads.count ?? 0)) }
    var canAddAttachment: Bool { canEditComposerDraft && composerProvider?.attachments == true && attachmentSlots > 0 }
    var canChooseSkills: Bool { canEditComposerDraft && composerProvider?.skills == true }
    var canEditAttachments: Bool { canEditComposerDraft && composerProvider?.attachments == true }
    var editingComposerDraft: Bool { draftOperations.contains(DestinationKey(destination)) }

    private var canStartChatAction: Bool { !busy && chatAction == nil }
    private var promptReady: Bool {
        composerIssue == nil && !editingComposerDraft && snapshot?.composer.uploads.allSatisfy { $0.ready && !$0.failed } == true
    }
    private var canInteractWithAgent: Bool {
        connected && destination.host != nil && selectedChatAgent?.launchPending == false &&
            composerProvider != nil && sessionNeedingResume == nil && snapshot?.agentPause == .running
    }
    private var canEditComposerDraft: Bool { canStartChatAction && !editingComposerDraft && composerDraftReady }
    private var composerDraftReady: Bool {
        connected && destination.host != nil &&
            selectedChatAgent?.launchPending == false && sessionNeedingResume == nil && snapshot?.composer.ready == true
    }
    private var responseInProgress: Bool {
        snapshot?.responsePhase.isInProgress == true
    }
    private var interruptibleTurn: Bool {
        guard canInteractWithAgent, let provider = composerProvider else { return false }
        if provider.managedChat {
            return snapshot?.composer.ready == true && (responseInProgress || snapshot?.responsePhase == .waiting)
        }
        return provider.terminal && ["working", "blocked"].contains(selectedChatAgent?.status ?? "")
    }

    private func hasDraftContent(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
            snapshot?.composer.uploads.isEmpty == false || snapshot?.composer.skills.selected.isEmpty == false
    }

    func hostAlias(for id: String) -> String? { hostAliases[id] }
    func displayName(for host: HostRecord) -> String { hostAlias(for: host.id) ?? host.host }
    func displayHostLabel(for hostId: String, fallback: String) -> String {
        if let alias = hostAlias(for: hostId), !alias.isEmpty { return alias }
        if !fallback.isEmpty { return fallback }
        if let record = snapshot?.hosts.first(where: { $0.id == hostId }) { return record.host }
        return hostId
    }
    func displayMachine(for task: SubagentInfo) -> String? {
        task.hostId.flatMap { hostAlias(for: $0) } ?? task.machine
    }
    func hostMatches(_ host: HostRecord, query: String) -> Bool {
        host.host.localizedCaseInsensitiveContains(query) || hostAlias(for: host.id)?.localizedCaseInsensitiveContains(query) == true
    }

    init(
        defaults: UserDefaults = .standard,
        core: KiteCore? = nil,
        systemNotifications: SystemNotificationDelivering? = nil
    ) {
        self.defaults = defaults
        self.core = core
        self.systemNotifications = systemNotifications ?? MacSystemNotificationCenter()
        hostAliases = defaults.dictionary(forKey: Self.hostAliasesKey) as? [String: String] ?? [:]
        groupByProject = defaults.bool(forKey: Self.groupByProjectKey)
        clipboardEnabled = defaults.bool(forKey: "clipboardEnabled")
        muted = defaults.bool(forKey: "muted")
        notificationsEnabled = defaults.object(forKey: Self.notificationsEnabledKey) as? Bool ?? true
        self.systemNotifications.shouldSuppressPresentation = { [weak self] hostId, sessionId in
            self?.isFocusedOnSession(hostId: hostId, sessionId: sessionId) ?? false
        }
        self.systemNotifications.onOpenTarget = { [weak self] hostId, sessionId, noticeId in
            self?.requestNavigation(hostId: hostId, sessionId: sessionId, noticeId: noticeId)
        }
        guard core == nil, ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil else { return }
        let observer = StateObserver { [weak self] next in self?.accept(next) }
        do { self.core = try KiteCore(secretStore: DeviceKeyStore(), observer: observer) }
        catch { reportNativeError(String(describing: error), source: .initialization) }
        media.attach()
        media.audio.muted = muted
        media.leaveOperation = { [weak self] in self?.takeover(false) }
        media.requestClipboardPaste = { [weak self] canvas, isRepeat in
            self?.pasteDesktopClipboard(from: canvas, isRepeat: isRepeat) ?? false
        }
    }

    func initialize() async {
        if snapshot?.initialized == true { return }
        if let initialization { await initialization.value; return }
        guard let core else { return }
        let previousFailure = nativeFailureID(for: .initialization)
        let task = Task { @MainActor in
            do {
                let folder = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("io.github.wenshiqi0.kite.mac/core", isDirectory: true)
                try await core.initialize(dataDirectory: folder.path, deviceName: "kite@macOS", legacy: LegacyData(source: "macos-v1", host: nil, trustedKeys: []))
                accept(try core.snapshot())
                clearNativeError(previousFailure)
                if notificationsEnabled { systemNotifications.requestAuthorizationIfNeeded() }
                try await core.restoreConnection()
            } catch { reportNativeError(String(describing: error), source: .initialization) }
        }
        initialization = task
        await task.value
        initialization = nil
    }

    func networkChanged(available: Bool) {
        try? core?.networkChanged(available: available)
    }

    #if DEBUG
    func writeIdentityProbe(to url: URL) {
        var report: [String: Any] = ["initialized": snapshot?.initialized == true,
            "device_id": snapshot?.deviceId ?? "",
            "fingerprint": snapshot?.deviceKey?.fingerprint ?? "",
            "error": nativeError ?? ""]
        do {
            report["existing_ssh_identity_readable"] = try DeviceKeyStore().read(name: "ssh-ed25519") != nil
            report["existing_stream_identity_readable"] = try DeviceKeyStore().read(name: "sunshine-identity") != nil
        } catch { report["error"] = String(describing: error) }
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url, options: .atomic)
        }
    }
    #endif

    static func conversationSyncRetryDelayMs(attempt: Int) -> UInt64 {
        let clamped = UInt64(min(max(attempt, 0), 5))
        return min(2_000, 100 << clamped)
    }

    func accept(_ next: CoreSnapshot) {
        if let current = snapshot, next.revision <= current.revision {
            if conversationSyncRetryTask == nil && needsConversationSync(for: current) {
                synchronizeConversation()
            }
            return
        }
        let previous = destination
        let previousConversationRevision = snapshot?.conversationRevision
        let nextDestination = Destination(host: next.selectedHost, agent: next.selectedAgent, conversation: next.conversationContext)
        if previous != nextDestination {
            destinationGeneration &+= 1
            if case .conversation = nativeFailure?.source { nativeFailure = nil }
            handoffNotice = nil
            let oldKey = DestinationKey(previous)
            let newKey = DestinationKey(nextDestination)
            if oldKey != newKey {
                drafts[oldKey] = draft.isEmpty ? nil : draft
                draft = drafts.removeValue(forKey: newKey) ?? ""
            }
            questionReopenTarget = nil
            media.input.cancel()
        }
        if case .core(let host, let failure) = dismissedCoreFailure, host == next.selectedHost, next.failure != failure {
            dismissedCoreFailure = nil
        }
        if questionReopenTarget?.request != next.question?.id { questionReopenTarget = nil }
        let previousHost = snapshot?.selectedHost
        let previousSession = snapshot?.selectedSession
        let connectionDropped = snapshot?.connection == .connected && next.connection != .connected
        if previous.host != nextDestination.host || next.desktop.status != .streaming || connectionDropped || next.connection == .reconnecting {
            desktopOperationRequested = false
            if next.desktop.status != .streaming || connectionDropped || next.connection == .reconnecting {
                media.input.cancel()
            }
        }
        snapshot = next
        if !pendingArchiveOverrides.isEmpty {
            let convergedKeys = pendingArchiveOverrides.keys.filter { key in
                guard !archivingKeys.contains(key) else { return false }
                guard let session = key.session(in: next) else { return true }
                return session.archived == pendingArchiveOverrides[key]
            }
            for key in convergedKeys {
                pendingArchiveOverrides.removeValue(forKey: key)
            }
        }
        if needsConversationSync(for: next, previousConversationRevision: previousConversationRevision) {
            synchronizeConversation()
        }
        refreshChatPaneState()
        let enableInput = desktopOperating && NSApp.isActive && windowFocused
        if media.input.enabled != enableInput { media.input.enabled = enableInput }
        if next.initialized && (lastNotificationRevision != next.notificationRevision
                                || previousHost != next.selectedHost
                                || previousSession != next.selectedSession) {
            lastNotificationRevision = next.notificationRevision
            refreshNotifications()
        }
        if next.initialized {
            syncViewingState()
        }
    }

    func setViewingConversation(_ viewing: Bool) {
        let changed = isViewingConversation != viewing
        isViewingConversation = viewing
        if changed || viewing {
            syncViewingState()
        }
    }

    func workspaceVisibilityChanged() {
        guard snapshot?.initialized == true else { return }
        syncViewingState()
        if currentDesiredViewingSession() == nil {
            refreshNotifications()
        }
    }

    private func currentDesiredViewingSession() -> WorkspaceSessionKey? {
        guard isViewingConversation,
              let state = snapshot,
              state.initialized,
              let host = state.selectedHost, !host.isEmpty,
              let session = state.selectedSession, !session.isEmpty else {
            return nil
        }
        if let check = isWorkspaceSessionVisible, !check(host, session) {
            return nil
        }
        return WorkspaceSessionKey(hostId: host, sessionId: session)
    }

    private func syncViewingState() {
        guard core != nil, snapshot?.initialized == true else { return }
        let desired = currentDesiredViewingSession()
        guard desired != desiredViewingSession else { return }
        desiredViewingSession = desired
        if let desired {
            let deliveredToClear = notifications
                .filter { $0.hostId == desired.hostId && $0.sessionId == desired.sessionId }
                .map(\.id)
            systemNotifications.removeDelivered(ids: deliveredToClear)
        }
        guard viewingSyncTask == nil else { return }
        viewingSyncTask = Task { @MainActor [weak self] in
            defer { self?.viewingSyncTask = nil }
            while let self, let core = self.core {
                let target = self.desiredViewingSession
                if target == self.appliedViewingSession { break }
                if let previous = self.appliedViewingSession, previous != target {
                    try? await core.setViewing(hostId: previous.hostId, sessionId: previous.sessionId, visible: false)
                    self.appliedViewingSession = nil
                }
                if let target, target == self.desiredViewingSession {
                    try? await core.setViewing(hostId: target.hostId, sessionId: target.sessionId, visible: true)
                    self.appliedViewingSession = target
                    if let latest = await Self.fetchLatestSnapshot(from: core, priority: .utility) {
                        self.accept(latest)
                    }
                }
            }
        }
    }

    func showWorkspaceToast(_ message: String) {
        workspaceToastTask?.cancel()
        workspaceToast = message
        workspaceToastTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(3_200)) } catch { return }
            guard let self, self.workspaceToast == message else { return }
            self.workspaceToast = nil
            self.workspaceToastTask = nil
        }
    }

    func dismissWorkspaceToast() {
        workspaceToastTask?.cancel()
        workspaceToastTask = nil
        workspaceToast = nil
    }

    func isFocusedOnSession(hostId: String, sessionId: String) -> Bool {
        if let check = isWorkspaceSessionVisible {
            return check(hostId, sessionId)
        }
        return false
    }

    func requestNavigation(hostId: String, sessionId: String, noticeId: String? = nil) {
        guard !hostId.isEmpty, !sessionId.isEmpty else { return }
        navigationRequest = InboxNavigationRequest(
            session: WorkspaceSessionKey(hostId: hostId, sessionId: sessionId),
            noticeId: noticeId
        )
        onRequestFocusWorkspace?()
    }

    func consumeNavigationRequest(_ id: UUID) {
        if navigationRequest?.id == id { navigationRequest = nil }
    }

    func requestShowActiveConversation() {
        showActiveConversationTrigger &+= 1
        onRequestFocusWorkspace?()
    }

    func requestSessionHandoff() {
        guard connected, selectedHost != nil, selectedSession != nil else { return }
        sessionHandoffRequestTrigger &+= 1
        onRequestFocusWorkspace?()
    }

    func requestControlRoom() {
        controlRoomRequestTrigger &+= 1
        onRequestFocusWorkspace?()
    }

    func dismissHandoffNotice() { handoffNotice = nil }

    func refreshNotifications(nowMs: Int64? = nil) {
        guard let core, snapshot?.initialized == true else { return }
        if refreshingNotifications {
            refreshNotificationsAgain = true
            return
        }
        refreshingNotifications = true
        Task { @MainActor in
            defer {
                refreshingNotifications = false
                if refreshNotificationsAgain {
                    refreshNotificationsAgain = false
                    refreshNotifications()
                }
            }
            let notices = await Task.detached(priority: .userInitiated) { core.notifications() }.value
            // Acknowledgements or navigation during the read require a fresh plan.
            guard !refreshNotificationsAgain else { return }
            notifications = notices
            let items = notices.map {
                NotificationDeliveryItem(
                    id: $0.id,
                    hostId: $0.hostId,
                    sessionId: $0.sessionId,
                    createdMs: $0.createdMs,
                    read: $0.read,
                    alerted: $0.alerted
                )
            }
            let plan = NotificationDeliveryPlanner.plan(
                items: items,
                nowMs: nowMs ?? Int64(Date().timeIntervalSince1970 * 1000),
                notificationsEnabled: notificationsEnabled,
                isFocusedOnSession: { [weak self] hostId, sessionId in
                    self?.isFocusedOnSession(hostId: hostId, sessionId: sessionId) ?? false
                }
            )
            let byID = Dictionary(uniqueKeysWithValues: notices.map { ($0.id, $0) })
            if !plan.markReadAndAlerted.isEmpty {
                systemNotifications.removeDelivered(ids: plan.markReadAndAlerted)
            }
            var alerted = plan.markAlertedOnly
            for id in plan.deliverIDs {
                guard let notice = byID[id] else { continue }
                let hostLabel = displayHostLabel(for: notice.hostId, fallback: notice.hostLabel)
                let content = SystemNotificationContent(
                    id: notice.id,
                    hostId: notice.hostId,
                    sessionId: notice.sessionId,
                    title: notice.title.isEmpty ? tr("notice_title") : notice.title,
                    subtitle: hostLabel,
                    body: noticeKindLabel(notice.kind),
                    threadId: "kite-agent-\(notice.hostId)"
                )
                if await systemNotifications.deliver(content) {
                    alerted.append(notice.id)
                }
            }
            if !plan.markReadAndAlerted.isEmpty || !alerted.isEmpty {
                try? await core.acknowledgeNotifications(readIds: plan.markReadAndAlerted, alertedIds: alerted)
            }
        }
    }

    func markAllNotificationsRead() {
        guard core != nil else { return }
        if refreshingNotifications { refreshNotificationsAgain = true }
        systemNotifications.removeAllDelivered()
        if notifications.contains(where: { !$0.read }) {
            notifications = notifications.map { notice in
                guard !notice.read else { return notice }
                var copy = notice
                copy.read = true
                return copy
            }
        }
        command(scoped: false) { [weak self] core in
            do {
                try await core.markAllNotificationsRead()
                guard let self else { return }
                if let latest = try? core.snapshot() {
                    self.accept(latest)
                }
                self.refreshNotifications()
            } catch {
                self?.refreshNotifications()
                throw error
            }
        }
    }

    func markSessionNotificationsRead(hostId: String, sessionId: String) {
        guard core != nil, !hostId.isEmpty, !sessionId.isEmpty else { return }
        if refreshingNotifications { refreshNotificationsAgain = true }
        let deliveredToClear = notifications
            .filter { $0.hostId == hostId && $0.sessionId == sessionId }
            .map(\.id)
        systemNotifications.removeDelivered(ids: deliveredToClear)
        if notifications.contains(where: { $0.hostId == hostId && $0.sessionId == sessionId && !$0.read }) {
            notifications = notifications.map { notice in
                guard notice.hostId == hostId && notice.sessionId == sessionId && !notice.read else { return notice }
                var copy = notice
                copy.read = true
                return copy
            }
        }
        command(scoped: false) { [weak self] core in
            do {
                try await core.markSessionNotificationsRead(hostId: hostId, sessionId: sessionId)
                guard let self else { return }
                if let latest = try? core.snapshot() {
                    self.accept(latest)
                }
                self.refreshNotifications()
            } catch {
                self?.refreshNotifications()
                throw error
            }
        }
    }

    func acknowledgeNotificationRead(id: String) {
        guard core != nil, !id.isEmpty else { return }
        if refreshingNotifications { refreshNotificationsAgain = true }
        systemNotifications.removeDelivered(ids: [id])
        if let index = notifications.firstIndex(where: { $0.id == id && (!$0.read || !$0.alerted) }) {
            var updated = notifications
            updated[index].read = true
            updated[index].alerted = true
            notifications = updated
        }
        command(scoped: false) { [weak self] core in
            do {
                try await core.acknowledgeNotification(id: id, read: true, alerted: true)
                guard let self else { return }
                if let latest = try? core.snapshot() {
                    self.accept(latest)
                }
                self.refreshNotifications()
            } catch {
                self?.refreshNotifications()
                throw error
            }
        }
    }

    private func refreshChatPaneState() {
        let state = snapshot
        let target = destination
        let phase = state?.responsePhase ?? .idle
        let next = ChatPaneState(
            destination: target,
            streamingMessageID: phase == .responding ? transcript.streamingAssistantID : nil,
            canOpenDesktop: connected && !busy,
            historyWaiting: state?.history.waiting == true,
            historyLoading: state?.history.loading == true,
            hasOlderHistory: state?.history.hasOlder == true && state?.connection == .connected,
            historyFailed: state?.history.failed == true,
            interiorGapFailed: state?.history.interiorGapFailed == true,
            interiorGapIndex: state?.history.interiorGapIndex.map(Int.init),
            approval: target.agent != nil ? state?.approval : nil,
            question: target.agent != nil ? state?.question : nil,
            responsePhase: phase,
            activeTool: state?.activeTool,
            turnIntent: state?.turnIntent,
            failureDetails: phase == .failed ? (state?.composer.details ?? "") : ""
        )
        if chatPaneState != next { chatPaneState = next }
    }

    private func needsConversationSync(
        for state: CoreSnapshot,
        previousConversationRevision: UInt64? = nil
    ) -> Bool {
        if appliedConversationHost != state.selectedHost
            || appliedConversationContext != state.conversationContext
            || transcript.version.context != state.conversationContext
            || forceResetNextConversationSync {
            return true
        }
        if messageRevision < state.conversationRevision {
            return true
        }
        if let previousConversationRevision,
           state.conversationRevision != previousConversationRevision,
           state.conversationRevision != messageRevision {
            return true
        }
        return false
    }

    private func synchronizeConversation() {
        guard let core, let state = snapshot else { return }
        conversationSyncRetryTask?.cancel()
        conversationSyncRetryTask = nil

        let target = ConversationSyncTarget(host: state.selectedHost, context: state.conversationContext)
        let inFlightSameTarget = conversationSyncTask != nil
            && requestedConversationTarget == target
            && transcript.version.context == state.conversationContext

        let contextChanged = !inFlightSameTarget && (
            appliedConversationHost != state.selectedHost
                || appliedConversationContext != state.conversationContext
                || transcript.version.context != state.conversationContext
        )
        if contextChanged {
            conversationSyncGeneration &+= 1
            conversationSyncTask?.cancel()
            conversationSyncTask = nil
            requestedConversationTarget = nil
            requestedConversationIsReset = false
            conversationSyncPending = false
            transcript.resetEmpty(context: state.conversationContext)
            messageRevision = 0
            appliedConversationHost = nil
            appliedConversationContext = nil
            draftContext = nil
        }

        if state.conversationContext.isEmpty && state.conversationRevision == 0 {
            conversationSyncGeneration &+= 1
            conversationSyncTask?.cancel()
            conversationSyncTask = nil
            requestedConversationTarget = nil
            requestedConversationIsReset = false
            conversationSyncPending = false
            appliedConversationHost = state.selectedHost
            appliedConversationContext = ""
            messageRevision = 0
            draftContext = destination
            forceResetNextConversationSync = false
            conversationSyncRetryAttempt = 0
            refreshChatPaneState()
            return
        }

        if conversationSyncTask != nil {
            if forceResetNextConversationSync && !requestedConversationIsReset {
                conversationSyncGeneration &+= 1
                conversationSyncTask?.cancel()
                conversationSyncTask = nil
                requestedConversationTarget = nil
                requestedConversationIsReset = false
                conversationSyncPending = false
            } else {
                conversationSyncPending = true
                return
            }
        }

        let requestReset = contextChanged || forceResetNextConversationSync
        let queryContext = forceResetNextConversationSync ? "" : state.conversationContext
        let queryRevision = requestReset ? 0 : messageRevision
        let expectedHost = state.selectedHost
        let expectedContext = state.conversationContext
        let expectedDestination = destination
        conversationSyncGeneration &+= 1
        let syncGeneration = conversationSyncGeneration
        requestedConversationTarget = target
        requestedConversationIsReset = requestReset
        if contextChanged {
            refreshChatPaneState()
        }

        conversationSyncTask = Task { @MainActor [weak self] in
            let delta = await Task.detached(priority: .userInitiated) {
                core.conversationSince(context: queryContext, revision: queryRevision)
            }.value
            guard let self else { return }
            guard !Task.isCancelled, self.conversationSyncGeneration == syncGeneration else { return }
            self.conversationSyncTask = nil
            self.requestedConversationTarget = nil
            self.requestedConversationIsReset = false
            let hadPending = self.conversationSyncPending
            self.conversationSyncPending = false
            guard let latestState = self.snapshot,
                  latestState.selectedHost == expectedHost,
                  latestState.conversationContext == expectedContext else {
                if let current = self.snapshot, self.needsConversationSync(for: current) {
                    self.synchronizeConversation()
                }
                return
            }

            let contextMatches = delta.context == latestState.conversationContext
            let revisionAcceptable = requestReset || delta.reset || delta.revision >= self.messageRevision
            let applied = contextMatches
                && revisionAcceptable
                && self.transcript.apply(delta, changingConversation: requestReset)
            guard applied else {
                if !requestReset {
                    self.forceResetNextConversationSync = true
                }
                self.scheduleConversationSyncRetry()
                self.refreshChatPaneState()
                return
            }

            self.appliedConversationHost = latestState.selectedHost
            self.appliedConversationContext = delta.context
            self.messageRevision = delta.revision
            self.draftContext = expectedDestination
            self.forceResetNextConversationSync = false

            if hadPending && self.needsConversationSync(for: latestState) {
                self.conversationSyncRetryAttempt = 0
                self.refreshChatPaneState()
                self.synchronizeConversation()
                return
            }
            if delta.revision < latestState.conversationRevision {
                self.scheduleConversationSyncRetry()
            } else {
                self.conversationSyncRetryAttempt = 0
            }
            self.refreshChatPaneState()
        }
    }

    private func scheduleConversationSyncRetry() {
        let delayMs = Self.conversationSyncRetryDelayMs(attempt: conversationSyncRetryAttempt)
        conversationSyncRetryAttempt = min(conversationSyncRetryAttempt + 1, 8)
        conversationSyncRetryTask?.cancel()
        conversationSyncRetryTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(delayMs)) } catch { return }
            guard !Task.isCancelled, let self, let core = self.core else { return }
            self.conversationSyncRetryTask = nil
            if let latest = try? core.snapshot(),
               self.snapshot == nil || latest.revision > self.snapshot!.revision {
                self.accept(latest)
                return
            }
            if let current = self.snapshot, self.needsConversationSync(for: current) {
                self.synchronizeConversation()
            }
        }
    }

    func loadOlderHistory(context: String) async -> Bool {
        guard let core, !context.isEmpty, destination.conversation == context else { return false }
        let target = destination
        let generation = destinationGeneration
        do {
            try await core.loadOlderHistory(context: context)
            if let latest = try? core.snapshot() { accept(latest) }
            return destination == target && generation == destinationGeneration
        } catch is CancellationError {
            return false
        } catch {
            if generation == destinationGeneration {
                reportNativeError(failureMessage(error), source: .conversation(target, nil))
            }
            return false
        }
    }

    func subscribeHostResources(hostId: String) throws -> WorkspaceFeed? {
        try core?.subscribeHostResources(hostId: hostId)
    }

    func subscribeTerminalOutput(hostId: String, agentId: String) throws -> WorkspaceFeed? {
        try core?.subscribeTerminalOutput(hostId: hostId, agentId: agentId)
    }

    /// Capture before the asynchronous hop; stale UI actions never reach a new target.
    func command(scoped: Bool = true, _ action: @escaping @MainActor (KiteCore) async throws -> Void) {
        guard let core else { return }
        let target = destination
        let generation = destinationGeneration
        Task { @MainActor in
            guard !scoped || target == destination else { return }
            do { try await action(core) }
            catch is CancellationError { return }
            catch {
                if !scoped || generation == destinationGeneration {
                    reportNativeError(failureMessage(error), source: scoped ? .conversation(target, nil) : .workspace)
                }
            }
        }
    }

    func connect(_ id: String) {
        guard !busy, let core else { return }
        let source = NativeFailureSource.connect(id)
        let previousFailure = nativeFailureID(for: source)
        busy = true
        releaseDesktopInput()
        operation = Task { @MainActor in
            defer { busy = false }
            do {
                try await core.connect(hostId: id)
                clearNativeError(previousFailure)
            } catch { reportNativeError(String(describing: error), source: source) }
        }
    }
    func save(_ host: HostRecord, alias: String) async -> Bool {
        guard let core else { return false }
        do {
            let id = try await core.saveHost(host: host)
            let trimmedAlias = alias.trimmingCharacters(in: .whitespacesAndNewlines)
            hostAliases[id] = trimmedAlias.isEmpty ? nil : trimmedAlias
            hostAliasesRevision &+= 1
            defaults.set(hostAliases, forKey: Self.hostAliasesKey)
            return true
        } catch {
            reportNativeError(String(describing: error))
            return false
        }
    }
    func disconnect() {
        releaseDesktopInput()
        let host = snapshot?.selectedHost
        command(scoped: false) { [weak self] core in
            guard self?.snapshot?.selectedHost == host else { return }
            try await core.disconnect()
        }
    }
    func forgetHost(_ id: String) {
        if id == snapshot?.selectedHost { releaseDesktopInput() }
        command(scoped: false) { core in
            try await core.forgetHost(hostId: id)
        }
    }
    func open(_ session: WorkspaceSessionKey) async -> Bool {
        await openSessionWithOutcome(session) == .opened
    }

    /// Cancels any in-flight session open waiter (latest-wins preemption or back navigation)
    /// without blocking on a slow/unresponsive FFI call.
    func cancelPendingSessionOpen() {
        openGeneration &+= 1
        let cancel = activeOpenCancel
        activeOpenCancel = nil
        activeOpeningSession = nil
        cancel?()
    }

    /// Begins a latest-wins session open generation synchronously on `@MainActor`.
    @discardableResult
    func beginSessionOpen(for session: WorkspaceSessionKey) -> UInt64 {
        openGeneration &+= 1
        let cancel = activeOpenCancel
        activeOpenCancel = nil
        activeOpeningSession = session
        cancel?()
        return openGeneration
    }

    private enum AsyncOpenRaceResult: Sendable {
        case succeeded
        case failed(Error)
        case timedOut
        case cancelled
    }

    private final class SingleShotOpenRaceBox: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<AsyncOpenRaceResult, Never>?
        private var timeoutTask: Task<Void, Never>?
        private var resolved = false
        private var bufferedResult: AsyncOpenRaceResult?

        func attach(_ continuation: CheckedContinuation<AsyncOpenRaceResult, Never>) {
            let immediate: AsyncOpenRaceResult? = lock.withLock {
                if let buffered = bufferedResult {
                    bufferedResult = nil
                    return buffered
                }
                self.continuation = continuation
                return nil
            }
            if let immediate {
                continuation.resume(returning: immediate)
            }
        }

        func setTimeoutTask(_ task: Task<Void, Never>) {
            let shouldCancel = lock.withLock { () -> Bool in
                if resolved { return true }
                timeoutTask = task
                return false
            }
            if shouldCancel { task.cancel() }
        }

        func resolve(_ result: AsyncOpenRaceResult) {
            let (cont, timer): (CheckedContinuation<AsyncOpenRaceResult, Never>?, Task<Void, Never>?) = lock.withLock {
                guard !resolved else { return (nil, nil) }
                resolved = true
                let cont = continuation
                continuation = nil
                let timer = timeoutTask
                timeoutTask = nil
                if cont == nil {
                    bufferedResult = result
                }
                return (cont, timer)
            }
            timer?.cancel()
            cont?.resume(returning: result)
        }
    }

    private func raceOpenWorkspaceSession(
        core: KiteCore,
        session: WorkspaceSessionKey,
        timeout: Duration
    ) async -> AsyncOpenRaceResult {
        let box = SingleShotOpenRaceBox()
        activeOpenCancel = { box.resolve(.cancelled) }

        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            box.resolve(.timedOut)
        }
        box.setTimeoutTask(timer)

        Task {
            do {
                try await core.openWorkspaceSession(hostId: session.hostId, sessionId: session.sessionId)
                box.resolve(.succeeded)
            } catch {
                box.resolve(.failed(error))
            }
        }

        return await withCheckedContinuation { continuation in
            box.attach(continuation)
        }
    }

    private static func fetchLatestSnapshot(
        from core: KiteCore,
        priority: TaskPriority = .userInitiated
    ) async -> CoreSnapshot? {
        await Task.detached(priority: priority) {
            try? core.snapshot()
        }.value
    }

    private func awaitCurrentConversationSyncIfNeeded(forOpenGeneration gen: UInt64) async {
        guard openGeneration == gen, let syncTask = conversationSyncTask else { return }
        let box = SingleShotOpenRaceBox()
        let previousCancel = activeOpenCancel
        activeOpenCancel = {
            previousCancel?()
            box.resolve(.cancelled)
        }
        let timer = Task {
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            box.resolve(.timedOut)
        }
        box.setTimeoutTask(timer)
        Task { @MainActor in
            await syncTask.value
            box.resolve(.succeeded)
        }
        _ = await withCheckedContinuation { continuation in
            box.attach(continuation)
        }
        if openGeneration == gen {
            activeOpenCancel = nil
        }
    }

    func openSessionWithOutcome(
        _ session: WorkspaceSessionKey,
        generation preacquiredGeneration: UInt64? = nil
    ) async -> SessionOpenOutcome {
        guard !busy, let core else {
            if let preacquiredGeneration, openGeneration == preacquiredGeneration {
                activeOpeningSession = nil
            }
            return .failed
        }
        let gen: UInt64
        if let preacquiredGeneration {
            guard openGeneration == preacquiredGeneration else { return .superseded }
            gen = preacquiredGeneration
        } else {
            gen = beginSessionOpen(for: session)
        }

        if session.hostId != snapshot?.selectedHost { releaseDesktopInput() }
        let raceResult = await raceOpenWorkspaceSession(core: core, session: session, timeout: openSessionTimeout)

        guard openGeneration == gen else { return .superseded }
        activeOpenCancel = nil

        switch raceResult {
        case .cancelled:
            return .superseded
        case .timedOut:
            activeOpeningSession = nil
            reportNativeError(tr("session_open_timed_out"), source: .conversation(destination, nil))
            return .timedOut
        case .succeeded:
            if let latest = await Self.fetchLatestSnapshot(from: core) {
                guard openGeneration == gen else { return .superseded }
                accept(latest)
                await awaitCurrentConversationSyncIfNeeded(forOpenGeneration: gen)
            }
            guard openGeneration == gen else { return .superseded }
            activeOpeningSession = nil
            if snapshot?.selectedHost == session.hostId && snapshot?.selectedSession == session.sessionId {
                return .opened
            }
            let hostPresent = (snapshot?.hosts.contains(where: { $0.id == session.hostId }) == true)
                || (snapshot?.hostConnections.contains(where: { $0.hostId == session.hostId }) == true)
            if !hostPresent || session.session(in: snapshot) == nil {
                return .missing
            }
            return .failed
        case .failed(let error):
            if let latest = await Self.fetchLatestSnapshot(from: core) {
                guard openGeneration == gen else { return .superseded }
                accept(latest)
            }
            guard openGeneration == gen else { return .superseded }
            activeOpeningSession = nil
            let message = failureMessage(error)
            let hostPresent = (snapshot?.hosts.contains(where: { $0.id == session.hostId }) == true)
                || (snapshot?.hostConnections.contains(where: { $0.hostId == session.hostId }) == true)
            let connectedAndMissing = session.connection(in: snapshot)?.connection == .connected
                && session.session(in: snapshot) == nil
            if !hostPresent || connectedAndMissing || Self.isMissingSessionFailure(message) {
                return .missing
            }
            reportNativeError(String(describing: error), source: .conversation(destination, nil))
            return .failed
        }
    }

    private func raceArchiveSession(
        core: KiteCore,
        key: WorkspaceSessionKey,
        archived: Bool,
        preferredNext: WorkspaceSessionKey?,
        mutationGen: UInt64,
        timeout: Duration
    ) async -> AsyncOpenRaceResult {
        let box = SingleShotOpenRaceBox()
        activeArchiveCancels[key] = (mutationGen, { box.resolve(.cancelled) })

        let timer = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            box.resolve(.timedOut)
        }
        box.setTimeoutTask(timer)

        Task {
            do {
                try await core.archiveSession(
                    hostId: key.hostId,
                    sessionId: key.sessionId,
                    archived: archived,
                    preferredNext: preferredNext
                )
                box.resolve(.succeeded)
            } catch {
                box.resolve(.failed(error))
            }
        }

        return await withCheckedContinuation { continuation in
            box.attach(continuation)
        }
    }

    /// Starts an optimistic, per-key deduplicated archive/restore mutation with bounded timeout
    /// without locking global `model.busy`. When archiving the currently selected session, pass
    /// `preferredNext` so Core atomically switches within the same archive generation and rolls
    /// back selection on remote failure unless the user navigated elsewhere in the meantime.
    @discardableResult
    func startArchiveSession(
        _ key: WorkspaceSessionKey,
        archived: Bool,
        preferredNext: WorkspaceSessionKey? = nil
    ) -> Task<ArchiveSessionOutcome, Never>? {
        guard !busy, let core, !archivingKeys.contains(key) else { return nil }
        guard key.connection(in: snapshot)?.connection == .connected,
              let session = key.session(in: snapshot),
              effectiveArchived(for: key, session: session) != archived else { return nil }

        if let preferredNext, preferredNext.hostId != snapshot?.selectedHost {
            releaseDesktopInput()
        }

        nextArchiveMutationGeneration &+= 1
        let mutationGen = nextArchiveMutationGeneration
        archiveMutationGenerations[key] = mutationGen
        archivingKeys.insert(key)
        pendingArchiveOverrides[key] = archived
        refreshChatPaneState()

        return Task { @MainActor [weak self] in
            guard let self else { return .ignored }
            let raceResult = await self.raceArchiveSession(
                core: core,
                key: key,
                archived: archived,
                preferredNext: preferredNext,
                mutationGen: mutationGen,
                timeout: self.archiveSessionTimeout
            )
            if self.activeArchiveCancels[key]?.0 == mutationGen {
                self.activeArchiveCancels.removeValue(forKey: key)
            }

            switch raceResult {
            case .succeeded:
                let stillNeedsRefresh = key.session(in: self.snapshot)?.archived != archived
                    || (archived && preferredNext != nil && self.selectedSessionKey == key)
                if stillNeedsRefresh {
                    if let latest = await Self.fetchLatestSnapshot(from: core) {
                        self.accept(latest)
                    }
                }
                if self.archiveMutationGenerations[key] == mutationGen {
                    self.archivingKeys.remove(key)
                    self.pendingArchiveOverrides.removeValue(forKey: key)
                    self.refreshChatPaneState()
                }
                return .completed
            case .cancelled:
                if self.archiveMutationGenerations[key] == mutationGen {
                    self.archivingKeys.remove(key)
                    self.pendingArchiveOverrides.removeValue(forKey: key)
                    self.refreshChatPaneState()
                }
                return .ignored
            case .timedOut:
                if let latest = await Self.fetchLatestSnapshot(from: core) {
                    self.accept(latest)
                }
                if self.archiveMutationGenerations[key] == mutationGen {
                    self.archivingKeys.remove(key)
                    self.pendingArchiveOverrides.removeValue(forKey: key)
                    self.refreshChatPaneState()
                }
                let message = tr(archived ? "archive_session_timed_out" : "restore_session_timed_out")
                self.reportNativeError(message, source: .workspace)
                self.showWorkspaceToast(message)
                return .timedOut
            case .failed(let error):
                if error is CancellationError {
                    if self.archiveMutationGenerations[key] == mutationGen {
                        self.archivingKeys.remove(key)
                        self.pendingArchiveOverrides.removeValue(forKey: key)
                        self.refreshChatPaneState()
                    }
                    return .ignored
                }
                if let latest = await Self.fetchLatestSnapshot(from: core) {
                    self.accept(latest)
                }
                if self.archiveMutationGenerations[key] == mutationGen {
                    self.archivingKeys.remove(key)
                    self.pendingArchiveOverrides.removeValue(forKey: key)
                    self.refreshChatPaneState()
                }
                let details = self.failureMessage(error)
                let title = tr(archived ? "archive_session_failed" : "restore_session_failed")
                let combined = details.isEmpty ? title : "\(title)\n\(details)"
                self.reportNativeError(combined, source: .workspace)
                self.showWorkspaceToast(title)
                return .failed(combined)
            }
        }
    }

    @discardableResult
    func archiveSession(
        _ key: WorkspaceSessionKey,
        archived: Bool,
        preferredNext: WorkspaceSessionKey? = nil
    ) async -> ArchiveSessionOutcome {
        guard let task = startArchiveSession(key, archived: archived, preferredNext: preferredNext) else { return .ignored }
        return await task.value
    }

    private static func isMissingSessionFailure(_ message: String) -> Bool {
        let lower = message.lowercased()
        return lower.contains("not found")
            || lower.contains("unknown host")
            || lower.contains("unknown session")
            || lower.contains("does not exist")
            || lower.contains("removed")
            || lower.contains("deleted")
            || lower.contains("不存在")
    }

    func renameSession(hostId: String, sessionId: String, title: String) async throws {
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("chat_backend_unavailable")])
        }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw NSError(domain: "Kite", code: 2, userInfo: [NSLocalizedDescriptionKey: tr("rename_title_empty_error")])
        }
        try await core.renameSession(hostId: hostId, sessionId: sessionId, title: trimmed)
        if let latest = try? core.snapshot() {
            accept(latest)
        }
    }
    func selectConnectedHostForDesktop(_ hostId: String) async -> Bool {
        guard !busy else { return false }
        if snapshot?.selectedHost == hostId && connected { return true }
        guard let core, snapshot?.hostConnections.contains(where: {
            $0.hostId == hostId && $0.connection == .connected
        }) == true else { return false }
        busy = true
        defer { busy = false }
        releaseDesktopInput()
        media.input.cancel()
        do {
            try await core.selectHost(hostId: hostId)
            accept(try core.snapshot())
            return snapshot?.selectedHost == hostId && connected
        } catch is CancellationError {
            return false
        } catch {
            reportNativeError(failureMessage(error))
            return false
        }
    }
    func createSession(hostId: String, provider: String, cwd: String, title: String) async -> Bool {
        guard !busy, let core,
              let workspace = snapshot?.hostConnections.first(where: { $0.hostId == hostId }) else { return false }
        guard WorkspaceHostResources.canStart(workspace.resources) else {
            reportNativeError(tr("resource_new_sessions_paused"))
            return false
        }
        busy = true
        defer { busy = false }
        do {
            try await core.createSession(hostId: hostId, provider: provider, cwd: cwd, title: title)
            accept(try core.snapshot())
            return true
        } catch {
            reportNativeError(String(describing: error))
            return false
        }
    }
    func inspectTask(host: String, parent: String, child: String) async throws -> SubagentInspectionInfo? {
        try await core?.inspectSubagent(hostId: host, parentId: parent, childId: child)
    }

    func antigravitySwarm(hostId: String, sessionId: String, etag: String?, before: UInt32?) async throws -> SwarmSnapshotInfo {
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("chat_backend_unavailable")])
        }
        return try await core.antigravitySwarm(hostId: hostId, sessionId: sessionId, etag: etag, before: before)
    }

    func subscribeSwarm(hostId: String, sessionId: String, expanded: Bool) throws -> SwarmFeed? {
        try core?.subscribeSwarm(hostId: hostId, sessionId: sessionId, expanded: expanded)
    }

    func inspectSwarmMember(hostId: String, sessionId: String, memberName: String) async throws -> SubagentInspectionInfo? {
        try await core?.inspectSwarmMember(hostId: hostId, sessionId: sessionId, memberName: memberName)
    }

    func loadChatAttachment(context: String, file: AttachmentInfo) async throws -> Data {
        try await loadChatAttachment(context: context, id: file.id, generatedImage: file.generatedImage)
    }

    func loadChatAttachment(context: String, id: String, generatedImage: Bool = false) async throws -> Data {
        let target = destination
        try Task.checkCancellation()
        guard !context.isEmpty, target.conversation == context else { throw CancellationError() }
        let cacheKey = "\(context)\u{0}\(generatedImage ? "i" : "a")\u{0}\(id)"
        if let cached = chatAttachmentCache.object(forKey: cacheKey as NSString) {
            return Data(referencing: cached)
        }
        guard let core else {
            throw NSError(domain: "Kite", code: 1, userInfo: [NSLocalizedDescriptionKey: tr("chat_backend_unavailable")])
        }
        let waiter = UUID()
        let load: InFlightAttachmentLoad
        if let existing = activeAttachmentLoads[cacheKey] {
            load = existing
        } else {
            let created = InFlightAttachmentLoad()
            created.task = Task<Data, Error> { @MainActor [weak self] in
                defer {
                    if self?.activeAttachmentLoads[cacheKey] === created {
                        self?.activeAttachmentLoads.removeValue(forKey: cacheKey)
                    }
                }
                let data: Data
                if generatedImage {
                    data = try await core.chatImage(context: context, id: id)
                } else {
                    data = try await core.chatAttachment(context: context, id: id)
                }
                if !data.isEmpty, data.count <= 25 * 1024 * 1024 {
                    self?.chatAttachmentCache.setObject(data as NSData, forKey: cacheKey as NSString, cost: data.count)
                }
                return data
            }
            activeAttachmentLoads[cacheKey] = created
            load = created
        }
        load.waiters.insert(waiter)
        defer {
            load.waiters.remove(waiter)
            if load.waiters.isEmpty {
                if activeAttachmentLoads[cacheKey] === load {
                    activeAttachmentLoads.removeValue(forKey: cacheKey)
                }
                load.task.cancel()
            }
        }
        do {
            let data = try await withTaskCancellationHandler {
                try await load.task.value
            } onCancel: {
                Task { @MainActor [weak self] in
                    load.waiters.remove(waiter)
                    if load.waiters.isEmpty {
                        if self?.activeAttachmentLoads[cacheKey] === load {
                            self?.activeAttachmentLoads.removeValue(forKey: cacheKey)
                        }
                        load.task.cancel()
                    }
                }
            }
            try Task.checkCancellation()
            guard destination == target else { throw CancellationError() }
            return data
        } catch {
            if Task.isCancelled || destination != target { throw CancellationError() }
            throw error
        }
    }

    func noteTranscriptManualNavigation() {
        transcriptNavigationGeneration &+= 1
    }

    @discardableResult
    func send(for target: Destination) -> Task<Void, Never>? {
        guard canSend, let host = target.host, let agent = target.agent else { return nil }
        let original = draft
        let text = original.trimmingCharacters(in: .whitespacesAndNewlines)
        let sentDestinationGeneration = destinationGeneration
        let sentNavigationGeneration = transcriptNavigationGeneration
        let blocking: ChatRequestTarget? = snapshot?.question.flatMap { question in
            question.blocking ? ChatRequestTarget(destination: target, request: question.id) : nil
        }
        return performChatAction(.sending, for: target, validate: { self.promptReady && self.hasDraftContent(text) }) { core in
            try await core.promptAgent(hostId: host, agentId: agent, text: text)
            self.clearSentDraft(original, for: target)
            self.handoffNotice = nil
            if let blocking { self.questionDrafts.removeValue(forKey: blocking) }
            // Spec §5.8: send-triggered return fires ONLY on confirmed submission and yields to
            // any newer conversation switch or manual navigation that occurred while in flight.
            if self.destination == target,
               self.destinationGeneration == sentDestinationGeneration,
               self.transcriptNavigationGeneration == sentNavigationGeneration {
                self.nextConfirmedSendReturnID &+= 1
                self.confirmedSendReturn = ChatConfirmedSendReturn(
                    id: self.nextConfirmedSendReturnID,
                    host: target.host,
                    conversation: target.conversation,
                    destinationGeneration: sentDestinationGeneration,
                    navigationGeneration: sentNavigationGeneration
                )
            }
        }
    }

    private func clearSentDraft(_ original: String, for target: Destination) {
        let key = DestinationKey(target)
        if DestinationKey(destination) == key {
            if draft == original { draft = "" }
        } else {
            if drafts[key] == original { drafts.removeValue(forKey: key) }
        }
    }

    @discardableResult
    func interrupt(for target: Destination) -> Task<Void, Never>? {
        guard canInterrupt, let host = target.host, let agent = target.agent else { return nil }
        return performChatAction(.interrupting, for: target, validate: { self.interruptibleTurn }) { core in
            try await core.interruptAgent(hostId: host, agentId: agent)
        }
    }

    @discardableResult
    func resumeSession(_ session: SessionInfo, for target: Destination) -> Task<Void, Never>? {
        guard canResumeSession, sessionNeedingResume?.id == session.id, let host = target.host else { return nil }
        return performChatAction(.resuming, for: target, validate: {
            self.connected && self.resumeProviderAvailable && self.sessionNeedingResume?.id == session.id
        }) { core in
            try await core.resumeSession(hostId: host, sessionId: session.id)
        }
    }

    func canRespond(to approval: ApprovalInfo, for target: Destination) -> Bool {
        canStartChatAction && destination == target && canInteractWithAgent && snapshot?.approval == approval
    }

    @discardableResult
    func respond(to approval: ApprovalInfo, choice: Int, for target: Destination) -> Task<Void, Never>? {
        guard canRespond(to: approval, for: target), approval.choices.indices.contains(choice),
              let host = target.host, let agent = target.agent else { return nil }
        return performChatAction(.approving, for: target, validate: {
            self.canInteractWithAgent && self.snapshot?.approval == approval
        }) { core in
            try await core.respondApproval(hostId: host, agentId: agent, requestId: approval.id, choice: UInt32(choice))
        }
    }

    func questionDraft(for request: ChatRequestTarget) -> ChatQuestionDraft { questionDrafts[request] ?? ChatQuestionDraft() }

    func canAnswer(_ request: ChatRequestTarget) -> Bool {
        canStartChatAction && canInteractWithAgent && isCurrentQuestion(request)
    }

    func editQuestion(_ request: ChatRequestTarget, _ edit: (inout ChatQuestionDraft) -> Void) {
        guard canAnswer(request) else { return }
        updateQuestionDraft(request, edit)
    }

    func dismissQuestion(_ request: ChatRequestTarget) {
        guard isCurrentQuestion(request) else { return }
        updateQuestionDraft(request) { $0.expanded = false }
        clearQuestionReopen(for: request)
    }

    func reopenQuestion(_ request: ChatRequestTarget) {
        guard isCurrentQuestion(request) else { return }
        updateQuestionDraft(request) { $0.expanded = true }
        questionReopenTarget = request
    }

    func clearQuestionReopen(for request: ChatRequestTarget) {
        if questionReopenTarget == request { questionReopenTarget = nil }
    }

    private func isCurrentQuestion(_ request: ChatRequestTarget) -> Bool {
        destination == request.destination && snapshot?.question?.id == request.request
    }

    private func updateQuestionDraft(_ request: ChatRequestTarget, _ edit: (inout ChatQuestionDraft) -> Void) {
        edit(&questionDrafts[request, default: ChatQuestionDraft()])
        if questionDrafts.count > 16, let older = questionDrafts.keys.first(where: { $0 != request }) {
            questionDrafts.removeValue(forKey: older)
        }
    }

    @discardableResult
    func answerQuestion(_ question: QuestionInfo, for request: ChatRequestTarget) -> Task<Void, Never>? {
        let target = request.destination
        guard canAnswer(request), snapshot?.question == question, !question.fields.isEmpty,
              let host = target.host, let agent = target.agent else { return nil }
        let draft = questionDraft(for: request)
        let answers = question.fields.map { field in QuestionAnswerInfo(questionId: field.id, value: draft.value(for: field)) }
        guard answers.allSatisfy({ !$0.value.isEmpty }) else { return nil }
        return performChatAction(.answering, for: target, validate: {
            self.canInteractWithAgent && self.snapshot?.question == question
        }) { core in
            try await core.answerQuestion(hostId: host, agentId: agent, requestId: request.request, answers: answers)
            self.questionDrafts.removeValue(forKey: request)
        }
    }

    private func performChatAction(_ action: ChatAction, for target: Destination,
                                   validate: @escaping @MainActor () -> Bool,
                                   perform: @escaping @MainActor (KiteCore) async throws -> Void) -> Task<Void, Never>? {
        guard destination == target, canStartChatAction, let core else { return nil }
        let key = DestinationKey(target)
        let generation = destinationGeneration
        let previousFailure = nativeFailureID(for: .conversation(target, action))
        pendingChatActions[key] = action
        return Task { @MainActor in
            defer { pendingChatActions.removeValue(forKey: key) }
            do {
                accept(try core.snapshot())
                guard destination == target, !busy, validate() else { return }
                try await perform(core)
                if let next = try? core.snapshot() { accept(next) }
                clearNativeError(previousFailure)
            } catch {
                if let next = try? core.snapshot() { accept(next) }
                if generation == destinationGeneration {
                    reportChatFailure(error, title: action.rawValue, for: target, action: action)
                }
            }
        }
    }

    private func reportChatFailure(_ error: Error, title: String, for target: Destination, action: ChatAction? = nil) {
        guard destination == target, !(error is CancellationError) else { return }
        let message = failureMessage(error)
        reportNativeError(message.isEmpty ? tr(title) : "\(tr(title))\n\(message)", source: .conversation(target, action))
    }

    private func reportNativeError(_ details: String, source: NativeFailureSource = .workspace) {
        nativeFailure = NativeFailure(source: source, details: details)
    }

    private func nativeFailureID(for source: NativeFailureSource) -> UUID? {
        nativeFailure?.source == source ? nativeFailure?.id : nil
    }

    private func clearNativeError(_ id: UUID?) {
        if let id, nativeFailure?.id == id { nativeFailure = nil }
    }

    private func failureMessage(_ error: Error) -> String {
        let message: String
        switch error {
        case KiteError.InvalidState(let details), KiteError.Connection(let details), KiteError.TerminalApi(let details),
             KiteError.Storage(let details), KiteError.Probe(let details), KiteError.InvalidKey(let details):
            message = details
        default:
            message = error.localizedDescription
        }
        if message.contains("Failed to open channel (ConnectFailed)") {
            return "\(tr("chat_ssh_channel_failed"))\n\(message)"
        }
        return message
    }

    func desktop() {
        guard let state = snapshot, let host = state.selectedHost else { return }
        if state.desktop.status == .streaming || state.desktop.status == .starting || state.desktop.status == .pairing {
            releaseDesktopInput()
            command { try await $0.stopDesktop(hostId: host) }
        } else { startDesktop() }
    }
    func startDesktop() {
        guard connected, let state = snapshot, let host = state.selectedHost,
              [.idle, .failed].contains(state.desktop.status) else { return }
        let handle = media.handle
        command { try await $0.startDesktop(hostId: host, mediaTarget: handle) }
    }
    func takeover(_ value: Bool) {
        if !value { releaseDesktopInput() }
        guard let host = snapshot?.selectedHost, !value || (windowFocused && !desktopDiagnosticsVisible) else { return }
        desktopOperationRequested = value
        command(scoped: value) {
            guard !value || (self.desktopOperationRequested && self.windowFocused && !self.desktopDiagnosticsVisible) else { return }
            try await $0.setTakeover(hostId: host, enabled: value)
        }
    }
    func setDesktopDiagnosticsVisible(_ visible: Bool) {
        guard desktopDiagnosticsVisible != visible else { return }
        desktopDiagnosticsVisible = visible
        if visible && (desktopOperationRequested || snapshot?.desktop.takeover == true) { takeover(false) }
    }
    func lostFocus() {
        let relinquish = windowFocused && (desktopOperationRequested || snapshot?.desktop.takeover == true)
        windowFocused = false
        if relinquish { takeover(false) }
        else { releaseDesktopInput() }
    }
    private func releaseDesktopInput() {
        desktopOperationRequested = false
        media.input.enabled = false
    }
    func gainedFocus() { windowFocused = true }
    func closeDesktop() {
        lostFocus()
        guard let state = snapshot, let host = state.selectedHost,
              state.desktop.status != .idle else { return }
        command(scoped: false) { try await $0.stopDesktop(hostId: host) }
    }
    @discardableResult
    func handoffDesktopToChat() async -> Bool {
        guard !handoffInProgress, connected, let core, let hostId = snapshot?.selectedHost,
              snapshot?.selectedSession != nil else { return false }
        let target = destination
        let generation = destinationGeneration
        let wasOperating = desktopOperationRequested || snapshot?.desktop.takeover == true
        releaseDesktopInput()
        media.input.cancel()
        handoffInProgress = true
        handoffNotice = nil
        defer { handoffInProgress = false }
        if wasOperating {
            try? await core.setTakeover(hostId: hostId, enabled: false)
            if let latest = try? core.snapshot() { accept(latest) }
        }
        do {
            let handoff = try await core.captureDesktopHandoff(hostId: hostId)
            guard destination == target, generation == destinationGeneration else { return false }
            var screenshotAttached = false
            if handoff.available, let png = handoff.screenshotPng, !png.isEmpty,
               let agent = target.agent, composerProvider?.attachments == true, attachmentSlots > 0, composerDraftReady {
                if let fileURL = writeHandoffScreenshot(png, capturedMs: handoff.capturedMs) {
                    do {
                        try await core.uploadAttachment(
                            hostId: hostId,
                            agentId: agent,
                            localPath: fileURL.path,
                            name: fileURL.lastPathComponent,
                            mime: "image/png",
                            retryId: nil
                        )
                        if let latest = try? core.snapshot() { accept(latest) }
                        screenshotAttached = true
                    } catch {
                        reportChatFailure(error, title: "chat_attachment_failed", for: target)
                    }
                }
            }
            guard destination == target, generation == destinationGeneration else { return false }
            if handoff.available || (handoff.activeWindowTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) {
                // Draft-only handoff: attach context into composer without ever auto-sending.
                draft = formatDesktopHandoffDraft(
                    existingDraft: draft,
                    activeWindowTitle: handoff.activeWindowTitle,
                    display: handoff.display,
                    width: handoff.width > 0 ? handoff.width : nil,
                    height: handoff.height > 0 ? handoff.height : nil,
                    screenshotAttached: screenshotAttached
                )
            } else {
                handoffNotice = tr("desktop_handoff_unavailable")
            }
            requestShowActiveConversation()
            return true
        } catch is CancellationError {
            return false
        } catch {
            if generation == destinationGeneration {
                reportChatFailure(error, title: "desktop_handoff_failed", for: target)
            }
            return false
        }
    }

    private func writeHandoffScreenshot(_ data: Data, capturedMs: Int64) -> URL? {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("kite-handoff-\(UUID().uuidString)", isDirectory: true)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let stamp = capturedMs > 0 ? capturedMs : Int64(Date().timeIntervalSince1970 * 1000)
            let url = directory.appendingPathComponent("desktop-handoff-\(stamp).png", isDirectory: false)
            try data.write(to: url, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            handoffTempDirectories.append(directory)
            while handoffTempDirectories.count > 5 {
                let oldest = handoffTempDirectories.removeFirst()
                try? manager.removeItem(at: oldest)
            }
            return url
        } catch {
            try? manager.removeItem(at: directory)
            return nil
        }
    }

    private func cleanupHandoffFiles() {
        for directory in handoffTempDirectories {
            try? FileManager.default.removeItem(at: directory)
        }
        handoffTempDirectories.removeAll()
    }

    func shutdown() async {
        lostFocus()
        cancelPendingSessionOpen()
        let archiveCancels = activeArchiveCancels.values.map(\.1)
        activeArchiveCancels.removeAll()
        for cancel in archiveCancels { cancel() }
        conversationSyncTask?.cancel()
        conversationSyncTask = nil
        requestedConversationTarget = nil
        requestedConversationIsReset = false
        conversationSyncPending = false
        conversationSyncRetryTask?.cancel()
        conversationSyncRetryTask = nil
        viewingSyncTask?.cancel()
        viewingSyncTask = nil
        workspaceToastTask?.cancel()
        workspaceToastTask = nil
        if let applied = appliedViewingSession {
            try? await core?.setViewing(hostId: applied.hostId, sessionId: applied.sessionId, visible: false)
            appliedViewingSession = nil
        }
        cleanupHandoffFiles()
        try? await core?.shutdown()
        media.detach()
    }
    func dismissDiagnostic(_ diagnostic: ClientDiagnostic) {
        switch diagnostic {
        case .native(let id, _):
            if nativeFailure?.id == id { dismissedNativeFailure = id }
        case .core(let host, let failure):
            if snapshot?.selectedHost == host, snapshot?.failure == failure { dismissedCoreFailure = diagnostic }
        }
    }
    func upload(_ urls: [URL], for target: Destination) {
        guard canAddAttachment, !urls.isEmpty, let host = target.host, let agent = target.agent else { return }
        modifyComposerDraft(for: target, failure: "chat_attachment_failed") { core in
            for url in urls.prefix(self.attachmentSlots) {
                guard self.destination == target, self.composerDraftReady, self.composerProvider?.attachments == true else { return }
                let mime = (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.preferredMIMEType ?? "application/octet-stream"
                do {
                    try await core.uploadAttachment(hostId: host, agentId: agent, localPath: url.path, name: url.lastPathComponent,
                                                    mime: mime, retryId: nil)
                } catch {
                    self.reportChatFailure(error, title: "chat_attachment_failed", for: target)
                }
                if let next = try? core.snapshot() { self.accept(next) }
            }
        }
    }

    func retryAttachment(_ upload: UploadInfo, for target: Destination) {
        guard canEditAttachments, upload.failed, !upload.localPath.isEmpty,
              let host = target.host, let agent = target.agent else { return }
        modifyComposerDraft(for: target, failure: "chat_attachment_failed") { core in
            guard self.snapshot?.composer.uploads.contains(upload) == true, self.composerProvider?.attachments == true else { return }
            try await core.uploadAttachment(hostId: host, agentId: agent, localPath: upload.localPath, name: upload.file.name,
                                            mime: upload.file.mime, retryId: upload.file.id)
        }
    }

    func removeAttachment(_ upload: UploadInfo, for target: Destination) {
        guard canEditAttachments, upload.ready || upload.failed, let host = target.host, let agent = target.agent else { return }
        modifyComposerDraft(for: target, failure: "chat_attachment_remove_failed") { core in
            guard self.snapshot?.composer.uploads.contains(upload) == true else { return }
            try await core.removeAttachment(hostId: host, agentId: agent, uploadId: upload.file.id)
        }
    }

    func refreshSkills(for target: Destination) {
        guard destination == target, canChooseSkills, let agent = target.agent else { return }
        command { [weak self] core in
            try await core.refreshSkills(agentId: agent)
            if let next = try? core.snapshot() { self?.accept(next) }
        }
    }

    func selectSkill(_ path: String, selected: Bool, for target: Destination) {
        guard canChooseSkills, let host = target.host, let agent = target.agent else { return }
        modifyComposerDraft(for: target, failure: "chat_skill_selection_failed") { core in
            guard let skills = self.snapshot?.composer.skills, self.composerProvider?.skills == true,
                  skills.selected.contains(where: { $0.path == path }) != selected else { return }
            try await core.selectSkill(hostId: host, agentId: agent, path: path, selected: selected)
        }
    }

    private func modifyComposerDraft(for target: Destination, failure: String,
                                     _ modify: @escaping @MainActor (KiteCore) async throws -> Void) {
        guard destination == target, canEditComposerDraft, let core else { return }
        let key = DestinationKey(target)
        draftOperations.insert(key)
        Task { @MainActor in
            defer { draftOperations.remove(key) }
            do {
                accept(try core.snapshot())
                guard destination == target, !busy, composerDraftReady else { return }
                try await modify(core)
            } catch {
                reportChatFailure(error, title: failure, for: target)
            }
            if let next = try? core.snapshot() { accept(next) }
        }
    }
    private var desktopClipboardTarget: DesktopClipboardPaste.Target? {
        guard clipboardEnabled, NSApp.isActive, windowFocused, connected, desktopOperating,
              let state = snapshot, state.desktop.status == .streaming, let host = state.selectedHost,
              media.handle != 0, media.input.enabled else { return nil }
        return DesktopClipboardPaste.Target(
            hostId: host, mediaHandle: media.handle, streamGeneration: media.streamGeneration,
            inputGeneration: media.input.generation
        )
    }

    private func pasteDesktopClipboard(from canvas: VideoCanvas, isRepeat: Bool) -> Bool {
        guard let core else { return false }
        let currentTarget: @MainActor () -> DesktopClipboardPaste.Target? = { [weak self, weak canvas] in
            guard let self, let canvas, canvas.canSendSynchronizedPaste,
                  self.media.presenter.view === canvas else { return nil }
            return self.desktopClipboardTarget
        }
        if isRepeat { return currentTarget() != nil }

        let handled = desktopClipboardPaste.request(
            currentTarget: currentTarget,
            readText: { NSPasteboard.general.string(forType: .string) },
            write: { host, text in try await core.writeClipboard(hostId: host, text: text) },
            send: { [weak self] target, platform in
                guard let self, let latest = try? core.snapshot(),
                      latest.selectedHost == target.hostId, latest.connection == .connected,
                      latest.desktop.status == .streaming, latest.desktop.takeover,
                      currentTarget() == target else { return }
                self.media.input.paste(platform)
            }
        )
        if handled { media.input.barrier() }
        return handled
    }

    func synchronizeClipboard() async {
        guard desktopClipboardTarget != nil else { return }
        await desktopClipboardPaste.synchronize { [weak self] in
            guard let self, let core, let target = desktopClipboardTarget,
                  !Task.isCancelled, desktopClipboardPaste.pending == nil else { return }
            let pasteRevision = desktopClipboardPaste.revision
            let board = NSPasteboard.general, change = board.changeCount
            let text = board.string(forType: .string)
            do {
                let remote = try await core.synchronizeClipboard(hostId: target.hostId, local: text)
                guard !Task.isCancelled, desktopClipboardTarget == target, desktopClipboardPaste.revision == pasteRevision,
                      board.changeCount == change, let remote, remote != text else { return }
                board.clearContents(); board.setString(remote, forType: .string)
            } catch { /* Transient clipboard failures are local to the sync operation. */ }
        }
    }
    func runClipboard() async {
        while !Task.isCancelled {
            await synchronizeClipboard()
            do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
        }
    }
}
