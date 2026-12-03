import SwiftUI

private enum ChatDisclosureID: Hashable {
    case toolGroup(String)
    case skill(message: String, block: Int)
}

@MainActor @Observable
private final class ChatTranscriptPresentation {
    struct Disclosure: Hashable {
        let scope: ChatTranscriptScope
        let id: ChatDisclosureID
    }

    struct Selection: Identifiable {
        let scope: ChatTranscriptScope
        let group: String
        let inspection: ChatToolInspection
        var id: String { inspection.id }
    }

    var expanded: Set<Disclosure> = []
    var selection: Selection?
}

private struct ChatTranscriptPresentationContext {
    let scope: ChatTranscriptScope
    let presentation: ChatTranscriptPresentation

    @MainActor
    func expansion(for id: ChatDisclosureID) -> Binding<Bool> {
        let disclosure = ChatTranscriptPresentation.Disclosure(scope: scope, id: id)
        return Binding(get: { presentation.expanded.contains(disclosure) }, set: { isExpanded in
            if isExpanded { presentation.expanded.insert(disclosure) }
            else { presentation.expanded.remove(disclosure) }
        })
    }
}

private struct ChatTranscriptPresentationKey: EnvironmentKey {
    static let defaultValue: ChatTranscriptPresentationContext? = nil
}

private extension EnvironmentValues {
    var chatTranscriptPresentation: ChatTranscriptPresentationContext? {
        get { self[ChatTranscriptPresentationKey.self] }
        set { self[ChatTranscriptPresentationKey.self] = newValue }
    }
}

private struct ChatTranscriptPresentationModifier: ViewModifier {
    let scope: ChatTranscriptScope
    @State private var presentation = ChatTranscriptPresentation()

    func body(content: Content) -> some View {
        @Bindable var presentation = presentation
        content
            .environment(\.chatTranscriptPresentation, ChatTranscriptPresentationContext(scope: scope, presentation: presentation))
            .sheet(item: $presentation.selection) { selection in
                ChatToolDetails(inspection: selection.inspection)
            }
            .onChange(of: scope) { _, next in
                presentation.expanded = presentation.expanded.filter { $0.scope == next }
                if presentation.selection?.scope != next { presentation.selection = nil }
            }
    }
}

extension View {
    func chatTranscriptPresentation(in scope: ChatTranscriptScope) -> some View {
        modifier(ChatTranscriptPresentationModifier(scope: scope))
    }
}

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
            ChatToolGroupCard(group: group, working: working, inspect: inspect, openDesktop: openDesktop)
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
            let longReply = message.role == .assistant && isLongReply(runs)
            content(runs, expandedSpacing: longReply)
                .padding(.horizontal, user ? 12 : 15).padding(.vertical, user ? 10 : 11)
                .background(user ? Color.accentColor.opacity(0.20) : Color.primary.opacity(0.07),
                            in: RoundedRectangle(cornerRadius: 19))
                .frame(maxWidth: longReply ? 640 : 340, alignment: alignment)
                .frame(maxWidth: .infinity, alignment: alignment)
                .accessibilityElement(children: .contain).accessibilityLabel(tr(user ? "you" : "agent"))
        }
    }

    private func isLongReply(_ runs: [ChatItemRun]) -> Bool {
        // Bound the work here and let ChatMarkdown parse the prose once for rendering.
        var remainingCodeUnits = 320
        var remainingLines = 6
        for run in runs {
            guard case .prose(let markdown, _) = run.content, !markdown.isEmpty else { continue }
            remainingCodeUnits -= markdown.utf16.prefix(remainingCodeUnits).count
            if remainingCodeUnits == 0 { return true }
            remainingLines -= 1 + markdown.lazy.filter(\.isNewline).prefix(remainingLines).count
            if remainingLines <= 0 { return true }
        }
        return false
    }

    private func content(_ runs: [ChatItemRun], expandedSpacing: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: expandedSpacing ? 13 : 9) {
            ForEach(runs) { run in
                switch run.content {
                case .prose(let markdown, let files):
                    if !files.isEmpty {
                        ChatAttachmentContent(model: model, files: files, context: context,
                                              inlineMarkdown: markdown, streaming: streaming,
                                              expandedSpacing: expandedSpacing)
                    } else if !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ChatMarkdown(source: markdown, streaming: streaming, expandedSpacing: expandedSpacing)
                    }
                case .media(let files):
                    ChatAttachmentContent(model: model, files: files, context: context)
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
            SkillTranscriptCard(name: name, path: path, content: content,
                                disclosure: .skill(message: message.id, block: index), inspect: inspect)
        case .tool(let tool):
            let id = "\(message.id):block:\(index)"
            ChatToolGroupCard(group: ChatWorkGroup(anchor: id, calls: [ChatToolCall(id: id, tool: tool)]),
                              working: streaming, inspect: inspect, openDesktop: openDesktop)
        case .questionReply(let reply):
            AnsweredQuestionCard(reply: reply)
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
    let disclosure: ChatDisclosureID
    let inspect: () -> Void
    @Environment(\.chatTranscriptPresentation) private var presentation
    @State private var expanded = false

    var body: some View {
        let expansion = presentation?.expansion(for: disclosure) ?? $expanded
        DisclosureGroup(isExpanded: expansion) {
            VStack(alignment: .leading, spacing: 8) {
                let source = String(format: tr("skill_context_source"), path)
                Text(source).font(.caption).foregroundStyle(.secondary)
                    .chatTextActions { source }
                if !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    ChatMarkdown(source: content)
                }
            }
            .padding(.horizontal, 12).padding(.top, 4).padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(tr("skill_context_title")).font(.caption).foregroundStyle(.secondary)
                    Text(name).font(.callout).lineLimit(2)
                }
            } icon: { Image(systemName: "book.closed") }
            .padding(.vertical, 8)
        }
        .disclosureGroupStyle(FullWidthDisclosureStyle(horizontalPadding: 12))
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .onChange(of: expansion.wrappedValue) { _, open in if open { inspect() } }
    }
}

private struct AnsweredQuestionCard: View {
    let reply: QuestionReplyInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            section(tr("answered_question"), background: Color.primary.opacity(0.06), tint: .secondary) {
                ChatMarkdown(source: reply.question)
            }
            section(tr("answered_reply"), background: Color.accentColor.opacity(0.15), tint: .accentColor) {
                Text(reply.answer).fixedSize(horizontal: false, vertical: true)
                    .chatTextActions { reply.answer }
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
    let group: ChatWorkGroup
    let working: Bool
    let inspect: () -> Void
    let openDesktop: (() -> Void)?
    @Environment(\.chatTranscriptPresentation) private var presentation
    @State private var expanded = false
    @State private var selection: ChatToolInspection?

    private var running: Bool { group.calls.contains { !$0.tool.complete } }
    private var failedCount: Int { group.calls.count { $0.tool.failed } }
    private var selectedInspection: ChatToolInspection? {
        guard let presentation else { return selection }
        guard let selection = presentation.presentation.selection,
              selection.scope == presentation.scope, selection.group == group.anchor else { return nil }
        return selection.inspection
    }
    private var selectedTool: ToolInfo? { group.calls.first { $0.id == selectedInspection?.id }?.tool }

    var body: some View {
        let expansion = presentation?.expansion(for: .toolGroup(group.anchor)) ?? $expanded
        let expanded = expansion.wrappedValue
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    if !expansion.wrappedValue { inspect() }
                    expansion.wrappedValue.toggle()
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
                    }
                    .padding(.horizontal, 12).padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(String(format: tr(expanded ? "collapse_tool_group" : "expand_tool_group"), group.calls.count))
                .accessibilityValue(status)
                if let openDesktop, group.calls.contains(where: { $0.tool.computer }) {
                    Button(action: openDesktop) { Image(systemName: "display").iconHitArea() }
                        .buttonStyle(.borderless).help(tr("open_desktop")).accessibilityLabel(tr("open_desktop"))
                        .padding(.trailing, 6)
                }
            }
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
        .sheet(item: $selection) { inspection in
            ChatToolDetails(inspection: inspection)
        }
        .onChange(of: selectedTool) { _, tool in
            if let tool { selectedInspection?.tool = tool }
        }
    }

    private var status: String {
        let label: String
        if running && working { label = tr("tool_group_running") }
        else if failedCount > 0 { label = String(format: tr("tool_group_failed"), failedCount) }
        else { label = tr(running ? "tool_group_pending" : "tool_group_completed") }
        let summary = group.calls.last?.tool.summary ?? ""
        return summary.isEmpty ? label : "\(label) · \(summary)"
    }

    private func callButton(_ call: ChatToolCall) -> some View {
        let tool = call.tool
        return Button {
            inspect()
            let inspection = ChatToolInspection(call)
            if let presentation {
                presentation.presentation.selection = .init(scope: presentation.scope, group: group.anchor, inspection: inspection)
            } else {
                selection = inspection
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: tool.computer ? "display" : "terminal")
                    .foregroundStyle(tool.failed ? Color.orange : .secondary)
                Text(tool.summary.isEmpty || tool.summary == tool.label ? tool.label : "\(tool.label) · \(tool.summary)")
                    .font(.caption).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                if !tool.complete && working {
                    ProgressView().controlSize(.mini)
                } else if tool.complete {
                    Image(systemName: tool.failed ? "exclamationmark.circle" : "checkmark")
                        .foregroundStyle(tool.failed ? Color.orange : .secondary)
                        .accessibilityLabel(tr(tool.failed ? "session_failed" : "tool_group_completed"))
                }
            }.padding(.horizontal, 7).frame(height: 36).contentShape(Rectangle())
        }.buttonStyle(.plain)
    }
}

@Observable
final class ChatToolInspection: Identifiable {
    let id: String
    var tool: ToolInfo

    init(_ call: ChatToolCall) {
        id = call.id
        tool = call.tool
    }
}

struct ChatToolDetails: View {
    let inspection: ChatToolInspection
    @State private var section: Section
    @Environment(\.dismiss) private var dismiss

    private enum Section: String {
        case input, output

        var title: String { tr(self == .input ? "tool_arguments" : "tool_output") }
    }

    init(inspection: ChatToolInspection) {
        self.inspection = inspection
        let tool = inspection.tool
        let showInput = tool.complete && !tool.output.contains { !$0.isWhitespace }
            && tool.arguments.contains { !$0.isWhitespace }
        _section = State(initialValue: showInput ? .input : .output)
    }

    var body: some View {
        let tool = inspection.tool
        let source = section == .input ? tool.arguments : tool.output
        let hasContent = source.contains { !$0.isWhitespace }
        let copyLabel = "\(tr("copy")) \(section.title)"
        VStack(alignment: .leading, spacing: 12) {
            Text(tool.label).font(.headline).lineLimit(2)
            HStack {
                Picker(tr("details"), selection: $section) {
                    Text(Section.input.title).tag(Section.input)
                    Text(Section.output.title).tag(Section.output)
                }
                .pickerStyle(.segmented).labelsHidden().controlSize(.small).fixedSize()
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc").iconHitArea()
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
            .frame(height: 250)
            HStack {
                Spacer()
                Button(tr("associated_task_close")) { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.frame(width: 360).padding(18)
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
