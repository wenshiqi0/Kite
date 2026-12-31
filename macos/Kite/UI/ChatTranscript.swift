import AppKit
import SwiftUI

struct ChatEntryRow: View {
    let model: ClientModel
    let entry: ChatEntry
    var context: String?
    var turnIntent: String? = nil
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
            ChatToolGroupCard(model: model, location: .work, group: group, turnIntent: turnIntent,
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
        let refreshToken = streaming ? (revealController?.drawProbeRefreshToken ?? 0) : 0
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
        .frame(minWidth: streaming ? 1 : nil, minHeight: streaming ? 1 : nil, alignment: .leading)
        .background(alignment: .topLeading) {
            if streaming, let revealController {
                StreamingDrawCommitProbe(
                    scope: revealController.currentScope,
                    messageID: message.id,
                    cursor: revealedCount,
                    refreshToken: refreshToken
                ) { drawScope, drawMessageID, drawCursor in
                    revealController.noteCommittedDraw(
                        scope: drawScope,
                        messageID: drawMessageID,
                        cursor: drawCursor
                    )
                }
                .frame(minWidth: 1, minHeight: 1)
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
            case .tool(let tool): !tool.hidden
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
            if !tool.hidden {
                let id = "\(message.id):block:\(index)"
                ChatToolGroupCard(model: model, location: .message(message.id, index),
                                  group: ChatWorkGroup(anchor: id, calls: [ChatToolCall(id: id, tool: tool)]),
                                  turnIntent: nil, inspect: inspect, openDesktop: openDesktop)
            }
        case .questionReply(let reply):
            AnsweredQuestionCard(reply: reply, inspect: inspect)
        case .embed(let reference):
            ChatEmbedReferenceView(
                model: model,
                messageID: message.id,
                reference: reference,
                context: context,
                onUserBubble: onUserBubble,
                depth: 0,
                inspect: inspect,
                openDesktop: openDesktop
            )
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

struct ChatEmbedReferenceView: View {
    static let maxDepth = 3

    let model: ClientModel
    let messageID: String
    let reference: ReferenceInfo
    let context: String?
    let onUserBubble: Bool
    let depth: Int
    let inspect: () -> Void
    let openDesktop: (() -> Void)?

    static func liveLabel(conversation: String, item: String) -> String {
        let trimmedConversation = conversation.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedItem = item.trimmingCharacters(in: .whitespacesAndNewlines)
        let source = !trimmedConversation.isEmpty ? trimmedConversation : trimmedItem
        guard !source.isEmpty else { return tr("chat_reference_live_generic") }
        return String(format: tr("chat_reference_live"), source)
    }

    var body: some View {
        switch reference {
        case .live(let conversation, let item):
            Label(Self.liveLabel(conversation: conversation, item: item), systemImage: "link")
                .font(.caption)
                .foregroundStyle(onUserBubble ? KitePalette.onUserBubble : KitePalette.muted)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("chat-embed-live")
        case .snapshot(_, _, let blocks):
            let visibleRuns = chatItemRuns(blocks).filter(MessageRow.isVisibleRun)
            if depth < Self.maxDepth, !visibleRuns.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(visibleRuns) { run in
                        embeddedRunView(run)
                    }
                }
                .padding(.leading, 10)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(onUserBubble ? KitePalette.onUserBubble.opacity(0.45) : KitePalette.link.opacity(0.7))
                        .frame(width: 2)
                        .allowsHitTesting(false)
                }
                .accessibilityIdentifier("chat-embed-snapshot-\(depth)")
            } else {
                Text(tr("chat_reference_pending"))
                    .font(.callout)
                    .foregroundStyle(onUserBubble ? KitePalette.onUserBubble : KitePalette.muted)
            }
        }
    }

    @ViewBuilder
    private func embeddedRunView(_ run: ChatItemRun) -> some View {
        switch run.content {
        case .prose(let markdown, let files):
            if !files.isEmpty {
                ChatAttachmentContent(
                    model: model,
                    files: files,
                    context: context,
                    inlineMarkdown: markdown,
                    streaming: false,
                    expandedSpacing: false,
                    inspect: inspect
                )
            } else if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ChatMarkdown(source: markdown, streaming: false, expandedSpacing: false, inspect: inspect)
            }
        case .media(let files):
            ChatAttachmentContent(model: model, files: files, context: context, inspect: inspect)
        case .block(let block):
            embeddedBlockView(block, index: run.id)
        }
    }

    private func embeddedBlockView(_ block: BlockInfo, index: Int) -> AnyView {
        switch block {
        case .skillSelection(let names):
            return AnyView(SkillTags(names: names))
        case .skillContext(let name, let path, let content):
            return AnyView(SkillTranscriptCard(name: name, path: path, content: content, inspect: inspect))
        case .tool(let tool):
            if tool.hidden { return AnyView(EmptyView()) }
            let id = "\(messageID):embed:\(depth):\(index)"
            return AnyView(
                ChatToolGroupCard(
                    model: model,
                    location: .message(messageID, index),
                    group: ChatWorkGroup(anchor: id, calls: [ChatToolCall(id: id, tool: tool)]),
                    turnIntent: nil,
                    inspect: inspect,
                    openDesktop: openDesktop
                )
            )
        case .questionReply(let reply):
            return AnyView(AnsweredQuestionCard(reply: reply, inspect: inspect))
        case .embed(let nested):
            return AnyView(
                ChatEmbedReferenceView(
                    model: model,
                    messageID: messageID,
                    reference: nested,
                    context: context,
                    onUserBubble: onUserBubble,
                    depth: depth + 1,
                    inspect: inspect,
                    openDesktop: openDesktop
                )
            )
        case .attachment, .text:
            return AnyView(EmptyView())
        }
    }
}

struct ChatToolGroupCard: View {
    let model: ClientModel
    let location: ChatToolLocation
    let group: ChatWorkGroup
    let turnIntent: String?
    let inspect: () -> Void
    let openDesktop: (() -> Void)?
    @State private var expanded: Bool
    @Environment(\.openChatReadingPage) private var openPage

    init(
        model: ClientModel,
        location: ChatToolLocation,
        group: ChatWorkGroup,
        turnIntent: String?,
        initiallyExpanded: Bool = false,
        inspect: @escaping () -> Void,
        openDesktop: (() -> Void)?
    ) {
        self.model = model
        self.location = location
        self.group = group
        self.turnIntent = turnIntent
        self._expanded = State(initialValue: initiallyExpanded)
        self.inspect = inspect
        self.openDesktop = openDesktop
    }

    var body: some View {
        let presentation = ChatWorkGroupPresentation(group: group, turnIntent: turnIntent)
        if !presentation.displayRows.isEmpty {
            let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
            let expandedHeight = min(
                320,
                8 + presentation.displayRows.reduce(CGFloat(0)) { sum, row in
                    sum + (row.call.tool.chatExpandedSecondaryLine != nil ? 48 : 36)
                }
            )
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Button {
                        if !expanded { inspect() }
                        expanded.toggle()
                    } label: {
                        HStack(spacing: 9) {
                            leadingIcon(for: presentation.state)
                            HStack(spacing: 6) {
                                Text(verbatim: presentation.primaryTitle)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(KitePalette.text)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                if let suffix = presentation.secondarySummary {
                                    Text(verbatim: suffix)
                                        .font(.system(size: 12))
                                        .foregroundStyle(KitePalette.muted)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            if let statusLabel = presentation.statusLabel {
                                Text(verbatim: statusLabel)
                                    .font(.caption)
                                    .foregroundStyle(statusLabelColor(for: presentation.state))
                                    .fixedSize()
                            }
                            Text(String(format: tr("tool_group_count"), presentation.callCount))
                                .font(.caption).foregroundStyle(KitePalette.muted).fixedSize()
                            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                .font(.caption)
                                .foregroundStyle(KitePalette.muted)
                                .accessibilityHidden(true)
                        }.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .accessibilityLabel(String(format: tr(expanded ? "collapse_tool_group" : "expand_tool_group"), presentation.callCount))
                    .accessibilityValue(accessibilityValue(for: presentation))
                    if let openDesktop, presentation.hasComputerTool {
                        Button(action: openDesktop) { Image(systemName: "display").font(.system(size: 13, weight: .medium)) }
                            .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                            .help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                    }
                }.padding(.horizontal, 12).padding(.vertical, 9)
                if expanded {
                    Rectangle().fill(KitePalette.line).frame(height: 1)
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(presentation.displayRows) { row in
                                callButton(row)
                            }
                        }.padding(.horizontal, 6).padding(.vertical, 4)
                    }.frame(height: expandedHeight)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(presentation.isRunning ? KitePalette.runningSurface : KitePalette.toolSurface, in: shape)
            .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        }
    }

    @ViewBuilder
    private func leadingIcon(for state: ChatWorkGroupState) -> some View {
        switch state {
        case .running:
            ProgressView().controlSize(.small).tint(KitePalette.running)
        case .completed:
            Image(systemName: "checkmark").foregroundStyle(KitePalette.success)
        case .failed:
            Image(systemName: "exclamationmark.circle").foregroundStyle(KitePalette.error)
        case .interrupted:
            Image(systemName: "minus").foregroundStyle(KitePalette.muted)
        }
    }

    private func statusLabelColor(for state: ChatWorkGroupState) -> Color {
        switch state {
        case .running: KitePalette.running
        case .failed: KitePalette.error
        case .interrupted: KitePalette.muted
        case .completed: KitePalette.success
        }
    }

    private func accessibilityValue(for presentation: ChatWorkGroupPresentation) -> String {
        let status = presentation.statusLabel ?? tr("tool_group_completed")
        if let suffix = presentation.secondarySummary {
            return "\(presentation.primaryTitle) · \(suffix) · \(status)"
        }
        return "\(presentation.primaryTitle) · \(status)"
    }

    private func callButton(_ row: ChatToolDisplayRow) -> some View {
        let call = row.call
        let tool = call.tool
        let target = model.destination
        return ChatToolCallRow(tool: tool, effectivePhase: row.effectivePhase) {
            guard model.destination == target else { return }
            inspect()
            openPage(ChatReadingPage(title: tool.chatCallTitle) {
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
    let effectivePhase: ToolPhase
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let secondary = tool.chatExpandedSecondaryLine
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: tool.computer ? "display" : "terminal")
                    .foregroundStyle(effectivePhase == .failed ? KitePalette.error : KitePalette.muted)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: tool.chatCallTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let secondary {
                        Text(verbatim: secondary)
                            .font(.system(size: 12))
                            .foregroundStyle(KitePalette.muted)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                phaseIndicator
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .foregroundStyle(KitePalette.muted.opacity(0.6)).accessibilityHidden(true)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, secondary != nil ? 6 : 0)
            .frame(minHeight: secondary != nil ? 48 : 36)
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

    @ViewBuilder
    private var phaseIndicator: some View {
        switch effectivePhase {
        case .running:
            ProgressView().controlSize(.small).tint(KitePalette.running)
        case .completed:
            Image(systemName: "checkmark")
                .foregroundStyle(KitePalette.success)
                .accessibilityLabel(tr("tool_group_completed"))
        case .failed:
            Image(systemName: "exclamationmark.circle")
                .foregroundStyle(KitePalette.error)
                .accessibilityLabel(tr("session_failed"))
        case .interrupted:
            Image(systemName: "minus")
                .foregroundStyle(KitePalette.muted)
                .accessibilityLabel(tr("tool_group_interrupted"))
        }
    }
}

enum ChatToolLocation {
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

/// Shared semantic activity presentation contract for both `ToolInfo` and `ToolActivityInfo`
/// (`docs/spec/client-interaction.md` §5.2 & canonical zh-Hans copy).
protocol ToolActivityPresentable {
    var kind: ActivityKind { get }
    var intent: String? { get }
    var target: String? { get }
    var extraTarget: String? { get }
    var targetTotal: UInt32 { get }
    var detail: ToolDetailInfo? { get }
    var phase: ToolPhase { get }
    var waitsFor: String? { get }
    var originKind: ActivityKind? { get }
    var stepTotal: UInt32 { get }
    var hidden: Bool { get }
}

extension ToolInfo: ToolActivityPresentable {}
extension ToolActivityInfo: ToolActivityPresentable {}

extension ActivityKind {
    /// Significance priority for completed group summaries (matches canonical §5.2 / #125 / Rust oracle order, 30..1).
    var significanceRank: Int {
        switch self {
        case .deleteClean: 30
        case .gitWrite: 29
        case .test: 28
        case .build: 27
        case .install: 26
        case .create: 25
        case .edit: 24
        case .subagentSpawn: 23
        case .logs: 22
        case .request: 21
        case .browser: 20
        case .desktop: 19
        case .screenshot: 18
        case .process: 17
        case .webSearch: 16
        case .webRead: 15
        case .search: 14
        case .read: 13
        case .image: 12
        case .list: 11
        case .gitInspect: 10
        case .plan: 9
        case .mcp: 8
        case .run: 7
        case .sendInput: 6
        case .script: 5
        case .other: 4
        case .subagentWait: 3
        case .waitCommand: 2
        case .switchMode: 1
        }
    }

    var isWait: Bool {
        self == .waitCommand || self == .subagentWait
    }

    var isFileMultiTargetKind: Bool {
        self == .read || self == .edit || self == .create
    }

    func templateTitle(target: String?) -> String {
        let trimmed = target?.trimmingCharacters(in: .whitespacesAndNewlines)
        let t = (trimmed?.isEmpty == false) ? trimmed : nil
        switch (self, t) {
        case (.read, .some(let t)): return String(format: chatExtra("tool_kind_read_target"), t)
        case (.read, .none): return chatExtra("tool_kind_read")
        case (.edit, .some(let t)): return String(format: chatExtra("tool_kind_edit_target"), t)
        case (.edit, .none): return chatExtra("tool_kind_edit")
        case (.create, .some(let t)): return String(format: chatExtra("tool_kind_create_target"), t)
        case (.create, .none): return chatExtra("tool_kind_create")
        case (.deleteClean, .some(let t)): return String(format: chatExtra("tool_kind_delete_clean_target"), t)
        case (.deleteClean, .none): return chatExtra("tool_kind_delete_clean")
        case (.search, .some(let t)): return String(format: chatExtra("tool_kind_search_target"), t)
        case (.search, .none): return chatExtra("tool_kind_search")
        case (.list, .some(let t)): return String(format: chatExtra("tool_kind_list_target"), t)
        case (.list, .none): return chatExtra("tool_kind_list")
        case (.test, .some(let t)): return String(format: chatExtra("tool_kind_test_target"), t)
        case (.test, .none): return chatExtra("tool_kind_test")
        case (.build, .some(let t)): return String(format: chatExtra("tool_kind_build_target"), t)
        case (.build, .none): return chatExtra("tool_kind_build")
        case (.run, .some(let t)): return String(format: chatExtra("tool_kind_run_target"), t)
        case (.run, .none): return chatExtra("tool_kind_run")
        case (.sendInput, .some(let t)): return String(format: chatExtra("tool_kind_send_input_target"), t)
        case (.sendInput, .none): return chatExtra("tool_kind_send_input")
        case (.logs, .some(let t)): return String(format: chatExtra("tool_kind_logs_target"), t)
        case (.logs, .none): return chatExtra("tool_kind_logs")
        case (.gitInspect, .some(let t)): return String(format: chatExtra("tool_kind_git_inspect_target"), t)
        case (.gitInspect, .none): return chatExtra("tool_kind_git_inspect")
        case (.gitWrite, .some(let t)): return String(format: chatExtra("tool_kind_git_write_target"), t)
        case (.gitWrite, .none): return chatExtra("tool_kind_git_write")
        case (.install, .some(let t)): return String(format: chatExtra("tool_kind_install_target"), t)
        case (.install, .none): return chatExtra("tool_kind_install")
        case (.process, .some(let t)): return String(format: chatExtra("tool_kind_process_target"), t)
        case (.process, .none): return chatExtra("tool_kind_process")
        case (.request, .some(let t)): return String(format: chatExtra("tool_kind_request_target"), t)
        case (.request, .none): return chatExtra("tool_kind_request")
        case (.webSearch, .some(let t)): return String(format: chatExtra("tool_kind_web_search_target"), t)
        case (.webSearch, .none): return chatExtra("tool_kind_web_search")
        case (.webRead, .some(let t)): return String(format: chatExtra("tool_kind_web_read_target"), t)
        case (.webRead, .none): return chatExtra("tool_kind_web_read")
        case (.browser, .some(let t)): return String(format: chatExtra("tool_kind_browser_target"), t)
        case (.browser, .none): return chatExtra("tool_kind_browser")
        case (.desktop, .some(let t)): return String(format: chatExtra("tool_kind_desktop_target"), t)
        case (.desktop, .none): return chatExtra("tool_kind_desktop")
        case (.screenshot, _): return chatExtra("tool_kind_screenshot")
        case (.image, .some(let t)): return String(format: chatExtra("tool_kind_image_target"), t)
        case (.image, .none): return chatExtra("tool_kind_image")
        case (.plan, .some(let t)): return String(format: chatExtra("tool_kind_plan_target"), t)
        case (.plan, .none): return chatExtra("tool_kind_plan")
        case (.subagentSpawn, .some(let t)): return String(format: chatExtra("tool_kind_subagent_spawn_target"), t)
        case (.subagentSpawn, .none): return chatExtra("tool_kind_subagent_spawn")
        case (.subagentWait, .some(let t)): return String(format: chatExtra("tool_kind_subagent_wait_target"), t)
        case (.subagentWait, .none): return chatExtra("tool_kind_subagent_wait")
        case (.waitCommand, .some(let t)): return String(format: chatExtra("tool_kind_wait_command_target"), t)
        case (.waitCommand, .none): return chatExtra("tool_kind_wait_command")
        case (.mcp, .some(let t)): return t
        case (.mcp, .none): return chatExtra("tool_kind_mcp")
        case (.script, _): return chatExtra("tool_kind_script")
        case (.other, .some(let t)): return t
        case (.other, .none): return chatExtra("tool_kind_other")
        case (.switchMode, .some(let t)): return String(format: chatExtra("tool_kind_switch_mode_target"), t)
        case (.switchMode, .none): return chatExtra("tool_kind_switch_mode")
        }
    }

    func countedSummary(_ count: Int) -> String {
        let key: String = switch self {
        case .read: "tool_kind_read_count"
        case .edit: "tool_kind_edit_count"
        case .create: "tool_kind_create_count"
        case .deleteClean: "tool_kind_delete_clean_count"
        case .search: "tool_kind_search_count"
        case .list: "tool_kind_list_count"
        case .test: "tool_kind_test_count"
        case .build: "tool_kind_build_count"
        case .run: "tool_kind_run_count"
        case .sendInput: "tool_kind_send_input_count"
        case .logs: "tool_kind_logs_count"
        case .gitInspect: "tool_kind_git_inspect_count"
        case .gitWrite: "tool_kind_git_write_count"
        case .install: "tool_kind_install_count"
        case .process: "tool_kind_process_count"
        case .request: "tool_kind_request_count"
        case .webSearch: "tool_kind_web_search_count"
        case .webRead: "tool_kind_web_read_count"
        case .browser: "tool_kind_browser_count"
        case .desktop: "tool_kind_desktop_count"
        case .screenshot: "tool_kind_screenshot_count"
        case .image: "tool_kind_image_count"
        case .plan: "tool_kind_plan_count"
        case .subagentSpawn: "tool_kind_subagent_spawn_count"
        case .subagentWait: "tool_kind_subagent_wait_count"
        case .waitCommand: "tool_kind_wait_command_count"
        case .mcp: "tool_kind_mcp_count"
        case .script: "tool_kind_script_count"
        case .other: "tool_kind_other_count"
        case .switchMode: "tool_kind_switch_mode_count"
        }
        return String(format: chatExtra(key), count)
    }
}

extension ToolDetailInfo {
    var formattedDisplay: String? {
        switch self {
        case .diffStat(let added, let removed):
            if added == 0 && removed == 0 { return nil }
            if removed == 0 { return "+\(added)" }
            if added == 0 { return "−\(removed)" }
            return "+\(added) −\(removed)"
        case .directory(let path):
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(format: chatExtra("tool_detail_directory"), trimmed)
        case .filter(let pattern):
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : String(format: chatExtra("tool_detail_filter"), trimmed)
        }
    }
}

extension ToolActivityPresentable {
    var trimmedIntent: String? {
        guard let raw = intent?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    var trimmedTarget: String? {
        guard let raw = target?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    var trimmedExtraTarget: String? {
        guard let raw = extraTarget?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
        return raw
    }

    var formattedDetail: String? {
        detail?.formattedDisplay
    }

    var formattedStepTotal: String? {
        stepTotal >= 2 ? String(format: chatExtra("tool_step_total"), Int(stepTotal)) : nil
    }

    var formattedDisplayTarget: String? {
        if (kind == .waitCommand || kind == .sendInput), let originKind {
            return originKind.templateTitle(target: trimmedTarget)
        }
        guard let t = trimmedTarget else { return nil }
        if targetTotal >= 2 {
            if kind.isFileMultiTargetKind {
                return String(format: chatExtra("tool_target_files_more"), t, Int(targetTotal))
            }
            if targetTotal == 2, let extra = trimmedExtraTarget {
                return String(format: chatExtra("tool_target_pair"), t, extra)
            }
            if targetTotal > 2, let extra = trimmedExtraTarget {
                return String(format: chatExtra("tool_target_items_more"), t, extra, Int(targetTotal))
            }
            return String(format: chatExtra("tool_target_items_single_more"), t, Int(targetTotal))
        }
        return t
    }

    var chatTemplateTitle: String {
        let displayTarget = formattedDisplayTarget
        if displayTarget == nil && targetTotal >= 2 {
            return kind.countedSummary(Int(targetTotal))
        }
        return kind.templateTitle(target: displayTarget)
    }

    /// Primary call title: model `intent` if present, else localized template (§5.2).
    var chatCallTitle: String {
        trimmedIntent ?? chatTemplateTitle
    }

    /// Live running title for collapsed running header and bottom response indicator (§5.2).
    var chatLiveTitle: String {
        if let intent = trimmedIntent {
            return intent
        }
        if kind == .mcp, let t = formattedDisplayTarget {
            return String(format: chatExtra("tool_live_mcp_target"), t)
        }
        if kind == .other, let t = formattedDisplayTarget {
            return String(format: chatExtra("tool_live_other_target"), t)
        }
        let base = chatTemplateTitle
        return base.hasPrefix("正在") ? base : String(format: chatExtra("tool_live_prefix"), base)
    }

    /// Muted line 2 in expanded tool list: `template · detail · 共 N 步` (§5.2 / #107).
    var chatExpandedSecondaryLine: String? {
        var parts: [String] = []
        let template = chatTemplateTitle
        if let intent = trimmedIntent, template != intent {
            parts.append(template)
        }
        if let detail = formattedDetail,
           detail != chatCallTitle,
           detail != template,
           !parts.contains(detail) {
            parts.append(detail)
        }
        if let steps = formattedStepTotal,
           steps != chatCallTitle,
           !parts.contains(steps) {
            parts.append(steps)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Single-line summary for compact contexts such as Swarm member roster (`callTitle · detail · 共 N 步`).
    var chatSingleLineActivity: String {
        guard !hidden else { return "" }
        var parts: [String] = [chatCallTitle]
        if let detail = formattedDetail, !parts.contains(detail) {
            parts.append(detail)
        }
        if let steps = formattedStepTotal, !parts.contains(steps) {
            parts.append(steps)
        }
        return parts.joined(separator: " · ")
    }
}

struct ChatToolDisplayRow: Identifiable, Equatable {
    let call: ChatToolCall
    let effectivePhase: ToolPhase
    let foldedWaitCalls: [ChatToolCall]
    var id: String { call.id }
}

enum ChatWorkGroupState: Equatable, Sendable {
    case running
    case completed
    case failed(Int)
    case interrupted
}

/// Pure, unit-testable presentation model for a `ChatWorkGroup` enforcing `docs/spec/client-interaction.md` §5.2.
struct ChatWorkGroupPresentation: Equatable {
    let displayRows: [ChatToolDisplayRow]
    let state: ChatWorkGroupState
    let primaryTitle: String
    let secondarySummary: String?
    let statusLabel: String?
    let callCount: Int
    let hasComputerTool: Bool

    var isRunning: Bool { state == .running }

    init(group: ChatWorkGroup, turnIntent: String? = nil) {
        let visible = group.calls.filter { !$0.tool.hidden }
        let visibleIDs = Set(visible.map(\.id))

        var waitsByOrigin: [String: [ChatToolCall]] = [:]
        var topLevelCalls: [ChatToolCall] = []
        topLevelCalls.reserveCapacity(visible.count)
        for call in visible {
            if let originID = call.tool.waitsFor, visibleIDs.contains(originID) {
                waitsByOrigin[originID, default: []].append(call)
            } else {
                topLevelCalls.append(call)
            }
        }

        let rows: [ChatToolDisplayRow] = topLevelCalls.map { call in
            let folded = waitsByOrigin[call.id] ?? []
            let phase = Self.resolveEffectivePhase(origin: call.tool.phase, foldedWaits: folded)
            return ChatToolDisplayRow(call: call, effectivePhase: phase, foldedWaitCalls: folded)
        }
        self.displayRows = rows
        self.callCount = rows.count
        self.hasComputerTool = rows.contains { $0.call.tool.computer }

        guard !rows.isEmpty else {
            state = .completed
            primaryTitle = ""
            secondarySummary = nil
            statusLabel = nil
            return
        }

        let runningRows = rows.filter { $0.effectivePhase == .running }
        let failedRows = rows.filter { $0.effectivePhase == .failed }
        let interruptedRows = rows.filter { $0.effectivePhase == .interrupted }

        if !runningRows.isEmpty {
            state = .running
            statusLabel = tr("tool_group_running")
            secondarySummary = nil
            let chosen = runningRows.last { !$0.call.tool.kind.isWait } ?? runningRows.last!
            let cleanedTurnIntent = turnIntent?.trimmingCharacters(in: .whitespacesAndNewlines)
            let anyHasIntent = rows.contains { $0.call.tool.trimmedIntent != nil }
            if chosen.call.tool.trimmedIntent != nil {
                primaryTitle = chosen.call.tool.chatLiveTitle
            } else if !anyHasIntent, let cleanedTurnIntent, !cleanedTurnIntent.isEmpty {
                primaryTitle = cleanedTurnIntent
            } else {
                primaryTitle = chosen.call.tool.chatLiveTitle
            }
        } else if !failedRows.isEmpty {
            state = .failed(failedRows.count)
            statusLabel = String(format: tr("tool_group_failed"), failedRows.count)
            secondarySummary = nil
            let chosen = failedRows.last { !$0.call.tool.kind.isWait } ?? failedRows.last!
            primaryTitle = chosen.call.tool.chatCallTitle
        } else if !interruptedRows.isEmpty {
            state = .interrupted
            statusLabel = tr("tool_group_interrupted")
            let (primary, suffix) = Self.completedHeadline(for: rows)
            primaryTitle = primary
            secondarySummary = suffix
        } else {
            state = .completed
            statusLabel = nil
            let (primary, suffix) = Self.completedHeadline(for: rows)
            primaryTitle = primary
            secondarySummary = suffix
        }
    }

    private static func resolveEffectivePhase(origin: ToolPhase, foldedWaits: [ChatToolCall]) -> ToolPhase {
        guard !foldedWaits.isEmpty else { return origin }
        if foldedWaits.contains(where: { $0.tool.phase == .running }) {
            return .running
        }
        if origin == .failed || foldedWaits.contains(where: { $0.tool.phase == .failed }) {
            return .failed
        }
        if origin == .running {
            return .running
        }
        if origin == .interrupted || foldedWaits.last?.tool.phase == .interrupted {
            return .interrupted
        }
        return .completed
    }

    private static func completedHeadline(for rows: [ChatToolDisplayRow]) -> (primary: String, suffix: String?) {
        if rows.count == 1 {
            return (rows[0].call.tool.chatCallTitle, nil)
        }
        let substantive = rows.filter { !$0.call.tool.kind.isWait }
        let source = substantive.isEmpty ? rows : substantive
        let intentRows = source.filter { $0.call.tool.trimmedIntent != nil }
        if intentRows.count == 1, let singleIntent = intentRows[0].call.tool.trimmedIntent {
            let aggregate = buildAggregateSummary(from: source, useTemplatesOnly: true)
            let suffix = aggregate == singleIntent ? nil : aggregate
            return (singleIntent, suffix)
        }
        return (buildAggregateSummary(from: source, useTemplatesOnly: false), nil)
    }

    private static func buildAggregateSummary(
        from rows: [ChatToolDisplayRow],
        useTemplatesOnly: Bool
    ) -> String {
        var byKind: [ActivityKind: [ChatToolDisplayRow]] = [:]
        for row in rows {
            byKind[row.call.tool.kind, default: []].append(row)
        }
        let orderedKinds = byKind.keys.sorted { lhs, rhs in
            lhs.significanceRank > rhs.significanceRank
        }
        let segments: [String] = orderedKinds.prefix(3).compactMap { kind in
            guard let bucket = byKind[kind], !bucket.isEmpty else { return nil }
            if bucket.count == 1 {
                let tool = bucket[0].call.tool
                return useTemplatesOnly ? tool.chatTemplateTitle : tool.chatCallTitle
            }
            return kind.countedSummary(bucket.count)
        }
        let joined = segments.joined(separator: " · ")
        if orderedKinds.count > 3 {
            return String(format: chatExtra("tool_summary_more"), joined, orderedKinds.count)
        }
        return joined
    }
}

extension ChatWorkGroup {
    var hasVisibleCalls: Bool {
        calls.contains { !$0.tool.hidden }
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
        let showInput = tool.phase == .completed && tool.output.isEmpty && tool.outputFileId == nil &&
            (!tool.arguments.isEmpty || tool.argumentsFileId != nil)
        _section = State(initialValue: showInput ? .input : .output)
    }

    var body: some View {
        let tool = currentTool()
        let title = tool.chatCallTitle
        let name = tool.name == title ? "" : tool.name
        let secondary = tool.chatExpandedSecondaryLine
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
            if !name.isEmpty || secondary != nil || tool.phase == .failed {
                VStack(alignment: .leading, spacing: 6) {
                    if !name.isEmpty {
                        Text(verbatim: name).font(.caption.monospaced()).foregroundStyle(KitePalette.muted)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    if let secondary {
                        Text(verbatim: secondary).font(.callout).foregroundStyle(KitePalette.muted)
                            .textSelection(.enabled)
                    }
                    if tool.phase == .failed {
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
                    let emptyKey: String = if section == .output && tool.phase == .running {
                        "tool_group_running"
                    } else if section == .output && tool.phase == .interrupted {
                        "tool_group_interrupted"
                    } else {
                        "tool_details_empty"
                    }
                    Text(tr(emptyKey))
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
