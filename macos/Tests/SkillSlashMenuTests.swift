import AppKit
import SwiftUI
import XCTest
@testable import Kite

private final class SkillFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Skill fixtures must not create identities")
    }
}

private final class SkillFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class SkillCoreFixture: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case refreshSkills(String)
        case selectSkill(String, String, String, Bool)
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var recorded: [Call] = []
    private let catalog: [ChatSkillInfo]

    init(catalog: [ChatSkillInfo], preloaded: Bool = true) throws {
        let defaults = try KiteCore(secretStore: SkillFixtureSecrets(), observer: SkillFixtureObserver())
        var state = try defaults.snapshot()
        state.selectedHost = "host-1"
        state.connection = .connected
        state.selectedSession = "session-1"
        state.selectedAgent = "agent-1"
        state.conversationContext = "host-1/session-1"
        state.sessions = [SessionInfo(
            id: "session-1", provider: "codex", title: "Skill Fixture", preview: "", cwd: "/project",
            archived: false, updatedMs: 0, agentId: "agent-1", status: "idle", recorded: true,
            subagents: [], subagentsError: false
        )]
        state.agents = [AgentInfo(
            id: "agent-1", name: nil, agent: "codex", title: nil, status: "idle", paneId: "pane-1",
            cwd: "/project", canPause: true, launchPending: false, managedReady: true
        )]
        state.providers = [ProviderInfo(
            id: "codex", managedChat: true, models: true, attachments: true, skills: true,
            usage: false, pause: true, terminal: true, release: true
        )]
        state.agentPause = .running
        state.composer.ready = true
        state.composer.skills = SkillDraftInfo(
            available: preloaded ? catalog : [],
            selected: [],
            loaded: preloaded,
            loading: false,
            details: ""
        )
        self.state = state
        self.catalog = catalog
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Skill fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func refreshSkills(agentId: String) async throws {
        lock.withLock {
            recorded.append(.refreshSkills(agentId))
            state.composer.skills.available = catalog
            state.composer.skills.loaded = true
            state.composer.skills.loading = false
            state.composer.skills.details = ""
            state.revision += 1
        }
    }

    override func selectSkill(hostId: String, agentId: String, path: String, selected: Bool) async throws {
        lock.withLock {
            recorded.append(.selectSkill(hostId, agentId, path, selected))
            if selected {
                if !state.composer.skills.selected.contains(where: { $0.path == path }),
                   let match = state.composer.skills.available.first(where: { $0.path == path }) {
                    state.composer.skills.selected.append(match)
                }
            } else {
                state.composer.skills.selected.removeAll { $0.path == path }
            }
            state.revision += 1
        }
    }
}

final class SkillSlashMenuTests: XCTestCase {
    func testSlashTriggerDetectionAndPathExclusions() {
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "/", selection: NSRange(location: 1, length: 0)),
            SlashSkillTrigger(start: 0, end: 1, query: "")
        )
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "/med", selection: NSRange(location: 4, length: 0)),
            SlashSkillTrigger(start: 0, end: 4, query: "med")
        )
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "请用 /med", selection: NSRange(location: 7, length: 0)),
            SlashSkillTrigger(start: 3, end: 7, query: "med")
        )
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "🚀 /med", selection: NSRange(location: 7, length: 0)),
            SlashSkillTrigger(start: 3, end: 7, query: "med")
        )
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "line1\n/med", selection: NSRange(location: 10, length: 0)),
            SlashSkillTrigger(start: 6, end: 10, query: "med")
        )
        XCTAssertEqual(
            SlashSkillMatcher.findTrigger(in: "hello /med world", selection: NSRange(location: 10, length: 0)),
            SlashSkillTrigger(start: 6, end: 10, query: "med")
        )

        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "/med", selection: NSRange(location: 1, length: 3)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "", selection: NSRange(location: 0, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "打开/关闭", selection: NSRange(location: 5, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "A/B", selection: NSRange(location: 3, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "https://example.com", selection: NSRange(location: 19, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "/home/wenshiqi", selection: NSRange(location: 14, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "/home/wenshiqi", selection: NSRange(location: 5, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "/med ", selection: NSRange(location: 5, length: 0)))
        XCTAssertNil(SlashSkillMatcher.findTrigger(in: "/med\n", selection: NSRange(location: 5, length: 0)))
    }

    func testSlashTriggerRemovalPreservesSurroundingTextAndCursor() {
        XCTAssertEqual(
            SlashSkillMatcher.removeTrigger(from: "/", trigger: SlashSkillTrigger(start: 0, end: 1, query: "")),
            SlashRemovalResult(text: "", cursor: 0)
        )
        XCTAssertEqual(
            SlashSkillMatcher.removeTrigger(from: "hello /med", trigger: SlashSkillTrigger(start: 6, end: 10, query: "med")),
            SlashRemovalResult(text: "hello ", cursor: 6)
        )
        XCTAssertEqual(
            SlashSkillMatcher.removeTrigger(from: "/med world", trigger: SlashSkillTrigger(start: 0, end: 4, query: "med")),
            SlashRemovalResult(text: "world", cursor: 0)
        )
        XCTAssertEqual(
            SlashSkillMatcher.removeTrigger(from: "hello /med world", trigger: SlashSkillTrigger(start: 6, end: 10, query: "med")),
            SlashRemovalResult(text: "hello world", cursor: 6)
        )
        XCTAssertEqual(
            SlashSkillMatcher.removeTrigger(from: "🚀 /med world", trigger: SlashSkillTrigger(start: 3, end: 7, query: "med")),
            SlashRemovalResult(text: "🚀 world", cursor: 3)
        )
    }

    func testFilterRanksNamePrefixBeforeContainsAndDescription() {
        let aws = ChatSkillInfo(name: "aws-sso-login", description: "Used by medeo-dev", path: "/skills/aws", displayName: nil, shortDescription: nil)
        let helper = ChatSkillInfo(name: "my-medeo-helper", description: "Helper", path: "/skills/helper", displayName: nil, shortDescription: nil)
        let medeo = ChatSkillInfo(name: "medeo-dev", description: "Operate infra", path: "/skills/medeo", displayName: nil, shortDescription: nil)
        XCTAssertEqual(
            SlashSkillMatcher.filter([aws, helper, medeo], query: "medeo").map(\.name),
            ["medeo-dev", "my-medeo-helper", "aws-sso-login"]
        )
        XCTAssertEqual(SlashSkillMatcher.stepIndex(current: 0, count: 3, delta: -1), 2)
        XCTAssertEqual(SlashSkillMatcher.stepIndex(current: 2, count: 3, delta: 1), 0)
        XCTAssertEqual(SlashSkillMatcher.stepIndex(current: 0, count: 0, delta: 1), -1)
    }

    @MainActor
    func testEscDismissalSurvivesCursorMoveAndManualEntryExitsOnSlashInvalidation() {
        let menu = ComposerSkillMenuState()

        // B-1: Esc on '/med' followed by Left/Right cursor moves keeps the menu closed.
        menu.updateEditor(text: "/med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertTrue(menu.isOpen(canUseSkills: true))
        menu.dismiss()
        XCTAssertFalse(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/med", selection: NSRange(location: 3, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // Deleting '/' clears dismissal; typing a fresh '/' reopens.
        menu.updateEditor(text: "", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        XCTAssertTrue(menu.dismissedSlashStarts.isEmpty)
        menu.updateEditor(text: "/", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        XCTAssertTrue(menu.isOpen(canUseSkills: true))

        // B-1 (shift): Inserting/deleting prefix before dismissed slash shifts dismissal without reopening.
        menu.reset(draft: "")
        menu.updateEditor(text: "a /med", selection: NSRange(location: 6, length: 0), hasMarkedText: false)
        menu.dismiss()
        XCTAssertEqual(menu.dismissedSlashStarts, [2])
        menu.updateEditor(text: "a /med", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "xa /med", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [3])
        menu.updateEditor(text: "xa /med", selection: NSRange(location: 7, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // Deleting prefix before dismissed slash shifts dismissal back.
        menu.updateEditor(text: "xa /med", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "a /med", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [2])
        menu.updateEditor(text: "a /med", selection: NSRange(location: 6, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // Pasting '/new ' at offset 0 before dismissed '/med' shifts dismissal to '/med' and allows '/new' to open;
        // dismissing '/new' preserves '/med' dismissal across cursor bounces, while deleting+retyping '/new' reopens it.
        menu.reset(draft: "")
        menu.updateEditor(text: "/med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        menu.dismiss()
        XCTAssertEqual(menu.dismissedSlashStarts, [0])
        menu.updateEditor(text: "/med", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 5, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [5])
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertTrue(menu.isOpen(canUseSkills: true))
        XCTAssertEqual(menu.query(canUseSkills: true), "new")
        menu.dismiss()
        XCTAssertEqual(menu.dismissedSlashStarts, [0, 5])
        XCTAssertFalse(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 9, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // Deleting and retyping '/new' clears only its dismissal while keeping '/med' dismissed.
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "new /med", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [4])
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [5])
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertTrue(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/new /med", selection: NSRange(location: 9, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // IME marked text before dismissed slash reconciles cleanly against the pre-IME text upon commit.
        menu.reset(draft: "")
        menu.updateEditor(text: "a /med", selection: NSRange(location: 6, length: 0), hasMarkedText: false)
        menu.dismiss()
        menu.updateEditor(text: "a /med", selection: NSRange(location: 0, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "nia /med", selection: NSRange(location: 2, length: 0), hasMarkedText: true)
        menu.updateEditor(text: "你a /med", selection: NSRange(location: 1, length: 0), hasMarkedText: false)
        XCTAssertEqual(menu.dismissedSlashStarts, [3])
        menu.updateEditor(text: "你a /med", selection: NSRange(location: 7, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        // B-2: Manual open transitions into slash filtering and closes when trigger invalidates.
        menu.reset(draft: "")
        menu.openManual()
        XCTAssertTrue(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.manualOpen)
        XCTAssertTrue(menu.isOpen(canUseSkills: true))
        menu.updateEditor(text: "/med ", selection: NSRange(location: 5, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))

        menu.reset(draft: "")
        menu.openManual()
        menu.updateEditor(text: "/med", selection: NSRange(location: 4, length: 0), hasMarkedText: false)
        menu.updateEditor(text: "/med/", selection: NSRange(location: 5, length: 0), hasMarkedText: false)
        XCTAssertFalse(menu.isOpen(canUseSkills: true))
    }

    @MainActor
    func testChatPaneSlashMenuArrowSelectionAutoCollapseAndInBoxChips() async throws {
        let report = ChatSkillInfo(
            name: "report", description: "Write weekly progress report", path: "/skills/report/SKILL.md",
            displayName: "项目进展报告", shortDescription: "汇总本周进展"
        )
        let review = ChatSkillInfo(
            name: "review", description: "Inspect pull request risks", path: "/skills/review/SKILL.md",
            displayName: nil, shortDescription: "检查代码中的问题"
        )
        let core = try SkillCoreFixture(catalog: [report, review], preloaded: false)
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())

        let (host, window) = presentTranscriptFixture(ChatPane(model: model))
        defer { window.close() }

        try await waitForLayout(host) { nativeView(ComposerTextView.self, in: host) != nil }
        let editor = try XCTUnwrap(nativeView(ComposerTextView.self, in: host))
        XCTAssertTrue(window.makeFirstResponder(editor))

        // Typing '/' opens the menu and triggers skills refresh when not yet loaded.
        editor.insertText("帮我处理 /", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await waitForLayout(host) {
            core.calls.contains(.refreshSkills("agent-1")) &&
                model.snapshot?.composer.skills.loaded == true
        }

        // Down arrow moves from index 0 (report) to index 1 (review); Return selects and auto-collapses.
        let down = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: 125
        ))
        let enter = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ))
        editor.keyDown(with: down)
        editor.keyDown(with: enter)

        try await waitForLayout(host) {
            model.snapshot?.composer.skills.selected.map(\.path) == [review.path]
        }
        XCTAssertEqual(model.draft, "帮我处理 ")
        XCTAssertEqual(editor.string, "帮我处理 ")
        XCTAssertEqual(editor.selectedRange(), NSRange(location: 5, length: 0))
        XCTAssertTrue(window.firstResponder === editor)
        XCTAssertTrue(nativeView(ComposerTextView.self, in: host) === editor)

        // Escape dismisses without deleting the typed '/' text, and Left/Right cursor moves keep it closed (B-1).
        editor.insertText("/rep", replacementRange: NSRange(location: NSNotFound, length: 0))
        let escape = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}",
            isARepeat: false, keyCode: 53
        ))
        XCTAssertTrue(editor.performKeyEquivalent(with: escape))
        XCTAssertEqual(editor.string, "帮我处理 /rep")
        let endLoc = (editor.string as NSString).length
        editor.setSelectedRange(NSRange(location: endLoc - 1, length: 0))
        editor.setSelectedRange(NSRange(location: endLoc, length: 0))
        XCTAssertFalse(editor.performKeyEquivalent(with: escape), "Dismissed slash must not reopen after cursor move")

        // Backspace at caret 0 with empty selection removes the last selected skill chip.
        editor.applyDraft("", selection: NSRange(location: 0, length: 0))
        model.draft = ""
        try await waitForLayout(host) { editor.string.isEmpty }
        let backspace = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "\u{7F}", charactersIgnoringModifiers: "\u{7F}",
            isARepeat: false, keyCode: 51
        ))
        editor.keyDown(with: backspace)
        try await waitForLayout(host) {
            model.snapshot?.composer.skills.selected.isEmpty == true
        }
    }
}
