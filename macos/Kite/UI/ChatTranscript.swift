import AppKit
import SwiftUI

struct ChatEntryRow: View {
    let model: ClientModel
    let entry: ChatEntry
    var context: String?
    var working = false
    var streamingID: String?
    var revealController: ChatStreamingRevealController? = nil
    var inspect: () -> Void = {}
    var beginSelectionInspect: () -> Void = {}
    var endSelectionInspect: () -> Void = {}
    var openDesktop: (() -> Void)?

    var body: some View {
        switch entry {
        case .message(let item):
            MessageRow(
                model: model,
                message: item,
                context: context,
                streaming: item.id == streamingID,
                revealController: revealController,
                inspect: inspect,
                beginSelectionInspect: beginSelectionInspect,
                endSelectionInspect: endSelectionInspect,
                openDesktop: openDesktop
            )
        case .work(let group):
            ChatToolGroupCard(model: model, location: .work, group: group, working: working,
                              inspect: inspect, openDesktop: openDesktop)
        }
    }
}

struct MessageRow: View {
    let model: ClientModel
    let message: ItemInfo
    var context: String?
    var streaming = false
    var revealController: ChatStreamingRevealController? = nil
    var inspect: () -> Void = {}
    var beginSelectionInspect: () -> Void = {}
    var endSelectionInspect: () -> Void = {}
    var openDesktop: (() -> Void)?
    @Environment(\.chatContentWidth) private var chatContentWidth

    static let bubbleContainerIdentifier = NSUserInterfaceItemIdentifier("kite.message.bubble.container")

    private var userBubbleMaxWidth: CGFloat {
        chatContentWidth > 0 ? min(340, floor(chatContentWidth * 0.85)) : 340
    }

    private enum Segment: Identifiable {
        case bubble(id: Int, runs: [ChatItemRun])
        case fullWidth(id: Int, block: BlockInfo)
        case alignedCard(id: Int, block: BlockInfo)

        var id: Int {
            switch self {
            case .bubble(let id, _), .fullWidth(let id, _), .alignedCard(let id, _): id
            }
        }
    }

    static func authoritativeProseByRunID(for message: ItemInfo) -> [Int: String] {
        var result: [Int: String] = [:]
        for run in chatItemRuns(message.blocks) {
            if case .prose(let markdown, _) = run.content {
                result[run.id] = markdown
            }
        }
        return result
    }

    /// Returns whether a specific `.prose` run inside a streaming message should still be rendered
    /// with `streaming: true`. Completed earlier runs before a later visible block/run render with
    /// `streaming: false` so their EOF closing fences close cleanly immediately (§5.7).
    static func isRunActivelyStreaming(
        runID: Int,
        presentedMarkdown: String,
        messageStreaming: Bool,
        authoritativeProseByRunID: [Int: String],
        lastAuthoritativeVisibleRunID: Int?
    ) -> Bool {
        guard messageStreaming else { return false }
        if runID == lastAuthoritativeVisibleRunID {
            return true
        }
        if let auth = authoritativeProseByRunID[runID], presentedMarkdown != auth {
            return true
        }
        return false
    }

    var body: some View {
        let presented = streaming
            ? (revealController?.displayedMessage(for: message, streaming: true) ?? message)
            : message
        let authoritativeRuns = streaming ? chatItemRuns(message.blocks) : []
        let authoritativeProse: [Int: String] = streaming
            ? Dictionary(uniqueKeysWithValues: authoritativeRuns.compactMap { run in
                if case .prose(let markdown, _) = run.content { return (run.id, markdown) }
                return nil
            })
            : [:]
        let lastAuthoritativeVisibleRunID: Int? = streaming
            ? authoritativeRuns.last(where: Self.isVisibleRun)?.id
            : nil
        let revealedCount = streaming ? (revealController?.revealedGraphemes ?? -1) : -1
        Group {
            if presented.isGlobalChatInstructions {
                Text(tr("global_instructions_loaded"))
                    .font(.caption).foregroundStyle(KitePalette.muted)
                    .frame(maxWidth: .infinity).padding(.vertical, 4)
            } else if presented.role == .error {
                ChatTurnFailure(details: presented.chatText)
            } else if presented.isChatSkillContextOnly || presented.role == .tool {
                content(
                    chatItemRuns(presented.blocks),
                    authoritativeProseByRunID: authoritativeProse,
                    lastAuthoritativeVisibleRunID: lastAuthoritativeVisibleRunID
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let user = presented.role == .user
                let alignment: Alignment = user ? .trailing : .leading
                let segments = buildSegments(chatItemRuns(presented.blocks))
                Group {
                    if segments.count == 1, let only = segments.first {
                        segmentView(
                            only,
                            user: user,
                            alignment: alignment,
                            authoritativeProseByRunID: authoritativeProse,
                            lastAuthoritativeVisibleRunID: lastAuthoritativeVisibleRunID
                        )
                    } else {
                        VStack(alignment: user ? .trailing : .leading, spacing: 8) {
                            ForEach(segments) { segment in
                                segmentView(
                                    segment,
                                    user: user,
                                    alignment: alignment,
                                    authoritativeProseByRunID: authoritativeProse,
                                    lastAuthoritativeVisibleRunID: lastAuthoritativeVisibleRunID
                                )
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: alignment)
                    }
                }
                .accessibilityElement(children: .contain).accessibilityLabel(tr(user ? "you" : "agent"))
            }
        }
        .background {
            if streaming, let revealController {
                StreamingDrawCommitProbe(
                    scope: revealController.currentScope,
                    messageID: message.id,
                    cursor: revealedCount
                ) { drawScope, drawMessageID, drawCursor in
                    revealController.noteCommittedDraw(
                        scope: drawScope,
                        messageID: drawMessageID,
                        cursor: drawCursor
                    )
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func buildSegments(_ runs: [ChatItemRun]) -> [Segment] {
        var segments: [Segment] = []
        var pendingBubble: [ChatItemRun] = []

        func flushBubble() {
            guard let first = pendingBubble.first else { return }
            segments.append(.bubble(id: first.id, runs: pendingBubble))
            pendingBubble.removeAll(keepingCapacity: true)
        }

        for run in runs where Self.isVisibleRun(run) {
            if case .block(let block) = run.content {
                switch block {
                case .tool, .skillContext:
                    flushBubble()
                    segments.append(.fullWidth(id: run.id, block: block))
                case .questionReply:
                    flushBubble()
                    segments.append(.alignedCard(id: run.id, block: block))
                default:
                    pendingBubble.append(run)
                }
            } else {
                pendingBubble.append(run)
            }
        }
        flushBubble()
        return segments
    }

    static func isVisibleRun(_ run: ChatItemRun) -> Bool {
        switch run.content {
        case .prose(let markdown, let files):
            !files.isEmpty || ChatStreamingRevealController.hasVisibleText(markdown)
        case .media(let files):
            !files.isEmpty
        case .block(let block):
            switch block {
            case .attachment, .text: false
            default: true
            }
        }
    }

    @ViewBuilder
    private func segmentView(
        _ segment: Segment,
        user: Bool,
        alignment: Alignment,
        authoritativeProseByRunID: [Int: String] = [:],
        lastAuthoritativeVisibleRunID: Int? = nil
    ) -> some View {
        switch segment {
        case .bubble(_, let runs):
            let shape = RoundedRectangle(cornerRadius: 19, style: .continuous)
            content(
                runs,
                expandedSpacing: !user,
                onUserBubble: user,
                authoritativeProseByRunID: authoritativeProseByRunID,
                lastAuthoritativeVisibleRunID: lastAuthoritativeVisibleRunID
            )
                .foregroundStyle(user ? KitePalette.onUserBubble : KitePalette.text)
                .environment(\.chatOnUserBubble, user)
                .padding(.horizontal, user ? 12 : 15)
                .padding(.vertical, user ? 10 : 11)
                .background(shape.fill(user ? KitePalette.userBubble : KitePalette.assistantBubble))
                .background {
                    MessageBubbleBoundsProbe()
                        .allowsHitTesting(false)
                }
                .clipShape(shape)
                .frame(maxWidth: user ? userBubbleMaxWidth : 640, alignment: alignment)
                .frame(maxWidth: .infinity, alignment: alignment)
        case .fullWidth(let index, let block):
            blockContent(block, index: index, onUserBubble: false)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .alignedCard(let index, let block):
            blockContent(block, index: index, onUserBubble: false)
                .frame(maxWidth: user ? userBubbleMaxWidth : 640, alignment: alignment)
                .frame(maxWidth: .infinity, alignment: alignment)
        }
    }

    private func content(
        _ runs: [ChatItemRun],
        expandedSpacing: Bool = false,
        onUserBubble: Bool = false,
        authoritativeProseByRunID: [Int: String] = [:],
        lastAuthoritativeVisibleRunID: Int? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: expandedSpacing ? 13 : 9) {
            ForEach(runs) { run in
                switch run.content {
                case .prose(let markdown, let files):
                    let runAuthoritative = authoritativeProseByRunID[run.id]
                    let runStreaming = Self.isRunActivelyStreaming(
                        runID: run.id,
                        presentedMarkdown: markdown,
                        messageStreaming: streaming,
                        authoritativeProseByRunID: authoritativeProseByRunID,
                        lastAuthoritativeVisibleRunID: lastAuthoritativeVisibleRunID
                    )
                    if !files.isEmpty {
                        ChatAttachmentContent(
                            model: model,
                            files: files,
                            context: context,
                            inlineMarkdown: markdown,
                            streaming: runStreaming,
                            expandedSpacing: expandedSpacing,
                            authoritativeCopySource: runAuthoritative,
                            inspect: inspect,
                            beginSelectionInspect: beginSelectionInspect,
                            endSelectionInspect: endSelectionInspect
                        )
                    } else if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ChatMarkdown(
                            source: markdown,
                            streaming: runStreaming,
                            expandedSpacing: expandedSpacing,
                            authoritativeCopySource: runAuthoritative,
                            inspect: inspect,
                            beginSelectionInspect: beginSelectionInspect,
                            endSelectionInspect: endSelectionInspect
                        )
                    }
                case .media(let files):
                    ChatAttachmentContent(model: model, files: files, context: context, inspect: inspect)
                case .block(let block):
                    blockContent(block, index: run.id, onUserBubble: onUserBubble)
                }
            }
        }
    }

    @ViewBuilder
    private func blockContent(_ block: BlockInfo, index: Int, onUserBubble: Bool = false) -> some View {
        switch block {
        case .skillSelection(let names):
            SkillTags(names: names)
        case .skillContext(let name, let path, let content):
            SkillTranscriptCard(name: name, path: path, content: content, inspect: inspect)
        case .tool(let tool):
            let id = "\(message.id):block:\(index)"
            ChatToolGroupCard(model: model, location: .message(message.id, index),
                              group: ChatWorkGroup(anchor: id, calls: [ChatToolCall(id: id, tool: tool)]),
                              working: streaming, inspect: inspect, openDesktop: openDesktop)
        case .questionReply(let reply):
            AnsweredQuestionCard(reply: reply, inspect: inspect)
        case .embed:
            Text(tr("chat_reference_pending"))
                .font(.callout)
                .foregroundStyle(onUserBubble ? KitePalette.onUserBubble : KitePalette.muted)
        case .attachment, .text:
            EmptyView()
        }
    }
}

struct ChatTurnFailure: View {
    let details: String

    var body: some View {
        let message = details.trimmingCharacters(in: .whitespacesAndNewlines)
        let capacity = ["serverOverloaded", "server_overloaded", "Selected model is at capacity"]
            .contains { message.localizedCaseInsensitiveContains($0) }
        VStack(alignment: .leading, spacing: 6) {
            Label(tr(capacity ? "response_model_capacity" : "phase_failed"), systemImage: "exclamationmark.triangle")
                .fontWeight(.semibold)
                .foregroundStyle(KitePalette.error)
            if message.isEmpty {
                Text(tr("response_failure_no_details")).foregroundStyle(KitePalette.muted)
            } else {
                Text(message).foregroundStyle(KitePalette.text)
                    .chatTextActions { message }
            }
            if capacity {
                Text(tr("response_model_capacity_hint")).foregroundStyle(KitePalette.muted)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4).padding(.vertical, 6)
    }
}

private struct SkillTags: View {
    let names: [String]

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { tags }
            VStack(alignment: .leading, spacing: 5) { tags }
        }
    }

    private var tags: some View {
        ForEach(Array(names.enumerated()), id: \.offset) { _, name in
            Label(name, systemImage: "sparkles")
                .font(.caption.weight(.medium))
                .foregroundStyle(KitePalette.link)
                .lineLimit(1)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(KitePalette.selected, in: Capsule())
        }
    }
}

private struct SkillTranscriptCard: View {
    let name: String
    let path: String
    let content: String
    let inspect: () -> Void
    @State private var expanded = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                let source = String(format: tr("skill_context_source"), path)
                Text(source).font(.caption).foregroundStyle(KitePalette.muted)
                    .chatTextActions { source }
                if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ChatMarkdown(source: content, inspect: inspect)
                }
            }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("skill_context_title")).font(.caption).foregroundStyle(KitePalette.muted)
                    Text(name).font(.callout).foregroundStyle(KitePalette.text).lineLimit(2)
                }
            } icon: {
                Image(systemName: "book.closed").foregroundStyle(KitePalette.link)
            }
        }
        .padding(12)
        .background(KitePalette.toolSurface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        .onChange(of: expanded) { _, open in if open { inspect() } }
    }
}

private struct AnsweredQuestionCard: View {
    let reply: QuestionReplyInfo
    let inspect: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            section(tr("answered_question"), background: KitePalette.surface, tint: KitePalette.muted) {
                ChatMarkdown(source: reply.question, inspect: inspect)
            }
            Rectangle().fill(KitePalette.line).frame(height: 1)
            section(tr("answered_reply"), background: KitePalette.selected, tint: KitePalette.link) {
                Text(reply.answer)
                    .foregroundStyle(KitePalette.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .chatTextActions(inspect: inspect) { reply.answer }
            }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private func section<Content: View>(
        _ title: String, background: Color, tint: Color, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(tint)
            content()
        }.padding(10).frame(maxWidth: .infinity, alignment: .leading).background(background)
    }
}

private struct ChatToolGroupCard: View {
    let model: ClientModel
    let location: ChatToolLocation
    let group: ChatWorkGroup
    let working: Bool
    let inspect: () -> Void
    let openDesktop: (() -> Void)?
    @State private var expanded = false
    @Environment(\.openChatReadingPage) private var openPage

    private var running: Bool { group.calls.contains { !$0.tool.complete } }
    private var activelyRunning: Bool { running && working }
    private var failedCount: Int { group.calls.count { $0.tool.failed } }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if !expanded { inspect() }
                    expanded.toggle()
                } label: {
                    HStack(spacing: 9) {
                        if activelyRunning {
                            ProgressView().controlSize(.small).tint(KitePalette.running)
                        } else {
                            Image(systemName: failedCount > 0 ? "exclamationmark.circle" : running ? "terminal" : "checkmark")
                                .foregroundStyle(leadingIconColor)
                        }
                        Text(verbatim: activityTitle)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if running || failedCount > 0 {
                            Text(statusLabel).font(.caption).foregroundStyle(statusLabelColor).fixedSize()
                        }
                        Text(String(format: tr("tool_group_count"), group.calls.count))
                            .font(.caption).foregroundStyle(KitePalette.muted).fixedSize()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption)
                            .foregroundStyle(KitePalette.muted)
                            .accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .accessibilityLabel(String(format: tr(expanded ? "collapse_tool_group" : "expand_tool_group"), group.calls.count))
                .accessibilityValue("\(activityTitle) · \(statusLabel)")
                if let openDesktop, group.calls.contains(where: { $0.tool.computer }) {
                    Button(action: openDesktop) { Image(systemName: "display").font(.system(size: 13, weight: .medium)) }
                        .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                        .help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                }
            }.padding(.horizontal, 12).padding(.vertical, 9)
            if expanded {
                Rectangle().fill(KitePalette.line).frame(height: 1)
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(group.calls) { call in callButton(call) }
                    }.padding(.horizontal, 6).padding(.vertical, 4)
                }.frame(height: min(320, 8 + CGFloat(group.calls.count) * 36))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(activelyRunning ? KitePalette.runningSurface : KitePalette.toolSurface, in: shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private var leadingIconColor: Color {
        if failedCount > 0 { return KitePalette.error }
        return running ? KitePalette.muted : KitePalette.success
    }

    private var statusLabel: String {
        if activelyRunning { return tr("tool_group_running") }
        if failedCount > 0 { return String(format: tr("tool_group_failed"), failedCount) }
        return tr(running ? "tool_group_pending" : "tool_group_completed")
    }

    private var statusLabelColor: Color {
        if activelyRunning { return KitePalette.running }
        if failedCount > 0 { return KitePalette.error }
        return running ? KitePalette.muted : KitePalette.success
    }

    private var activityTitle: String {
        group.currentChatTool?.chatActivityTitle ?? chatExtra("tool_action_generic")
    }

    private func callButton(_ call: ChatToolCall) -> some View {
        let tool = call.tool
        let target = model.destination
        return ChatToolCallRow(tool: tool, working: working) {
            guard model.destination == target else { return }
            inspect()
            openPage(ChatReadingPage(title: tool.chatActionLabel) {
                ChatToolDetails(loadText: { id in
                    let data = try await model.loadChatAttachment(context: target.conversation, id: id)
                    return String(decoding: data, as: UTF8.self)
                }) {
                    guard model.destination == target else { return tool }
                    return location.resolve(call.id, in: model.chatEntries) ?? tool
                }
            })
        }
    }
}

private struct ChatToolCallRow: View {
    let tool: ToolInfo
    let working: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tool.computer ? "display" : "terminal")
                    .foregroundStyle(tool.failed ? KitePalette.error : KitePalette.muted)
                Text(verbatim: tool.chatActivityTitle)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(KitePalette.text)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !tool.complete && working {
                    ProgressView().controlSize(.mini).tint(KitePalette.running)
                } else if tool.complete {
                    Image(systemName: tool.failed ? "exclamationmark.circle" : "checkmark")
                        .foregroundStyle(tool.failed ? KitePalette.error : KitePalette.success)
                        .accessibilityLabel(tr(tool.failed ? "session_failed" : "tool_group_completed"))
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .foregroundStyle(KitePalette.muted.opacity(0.6)).accessibilityHidden(true)
            }
            .padding(.horizontal, 7)
            .frame(height: 36)
            .background(
                hovering ? KitePalette.filterHover : Color.clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .accessibilityHint(tr("details"))
    }
}

private enum ChatToolLocation {
    case work
    case message(String, Int)

    func resolve(_ id: String, in entries: [ChatEntry]) -> ToolInfo? {
        switch self {
        case .work:
            for entry in entries.reversed() {
                if case .work(let group) = entry, let call = group.calls.last(where: { $0.id == id }) {
                    return call.tool
                }
            }
        case .message(let messageID, let index):
            for entry in entries.reversed() {
                if case .message(let item) = entry, item.id == messageID,
                   item.blocks.indices.contains(index), case .tool(let tool) = item.blocks[index] {
                    return tool
                }
            }
        }
        return nil
    }
}

extension ChatWorkGroup {
    var currentChatTool: ToolInfo? {
        (calls.last { !$0.tool.complete } ?? calls.last { $0.tool.failed } ?? calls.last)?.tool
    }
}

extension ToolInfo {
    var chatActionLabel: String {
        switch label {
        case "MCP": chatExtra("tool_mcp_action")
        case "desktop_screenshot": chatExtra("tool_desktop_screenshot")
        case "desktop_click": chatExtra("tool_desktop_click")
        case "desktop_type", "desktop_key": chatExtra("tool_desktop_input")
        case "desktop_status": chatExtra("tool_desktop_status")
        case "kite_kite_desktop": tr("remote_desktop")
        case "Bash": chatExtra("tool_action_command")
        case "script": chatExtra("tool_action_script")
        case "python": chatExtra("tool_action_python")
        case "test": chatExtra("tool_action_test")
        case "build": chatExtra("tool_action_build")
        case "read": chatExtra("tool_action_read")
        case "edit": chatExtra("tool_action_edit")
        case "search": chatExtra("tool_action_search")
        case "list": chatExtra("tool_action_list")
        case "changes": chatExtra("tool_action_changes")
        case "wait": chatExtra("tool_action_wait")
        case "web": chatExtra("tool_action_web")
        case "image": chatExtra("tool_action_image")
        case "plan": chatExtra("tool_action_plan")
        case "title": chatExtra("tool_action_title")
        case "computer": chatExtra("tool_action_computer")
        default: chatExtra("tool_action_generic")
        }
    }

    var chatActivityTitle: String { chatActionSummary ?? chatActionLabel }

    var chatActionSummary: String? {
        let value = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == label || value == chatActionLabel ? nil : value
    }
}

struct ChatToolDetails: View {
    let currentTool: @MainActor () -> ToolInfo
    let loadText: (@MainActor (String) async throws -> String)?
    @State private var section: Section
    @State private var loadedTexts: [String: String] = [:]
    @State private var failedFileId: String?
    @State private var retry = 0

    private enum Section: String {
        case input, output

        var title: String { tr(self == .input ? "tool_arguments" : "tool_output") }
    }

    init(
        loadText: (@MainActor (String) async throws -> String)? = nil,
        tool: @escaping @MainActor () -> ToolInfo
    ) {
        currentTool = tool
        self.loadText = loadText
        let tool = tool()
        let showInput = tool.complete && !tool.failed && tool.output.isEmpty && tool.outputFileId == nil &&
            (!tool.arguments.isEmpty || tool.argumentsFileId != nil)
        _section = State(initialValue: showInput ? .input : .output)
    }

    var body: some View {
        let tool = currentTool()
        let name = tool.name == tool.chatActionLabel ? "" : tool.name
        let summary = tool.chatActionSummary
        let activeFileId = section == .input ? tool.argumentsFileId : tool.outputFileId
        let inlineSource = section == .input ? tool.arguments : tool.output
        let loadedSource = activeFileId.flatMap { loadedTexts[$0] }
        let source = activeFileId == nil ? inlineSource : (loadedSource ?? "")
        let awaitingDetail = activeFileId != nil && loadedSource == nil
        let failed = activeFileId != nil && failedFileId == activeFileId
        let hasContent = !source.isEmpty
        let copyLabel = "\(tr("copy")) \(section.title)"
        let detailShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 12) {
            if !name.isEmpty || summary != nil || tool.failed {
                VStack(alignment: .leading, spacing: 6) {
                    if !name.isEmpty {
                        Text(verbatim: name).font(.caption.monospaced()).foregroundStyle(KitePalette.muted)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    if let summary {
                        Text(verbatim: summary).font(.callout).foregroundStyle(KitePalette.muted)
                            .textSelection(.enabled)
                    }
                    if tool.failed {
                        Label(chatExtra("tool_failed_status"), systemImage: "exclamationmark.circle")
                            .font(.caption.weight(.medium)).foregroundStyle(KitePalette.error)
                    }
                }
            }
            HStack {
                ChatToolSectionPicker(
                    selection: Binding(
                        get: { section == .input ? 0 : 1 },
                        set: { section = $0 == 0 ? .input : .output }
                    ),
                    titles: [Section.input.title, Section.output.title],
                    accessibilityLabel: tr("details")
                )
                .fixedSize()
                Spacer()
                Button {
                    copyChatText(source)
                } label: {
                    Image(systemName: "doc.on.doc").font(.caption)
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                .disabled(!hasContent)
                .help(copyLabel).accessibilityLabel(copyLabel)
            }
            ScrollView {
                if awaitingDetail {
                    if failed {
                        HStack(spacing: 8) {
                            Text(tr("chat_attachment_failed")).font(.caption).foregroundStyle(KitePalette.error)
                            ChatToolRetryButton { retry += 1 }
                                .fixedSize()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ProgressView().controlSize(.small).tint(KitePalette.running)
                    }
                } else if !hasContent {
                    Text(tr(section == .output && !tool.complete ? "tool_group_pending" : "tool_details_empty"))
                        .font(.caption).foregroundStyle(KitePalette.muted)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ChatToolLiteral(source: source).equatable()
                }
            }
            .id(section)
            .contentMargins(12, for: .scrollContent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(KitePalette.toolSurface, in: detailShape)
            .overlay { detailShape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        }
        .padding(16)
        .task(id: "\(activeFileId ?? ""):\(retry)") {
            guard let id = activeFileId, loadedTexts[id] == nil else { return }
            if failedFileId == id { failedFileId = nil }
            guard let loadText else { failedFileId = id; return }
            do {
                let text = try await loadText(id)
                try Task.checkCancellation()
                loadedTexts[id] = text
                if failedFileId == id { failedFileId = nil }
            } catch is CancellationError {
            } catch {
                failedFileId = id
            }
        }
    }
}

private struct ChatToolRetryButton: NSViewRepresentable {
    let retry: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(retry: retry)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: tr("retry"), target: context.coordinator, action: #selector(Coordinator.runRetry))
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.setAccessibilityIdentifier("tool-detail-retry")
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.retry = retry
        button.title = tr("retry")
        button.isEnabled = context.environment.isEnabled
    }

    @MainActor
    final class Coordinator: NSObject {
        var retry: () -> Void

        init(retry: @escaping () -> Void) {
            self.retry = retry
        }

        @objc func runRetry() {
            retry()
        }
    }
}

private struct ChatToolSectionPicker: NSViewRepresentable {
    @Binding var selection: Int
    let titles: [String]
    let accessibilityLabel: String

    func makeCoordinator() -> Coordinator {
        Coordinator { selection = $0 }
    }

    func makeNSView(context: Context) -> KiteToolSegmentedControl {
        let control = KiteToolSegmentedControl()
        control.target = context.coordinator
        control.action = #selector(Coordinator.changed(_:))
        control.setAccessibilityLabel(accessibilityLabel)
        control.apply(titles: titles, selected: selection)
        return control
    }

    func updateNSView(_ nsView: KiteToolSegmentedControl, context: Context) {
        context.coordinator.onSelect = { selection = $0 }
        nsView.setAccessibilityLabel(accessibilityLabel)
        nsView.apply(titles: titles, selected: selection)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: KiteToolSegmentedControl, context: Context) -> CGSize? {
        nsView.intrinsicContentSize
    }

    @MainActor
    final class Coordinator: NSObject {
        var onSelect: (Int) -> Void

        init(onSelect: @escaping (Int) -> Void) {
            self.onSelect = onSelect
        }

        @objc func changed(_ sender: NSSegmentedControl) {
            guard sender.selectedSegment >= 0 else { return }
            onSelect(sender.selectedSegment)
        }
    }
}

private final class KiteToolSegmentedControl: NSSegmentedControl {
    private static let trackHeight: CGFloat = 26
    private static let trackInset: CGFloat = 2
    private static let segmentPaddingX: CGFloat = 11
    private static let minSegmentWidth: CGFloat = 52
    private static let activeFont = NSFont.systemFont(ofSize: 12, weight: .semibold)
    private static let inactiveFont = NSFont.systemFont(ofSize: 12, weight: .medium)

    private var titles: [String] = []
    private var hoveredSegment: Int?
    private var tracking: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        trackingMode = .selectOne
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let maxLabel = titles.map {
            ceil(($0 as NSString).size(withAttributes: [.font: Self.activeFont]).width)
        }.max() ?? 0
        let segmentWidth = max(Self.minSegmentWidth, maxLabel + Self.segmentPaddingX * 2)
        let totalWidth = Self.trackInset * 2 + segmentWidth * CGFloat(max(1, titles.count))
        return NSSize(width: totalWidth, height: Self.trackHeight)
    }

    func apply(titles: [String], selected: Int) {
        var changed = false
        if self.titles != titles || segmentCount != titles.count {
            self.titles = titles
            segmentCount = titles.count
            for (index, title) in titles.enumerated() {
                setLabel(title, forSegment: index)
            }
            invalidateIntrinsicContentSize()
            changed = true
        }
        if titles.indices.contains(selected), selectedSegment != selected {
            selectedSegment = selected
            changed = true
        }
        if changed {
            needsDisplay = true
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredSegment != nil {
            hoveredSegment = nil
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard isEnabled else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard let hit = segmentIndex(at: point), hit != selectedSegment else { return }
        selectedSegment = hit
        needsDisplay = true
        _ = sendAction(action, to: target)
    }

    override func keyDown(with event: NSEvent) {
        guard isEnabled, segmentCount > 1 else {
            super.keyDown(with: event)
            return
        }
        switch event.keyCode {
        case 123: // left arrow
            let next = max(0, selectedSegment - 1)
            if next != selectedSegment {
                selectedSegment = next
                needsDisplay = true
                _ = sendAction(action, to: target)
            }
        case 124: // right arrow
            let next = min(segmentCount - 1, selectedSegment + 1)
            if next != selectedSegment {
                selectedSegment = next
                needsDisplay = true
                _ = sendAction(action, to: target)
            }
        default:
            super.keyDown(with: event)
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let trackRect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let trackPath = NSBezierPath(roundedRect: trackRect, xRadius: 8, yRadius: 8)
        KitePalette.fieldNS.setFill()
        trackPath.fill()
        KitePalette.lineNS.setStroke()
        trackPath.lineWidth = 1
        trackPath.stroke()

        let count = segmentCount
        guard count > 0 else { return }
        for index in 0..<count {
            let rect = segmentRect(for: index)
            let isSelected = index == selectedSegment
            let isHovered = !isSelected && hoveredSegment == index
            if isSelected {
                KitePalette.selectedNS.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            } else if isHovered {
                KitePalette.iconHoverNS.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 6, yRadius: 6).fill()
            }
            let title = label(forSegment: index) ?? ""
            let attrs: [NSAttributedString.Key: Any] = [
                .font: isSelected ? Self.activeFont : Self.inactiveFont,
                .foregroundColor: (isSelected || isHovered) ? KitePalette.textNS : KitePalette.mutedNS
            ]
            let size = (title as NSString).size(withAttributes: attrs)
            let origin = NSPoint(
                x: round((rect.midX - size.width / 2) * 2) / 2,
                y: round((rect.midY - size.height / 2) * 2) / 2
            )
            (title as NSString).draw(at: origin, withAttributes: attrs)
        }

        if window?.isKeyWindow == true && window?.firstResponder === self {
            let ringRect = bounds.insetBy(dx: 0.75, dy: 0.75)
            let ringPath = NSBezierPath(roundedRect: ringRect, xRadius: 8, yRadius: 8)
            KitePalette.focusNS.setStroke()
            ringPath.lineWidth = 1.5
            ringPath.stroke()
        }
    }

    private func segmentRect(for index: Int) -> NSRect {
        let inner = bounds.insetBy(dx: Self.trackInset, dy: Self.trackInset)
        let count = max(1, segmentCount)
        let width = inner.width / CGFloat(count)
        return NSRect(x: inner.minX + CGFloat(index) * width, y: inner.minY, width: width, height: inner.height)
    }

    private func segmentIndex(at point: NSPoint) -> Int? {
        guard bounds.contains(point), segmentCount > 0 else { return nil }
        for index in 0..<segmentCount where segmentRect(for: index).contains(point) {
            return index
        }
        return nil
    }

    private func updateHover(at point: NSPoint) {
        let next = segmentIndex(at: point)
        guard hoveredSegment != next else { return }
        hoveredSegment = next
        needsDisplay = true
    }
}

private struct ChatToolLiteral: View, Equatable {
    let source: String

    var body: some View {
        let chunks = chatToolLiteralChunks(source)
        LazyVStack(alignment: .leading, spacing: 4) {
            ForEach(chunks.indices, id: \.self) { index in
                let chunk = chunks[index]
                Text(verbatim: chunk.last?.isNewline == true ? String(chunk.dropLast()) : chunk)
                    .font(.caption.monospaced())
                    .foregroundStyle(KitePalette.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Zero-draw geometry probe placed inside the rounded `19pt` message bubble background so layout tests
/// can inspect the actual rounded bubble bounds (distinct from the wider transcript lane/cell).
private struct MessageBubbleBoundsProbe: NSViewRepresentable {
    func makeNSView(context: Context) -> BubbleProbeView {
        let view = BubbleProbeView()
        view.identifier = MessageRow.bubbleContainerIdentifier
        return view
    }

    func updateNSView(_ nsView: BubbleProbeView, context: Context) {}

    final class BubbleProbeView: NSView {
        override var isOpaque: Bool { false }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}

/// Bound the size of each laid-out literal, preserving the underlying output for copy.
func chatToolLiteralChunks(_ source: String) -> [String] {
    var chunks: [String] = []
    var start = source.startIndex
    while start < source.endIndex {
        let limit = source.index(start, offsetBy: 1_024, limitedBy: source.endIndex) ?? source.endIndex
        let end = limit < source.endIndex
            ? source[start..<limit].lastIndex(where: \.isNewline).map { source.index(after: $0) } ?? limit
            : limit
        chunks.append(String(source[start..<end]))
        start = end
    }
    return chunks
}
