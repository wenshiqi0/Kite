import SwiftUI

struct ChatEntryRow: View {
    let model: ClientModel
    let entry: ChatEntry
    var context: String?
    var working = false
    var streamingID: String?
    var inspect: () -> Void = {}
    var openDesktop: (() -> Void)?

    var body: some View {
        switch entry {
        case .message(let item):
            MessageRow(model: model, message: item, context: context, streaming: item.id == streamingID,
                       inspect: inspect, openDesktop: openDesktop)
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
    var inspect: () -> Void = {}
    var openDesktop: (() -> Void)?

    var body: some View {
        if message.isGlobalChatInstructions {
            Text(tr("global_instructions_loaded"))
                .font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity).padding(.vertical, 4)
        } else if message.role == .error {
            ChatTurnFailure(details: message.chatText)
        } else if message.isChatSkillContextOnly || message.role == .tool {
            content(chatItemRuns(message.blocks)).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let user = message.role == .user
            let alignment: Alignment = user ? .trailing : .leading
            let runs = chatItemRuns(message.blocks)
            content(runs, expandedSpacing: !user)
                .padding(.horizontal, user ? 12 : 6).padding(.vertical, user ? 10 : 8)
                .background {
                    if user { RoundedRectangle(cornerRadius: 19).fill(Color.accentColor.opacity(0.20)) }
                }
                .frame(maxWidth: user ? 340 : 640, alignment: alignment)
                .frame(maxWidth: .infinity, alignment: alignment)
                .accessibilityElement(children: .contain).accessibilityLabel(tr(user ? "you" : "agent"))
        }
    }

    private func content(_ runs: [ChatItemRun], expandedSpacing: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: expandedSpacing ? 13 : 9) {
            ForEach(runs) { run in
                switch run.content {
                case .prose(let markdown, let files):
                    if !files.isEmpty {
                        ChatAttachmentContent(model: model, files: files, context: context,
                                              inlineMarkdown: markdown, streaming: streaming,
                                              expandedSpacing: expandedSpacing, inspect: inspect)
                    } else if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ChatMarkdown(source: markdown, streaming: streaming, expandedSpacing: expandedSpacing, inspect: inspect)
                    }
                case .media(let files):
                    ChatAttachmentContent(model: model, files: files, context: context, inspect: inspect)
                case .block(let block):
                    blockContent(block, index: run.id)
                }
            }
        }
    }

    @ViewBuilder
    private func blockContent(_ block: BlockInfo, index: Int) -> some View {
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
            Text(tr("chat_reference_pending")).font(.callout).foregroundStyle(.secondary)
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
                .foregroundStyle(.orange)
            if message.isEmpty {
                Text(tr("response_failure_no_details")).foregroundStyle(.secondary)
            } else {
                Text(message).foregroundStyle(.orange)
                    .chatTextActions { message }
            }
            if capacity {
                Text(tr("response_model_capacity_hint")).foregroundStyle(.secondary)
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
                .font(.caption).lineLimit(1).padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.accentColor.opacity(0.13), in: RoundedRectangle(cornerRadius: 8))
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
        DisclosureGroup(isExpanded: $expanded) {
            VStack(alignment: .leading, spacing: 8) {
                let source = String(format: tr("skill_context_source"), path)
                Text(source).font(.caption).foregroundStyle(.secondary)
                    .chatTextActions { source }
                if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ChatMarkdown(source: content, inspect: inspect)
                }
            }.padding(.top, 8).frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("skill_context_title")).font(.caption).foregroundStyle(.secondary)
                    Text(name).font(.callout).lineLimit(2)
                }
            } icon: { Image(systemName: "book.closed") }
        }
        .padding(12).background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: expanded) { _, open in if open { inspect() } }
    }
}

private struct AnsweredQuestionCard: View {
    let reply: QuestionReplyInfo
    let inspect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(tr("answered_question"), background: Color.primary.opacity(0.06), tint: .secondary) {
                ChatMarkdown(source: reply.question, inspect: inspect)
            }
            section(tr("answered_reply"), background: Color.accentColor.opacity(0.15), tint: .accentColor) {
                Text(reply.answer).fixedSize(horizontal: false, vertical: true)
                    .chatTextActions(inspect: inspect) { reply.answer }
            }
        }.clipShape(RoundedRectangle(cornerRadius: 10))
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
    private var failedCount: Int { group.calls.count { $0.tool.failed } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button {
                    if !expanded { inspect() }
                    expanded.toggle()
                } label: {
                    HStack(spacing: 9) {
                        if running && working { ProgressView().controlSize(.small) }
                        else {
                            Image(systemName: failedCount > 0 ? "exclamationmark.circle" : running ? "terminal" : "checkmark")
                                .foregroundStyle(failedCount > 0 && !running ? Color.orange : .secondary)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(String(format: tr("tool_group_count"), group.calls.count)).font(.callout.weight(.medium))
                            Text(status).font(.caption).foregroundStyle(failedCount > 0 && !running ? Color.orange : .secondary)
                                .lineLimit(1)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                            .foregroundStyle(.secondary).accessibilityHidden(true)
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: tr(expanded ? "collapse_tool_group" : "expand_tool_group"), group.calls.count))
                .accessibilityValue(status)
                if let openDesktop, group.calls.contains(where: { $0.tool.computer }) {
                    Button(action: openDesktop) { Image(systemName: "display") }
                        .buttonStyle(.borderless).help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                }
            }.padding(.horizontal, 12).padding(.vertical, 9)
            if expanded {
                Divider()
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(group.calls) { call in callButton(call) }
                    }.padding(.horizontal, 6).padding(.vertical, 4)
                }.frame(height: min(320, 8 + CGFloat(group.calls.count) * 36))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay { RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.14)).allowsHitTesting(false) }
    }

    private var status: String {
        let label: String
        if running && working { label = tr("tool_group_running") }
        else if failedCount > 0 { label = String(format: tr("tool_group_failed"), failedCount) }
        else { label = tr(running ? "tool_group_pending" : "tool_group_completed") }
        guard let current = group.currentChatTool else { return label }
        return "\(label) · \(current.chatActionSummary ?? current.chatActionLabel)"
    }

    private func callButton(_ call: ChatToolCall) -> some View {
        let tool = call.tool
        let target = model.destination
        return Button {
            guard model.destination == target else { return }
            inspect()
            openPage(ChatReadingPage(title: tool.chatActionLabel) {
                ChatToolDetails {
                    guard model.destination == target else { return tool }
                    return location.resolve(call.id, in: model.chatEntries) ?? tool
                }
            })
        } label: {
            HStack(spacing: 8) {
                Image(systemName: tool.computer ? "display" : "terminal")
                    .foregroundStyle(tool.failed ? Color.orange : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: tool.chatActionLabel).font(.caption.weight(.medium)).lineLimit(1)
                    if let summary = tool.chatActionSummary {
                        Text(verbatim: summary).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                if !tool.complete && working {
                    ProgressView().controlSize(.mini)
                } else if tool.complete {
                    Image(systemName: tool.failed ? "exclamationmark.circle" : "checkmark")
                        .foregroundStyle(tool.failed ? Color.orange : .secondary)
                        .accessibilityLabel(tr(tool.failed ? "session_failed" : "tool_group_completed"))
                }
                Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary).accessibilityHidden(true)
            }.padding(.horizontal, 7).frame(height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain).accessibilityHint(tr("details"))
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
        default: label.isEmpty ? name : label
        }
    }

    var chatActionSummary: String? {
        let value = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty || value == label || value == chatActionLabel ? nil : value
    }
}

struct ChatToolDetails: View {
    let currentTool: @MainActor () -> ToolInfo
    @State private var section: Section

    private enum Section: String {
        case input, output

        var title: String { tr(self == .input ? "tool_arguments" : "tool_output") }
    }

    init(tool: @escaping @MainActor () -> ToolInfo) {
        currentTool = tool
        let tool = tool()
        let showInput = tool.complete && !tool.failed && tool.output.isEmpty && !tool.arguments.isEmpty
        _section = State(initialValue: showInput ? .input : .output)
    }

    var body: some View {
        let tool = currentTool()
        let name = tool.name == tool.chatActionLabel ? "" : tool.name
        let summary = tool.chatActionSummary
        let source = section == .input ? tool.arguments : tool.output
        let hasContent = !source.isEmpty
        let copyLabel = "\(tr("copy")) \(section.title)"
        VStack(alignment: .leading, spacing: 12) {
            if !name.isEmpty || summary != nil || tool.failed {
                VStack(alignment: .leading, spacing: 6) {
                    if !name.isEmpty {
                        Text(verbatim: name).font(.caption.monospaced()).foregroundStyle(.secondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    }
                    if let summary {
                        Text(verbatim: summary).font(.callout).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if tool.failed {
                        Label(chatExtra("tool_failed_status"), systemImage: "exclamationmark.circle")
                            .font(.caption.weight(.medium)).foregroundStyle(.orange)
                    }
                }
            }
            HStack {
                Picker(tr("details"), selection: $section) {
                    Text(Section.input.title).tag(Section.input)
                    Text(Section.output.title).tag(Section.output)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                Spacer()
                Button {
                    copyChatText(source)
                } label: {
                    Image(systemName: "doc.on.doc").iconHitArea(24)
                }
                .buttonStyle(.borderless).controlSize(.small).disabled(!hasContent)
                .help(copyLabel).accessibilityLabel(copyLabel)
            }
            ScrollView {
                if !hasContent {
                    Text(tr(section == .output && !tool.complete ? "tool_group_pending" : "tool_details_empty"))
                        .font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    ChatToolLiteral(source: source).equatable()
                }
            }
            .id(section)
            .contentMargins(12, for: .scrollContent)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
        }.padding(16)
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
                    .font(.caption.monospaced()).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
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
