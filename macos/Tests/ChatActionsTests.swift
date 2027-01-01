import AppKit
import SwiftUI
import XCTest
@testable import Kite

private final class ChatFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Chat action fixtures must not create identities")
    }
}

private final class ChatFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class ChatCoreFixture: KiteCore, @unchecked Sendable {
    enum Call: Equatable {
        case send(String, String, String)
        case interrupt(String, String)
        case resume(String, String)
        case answer(String, String, String, [QuestionAnswerInfo])
        case approve(String, String, String, UInt32)
    }

    private let lock = NSLock()
    private var state: CoreSnapshot
    private var recorded: [Call] = []
    private var nextDelta: ConversationDeltaInfo?
    private let beforeSend: (@Sendable (String) async throws -> Void)?

    init(beforeSend: (@Sendable (String) async throws -> Void)? = nil) throws {
        let defaults = try KiteCore(secretStore: ChatFixtureSecrets(), observer: ChatFixtureObserver())
        var state = try defaults.snapshot()
        state.selectedHost = "first"
        state.connection = .connected
        state.selectedSession = "session"
        state.selectedAgent = "agent"
        state.conversationContext = "first/session"
        state.sessions = [SessionInfo(id: "session", provider: "codex", title: "Fixture", preview: "", cwd: nil,
                                      archived: false, updatedMs: 0, agentId: "agent", status: "idle", recorded: true,
                                      subagents: [], subagentsError: false)]
        state.agents = [AgentInfo(id: "agent", name: nil, agent: "codex", title: nil, status: "idle", paneId: "pane",
                                  cwd: nil, canPause: true, launchPending: false, managedReady: true)]
        state.providers = [ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true, skills: true,
                                        usage: false, pause: true, terminal: true, release: true)]
        state.agentPause = .running
        state.composer.ready = true
        self.state = state
        self.beforeSend = beforeSend
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Chat fixtures use the handle-less Core") }

    var calls: [Call] { lock.withLock { recorded } }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        lock.withLock {
            if let delta = nextDelta, delta.context == context {
                return delta
            }
            return ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
        }
    }

    func setDelta(_ delta: ConversationDeltaInfo) {
        lock.withLock {
            nextDelta = delta
        }
    }

    @discardableResult
    func change(_ update: (inout CoreSnapshot) -> Void) -> CoreSnapshot {
        lock.withLock {
            update(&state)
            state.revision += 1
            return state
        }
    }

    override func promptAgent(hostId: String, agentId: String, text: String) async throws {
        lock.withLock { recorded.append(.send(hostId, agentId, text)) }
        try await beforeSend?(hostId)
        change {
            guard $0.selectedHost == hostId, $0.selectedAgent == agentId else { return }
            $0.composer.uploads.removeAll()
            $0.composer.skills.selected.removeAll()
        }
    }

    override func interruptAgent(hostId: String, agentId: String) async throws {
        lock.withLock { recorded.append(.interrupt(hostId, agentId)) }
        change { $0.responsePhase = .idle }
    }

    override func resumeSession(hostId: String, sessionId: String) async throws {
        lock.withLock { recorded.append(.resume(hostId, sessionId)) }
        change {
            $0.sessions[0].archived = false
            $0.selectedAgent = "agent"
        }
    }

    override func answerQuestion(hostId: String, agentId: String, requestId: String, answers: [QuestionAnswerInfo]) async throws {
        lock.withLock { recorded.append(.answer(hostId, agentId, requestId, answers)) }
        change { $0.question = nil }
    }

    override func respondApproval(hostId: String, agentId: String, requestId: String, choice: UInt32) async throws {
        lock.withLock { recorded.append(.approve(hostId, agentId, requestId, choice)) }
        change {
            $0.approval = nil
            $0.responsePhase = .responding
        }
    }
}

final class ChatActionsTests: XCTestCase {
    @MainActor
    private func model(for core: ChatCoreFixture) throws -> ClientModel {
        let model = ClientModel(core: core)
        model.accept(try core.snapshot())
        return model
    }

    @MainActor
    func testAttachmentAndSkillOnlySendingWithPendingAndPausedGuards() async throws {
        let core = try ChatCoreFixture()
        let model = try model(for: core)
        let target = model.destination
        model.accept(core.change { $0.responsePhase = .responding })
        model.draft = " \n "
        XCTAssertTrue(model.showsInterrupt)
        XCTAssertNil(model.send(for: target), "Cmd+Return must not interrupt an empty active turn")

        let file = AttachmentInfo(id: "attachment", name: "report.txt", mime: "text/plain", size: 12, generatedImage: false)
        model.accept(core.change {
            $0.composer.uploads = [UploadInfo(file: file, sent: 0, ready: false, failed: false, localPath: "/tmp/fixture")]
        })
        XCTAssertFalse(model.showsInterrupt)
        XCTAssertFalse(model.canSend)
        model.accept(core.change { $0.composer.uploads[0].failed = true })
        XCTAssertFalse(model.canSend)
        model.accept(core.change {
            $0.composer.uploads[0].failed = false
            $0.composer.uploads[0].ready = true
        })
        let attachmentSend = try XCTUnwrap(model.send(for: target))
        await attachmentSend.value

        let skill = ChatSkillInfo(name: "fixture", description: "", path: "/fixture", displayName: nil, shortDescription: nil)
        model.accept(core.change {
            $0.composer.skills.selected = [skill]
            $0.agentPause = .paused
        })
        XCTAssertFalse(model.canSend)
        XCTAssertFalse(model.canInterrupt)
        model.accept(core.change {
            $0.agentPause = .running
            $0.composer.ready = false
        })
        XCTAssertFalse(model.canSend)
        model.accept(core.change { $0.composer.ready = true })
        let skillSend = try XCTUnwrap(model.send(for: target))
        await skillSend.value
        XCTAssertEqual(core.calls, [.send("first", "agent", ""), .send("first", "agent", "")])
    }

    @MainActor
    func testInFlightSendLocksOnlyItsChatAndPreservesNewerDraftsAcrossSwitches() async throws {
        let entered = expectation(description: "The first host's send is suspended")
        let release = AsyncStream<Void>.makeStream()
        defer { release.continuation.finish() }
        let core = try ChatCoreFixture { host in
            if host == "first" {
                entered.fulfill()
                for await _ in release.stream { break }
            }
        }
        let model = try model(for: core)
        let first = model.destination
        model.draft = "  original  "
        let firstSend = try XCTUnwrap(model.send(for: first))
        XCTAssertNil(model.send(for: first))
        await fulfillment(of: [entered], timeout: 3)

        model.draft = "newer draft on first host"
        model.accept(core.change {
            $0.selectedHost = "second"
            $0.conversationContext = "second/session"
        })
        model.draft = "second host prompt"
        XCTAssertNil(model.send(for: first))
        let secondSend = try XCTUnwrap(model.send(for: model.destination))
        await secondSend.value
        model.draft = "newer draft on second host"
        release.continuation.finish()
        await firstSend.value
        XCTAssertEqual(model.draft, "newer draft on second host")
        model.accept(core.change {
            $0.selectedHost = "first"
            $0.conversationContext = "first/session"
        })
        XCTAssertEqual(model.draft, "newer draft on first host")
        XCTAssertEqual(core.calls, [.send("first", "agent", "original"), .send("second", "agent", "second host prompt")])
    }

    @MainActor
    func testFailedSendKeepsDraftAndAStaleCoreTargetCannotDispatch() async throws {
        let core = try ChatCoreFixture { _ in throw KiteError.InvalidState(details: "Failed to open channel (ConnectFailed)") }
        let model = try model(for: core)
        let target = model.destination
        model.draft = "keep after failure"
        let failed = try XCTUnwrap(model.send(for: target))
        await failed.value
        XCTAssertEqual(model.draft, "keep after failure")
        XCTAssertTrue(model.nativeError?.contains("Failed to open channel (ConnectFailed)") == true)
        XCTAssertFalse(model.nativeError?.contains("InvalidState(details:") == true)

        core.change { $0.conversationContext = "first/other" }
        let stale = try XCTUnwrap(model.send(for: target))
        await stale.value
        XCTAssertEqual(model.destination.conversation, "first/other")
        XCTAssertEqual(core.calls, [.send("first", "agent", "keep after failure")])
    }

    @MainActor
    func testQuestionLaterKeepsPageAndMultiSelectionAndOnlyAnswersExactRequest() async throws {
        let core = try ChatCoreFixture()
        let model = try model(for: core)
        let options = [QuestionOptionInfo(label: "One", description: ""), QuestionOptionInfo(label: "Two", description: "")]
        let single = QuestionFieldInfo(id: "single", header: "One choice", text: "", allowOther: false, secret: false, options: options)
        let multi = QuestionFieldInfo(id: "multi", header: "Choose all", text: "", allowOther: true, secret: false, options: options, multiSelect: true)
        let secret = QuestionFieldInfo(id: "secret", header: "Secret", text: "", allowOther: true, secret: true, options: [])
        let question = QuestionInfo(id: "request", blocking: true, fields: [single, multi, secret])
        model.accept(core.change {
            $0.question = question
            $0.responsePhase = .waiting
        })
        let request = ChatRequestTarget(destination: model.destination, request: question.id)
        XCTAssertNil(model.answerQuestion(question, for: request))
        model.editQuestion(request) {
            $0.answers[single.id, default: ChatQuestionAnswerDraft()].select("One", multiSelect: false)
            $0.answers[multi.id, default: ChatQuestionAnswerDraft()].select("Two", multiSelect: true)
            $0.answers[multi.id, default: ChatQuestionAnswerDraft()].select("One", multiSelect: true)
            $0.answers[multi.id, default: ChatQuestionAnswerDraft()].setCustom("Custom", multiSelect: true)
            $0.answers[secret.id, default: ChatQuestionAnswerDraft()].setCustom("  secret  ", multiSelect: false)
            $0.page = 1
        }
        model.dismissQuestion(request)
        XCTAssertFalse(model.questionDraft(for: request).expanded)
        XCTAssertTrue(core.calls.isEmpty, "Dismissing only hides the form")
        model.draft = "A regular prompt with a pending question"
        XCTAssertTrue(model.canSend)
        model.accept(core.change {
            $0.selectedHost = "second"
            $0.conversationContext = "second/session"
        })
        XCTAssertNil(model.answerQuestion(question, for: request))
        model.reopenQuestion(request)
        XCTAssertNil(model.questionReopenTarget)

        model.accept(core.change {
            $0.selectedHost = "first"
            $0.conversationContext = "first/session"
        })
        model.reopenQuestion(request)
        XCTAssertEqual(model.questionReopenTarget, request)
        XCTAssertTrue(model.questionDraft(for: request).expanded)
        XCTAssertEqual(model.questionDraft(for: request).page, 1)
        let submit = try XCTUnwrap(model.answerQuestion(question, for: request))
        XCTAssertNil(model.answerQuestion(question, for: request))
        XCTAssertNil(model.send(for: request.destination))
        await submit.value
        XCTAssertNil(model.answerQuestion(question, for: request))
        XCTAssertEqual(core.calls, [.answer("first", "agent", question.id, [
            QuestionAnswerInfo(questionId: "single", value: "One"),
            QuestionAnswerInfo(questionId: "multi", value: "One\nTwo\nCustom"),
            QuestionAnswerInfo(questionId: "secret", value: "  secret  ")
        ])])
    }

    @MainActor
    func testApprovalDoesNotOverlapInterruptAndResumeIsExplicit() async throws {
        let core = try ChatCoreFixture()
        let model = try model(for: core)
        let approval = ApprovalInfo(id: "rpc-example", prompt: "Inspect", explanation: nil, command: "pwd", workingDirectory: "/fixture",
                                    choices: [ApprovalChoice(label: "Yes"), ApprovalChoice(label: "No")], operation: "bash", details: [])
        model.accept(core.change {
            $0.approval = approval
            $0.responsePhase = .waiting
        })
        let target = model.destination
        XCTAssertNil(model.respond(to: approval, choice: 2, for: target))
        let choosing = try XCTUnwrap(model.respond(to: approval, choice: 0, for: target))
        XCTAssertNil(model.respond(to: approval, choice: 1, for: target))
        XCTAssertNil(model.interrupt(for: target))
        await choosing.value
        XCTAssertNil(model.respond(to: approval, choice: 0, for: target))
        XCTAssertTrue(model.showsInterrupt)
        let stopping = try XCTUnwrap(model.interrupt(for: target))
        await stopping.value
        XCTAssertFalse(model.showsInterrupt)
        XCTAssertEqual(model.snapshot?.agentPause, .running)

        model.accept(core.change {
            $0.sessions[0].archived = true
            $0.selectedAgent = nil
        })
        let session = try XCTUnwrap(model.sessionNeedingResume)
        model.draft = "unsent while archived"
        XCTAssertNil(model.send(for: model.destination))
        XCTAssertEqual(core.calls, [.approve("first", "agent", approval.id, 0), .interrupt("first", "agent")])
        let resume = try XCTUnwrap(model.resumeSession(session, for: model.destination))
        XCTAssertNil(model.resumeSession(session, for: model.destination))
        await resume.value
        XCTAssertEqual(model.draft, "unsent while archived")
        XCTAssertTrue(model.canSend)
        XCTAssertEqual(core.calls.last, .resume("first", session.id))
    }

    @MainActor
    func testComposerEditorRetainsViewIdentityAcrossAgentRebindingAndUnrelatedPolls() async throws {
        let core = try ChatCoreFixture()
        let model = try model(for: core)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 420, height: 150),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let hosting = NSHostingController(rootView: ChatPane(model: model).preferredColorScheme(.dark))
        hosting.sizingOptions = []
        window.contentViewController = hosting
        window.setContentSize(NSSize(width: 420, height: 150))
        defer { window.close() }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        try await Task.sleep(for: .milliseconds(80))
        window.contentView?.layoutSubtreeIfNeeded()

        let initialPaneState = model.chatPaneState
        let initialEditor = try XCTUnwrap(nativeView(ComposerTextView.self, in: try XCTUnwrap(window.contentView)))
        XCTAssertTrue(window.makeFirstResponder(initialEditor))
        initialEditor.insertText("保持输入焦点", replacementRange: NSRange(location: NSNotFound, length: 0))
        initialEditor.setMarkedText("pinyin", selectedRange: NSRange(location: 6, length: 0),
                                    replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(initialEditor.hasMarkedText())

        // Background polls changing unrelated snapshot fields (output / host telemetry) must not touch chatPaneState.
        model.accept(core.change {
            $0.agentOutput = "unrelated background tick"
            $0.hostResources?.sampledAtMs &+= 2_000
        })
        XCTAssertEqual(model.chatPaneState, initialPaneState)

        // Agent detaching/rebinding in the same conversation must not recreate ComposerTextView.
        model.accept(core.change { $0.selectedAgent = nil })
        try await Task.sleep(for: .milliseconds(40))
        window.contentView?.layoutSubtreeIfNeeded()
        model.accept(core.change { $0.selectedAgent = "rebound-agent" })
        try await Task.sleep(for: .milliseconds(40))
        window.contentView?.layoutSubtreeIfNeeded()

        let currentEditor = try XCTUnwrap(nativeView(ComposerTextView.self, in: try XCTUnwrap(window.contentView)))
        XCTAssertTrue(currentEditor === initialEditor, "ComposerTextView must survive agent rebinding within the same conversation")
        XCTAssertTrue(window.firstResponder === initialEditor)
        XCTAssertTrue(initialEditor.hasMarkedText())
        XCTAssertEqual(model.draft, "保持输入焦点")
    }

    @MainActor
    func testStreamingMessageIDOnlyTargetsCurrentRespondingAssistantTurn() async throws {
        let core = try ChatCoreFixture()
        let model = try model(for: core)
        let u1 = ItemInfo(id: "u1", role: .user, blocks: [.text(text: "Turn 1")], intermediate: false, origin: nil)
        let a1 = ItemInfo(id: "a1", role: .assistant, blocks: [.text(text: "**未闭合定稿")], intermediate: false, origin: nil)
        let u2 = ItemInfo(id: "u2", role: .user, blocks: [.text(text: "Turn 2")], intermediate: false, origin: nil)
        let a2 = ItemInfo(id: "a2", role: .assistant, blocks: [.text(text: "**正在回复")], intermediate: false, origin: nil)

        func waitForMessageRevision(_ expected: UInt64) async throws {
            for _ in 0..<60 {
                if model.messageRevision == expected { return }
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertEqual(model.messageRevision, expected)
        }

        core.setDelta(ConversationDeltaInfo(
            context: "first/session",
            revision: 1,
            reset: true,
            edits: [ConversationEditInfo(at: 0, remove: 0, items: [u1, a1])]
        ))
        model.accept(core.change {
            $0.conversationRevision = 1
            $0.responsePhase = .idle
        })
        try await waitForMessageRevision(1)
        XCTAssertNil(model.streamingMessageID)

        // New turn in .sending / .thinking / .tool must NEVER re-mark Turn 1's finalized reply as streaming.
        for phase in [ResponsePhase.sending, .thinking, .tool] {
            model.accept(core.change { $0.responsePhase = phase })
            XCTAssertNil(
                model.streamingMessageID,
                "Phase \(phase) must not mark previous finalized assistant message as streaming"
            )
        }

        // Once Turn 2's user prompt lands, even .responding must wait until Turn 2's assistant item exists.
        core.setDelta(ConversationDeltaInfo(
            context: "first/session",
            revision: 2,
            reset: false,
            edits: [ConversationEditInfo(at: 2, remove: 0, items: [u2])]
        ))
        model.accept(core.change {
            $0.conversationRevision = 2
            $0.responsePhase = .responding
        })
        try await waitForMessageRevision(2)
        XCTAssertNil(model.streamingMessageID)

        // Once Turn 2's assistant reply arrives during .responding, only `a2` is marked streaming.
        core.setDelta(ConversationDeltaInfo(
            context: "first/session",
            revision: 3,
            reset: false,
            edits: [ConversationEditInfo(at: 3, remove: 0, items: [a2])]
        ))
        model.accept(core.change {
            $0.conversationRevision = 3
            $0.responsePhase = .responding
        })
        try await waitForMessageRevision(3)
        XCTAssertEqual(model.streamingMessageID, "a2")

        // Leaving .responding immediately clears streamingMessageID.
        model.accept(core.change { $0.responsePhase = .idle })
        XCTAssertNil(model.streamingMessageID)
    }
}
