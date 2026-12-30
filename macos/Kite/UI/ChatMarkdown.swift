import SwiftUI

/// SwiftUI lays out each block from Foundation's Markdown parser.
struct ChatMarkdown: View, Equatable {
    let source: String
    var streaming = false
    var allowsAttachmentLinks = false
    var expandedSpacing = false
    var authoritativeCopySource: String? = nil
    var inspect: () -> Void = {}
    var beginSelectionInspect: (() -> Void)? = nil
    var endSelectionInspect: () -> Void = {}

    /// Reference box holding the latest authoritative streaming Markdown slice so nested
    /// `EquatableView` blocks preserve identity without re-rendering frozen subtrees while
    /// Copy / Select Text always resolves the freshest authoritative text dynamically at copy time.
    final class AuthoritativeCopyBox {
        var source: String?
        var allowsAttachmentLinks: Bool = false

        func resolveCodeLiteral(for block: ChatMarkdownDocument.Block) -> String? {
            guard let full = source else { return nil }
            return ChatMarkdown.authoritativeCodeLiteral(
                for: block,
                in: full,
                allowsAttachmentLinks: allowsAttachmentLinks
            )
        }

        func resolveSelectionText() -> String? {
            guard let full = source else { return nil }
            return ChatMarkdownDocument(
                source: full,
                streaming: false,
                allowsAttachmentLinks: allowsAttachmentLinks
            ).selectionText
        }
    }

    @State private var authoritativeBox = AuthoritativeCopyBox()

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.allowsAttachmentLinks == rhs.allowsAttachmentLinks,
              lhs.expandedSpacing == rhs.expandedSpacing,
              lhs.authoritativeCopySource == rhs.authoritativeCopySource else { return false }
        if lhs.source == rhs.source {
            if lhs.streaming == rhs.streaming { return true }
            let normalized = normalizeChatMarkdown(lhs.source)
            let lhsEffective = effectiveChatMarkdownSource(
                lhs.source,
                streaming: lhs.streaming,
                normalized: normalized,
                authoritativeSource: lhs.authoritativeCopySource
            )
            let rhsEffective = effectiveChatMarkdownSource(
                rhs.source,
                streaming: rhs.streaming,
                normalized: normalized,
                authoritativeSource: rhs.authoritativeCopySource
            )
            let lhsTransform = lhs.streaming && hasStreamingOpenLineTransform(
                in: lhsEffective,
                rawSource: normalized,
                authoritativeSource: lhs.authoritativeCopySource
            )
            let rhsTransform = rhs.streaming && hasStreamingOpenLineTransform(
                in: rhsEffective,
                rawSource: normalized,
                authoritativeSource: rhs.authoritativeCopySource
            )
            guard lhsEffective == rhsEffective, lhsTransform == rhsTransform else { return false }
            if !lhs.streaming || !rhs.streaming {
                ChatMarkdownDocument.promoteCachedIfPresent(
                    effectiveSource: lhsEffective,
                    rawDisplaySource: normalized,
                    allowsAttachmentLinks: lhs.allowsAttachmentLinks
                )
            }
            return true
        }
        let lhsNormalized = normalizeChatMarkdown(lhs.source)
        let rhsNormalized = normalizeChatMarkdown(rhs.source)
        let lhsEffective = effectiveChatMarkdownSource(
            lhs.source,
            streaming: lhs.streaming,
            normalized: lhsNormalized,
            authoritativeSource: lhs.authoritativeCopySource
        )
        let rhsEffective = effectiveChatMarkdownSource(
            rhs.source,
            streaming: rhs.streaming,
            normalized: rhsNormalized,
            authoritativeSource: rhs.authoritativeCopySource
        )
        let lhsTransform = lhs.streaming && hasStreamingOpenLineTransform(
            in: lhsEffective,
            rawSource: lhsNormalized,
            authoritativeSource: lhs.authoritativeCopySource
        )
        let rhsTransform = rhs.streaming && hasStreamingOpenLineTransform(
            in: rhsEffective,
            rawSource: rhsNormalized,
            authoritativeSource: rhs.authoritativeCopySource
        )
        return lhsEffective == rhsEffective && lhsTransform == rhsTransform
    }

    var body: some View {
        EquatableView(content: prepareDrawing())
    }

    static func authoritativeCodeLiteral(
        for block: ChatMarkdownDocument.Block,
        in authoritativeSource: String,
        allowsAttachmentLinks: Bool = false
    ) -> String? {
        let authDoc = ChatMarkdownDocument(
            source: authoritativeSource,
            streaming: false,
            allowsAttachmentLinks: allowsAttachmentLinks
        )
        return findCodeLiteral(matchingBlockID: block.id, in: authDoc.blocks)
    }

    private static func findCodeLiteral(
        matchingBlockID targetID: Int,
        in blocks: [ChatMarkdownDocument.Block]
    ) -> String? {
        for candidate in blocks {
            if candidate.id == targetID, case .codeBlock = candidate.kind {
                return String(candidate.text.characters).trimmingOneTrailingNewline
            }
            if !candidate.children.isEmpty,
               let found = findCodeLiteral(matchingBlockID: targetID, in: candidate.children) {
                return found
            }
        }
        return nil
    }

    private func prepareDrawing() -> MarkdownDrawing {
        let rawDisplay = normalizeChatMarkdown(source)
        let displaySource = effectiveChatMarkdownSource(
            source,
            streaming: streaming,
            normalized: rawDisplay,
            authoritativeSource: authoritativeCopySource
        )
        let hasOpenLineTransform = streaming && hasStreamingOpenLineTransform(
            in: displaySource,
            rawSource: rawDisplay,
            authoritativeSource: authoritativeCopySource
        )
        authoritativeBox.source = authoritativeCopySource
        authoritativeBox.allowsAttachmentLinks = allowsAttachmentLinks
        if !streaming {
            ChatMarkdownDocument.promoteCachedIfPresent(
                effectiveSource: displaySource,
                rawDisplaySource: rawDisplay,
                allowsAttachmentLinks: allowsAttachmentLinks
            )
        }
        return MarkdownDrawing(
            displaySource: displaySource,
            rawDisplaySource: rawDisplay,
            streaming: streaming,
            hasOpenLineTransform: hasOpenLineTransform,
            allowsAttachmentLinks: allowsAttachmentLinks,
            expandedSpacing: expandedSpacing,
            authoritativeCopySource: authoritativeCopySource,
            authoritativeBox: authoritativeBox,
            inspect: inspect,
            beginSelectionInspect: beginSelectionInspect ?? inspect,
            endSelectionInspect: endSelectionInspect
        )
    }

    private struct MarkdownDrawing: View, Equatable {
        let displaySource: String
        let rawDisplaySource: String
        let streaming: Bool
        let hasOpenLineTransform: Bool
        let allowsAttachmentLinks: Bool
        let expandedSpacing: Bool
        let authoritativeCopySource: String?
        let authoritativeBox: AuthoritativeCopyBox
        let inspect: () -> Void
        let beginSelectionInspect: () -> Void
        let endSelectionInspect: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.displaySource == rhs.displaySource
                && lhs.hasOpenLineTransform == rhs.hasOpenLineTransform
                && lhs.allowsAttachmentLinks == rhs.allowsAttachmentLinks
                && lhs.expandedSpacing == rhs.expandedSpacing
                && lhs.authoritativeCopySource == rhs.authoritativeCopySource
                && lhs.authoritativeBox === rhs.authoritativeBox
        }

        var body: some View {
            authoritativeBox.source = authoritativeCopySource
            authoritativeBox.allowsAttachmentLinks = allowsAttachmentLinks
            let document = ChatMarkdownDocument.cached(
                effectiveSource: displaySource,
                rawDisplaySource: rawDisplaySource,
                allowsAttachmentLinks: allowsAttachmentLinks,
                streaming: streaming,
                authoritativeSource: authoritativeCopySource
            )
            let box = authoritativeBox
            return VStack(alignment: .leading, spacing: expandedSpacing ? 21 : 9) {
                ForEach(document.sections) { section in
                    EquatableView(content: MarkdownBlocks(
                        blocks: section.blocks,
                        spacing: expandedSpacing ? 13 : 9,
                        inspect: inspect,
                        beginSelectionInspect: beginSelectionInspect,
                        endSelectionInspect: endSelectionInspect,
                        authoritativeBox: box
                    ))
                }
            }
            .chatTextActions(
                enabled: !document.blocks.isEmpty || authoritativeCopySource != nil,
                inspect: inspect,
                beginSelectionInspect: beginSelectionInspect,
                endSelectionInspect: endSelectionInspect
            ) {
                box.resolveSelectionText() ?? document.selectionText
            }
        }
    }
}

private struct ChatOnUserBubbleKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var chatOnUserBubble: Bool {
        get { self[ChatOnUserBubbleKey.self] }
        set { self[ChatOnUserBubbleKey.self] = newValue }
    }
}

extension View {
    func chatTextActions(
        enabled: Bool = true,
        inspect: @escaping () -> Void = {},
        beginSelectionInspect: (() -> Void)? = nil,
        endSelectionInspect: @escaping () -> Void = {},
        text: @escaping () -> String
    ) -> some View {
        modifier(ChatTextActions(
            enabled: enabled,
            inspect: inspect,
            beginSelectionInspect: beginSelectionInspect ?? inspect,
            endSelectionInspect: endSelectionInspect,
            text: text
        ))
    }
}

private struct ChatTextActions: ViewModifier {
    let enabled: Bool
    let inspect: () -> Void
    let beginSelectionInspect: () -> Void
    let endSelectionInspect: () -> Void
    let text: () -> String
    @Environment(\.openChatReadingPage) private var openPage

    func body(content: Content) -> some View {
        // SwiftUI's inline selection adds a native overlay that can invalidate transcript layout.
        content.contextMenu {
            if enabled {
                Button(tr("copy")) {
                    copyChatText(text())
                }
                Button(tr("chat_select_text")) {
                    inspect()
                    let value = text()
                    let onBegin = beginSelectionInspect
                    let onEnd = endSelectionInspect
                    openPage(ChatReadingPage(title: tr("chat_select_text")) {
                        ChatTextSelectionView(text: value)
                            .onAppear(perform: onBegin)
                            .onDisappear(perform: onEnd)
                    })
                }
            }
        }
    }
}

struct ChatTextSelectionView: View {
    let text: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(spacing: 10) {
            HStack(spacing: 0) {
                Spacer()
                Button {
                    copyChatText(text)
                } label: {
                    Label(chatExtra("copy_all_text"), systemImage: "doc.on.doc")
                }
                .buttonStyle(KiteSecondaryButtonStyle())
            }
            ChatSelectableText(text: text)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(KitePalette.toolSurface, in: shape)
                .clipShape(shape)
                .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        }.padding(16)
    }
}

private struct ChatSelectableText: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = true
        scroll.backgroundColor = KitePalette.toolSurfaceNS
        scroll.autohidesScrollers = true
        scroll.scrollerKnobStyle = .light
        if let textView = scroll.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.isRichText = false
            textView.drawsBackground = true
            textView.backgroundColor = KitePalette.toolSurfaceNS
            textView.textColor = KitePalette.textNS
            textView.selectedTextAttributes = [.backgroundColor: KitePalette.selectedNS]
            textView.font = .systemFont(ofSize: NSFont.systemFontSize)
            textView.textContainerInset = NSSize(width: 12, height: 10)
            textView.setAccessibilityLabel(tr("chat_select_text"))
        }
        return scroll
    }

    func updateNSView(_ view: NSScrollView, context: Context) {
        if let textView = view.documentView as? NSTextView, textView.string != text {
            textView.string = text
        }
    }
}

/// A styled label lets the surrounding control retain its own click and keyboard action.
struct ChatMarkdownLabel: View {
    let source: String

    var body: some View {
        Text(ChatMarkdownDocument.label(source))
    }
}

struct ChatMarkdownDocument {
    struct Block: Identifiable, Equatable {
        let id: Int
        let kind: PresentationIntent.Kind
        var text = AttributedString()
        var children: [Block] = []
        var taskChecked: Bool?
        var tableColumnWidths: [CGFloat] = []
        var tableNeedsViewer = false

        mutating func append(
            _ chunk: AttributedString, to path: ArraySlice<PresentationIntent.IntentType>, taskChecked: Bool?
        ) {
            guard let next = path.first else {
                text += chunk
                if let taskChecked { self.taskChecked = taskChecked }
                return
            }
            if children.last?.id != next.identity {
                children.append(Block(id: next.identity, kind: next.kind))
            }
            children[children.count - 1].append(chunk, to: path.dropFirst(), taskChecked: taskChecked)
        }

        mutating func precomputeTableWidths() {
            if case .table(let columns) = kind {
                let table = ChatMarkdownTableData(columns: columns, rows: children)
                tableNeedsViewer = table.needsViewer
                if !tableNeedsViewer {
                    tableColumnWidths = ChatMarkdownTableMetrics.measureColumnWidths(count: columns.count, rows: children)
                }
            }
            for index in children.indices {
                children[index].precomputeTableWidths()
            }
        }
    }

    struct Section: Identifiable, Equatable {
        let id: Int
        let blocks: ArraySlice<Block>
    }

    let blocks: [Block]
    let sections: [Section]

    var selectionText: String {
        blocks.map(\.selectionText).joined(separator: "\n\n")
    }

    init(
        source: String,
        streaming: Bool = false,
        allowsAttachmentLinks: Bool = false,
        authoritativeSource: String? = nil
    ) {
        let rawDisplay = normalizeChatMarkdown(source)
        let effective = effectiveChatMarkdownSource(
            source,
            streaming: streaming,
            normalized: rawDisplay,
            authoritativeSource: authoritativeSource
        )
        self.init(
            effectiveSource: effective,
            rawDisplaySource: rawDisplay,
            allowsAttachmentLinks: allowsAttachmentLinks,
            streaming: streaming,
            authoritativeSource: authoritativeSource
        )
    }

    init(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool = false,
        streaming: Bool = false,
        authoritativeSource: String? = nil
    ) {
        let built = Self.buildIncrementalBlocks(
            effectiveSource: effectiveSource,
            rawDisplaySource: rawDisplaySource,
            allowsAttachmentLinks: allowsAttachmentLinks,
            streaming: streaming,
            authoritativeSource: authoritativeSource
        )
        blocks = built
        sections = Self.buildSections(from: built)
    }

    static func parseSliceBlocks(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool,
        baseTopIndex: Int,
        deferUnstableOpenLine: Bool = false,
        authoritativeSource: String? = nil
    ) -> [Block] {
        let transform = deferUnstableOpenLine
            ? streamingOpenLineTransform(
                in: effectiveSource,
                rawSource: rawDisplaySource,
                authoritativeSource: authoritativeSource
            )
            : nil
        let applied = applyStreamingOpenLineTransform(transform, to: effectiveSource)
        let sentinel = applied.sentinel
        let stripTrailingBacktickCount = applied.stripTrailingBacktickCount
        let sourceToParse = applied.sourceToParse
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, appliesSourcePositionAttributes: true
        )
        let parsed = (try? AttributedString(markdown: sourceToParse, options: options)) ?? AttributedString(rawDisplaySource)
        let sourceLines = rawDisplaySource.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        var root = Block(id: 0, kind: .paragraph)
        var lastLeaf: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            var chunk = Self.styled(AttributedString(parsed[run.range]), allowsAttachmentLinks: allowsAttachmentLinks)
            guard let leaf = components.first else {
                if let last = root.children.last, last.id < 0 {
                    root.children[root.children.count - 1].text += chunk
                } else {
                    root.children.append(Block(id: -(root.children.count + 1), kind: .paragraph, text: chunk))
                }
                continue
            }
            var taskChecked: Bool?
            if lastLeaf != leaf.identity, leaf.kind == .paragraph,
               components.count >= 2, case .listItem = components[1].kind,
               let position = run.markdownSourcePosition,
               run.inlinePresentationIntent == nil, run.link == nil,
               let check = Self.taskMarker(chunk, sourceLines: sourceLines, position: position) {
                chunk.removeSubrange(chunk.startIndex..<chunk.characters.index(chunk.startIndex, offsetBy: 4))
                taskChecked = check
            }
            root.append(chunk, to: Array(components.reversed())[...], taskChecked: taskChecked)
            lastLeaf = leaf.identity
        }
        if let sentinel {
            _ = Self.stripTrailingCodeSentinel(sentinel, from: &root.children)
        }
        if stripTrailingBacktickCount > 0 {
            _ = Self.stripTrailingCharacters("`", count: stripTrailingBacktickCount, from: &root.children)
        }
        root.precomputeTableWidths()
        return root.children.enumerated().map { offset, block in
            block.reindexed(topIndex: baseTopIndex + offset)
        }
    }

    /// Removes the single temporary sentinel appended to keep an unterminated streaming closing-fence
    /// candidate (` ``` ` without `\n`) open as literal code so ordinary code like ```` ```x ````
    /// advances strictly 1 rendered character per frame without a 4-char burst (§5.7).
    private static func stripTrailingCodeSentinel(_ sentinel: Character, from blocks: inout [Block]) -> Bool {
        guard !blocks.isEmpty else { return false }
        let lastIdx = blocks.count - 1
        if case .codeBlock = blocks[lastIdx].kind {
            var text = blocks[lastIdx].text
            let chars = text.characters
            guard !chars.isEmpty else { return false }
            let lastCharIdx = chars.index(before: chars.endIndex)
            if chars[lastCharIdx] == "\n", lastCharIdx > chars.startIndex {
                let prevIdx = chars.index(before: lastCharIdx)
                if chars[prevIdx] == sentinel {
                    text.removeSubrange(prevIdx..<lastCharIdx)
                    blocks[lastIdx].text = text
                    return true
                }
            } else if chars[lastCharIdx] == sentinel {
                text.removeSubrange(lastCharIdx..<chars.endIndex)
                blocks[lastIdx].text = text
                return true
            }
            return false
        }
        return stripTrailingCodeSentinel(sentinel, from: &blocks[lastIdx].children)
    }

    /// Removes `count` temporary trailing characters (used to break an unconfirmed trailing inline
    /// code-span closing backtick run at EOF without matching any earlier backtick run) from the
    /// last leaf block in `blocks`.
    private static func stripTrailingCharacters(_ target: Character, count: Int, from blocks: inout [Block]) -> Bool {
        guard count > 0, !blocks.isEmpty else { return false }
        let lastIdx = blocks.count - 1
        if !blocks[lastIdx].children.isEmpty {
            return stripTrailingCharacters(target, count: count, from: &blocks[lastIdx].children)
        }
        var text = blocks[lastIdx].text
        let chars = text.characters
        var cursor = chars.endIndex
        var matched = 0
        while matched < count && cursor > chars.startIndex {
            let prev = chars.index(before: cursor)
            guard chars[prev] == target else { return false }
            cursor = prev
            matched += 1
        }
        guard matched == count else { return false }
        text.removeSubrange(cursor..<chars.endIndex)
        blocks[lastIdx].text = text
        return true
    }

    private static func buildSections(from blocks: [Block]) -> [Section] {
        guard let first = blocks.indices.first else { return [] }
        var start = first
        var result: [Section] = []
        for index in blocks.indices.dropFirst() {
            if case .header = blocks[index].kind {
                result.append(Section(id: blocks[start].id, blocks: blocks[start..<index]))
                start = index
            }
        }
        result.append(Section(id: blocks[start].id, blocks: blocks[start...]))
        return result
    }

    static func label(_ source: String) -> AttributedString {
        let display = normalizeChatMarkdown(source)
        let parsed = (try? AttributedString(
            markdown: display, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        )) ?? AttributedString(display)
        return parsed.runs.reduce(into: AttributedString()) { result, run in
            result += styled(AttributedString(parsed[run.range]), allowsAttachmentLinks: false, interactive: false)
        }
    }

    private static func taskMarker(
        _ chunk: AttributedString, sourceLines: [Substring], position: AttributedString.MarkdownSourcePosition
    ) -> Bool? {
        let prefix = String(chunk.characters.prefix(4))
        guard ["[ ] ", "[x] ", "[X] "].contains(prefix),
              sourceLines.indices.contains(position.startLine - 1), position.startColumn > 0,
              sourceLines[position.startLine - 1].utf8.dropFirst(position.startColumn - 1).starts(with: prefix.utf8)
        else { return nil }
        return prefix != "[ ] "
    }

    private static func styled(
        _ content: AttributedString, allowsAttachmentLinks: Bool, interactive: Bool = true
    ) -> AttributedString {
        var result = content
        result.presentationIntent = nil
        result.markdownSourcePosition = nil
        result.imageURL = nil
        if result.inlinePresentationIntent?.contains(.code) == true {
            result.font = .system(.callout, design: .monospaced)
            result.foregroundColor = KitePalette.code
            result.backgroundColor = KitePalette.codeSurface
        }
        if let link = result.link {
            let allowed = allowsAttachmentLinks && link.scheme == "kite-attachment" || isExternalChatLink(link)
            if !interactive || !allowed { result.link = nil }
            if allowed {
                result.foregroundColor = KitePalette.link
                result.underlineStyle = .single
            }
        }
        return result
    }
}

private extension ChatMarkdownDocument.Block {
    var selectionText: String {
        switch kind {
        case .codeBlock:
            return String(text.characters).trimmingOneTrailingNewline
        case .orderedList, .unorderedList:
            let ordered = kind == .orderedList
            return children.map { item in
                guard case .listItem(let ordinal) = item.kind else { return item.selectionText }
                let marker: String
                if let checked = item.children.first?.taskChecked {
                    marker = checked ? "[x]" : "[ ]"
                } else {
                    marker = ordered ? "\(ordinal)." : "•"
                }
                return marker + " " + item.selectionText.replacingOccurrences(of: "\n", with: "\n  ")
            }.joined(separator: "\n")
        case .blockQuote, .listItem:
            return children.map(\.selectionText).joined(separator: "\n\n")
        case .table(let columns):
            return ChatMarkdownTableData(columns: columns, rows: children).copyText
        case .thematicBreak:
            return "---"
        default:
            return String(text.characters)
        }
    }
}

private func isExternalChatLink(_ url: URL) -> Bool {
    switch url.scheme?.lowercased() {
    case "http", "https":
        return url.host?.isEmpty == false
    case "mailto":
        return url.absoluteString.count > "mailto:".count
    default:
        return false
    }
}

private struct MarkdownBlocks: View, Equatable {
    let blocks: ArraySlice<ChatMarkdownDocument.Block>
    var spacing: CGFloat = 9
    let inspect: () -> Void
    var beginSelectionInspect: () -> Void = {}
    var endSelectionInspect: () -> Void = {}
    var authoritativeBox: ChatMarkdown.AuthoritativeCopyBox? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.spacing == rhs.spacing
            && lhs.blocks == rhs.blocks
            && lhs.authoritativeBox === rhs.authoritativeBox
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(blocks) { block in
                EquatableView(content: MarkdownBlock(
                    block: block,
                    inspect: inspect,
                    beginSelectionInspect: beginSelectionInspect,
                    endSelectionInspect: endSelectionInspect,
                    authoritativeBox: authoritativeBox
                ))
            }
        }
    }
}

private struct MarkdownBlock: View, Equatable {
    let block: ChatMarkdownDocument.Block
    let inspect: () -> Void
    var beginSelectionInspect: () -> Void = {}
    var endSelectionInspect: () -> Void = {}
    var authoritativeBox: ChatMarkdown.AuthoritativeCopyBox? = nil
    @Environment(\.chatOnUserBubble) private var onUserBubble

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.block == rhs.block && lhs.authoritativeBox === rhs.authoritativeBox
    }

    var body: some View {
        switch block.kind {
        case .header(let level):
            MarkdownText(text: block.text)
                .font(.system(size: headingSize(level), weight: .semibold))
                .accessibilityAddTraits(.isHeader)
        case .orderedList:
            list(ordered: true)
        case .unorderedList:
            list(ordered: false)
        case .blockQuote:
            MarkdownBlocks(
                blocks: block.children[...],
                inspect: inspect,
                beginSelectionInspect: beginSelectionInspect,
                endSelectionInspect: endSelectionInspect,
                authoritativeBox: authoritativeBox
            )
                .foregroundStyle(onUserBubble ? KitePalette.onUserBubble : KitePalette.muted)
                .padding(.leading, 11)
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(onUserBubble ? KitePalette.link : KitePalette.outline)
                        .frame(width: 3)
                }
        case .codeBlock(let language):
            code(language: language)
        case .table(let columns):
            if block.tableNeedsViewer {
                ExpandableChatMarkdownTable(table: ChatMarkdownTableData(columns: columns, rows: block.children), inspect: inspect)
            } else {
                MarkdownTable(columns: columns, rows: block.children, precomputedWidths: block.tableColumnWidths)
            }
        case .thematicBreak:
            Rectangle()
                .fill(onUserBubble ? KitePalette.focus : KitePalette.line)
                .frame(height: 1)
        default:
            MarkdownText(text: block.text)
        }
    }

    private func list(ordered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            ForEach(block.children) { item in
                if case .listItem(let ordinal) = item.kind {
                    HStack(alignment: .top, spacing: 7) {
                        if let checked = item.children.first?.taskChecked {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .foregroundStyle(checked ? KitePalette.success : (onUserBubble ? KitePalette.onUserBubble : KitePalette.muted))
                                .accessibilityLabel(tr(checked ? "markdown_task_checked" : "markdown_task_unchecked"))
                        } else {
                            Text(ordered ? "\(ordinal)." : "•")
                                .foregroundStyle(onUserBubble ? KitePalette.onUserBubble : KitePalette.muted)
                                .fixedSize().accessibilityHidden(true)
                        }
                        MarkdownBlocks(
                            blocks: item.children[...],
                            inspect: inspect,
                            beginSelectionInspect: beginSelectionInspect,
                            endSelectionInspect: endSelectionInspect,
                            authoritativeBox: authoritativeBox
                        )
                            .accessibilityElement(children: .contain)
                    }
                }
            }
        }
        .padding(.leading, 3)
    }

    private func code(language: String?) -> some View {
        let literal = String(block.text.characters).trimmingOneTrailingNewline
        let box = authoritativeBox
        let currentBlock = block
        let copyText: () -> String = {
            box?.resolveCodeLiteral(for: currentBlock) ?? literal
        }
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                if let language, !language.isEmpty {
                    Text(verbatim: language)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Button {
                    copyChatText(copyText())
                } label: {
                    Image(systemName: "doc.on.doc").font(.caption)
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 22, cornerRadius: 6))
                .disabled(literal.isEmpty && box?.source == nil)
                .help(chatExtra("copy_code")).accessibilityLabel(chatExtra("copy_code"))
            }
            .padding(.leading, 10).padding(.trailing, 4).padding(.top, 3)
            ScrollView(.horizontal) {
                Text(verbatim: literal)
                    .font(.callout.monospaced())
                    .foregroundStyle(KitePalette.text)
                    .fixedSize()
                    .lineSpacing(3).padding(.horizontal, 10).padding(.bottom, 10)
            }
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        }
        .background(KitePalette.toolSurface, in: shape)
        .clipShape(shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
        .chatTextActions(
            inspect: inspect,
            beginSelectionInspect: beginSelectionInspect,
            endSelectionInspect: endSelectionInspect,
            text: copyText
        )
    }

    private func headingSize(_ level: Int) -> CGFloat {
        switch level {
        case 1: 21
        case 2: 18
        case 3: 16
        case 4: 15
        default: 14
        }
    }
}

private struct MarkdownText: View {
    let text: AttributedString
    var alignment: TextAlignment = .leading

    var body: some View {
        Text(text).multilineTextAlignment(alignment)
            .lineSpacing(4).fixedSize(horizontal: false, vertical: true)
    }
}

private struct MarkdownTable: View {
    let columns: [PresentationIntent.TableColumn]
    let rows: [ChatMarkdownDocument.Block]
    private let columnWidths: [CGFloat]

    init(
        columns: [PresentationIntent.TableColumn],
        rows: [ChatMarkdownDocument.Block],
        precomputedWidths: [CGFloat] = []
    ) {
        self.columns = columns
        self.rows = rows
        columnWidths = precomputedWidths.count == columns.count
            ? precomputedWidths
            : ChatMarkdownTableMetrics.measureColumnWidths(count: columns.count, rows: rows)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 1, verticalSpacing: 1) {
                ForEach(rows) { row in
                    let header = row.kind == .tableHeaderRow
                    let cells: [Int: AttributedString] = Dictionary(uniqueKeysWithValues: row.children.compactMap { cell in
                        guard case .tableCell(let index) = cell.kind else { return nil }
                        return (index, cell.text)
                    })
                    GridRow {
                        ForEach(columns.indices, id: \.self) { index in
                            let alignment = alignment(for: columns[index].alignment)
                            MarkdownText(text: cells[index] ?? AttributedString(" "), alignment: alignment.text)
                                .font(.callout.weight(header ? .semibold : .regular))
                                .foregroundStyle(KitePalette.text)
                                .padding(.vertical, 5).padding(.horizontal, 7)
                                .frame(width: columnWidths[index], alignment: alignment.frame)
                                .frame(maxHeight: .infinity, alignment: alignment.frame)
                                .background(header ? KitePalette.surface : KitePalette.toolSurface)
                                .accessibilityAddTraits(header ? .isHeader : [])
                        }
                    }
                }
            }
            // Let the grid fit its rows while each cell fills its row.
            .fixedSize(horizontal: false, vertical: true)
            .padding(1)
            .background(KitePalette.line)
        }
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .clipShape(shape)
        .overlay { shape.strokeBorder(KitePalette.line, lineWidth: 1).allowsHitTesting(false) }
    }

    private func alignment(for alignment: PresentationIntent.TableColumn.Alignment) -> (
        text: TextAlignment, frame: Alignment
    ) {
        switch alignment {
        case .left: (.leading, .topLeading)
        case .center: (.center, .top)
        case .right: (.trailing, .topTrailing)
        @unknown default: (.leading, .topLeading)
        }
    }
}

extension String {
    fileprivate var trimmingOneTrailingNewline: String {
        last?.isNewline == true ? String(dropLast()) : self
    }
}

/// Describes how an unterminated trailing Markdown line during active streaming (`streaming == true`)
/// must be stabilized so provisional block-level AND inline closing-delimiter syntax (`---`, `***`,
/// `___`, setext `===`/`---`, empty `#` heading, trailing ATX `###`, empty list marker `-`/`1.`,
/// unconfirmed fence opener/closer, GFM table delimiter, unconfirmed link reference definition,
/// unconfirmed inline code-span closing backticks `` `abc` ``, strikethrough `~abc~`/`~~abc~~`,
/// intraword underscore `_abc_`/`__abc__`, and intraword Rule-9 `*`) renders monotonically without
/// temporarily hiding characters and bursting multiple characters when the next character arrives (§5.7).
enum StreamingOpenLineTransform: Equatable {
    case appendCodeSentinel(Character)
    case insertTrailingBackticks(count: Int, beforeSuffixLength: Int, leadingEscapeIndices: [String.Index] = [])
    case escapeIndices([String.Index], preserveTrailingChars: Int = 0, neutralizeStrippedURLTail: Bool = true)
}

/// Applies `StreamingOpenLineTransform` to `effectiveSource` (shared by `ChatMarkdownDocument.parseSliceBlocks`
/// and `renderedNonWhitespaceCountAfterOpenLineTransform` so actual rendering and Frame N+1 lookahead
/// verification are 100% identical with zero prediction drift).
private func applyStreamingOpenLineTransform(
    _ transform: StreamingOpenLineTransform?,
    to effectiveSource: String
) -> (sourceToParse: String, sentinel: Character?, stripTrailingBacktickCount: Int) {
    switch transform {
    case .appendCodeSentinel(let marker):
        return (effectiveSource + String(marker), marker, 0)
    case .insertTrailingBackticks(let count, let beforeSuffixLength, let leadingEscapeIndices):
        let insertAt = effectiveSource.utf8.index(effectiveSource.utf8.endIndex, offsetBy: -beforeSuffixLength)
        let withExtraTicks = String(effectiveSource[..<insertAt])
            + String(repeating: "`", count: count)
            + String(effectiveSource[insertAt...])
        let sourceToParse: String
        if leadingEscapeIndices.isEmpty {
            sourceToParse = withExtraTicks
        } else {
            // Every index in `leadingEscapeIndices` lies strictly before `insertAt`, so UTF-8 byte
            // offsets map 1-to-1 into `withExtraTicks` while the inserted trailing backticks break
            // the EOF-closing code span before `planAutolinkProtectedInsertions` inspects bare URLs.
            let mappedIndices: [String.Index] = leadingEscapeIndices.compactMap { idx in
                guard idx < insertAt else { return nil }
                let offset = effectiveSource.utf8.distance(from: effectiveSource.utf8.startIndex, to: idx)
                return withExtraTicks.utf8.index(withExtraTicks.utf8.startIndex, offsetBy: offset)
            }
            sourceToParse = applyStreamingOpenLineEscapes(
                withExtraTicks,
                at: mappedIndices,
                preserveTrailingChars: beforeSuffixLength,
                neutralizeStrippedURLTail: false
            )
        }
        return (sourceToParse, nil, count)
    case .escapeIndices(let indices, let preserveTrailingChars, let neutralizeStrippedURLTail):
        let sourceToParse = applyStreamingOpenLineEscapes(
            effectiveSource,
            at: indices,
            preserveTrailingChars: preserveTrailingChars,
            neutralizeStrippedURLTail: neutralizeStrippedURLTail
        )
        return (sourceToParse, nil, 0)
    case nil:
        return (effectiveSource, nil, 0)
    }
}

/// Evaluates the exact rendered non-whitespace character count of `effectiveSource` after applying
/// `transform` through the exact same `applyStreamingOpenLineTransform` path used for live rendering.
private func renderedNonWhitespaceCountAfterOpenLineTransform(
    effectiveSource: String,
    transform: StreamingOpenLineTransform?
) -> Int? {
    let applied = applyStreamingOpenLineTransform(transform, to: effectiveSource)
    let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .full)
    guard let parsed = try? AttributedString(markdown: applied.sourceToParse, options: options) else {
        return nil
    }
    var count = 0
    for ch in parsed.characters where !ch.isWhitespace && !ch.isNewline {
        count += 1
    }
    if applied.sentinel != nil {
        count = max(0, count - 1)
    }
    return max(0, count - applied.stripTrailingBacktickCount)
}

/// Evaluates the exact rendered non-whitespace character count of `rawPrefix` under our OWN full
/// streaming pipeline (`effectiveChatMarkdownSource` + `streamingOpenLineTransform(..., allowNextStepLookahead: false)`
/// + `renderedNonWhitespaceCountAfterOpenLineTransform`) so recursion depth is strictly 1 (O(1))
/// and Frame N lookahead can never drift from Frame N+1's actual rendered output!
private func actualNextFrameRenderedNonWhitespaceCount(
    rawPrefix: String,
    authoritativeSource: String?
) -> Int? {
    let normalized = normalizeChatMarkdown(rawPrefix)
    let effective = effectiveChatMarkdownSource(
        rawPrefix,
        streaming: true,
        normalized: normalized,
        authoritativeSource: authoritativeSource
    )
    let transform = streamingOpenLineTransform(
        in: effective,
        rawSource: normalized,
        authoritativeSource: authoritativeSource,
        allowNextStepLookahead: false
    )
    return renderedNonWhitespaceCountAfterOpenLineTransform(
        effectiveSource: effective,
        transform: transform
    )
}

func hasStreamingOpenLineTransform(
    in source: String,
    rawSource: String? = nil,
    authoritativeSource: String? = nil
) -> Bool {
    streamingOpenLineTransform(
        in: source,
        rawSource: rawSource,
        authoritativeSource: authoritativeSource
    ) != nil
}

private struct AutolinkProtectedInsertion {
    let offset: Int
    /// Ordering at identical character offset: `0` closes `>` before `2` inserts `\`; `1` opens `<`.
    let order: Int
    let text: String
}

private func mayContainGFMAutolink(_ source: String) -> Bool {
    let utf8 = source.utf8
    var i = utf8.startIndex
    var offset = 0
    while i < utf8.endIndex {
        let b = utf8[i]
        if b == 0x3A { // ':' -> check "://"
            let n1 = utf8.index(after: i)
            if n1 < utf8.endIndex && utf8[n1] == 0x2F {
                let n2 = utf8.index(after: n1)
                if n2 < utf8.endIndex && utf8[n2] == 0x2F {
                    return true
                }
            }
        } else if b == 0x2E, offset >= 3 { // '.' -> check case-insensitive "www."
            let p1 = utf8.index(before: i)
            let p2 = utf8.index(before: p1)
            let p3 = utf8.index(before: p2)
            if (utf8[p1] | 0x20) == 0x77 && (utf8[p2] | 0x20) == 0x77 && (utf8[p3] | 0x20) == 0x77 {
                return true
            }
        }
        i = utf8.index(after: i)
        offset += 1
    }
    return false
}

private func isGFMStrippableTrailingPunctByte(_ b: UInt8) -> Bool {
    switch b {
    case 0x3B, // ';'
         0x3F, // '?'
         0x21, // '!'
         0x2E, // '.'
         0x2C, // ','
         0x3A, // ':'
         0x2A, // '*'
         0x5F, // '_'
         0x7E, // '~'
         0x29, // ')'
         0x27, // '\''
         0x22: // '"'
        return true
    default:
        return false
    }
}

/// Extracts actual bare GFM autolink character runs parsed by Apple Foundation inside `tokenChars`
/// (returning the end offset strictly matching a `.link` run in `tokenChars`).
/// This ensures we ONLY protect spans that Foundation genuinely parses as bare GFM autolinks —
/// never touching non-autolink text like `见www.a.co/a*b*c` or `[https://a.co/a~b~c*`, and always
/// stopping `urlEnd` strictly before any closing `**` delimiter (`**https://a.co***` -> `urlEnd`
/// before `**`) or stripped trailing `&entity;` (`https://a.co/?x=1&amp;` -> `urlEnd` at `&`)!
private func actualParsedGFMLinkEnd(
    in chars: [Character],
    tokenStart: Int,
    tokenEnd: Int,
    candidateStart: Int,
    parsedLinks: [[Character]]
) -> Int? {
    guard !parsedLinks.isEmpty else { return nil }
    // `[` never starts a bare GFM autolink (it opens a Markdown link label like `[https://a.co/...]`).
    if candidateStart > tokenStart && chars[candidateStart - 1] == "[" {
        return nil
    }
    var bestEnd: Int?
    for linkChars in parsedLinks {
        let len = linkChars.count
        guard len >= 4, candidateStart + len <= tokenEnd else { continue }
        var matched = true
        for k in 0..<len {
            if chars[candidateStart + k] != linkChars[k] {
                matched = false
                break
            }
        }
        guard matched else { continue }
        // Exclude inline Markdown links whose label happens to equal a URL (`[https://a.co](dest)`).
        if candidateStart + len + 1 < tokenEnd,
           chars[candidateStart + len] == "]",
           chars[candidateStart + len + 1] == "(" {
            continue
        }
        let end = candidateStart + len
        if bestEnd == nil || end > bestEnd! {
            bestEnd = end
        }
    }
    return bestEnd
}

/// Extracts the exact exclusive source-character end offset of a CommonMark `<...>` angle-bracket
/// autolink starting at `candidateStart` (immediately after `<`) inside `chars[tokenStart..<tokenEnd]`
/// using Apple Foundation's `markdownSourcePosition` (1-based UTF-8 columns).
/// Because `<...>` autolinks decode HTML entities (`&copy;` -> `©`, `&quot;` -> `"`, `&lt;` -> `<`,
/// `&gt;` -> `>`, `&nbsp;` -> `\u{00A0}`, `&hellip;` -> `…`, `&#...;`) in their displayed characters,
/// matching via `markdownSourcePosition` avoids char-by-char display comparison completely!
private func actualParsedAngleAutolinkSourceEnd(
    in chars: [Character],
    tokenStart: Int,
    tokenEnd: Int,
    candidateStart: Int,
    parsed: AttributedString
) -> Int? {
    guard candidateStart > tokenStart,
          candidateStart < tokenEnd,
          chars[candidateStart - 1] == "<" else {
        return nil
    }
    var candidateStartCol = 1
    for idx in tokenStart..<candidateStart {
        candidateStartCol += chars[idx].utf8.count
    }

    var bestEnd: Int?
    for run in parsed.runs {
        guard run.link != nil,
              let sp = run.markdownSourcePosition,
              sp.startLine == 1,
              sp.endLine == 1,
              sp.startColumn == candidateStartCol,
              sp.endColumn >= candidateStartCol else {
            continue
        }
        var scanCol = candidateStartCol
        var scanIdx = candidateStart
        while scanIdx < tokenEnd {
            let charEndCol = scanCol + chars[scanIdx].utf8.count - 1
            if charEndCol == sp.endColumn {
                let endIdx = scanIdx + 1
                if endIdx < tokenEnd && chars[endIdx] == ">" {
                    if bestEnd == nil || endIdx > bestEnd! {
                        bestEnd = endIdx
                    }
                }
                break
            }
            if charEndCol > sp.endColumn { break }
            scanCol = charEndCol + 1
            scanIdx += 1
        }
    }
    return bestEnd
}

/// Returns `true` iff `offset` (in `chars[tokenStart..<tokenEnd]`) lies strictly inside ANY
/// Apple Foundation-parsed CommonMark `<...>` angle-bracket autolink in `parsed` (checked via
/// exact 1-based UTF-8 `markdownSourcePosition`, independent of HTML entity decoding).
private func isOffsetInsideParsedAngleAutolink(
    _ offset: Int,
    in chars: [Character],
    tokenStart: Int,
    tokenEnd: Int,
    parsed: AttributedString
) -> Bool {
    guard offset > tokenStart, offset < tokenEnd else { return false }
    var targetStartCol = 1
    for idx in tokenStart..<offset {
        targetStartCol += chars[idx].utf8.count
    }
    var colByCharStart: [Int: Int] = [:]
    var colByCharEnd: [Int: Int] = [:]
    var col = 1
    for idx in tokenStart..<tokenEnd {
        let len = chars[idx].utf8.count
        colByCharStart[col] = idx
        colByCharEnd[col + len - 1] = idx
        col += len
    }
    for run in parsed.runs {
        guard run.link != nil,
              let sp = run.markdownSourcePosition,
              sp.startLine == 1,
              sp.endLine == 1,
              sp.startColumn <= targetStartCol,
              targetStartCol <= sp.endColumn,
              let sIdx = colByCharStart[sp.startColumn],
              let eCharIdx = colByCharEnd[sp.endColumn],
              sIdx > tokenStart,
              chars[sIdx - 1] == "<",
              eCharIdx + 1 < tokenEnd,
              chars[eCharIdx + 1] == ">" else {
            continue
        }
        return true
    }
    return false
}

/// Exact Apple Foundation oracle answering whether a bare GFM autolink starting at `bareLinkStart`
/// inside `tokenChars` (whose Foundation `.link` currently ends at `currentLinkEnd` at prefix length
/// `prefixEnd`) extends strictly past `currentLinkEnd` at ANY future prefix `p` in
/// `(prefixEnd + 1)...tokenChars.count` — including promotion from a bare GFM autolink to a
/// CommonMark `<...>` angle-bracket autolink with decoded HTML entities (`**<https://a.co/x**&copy;>`).
///
/// Queries Apple Foundation (`AttributedString(markdown: ..., options: .inlineOnlyPreservingWhitespace,
/// appliesSourcePositionAttributes: true)`) directly instead of hand-emulating GFM §6.9 `(`, `)`,
/// `<`, `>`, entity, or punctuation rules:
/// - Paired / nested `)` (`**https://a.co/(x**.)`, `**https://a.co/((a**.)`) -> `true`
/// - Already-balanced `(x)` + excess `)` (`**https://a.co/(x)**.)`) -> `false`
/// - Angle-bracket autolink closure with decoded entities (`**<https://a.co/x**&copy;>`) -> `true`
/// - Hard `<` stop (`**https://a.co/(x**<)`) -> `false`
/// - Intermediate entity prefix (`**https://a.co/?x=1**x**.&amp;**` at `...**.&`) -> `true`
/// Deduplicates characters that failed to extend so even long pure-punctuation tails run in O(1) parses.
private func bareLinkExtendsInAuthoritativeToken(
    tokenChars: [Character],
    bareLinkStart: Int,
    currentLinkEnd: Int,
    from prefixEnd: Int
) -> Bool {
    guard bareLinkStart < currentLinkEnd,
          currentLinkEnd <= prefixEnd,
          prefixEnd < tokenChars.count else {
        return false
    }
    let inlineOptions = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        appliesSourcePositionAttributes: true
    )
    func extendsAtPrefix(_ p: Int) -> Bool {
        let prefixText = String(tokenChars[..<p])
        guard let parsed = try? AttributedString(markdown: prefixText, options: inlineOptions) else {
            return false
        }
        if let angleEnd = actualParsedAngleAutolinkSourceEnd(
            in: tokenChars,
            tokenStart: 0,
            tokenEnd: p,
            candidateStart: bareLinkStart,
            parsed: parsed
        ), angleEnd > currentLinkEnd {
            return true
        }
        let parsedLinks: [[Character]] = parsed.runs.compactMap { run in
            guard run.link != nil else { return nil }
            return Array(parsed[run.range].characters)
        }
        guard !parsedLinks.isEmpty else { return false }
        return actualParsedGFMLinkEnd(
            in: tokenChars,
            tokenStart: 0,
            tokenEnd: p,
            candidateStart: bareLinkStart,
            parsedLinks: parsedLinks
        ).map { $0 > currentLinkEnd } ?? false
    }

    var seenNonExtending: Set<Character> = []
    for k in prefixEnd..<tokenChars.count {
        let ch = tokenChars[k]
        if ch == "<" {
            // Confirm `<` itself doesn't extend, then stop (`<` permanently terminates bare GFM URLs).
            return extendsAtPrefix(k + 1)
        }
        if seenNonExtending.contains(ch) {
            continue
        }
        if extendsAtPrefix(k + 1) {
            return true
        }
        seenNonExtending.insert(ch)
    }
    return false
}

/// Returns every character offset inside a bare GFM autolink's stripped tail `[tailStart..<tailEnd]`
/// whose rendered character count can shrink when parsed outside an autolink:
/// - ALL HTML entities (`&[A-Za-z0-9#]+;` — named, decimal, and hex, consecutive or interleaved)
/// - ALL inline emphasis / strikethrough delimiters (`*`, `~`, `_`), excluding any contiguous `*`
///   prefix `[starKeepStart..<tailEnd]` intentionally left unescaped for an active `keep2` closer.
private func strippedTailNeutralizationOffsets(
    in chars: [Character],
    from tailStart: Int,
    to tailEnd: Int,
    keepTrailingStarRunFrom starKeepStart: Int? = nil
) -> [Int] {
    guard tailStart < tailEnd else { return [] }
    var offsets: [Int] = []
    var k = tailStart
    while k < tailEnd {
        let ch = chars[k]
        if ch == "<" {
            // '<' permanently terminates bare GFM autolinks; nothing at or after '<' is a stripped URL tail.
            break
        }
        if ch == "*" {
            if starKeepStart == nil || k < starKeepStart! {
                offsets.append(k)
            }
        } else if ch == "~" || ch == "_" {
            offsets.append(k)
        } else if ch == "&" {
            // Match `&[A-Za-z0-9#]+;` (named, decimal `&#38;`, hex `&#x26;`) anywhere inside `[k..<tailEnd]`.
            var scan = k + 1
            while scan < tailEnd {
                let c = chars[scan]
                if let ascii = c.asciiValue,
                   (ascii >= 0x30 && ascii <= 0x39)
                    || (ascii >= 0x41 && ascii <= 0x5A)
                    || (ascii >= 0x61 && ascii <= 0x7A)
                    || ascii == 0x23 { // '#'
                    scan += 1
                } else {
                    break
                }
            }
            if scan > k + 1 && scan < tailEnd && chars[scan] == ";" {
                offsets.append(k)
            }
        }
        k += 1
    }
    return offsets
}

/// Returns the length of a bare GFM autolink prefix (`https://`, `http://`, `ftp://`, or `www.`,
/// case-insensitive) starting at `pos` inside `chars[..<limit]`, or `nil` if none matches.
private func bareGFMAutolinkPrefixLength(
    in chars: [Character],
    at pos: Int,
    limit: Int
) -> Int? {
    func asciiLower(_ ch: Character) -> UInt8? {
        guard let ascii = ch.asciiValue else { return nil }
        return (ascii >= 0x41 && ascii <= 0x5A) ? (ascii + 0x20) : ascii
    }
    func matchesLowerASCII(_ bytes: [UInt8]) -> Bool {
        guard pos + bytes.count <= limit else { return false }
        for k in 0..<bytes.count {
            guard asciiLower(chars[pos + k]) == bytes[k] else { return false }
        }
        return true
    }
    if matchesLowerASCII([0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F, 0x2F]) { return 8 } // "https://"
    if matchesLowerASCII([0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F, 0x2F]) { return 7 }       // "http://"
    if matchesLowerASCII([0x66, 0x74, 0x70, 0x3A, 0x2F, 0x2F]) { return 6 }             // "ftp://"
    if matchesLowerASCII([0x77, 0x77, 0x77, 0x2E]) { return 4 }                         // "www."
    return nil
}

/// Computes a per-character boolean mask over `chars` marking every character strictly inside an
/// actual Apple Foundation-parsed bare GFM autolink (`http://`, `https://`, `ftp://`, `www.`).
/// Tokenized by whitespace/newline so identical URLs in different tokens can never false-match.
/// Used by ALL raw delimiter scanners (`analyzeUnclosedTrailingStrong`,
/// `isStrongOpenerConfirmedClosedInSameParagraph`, and `trailingInlineDelimiterTransform`) so
/// literal `*`, `~`, `_`, and `` ` `` characters inside bare URLs are never mistaken for
/// CommonMark emphasis or code-span delimiters.
private func bareGFMLinkCharMask(in chars: [Character]) -> [Bool] {
    var mask = Array(repeating: false, count: chars.count)
    guard !chars.isEmpty else { return mask }
    let inlineOptions = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace,
        appliesSourcePositionAttributes: true
    )
    var i = 0
    while i < chars.count {
        while i < chars.count && (chars[i].isWhitespace || chars[i].isNewline) { i += 1 }
        let tokenStart = i
        while i < chars.count && !chars[i].isWhitespace && !chars[i].isNewline { i += 1 }
        let tokenEnd = i
        guard tokenStart < tokenEnd else { continue }
        let tokenText = String(chars[tokenStart..<tokenEnd])
        let mayHaveAngle = tokenText.contains("<") && tokenText.contains(">")
        guard (mayContainGFMAutolink(tokenText) || mayHaveAngle),
              let parsedToken = try? AttributedString(markdown: tokenText, options: inlineOptions) else {
            continue
        }
        let parsedLinks: [[Character]] = parsedToken.runs.compactMap { run in
            guard run.link != nil else { return nil }
            return Array(parsedToken[run.range].characters)
        }
        guard !parsedLinks.isEmpty else { continue }

        var cursor = tokenStart
        while cursor < tokenEnd {
            let ch = chars[cursor]
            if ch == "`" {
                if let codeEnd = scanCodeSpan(in: chars, from: cursor), codeEnd <= tokenEnd {
                    cursor = codeEnd
                    continue
                }
                while cursor < tokenEnd && chars[cursor] == "`" { cursor += 1 }
                continue
            }
            if ch == "<" {
                var scan = cursor + 1
                var sawColon = false
                var foundClose: Int?
                while scan < tokenEnd {
                    let c = chars[scan]
                    if c == ">" {
                        if sawColon { foundClose = scan }
                        break
                    }
                    if c == "<" || c.isWhitespace || c.isNewline { break }
                    if c == ":" { sawColon = true }
                    scan += 1
                }
                if let closeAngle = foundClose {
                    // Mask verified CommonMark `<scheme:...>` angle-bracket autolinks via exact
                    // `markdownSourcePosition` so delimiters inside `<https://a.co/x**&copy;>` are
                    // never mistaken for CommonMark emphasis/code-span delimiters in raw scanners.
                    if actualParsedAngleAutolinkSourceEnd(
                        in: chars,
                        tokenStart: tokenStart,
                        tokenEnd: tokenEnd,
                        candidateStart: cursor + 1,
                        parsed: parsedToken
                    ) == closeAngle {
                        for k in cursor...closeAngle {
                            mask[k] = true
                        }
                    }
                    cursor = closeAngle + 1
                    continue
                }
                cursor += 1
                continue
            }
            if ch == "]", cursor + 1 < tokenEnd, chars[cursor + 1] == "(" {
                if let linkScan = scanInlineLinkDestination(in: chars, openParenIndex: cursor + 1),
                   linkScan.isComplete,
                   linkScan.end <= tokenEnd {
                    cursor = linkScan.end
                    continue
                }
                cursor += 1
                continue
            }
            if bareGFMAutolinkPrefixLength(in: chars, at: cursor, limit: tokenEnd) != nil,
               let end = actualParsedGFMLinkEnd(
                   in: chars,
                   tokenStart: tokenStart,
                   tokenEnd: tokenEnd,
                   candidateStart: cursor,
                   parsedLinks: parsedLinks
               ) {
                for k in cursor..<end {
                    mask[k] = true
                }
                cursor = end
                continue
            }
            cursor += 1
        }
    }
    return mask
}

/// Finds the last Foundation-parsed bare GFM autolink range `(start, end)` inside `chars[tokenStart..<tokenEnd]`
/// (matching `http://`, `https://`, `ftp://`, or `www.` strictly against `parsedLinks`).
private func lastParsedGFMLinkSpan(
    in chars: [Character],
    tokenStart: Int,
    tokenEnd: Int,
    parsedLinks: [[Character]]
) -> (start: Int, end: Int)? {
    guard !parsedLinks.isEmpty, tokenStart < tokenEnd else { return nil }
    func asciiLower(_ ch: Character) -> UInt8? {
        guard let ascii = ch.asciiValue else { return nil }
        return (ascii >= 0x41 && ascii <= 0x5A) ? (ascii + 0x20) : ascii
    }
    func matchesLowerASCII(_ bytes: [UInt8], at pos: Int) -> Bool {
        guard pos + bytes.count <= tokenEnd else { return false }
        for k in 0..<bytes.count {
            guard asciiLower(chars[pos + k]) == bytes[k] else { return false }
        }
        return true
    }
    let httpsBytes: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F, 0x2F]
    let httpBytes: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F, 0x2F]
    let ftpBytes: [UInt8] = [0x66, 0x74, 0x70, 0x3A, 0x2F, 0x2F]
    let wwwBytes: [UInt8] = [0x77, 0x77, 0x77, 0x2E]

    var lastSpan: (start: Int, end: Int)?
    var cursor = tokenStart
    while cursor < tokenEnd {
        let ch = chars[cursor]
        if ch == "`" {
            if let codeEnd = scanCodeSpan(in: chars, from: cursor), codeEnd <= tokenEnd {
                cursor = codeEnd
                continue
            }
            while cursor < tokenEnd && chars[cursor] == "`" { cursor += 1 }
            continue
        }
        if ch == "<" {
            var scan = cursor + 1
            var sawColon = false
            var foundClose: Int?
            while scan < tokenEnd {
                let c = chars[scan]
                if c == ">" {
                    if sawColon { foundClose = scan }
                    break
                }
                if c == "<" || c.isWhitespace || c.isNewline { break }
                if c == ":" { sawColon = true }
                scan += 1
            }
            if let closeAngle = foundClose {
                cursor = closeAngle + 1
                continue
            }
            cursor += 1
            continue
        }
        if ch == "]", cursor + 1 < tokenEnd, chars[cursor + 1] == "(" {
            if let linkScan = scanInlineLinkDestination(in: chars, openParenIndex: cursor + 1),
               linkScan.isComplete,
               linkScan.end <= tokenEnd {
                cursor = linkScan.end
                continue
            }
            cursor += 1
            continue
        }
        let isBareStart = matchesLowerASCII(httpsBytes, at: cursor)
            || matchesLowerASCII(httpBytes, at: cursor)
            || matchesLowerASCII(ftpBytes, at: cursor)
            || matchesLowerASCII(wwwBytes, at: cursor)
        if isBareStart,
           let end = actualParsedGFMLinkEnd(
               in: chars,
               tokenStart: tokenStart,
               tokenEnd: tokenEnd,
               candidateStart: cursor,
               parsedLinks: parsedLinks
           ) {
            lastSpan = (cursor, end)
            cursor = end
            continue
        }
        cursor += 1
    }
    return lastSpan
}

/// Plans the exact set of insertions (`\` escapes plus bare GFM extended autolink protection) for
/// `escapeOffsets` inside `chars`.
/// - Uses Apple Foundation's ACTUAL parsed `.link` runs within each contiguous token so non-autolink
///   text (`见www.a.co/a*b*c`, `[https://a.co/a~b~c*`) is NEVER altered, and `urlEnd` always stops
///   at the actual parsed link boundary (strictly before closing `**` in `**https://a.co***` /
///   `**www.a.co***`, or right at `&` in `**https://a.co/?x=1&amp;*`).
/// - For bare scheme autolinks (`http://`, `https://`, `ftp://`, case-insensitive) with no `<`/`>`/`&`/
///   whitespace/control chars and not preceded by an unclosed `<`, wraps `[urlStart..<urlEnd]` in
///   CommonMark §6.5 angle brackets (`<https://a.co/a*b*c>\*`, `` <https://a.co/a`b>\* ``,
///   `**<https://a.co>**\*`, `**<https://a.co/?x=1>\&amp;**`).
/// - For `www.` bare autolinks (or scheme URLs preceded by unclosed `<` or containing `<`/`>`/`&`),
///   neutralizes `www\.` / `scheme\://` AND escapes inline Markdown punctuation inside `[urlStart..<urlEnd]`.
/// - If a GFM §6.9 stripped trailing `&entity;` sits right at `urlEnd` strictly before `firstTarget`
///   (e.g. `**https://a.co/?x=1&amp;*`), also escapes `&` at `urlEnd` so `&amp;` never decodes and jumps!
private func planAutolinkProtectedInsertions(
    in chars: [Character],
    escapeOffsets: [Int],
    preserveTrailingChars: Int = 0,
    neutralizeStrippedURLTail: Bool = true
) -> [AutolinkProtectedInsertion] {
    guard !escapeOffsets.isEmpty else { return [] }

    var insertions: [AutolinkProtectedInsertion] = []
    insertions.reserveCapacity(escapeOffsets.count + 4)
    for offset in escapeOffsets {
        insertions.append(AutolinkProtectedInsertion(offset: offset, order: 2, text: "\\"))
    }

    func asciiLower(_ ch: Character) -> UInt8? {
        guard let ascii = ch.asciiValue else { return nil }
        return (ascii >= 0x41 && ascii <= 0x5A) ? (ascii + 0x20) : ascii
    }

    func matchesLowerASCII(_ bytes: [UInt8], at pos: Int, limit: Int) -> Bool {
        guard pos + bytes.count <= limit else { return false }
        for k in 0..<bytes.count {
            guard asciiLower(chars[pos + k]) == bytes[k] else { return false }
        }
        return true
    }

    func isFallbackInlinePunct(_ ch: Character) -> Bool {
        switch ch {
        case "*", "~", "_", "`", "[", "]", "\\", "<", ">", "&", ":":
            return true
        default:
            return false
        }
    }

    func canWrapCommonMarkAutolink(start: Int, end: Int) -> Bool {
        if start > 0 && (chars[start - 1] == "<" || chars[start - 1] == "\\") {
            return false
        }
        for k in start..<end {
            let c = chars[k]
            if c == "<" || c == ">" || c == "&" || c.isWhitespace || c.isNewline {
                return false
            }
            if let ascii = c.asciiValue, ascii < 0x21 || ascii == 0x7F {
                return false
            }
        }
        return true
    }

    func emitFallbackURLPunctEscapes(from bodyStart: Int, to limit: Int) {
        for k in bodyStart..<limit {
            let c = chars[k]
            if isFallbackInlinePunct(c) {
                insertions.append(AutolinkProtectedInsertion(offset: k, order: 2, text: "\\"))
            } else if c == ".", k >= 3,
                      asciiLower(chars[k - 1]) == 0x77,
                      asciiLower(chars[k - 2]) == 0x77,
                      asciiLower(chars[k - 3]) == 0x77 {
                insertions.append(AutolinkProtectedInsertion(offset: k, order: 2, text: "\\"))
            }
        }
    }

    let httpsBytes: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x73, 0x3A, 0x2F, 0x2F] // "https://"
    let httpBytes: [UInt8] = [0x68, 0x74, 0x74, 0x70, 0x3A, 0x2F, 0x2F]        // "http://"
    let ftpBytes: [UInt8] = [0x66, 0x74, 0x70, 0x3A, 0x2F, 0x2F]               // "ftp://"
    let wwwBytes: [UInt8] = [0x77, 0x77, 0x77, 0x2E]                           // "www."

    // Group targets by the start of their contiguous non-whitespace token (retaining ALL target
    // offsets per token so line-head escapes at `tokenStart` like `~~~https://a.co/x*` or
    // `[id]:<https://a.co/x*` still protect bare URLs against later targets `> cursor`!).
    var targetsByTokenStart: [Int: [Int]] = [:]
    for target in escapeOffsets {
        guard target >= 0 && target <= chars.count else { continue }
        var tokenStart = target
        while tokenStart > 0 {
            let ch = chars[tokenStart - 1]
            if ch.isWhitespace || ch.isNewline {
                break
            }
            tokenStart -= 1
        }
        targetsByTokenStart[tokenStart, default: []].append(target)
    }

    let inlineOptions = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace
    )

    let maxNeutralizeEnd = max(0, chars.count - preserveTrailingChars)

    func emitPostURLNeutralization(urlEnd: Int, actualEnd: Int, firstTarget: Int, neutralizeEnd: Int) {
        guard urlEnd < neutralizeEnd else { return }
        // Preserve an already-confirmed closing `**` when `firstTarget` is an intentionally-offset
        // `keep2` excess star (`**https://a.co/?x=1.&amp;***` inside `**https://a.co/?x=1.&amp;**** xyz`).
        let isKeep2AfterConfirmedClose = firstTarget > urlEnd
            && firstTarget < chars.count
            && chars[firstTarget] == "*"
            && chars[firstTarget - 1] == "*"
        guard !isKeep2AfterConfirmedClose else { return }
        // 1. Any `[urlEnd..<literalUrlEnd]` that WAS literally inside Foundation's parsed bare GFM
        //    autolink (`actualEnd`) before we closed the URL at `urlEnd` is now exposed as normal
        //    Markdown: escape all inline Markdown punctuation so nothing decodes or formats after `>`.
        let literalUrlEnd = min(actualEnd, neutralizeEnd)
        if urlEnd < literalUrlEnd {
            emitFallbackURLPunctEscapes(from: urlEnd, to: literalUrlEnd)
        }
        // 2. Any remaining GFM §6.9 stripped tail `[literalUrlEnd..<neutralizeEnd]` (covering BOTH
        //    before and after `firstTarget`!): neutralize ALL HTML entities (`&[A-Za-z0-9#]+;`) and
        //    inline emphasis/strikethrough delimiters (`*`, `~`, `_`) ONLY when the caller indicates
        //    the bare URL's stripped tail is still extensible (`neutralizeStrippedURLTail == true`)
        //    AND no hard `<` URL stop has already terminated the bare URL inside `[literalUrlEnd..<neutralizeEnd]`.
        //    When the bare URL is permanently finalized (`neutralizeStrippedURLTail == false` or `<`
        //    already arrived), closing `<url>` / `www\.` protects `\` from being swallowed without
        //    re-expanding already-settled entities/delimiters before `firstTarget`!
        if neutralizeStrippedURLTail,
           literalUrlEnd < neutralizeEnd,
           !chars[literalUrlEnd..<neutralizeEnd].contains("<") {
            for tailOffset in strippedTailNeutralizationOffsets(
                in: chars,
                from: literalUrlEnd,
                to: neutralizeEnd
            ) {
                insertions.append(AutolinkProtectedInsertion(offset: tailOffset, order: 2, text: "\\"))
            }
        }
    }

    for (tokenStart, rawTokenTargets) in targetsByTokenStart {
        let tokenTargets = rawTokenTargets.sorted()
        guard let lastTarget = tokenTargets.last, tokenStart < lastTarget else { continue }
        var tokenEnd = lastTarget
        while tokenEnd < chars.count {
            let ch = chars[tokenEnd]
            if ch.isWhitespace || ch.isNewline { break }
            tokenEnd += 1
        }
        let neutralizeEnd = min(tokenEnd, maxNeutralizeEnd)
        guard tokenStart < neutralizeEnd else { continue }
        let tokenText = String(chars[tokenStart..<neutralizeEnd])
        guard mayContainGFMAutolink(tokenText),
              let parsedToken = try? AttributedString(markdown: tokenText, options: inlineOptions) else {
            continue
        }
        let parsedLinks: [[Character]] = parsedToken.runs.compactMap { run in
            guard run.link != nil else { return nil }
            return Array(parsedToken[run.range].characters)
        }
        guard !parsedLinks.isEmpty else { continue }

        var cursor = tokenStart
        while cursor < lastTarget {
            guard let firstTarget = tokenTargets.first(where: { $0 > cursor }) else { break }
            let ch = chars[cursor]
            if ch == "`" {
                // Skip ONLY complete inline code spans strictly before `firstTarget`; for unmatched
                // backtick runs (e.g. ```` ```ftp://a.co/x`` ````), skip the ENTIRE run so we never
                // step into the middle of ```` ``` ```` and false-match `` `` `` as a code span!
                if let codeEnd = scanCodeSpan(in: chars, from: cursor), codeEnd <= lastTarget {
                    cursor = codeEnd
                    continue
                }
                while cursor < lastTarget && chars[cursor] == "`" { cursor += 1 }
                continue
            }
            if ch == "<" {
                // Skip complete CommonMark `<scheme:...>` angle-bracket autolinks strictly before `firstTarget`.
                var scan = cursor + 1
                var sawColon = false
                var foundClose: Int?
                while scan < firstTarget {
                    let c = chars[scan]
                    if c == ">" {
                        if sawColon { foundClose = scan }
                        break
                    }
                    if c == "<" || c.isWhitespace || c.isNewline {
                        break
                    }
                    if c == ":" { sawColon = true }
                    scan += 1
                }
                if let closeAngle = foundClose {
                    cursor = closeAngle + 1
                    continue
                }
                cursor += 1
                continue
            }
            if ch == "]", cursor + 1 < firstTarget, chars[cursor + 1] == "(" {
                // Skip complete inline links `[text](dest)` strictly before `firstTarget`.
                if let linkScan = scanInlineLinkDestination(in: chars, openParenIndex: cursor + 1),
                   linkScan.isComplete,
                   linkScan.end <= firstTarget {
                    cursor = linkScan.end
                    continue
                }
                cursor += 1
                continue
            }
            let matchedSchemeLen: Int?
            if matchesLowerASCII(httpsBytes, at: cursor, limit: firstTarget) {
                matchedSchemeLen = httpsBytes.count
            } else if matchesLowerASCII(httpBytes, at: cursor, limit: firstTarget) {
                matchedSchemeLen = httpBytes.count
            } else if matchesLowerASCII(ftpBytes, at: cursor, limit: firstTarget) {
                matchedSchemeLen = ftpBytes.count
            } else {
                matchedSchemeLen = nil
            }
            if let schemeLen = matchedSchemeLen, cursor + schemeLen < firstTarget {
                guard let actualEnd = actualParsedGFMLinkEnd(
                    in: chars,
                    tokenStart: tokenStart,
                    tokenEnd: neutralizeEnd,
                    candidateStart: cursor,
                    parsedLinks: parsedLinks
                ) else {
                    cursor += 1
                    continue
                }
                let urlEnd = min(firstTarget, actualEnd)
                guard urlEnd > cursor + schemeLen else {
                    cursor += 1
                    continue
                }
                // If `<` already hard-terminated this bare URL strictly before `firstTarget`,
                // inserting `\` at `firstTarget` cannot be swallowed by this URL and its tail is
                // permanently settled — advance past it without disturbing settled text before `<`.
                if actualEnd <= firstTarget && chars[actualEnd..<firstTarget].contains("<") {
                    cursor = actualEnd
                    continue
                }
                if canWrapCommonMarkAutolink(start: cursor, end: urlEnd) {
                    insertions.append(AutolinkProtectedInsertion(offset: cursor, order: 1, text: "<"))
                    insertions.append(AutolinkProtectedInsertion(offset: urlEnd, order: 0, text: ">"))
                } else {
                    let colon = cursor + schemeLen - 3
                    if colon == 0 || chars[colon - 1] != "\\" {
                        insertions.append(AutolinkProtectedInsertion(offset: colon, order: 2, text: "\\"))
                    }
                    emitFallbackURLPunctEscapes(from: cursor + schemeLen, to: urlEnd)
                }
                emitPostURLNeutralization(
                    urlEnd: urlEnd,
                    actualEnd: actualEnd,
                    firstTarget: firstTarget,
                    neutralizeEnd: neutralizeEnd
                )
                break
            }
            if matchesLowerASCII(wwwBytes, at: cursor, limit: firstTarget), cursor + 4 < firstTarget {
                guard let actualEnd = actualParsedGFMLinkEnd(
                    in: chars,
                    tokenStart: tokenStart,
                    tokenEnd: neutralizeEnd,
                    candidateStart: cursor,
                    parsedLinks: parsedLinks
                ) else {
                    cursor += 1
                    continue
                }
                let urlEnd = min(firstTarget, actualEnd)
                guard urlEnd > cursor + 4 else {
                    cursor += 1
                    continue
                }
                if actualEnd <= firstTarget && chars[actualEnd..<firstTarget].contains("<") {
                    cursor = actualEnd
                    continue
                }
                let dot = cursor + 3
                if dot == 0 || chars[dot - 1] != "\\" {
                    insertions.append(AutolinkProtectedInsertion(offset: dot, order: 2, text: "\\"))
                }
                emitFallbackURLPunctEscapes(from: cursor + 4, to: urlEnd)
                emitPostURLNeutralization(
                    urlEnd: urlEnd,
                    actualEnd: actualEnd,
                    firstTarget: firstTarget,
                    neutralizeEnd: neutralizeEnd
                )
                break
            }
            cursor += 1
        }
    }

    insertions.sort { lhs, rhs in
        if lhs.offset != rhs.offset { return lhs.offset < rhs.offset }
        return lhs.order < rhs.order
    }
    var deduped: [AutolinkProtectedInsertion] = []
    deduped.reserveCapacity(insertions.count)
    for item in insertions {
        if let prev = deduped.last, prev.offset == item.offset && prev.text == item.text {
            continue
        }
        deduped.append(item)
    }
    return deduped
}

func applyStreamingOpenLineEscapes(
    _ source: String,
    at indices: [String.Index],
    preserveTrailingChars: Int = 0,
    neutralizeStrippedURLTail: Bool = true
) -> String {
    guard !indices.isEmpty else { return source }
    guard mayContainGFMAutolink(source) else {
        var output = ""
        output.reserveCapacity(source.utf8.count + indices.count)
        var cursor = source.startIndex
        for idx in indices {
            output.append(contentsOf: source[cursor..<idx])
            output.append("\\")
            cursor = idx
        }
        output.append(contentsOf: source[cursor...])
        return output
    }

    var chars: [Character] = []
    var charIndices: [String.Index] = []
    var indexToOffset: [String.Index: Int] = [:]
    var scan = source.startIndex
    while scan < source.endIndex {
        indexToOffset[scan] = chars.count
        chars.append(source[scan])
        charIndices.append(scan)
        scan = source.index(after: scan)
    }
    let targetOffsets = indices.compactMap { indexToOffset[$0] }
    let insertions = planAutolinkProtectedInsertions(
        in: chars,
        escapeOffsets: targetOffsets,
        preserveTrailingChars: preserveTrailingChars,
        neutralizeStrippedURLTail: neutralizeStrippedURLTail
    )
    var output = ""
    output.reserveCapacity(source.utf8.count + insertions.count * 2)
    var cursor = source.startIndex
    for ins in insertions {
        let idx = ins.offset < charIndices.count ? charIndices[ins.offset] : source.endIndex
        if idx > cursor {
            output.append(contentsOf: source[cursor..<idx])
        }
        output.append(ins.text)
        cursor = idx
    }
    if cursor < source.endIndex {
        output.append(contentsOf: source[cursor...])
    }
    return output
}

func streamingOpenLineTransform(
    in source: String,
    rawSource: String? = nil,
    authoritativeSource: String? = nil,
    allowNextStepLookahead: Bool = true
) -> StreamingOpenLineTransform? {
    guard !source.isEmpty, let lastChar = source.last else {
        return nil
    }
    let utf8 = source.utf8
    if lastChar.isNewline {
        // When an open paragraph ends with a single newline (not a blank line), line-head constructs
        // on that line have terminated, but an unclosed backtick span in the paragraph can still
        // close on the following line (`a `b&amp;\n***x`, `| `a&amp; | b |\n| --- | ---x`). Preserve
        // open-backtick neutralization across the newline so entities/delimiters never collapse for
        // one frame and jump back on the next character.
        var scan = utf8.index(before: utf8.endIndex)
        if scan > utf8.startIndex && utf8[scan] == 0x0A && utf8[utf8.index(before: scan)] == 0x0D {
            scan = utf8.index(before: scan)
        }
        guard scan > utf8.startIndex else { return nil }
        // Blank line immediately before trailing newline closes any open paragraph.
        let beforeNL = utf8[utf8.index(before: scan)]
        if beforeNL == 0x0A || beforeNL == 0x0D { return nil }
        var sawBacktick = false
        var sawSensitive = false
        var lineHasNonBlank = false
        var pScan = scan
        while pScan > utf8.startIndex {
            let prev = utf8.index(before: pScan)
            let b = utf8[prev]
            if b == 0x0A {
                if !lineHasNonBlank { break }
                lineHasNonBlank = false
            } else if b != 0x0D {
                if b != 0x20 && b != 0x09 && b != 0x3E {
                    lineHasNonBlank = true
                }
                if b == 0x60 {
                    sawBacktick = true
                } else if b == 0x26 || b == 0x5C || b == 0x2A || b == 0x5F || b == 0x7E
                    || b == 0x5B || b == 0x5D || b == 0x21 || b == 0x3C {
                    sawSensitive = true
                }
                if sawBacktick && sawSensitive { break }
            }
            pScan = prev
        }
        guard sawBacktick && sawSensitive else { return nil }

        let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
        guard !lines.isEmpty else { return nil }
        var scanner = MarkdownContainerScanner()
        var lineResults: [MarkdownContainerScanner.LineResult] = []
        lineResults.reserveCapacity(lines.count)
        var lineContainers: [[MarkdownContainerScanner.Container]] = []
        lineContainers.reserveCapacity(lines.count)
        for idx in lines.indices {
            let line = lines[idx]
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            let res = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
            lineResults.append(res)
            lineContainers.append(scanner.containers)
        }
        let lastIdx = lines.count - 1
        guard lineResults[lastIdx].kind == .paragraph else { return nil }
        var paraStart = lastIdx
        while paraStart > 0 {
            if lineResults[paraStart].containerChanged { break }
            let prevIdx = paraStart - 1
            guard lineResults[prevIdx].kind == .paragraph,
                  lineContainers[prevIdx] == lineContainers[lastIdx] else {
                break
            }
            paraStart = prevIdx
        }
        return trailingInlineDelimiterTransform(
            in: source,
            rawSource: rawSource,
            utf8: utf8,
            lines: lines,
            lineResults: lineResults,
            inlineStartLineIdx: paraStart,
            lastIdx: lastIdx,
            isTableRow: false,
            openBacktickOnly: true,
            authoritativeSource: authoritativeSource,
            allowNextStepLookahead: allowNextStepLookahead
        )
    }
    // Determine whether the trailing `*` run at EOF is already confirmed permanently safe under
    // CommonMark §6.2:
    // 1. If `effectiveChatMarkdownSource` synthetically appended `**` (`rawSource != source`),
    //    `isStrongOpenerConfirmedClosedInSameParagraph` already verified safety.
    // 2. Otherwise, look ahead in `authoritativeSource` past any remaining contiguous `*`s of this
    //    closing run to capture `(fullRunLen, nextChar)` for exact CommonMark §6.2 right-flanking +
    //    Rule-9 validation inside `trailingInlineDelimiterTransform`.
    let trailingStarSyntheticClose: Bool
    let trailingStarAuthLookahead: (extraStars: Int, trailingTildes: Int, nextChar: Character)?
    if utf8[utf8.index(before: utf8.endIndex)] == 0x2A {
        let base = rawSource ?? source
        if base != source {
            trailingStarSyntheticClose = true
            trailingStarAuthLookahead = nil
        } else if let authoritativeSource {
            trailingStarSyntheticClose = false
            let authNorm = normalizeChatMarkdown(authoritativeSource)
            if authNorm.utf8.count > source.utf8.count, authNorm.hasPrefix(source) {
                var idx = authNorm.utf8.index(authNorm.utf8.startIndex, offsetBy: source.utf8.count)
                var extraStars = 0
                while idx < authNorm.utf8.endIndex && authNorm.utf8[idx] == 0x2A {
                    extraStars += 1
                    idx = authNorm.utf8.index(after: idx)
                }
                // In Apple `cmark-gfm`, any `~+` run immediately after `*+` is transparent to `*+`'s
                // flanking/Rule-9 evaluation, so look past the entire `~+` run to the actual successor.
                var trailingTildes = 0
                while idx < authNorm.utf8.endIndex && authNorm.utf8[idx] == 0x7E {
                    trailingTildes += 1
                    idx = authNorm.utf8.index(after: idx)
                }
                if idx < authNorm.utf8.endIndex {
                    let charIdx = String.Index(idx, within: authNorm) ?? authNorm.endIndex
                    if charIdx < authNorm.endIndex {
                        trailingStarAuthLookahead = (
                            extraStars: extraStars,
                            trailingTildes: trailingTildes,
                            nextChar: authNorm[charIdx]
                        )
                    } else {
                        trailingStarAuthLookahead = nil
                    }
                } else {
                    trailingStarAuthLookahead = nil
                }
            } else {
                trailingStarAuthLookahead = nil
            }
        } else {
            trailingStarSyntheticClose = false
            trailingStarAuthLookahead = nil
        }
    } else {
        trailingStarSyntheticClose = false
        trailingStarAuthLookahead = nil
    }
    // Compute the exact span of any synthetic strong closing suffix (`**` or `\**`) appended by
    // `effectiveChatMarkdownSource`:
    // - When there is no trailing horizontal whitespace (`wsLen == 0`), `syntheticStrongSuffixLength`
    //   is `2` (`**`) or `3` (`\**`) so `trailingInlineDelimiterTransform` always inspects the real
    //   raw text before the synthetic suffix and NEVER escapes the synthetic `**` itself!
    // - When there is trailing horizontal whitespace (`wsLen > 0`, e.g. `**a`&amp;** `),
    //   `syntheticStrongCloseStart` records the start of the synthetic suffix before the spaces so
    //   open-backtick neutralization stops strictly before the synthetic `**`.
    let syntheticStrongSuffixLength: Int
    let syntheticStrongCloseStart: String.Index?
    let forceSyntheticCandidate: Bool
    if let rawSource, rawSource != source {
        var wsLen = 0
        var srcTrim = utf8.endIndex
        while srcTrim > utf8.startIndex {
            let prev = utf8.index(before: srcTrim)
            let b = utf8[prev]
            if b == 0x20 || b == 0x09 {
                wsLen += 1
                srcTrim = prev
            } else {
                break
            }
        }
        let trimmedCount = utf8.distance(from: utf8.startIndex, to: srcTrim)
        if trimmedCount >= 3,
           utf8[utf8.index(srcTrim, offsetBy: -1)] == 0x2A,
           utf8[utf8.index(srcTrim, offsetBy: -2)] == 0x2A {
            var rawTrim = rawSource.utf8.endIndex
            while rawTrim > rawSource.utf8.startIndex {
                let prev = rawSource.utf8.index(before: rawTrim)
                let b = rawSource.utf8[prev]
                if b == 0x20 || b == 0x09 { rawTrim = prev } else { break }
            }
            var rawBS = 0
            var rScan = rawTrim
            while rScan > rawSource.utf8.startIndex {
                let prev = rawSource.utf8.index(before: rScan)
                if rawSource.utf8[prev] == 0x5C {
                    rawBS += 1
                    rScan = prev
                } else {
                    break
                }
            }
            var srcBS = 0
            var sScan = utf8.index(srcTrim, offsetBy: -2)
            while sScan > utf8.startIndex {
                let prev = utf8.index(before: sScan)
                if utf8[prev] == 0x5C {
                    srcBS += 1
                    sScan = prev
                } else {
                    break
                }
            }
            let suffixCoreBytes = (srcBS > rawBS && trimmedCount >= 4) ? 3 : 2
            let closeStart = utf8.index(srcTrim, offsetBy: -suffixCoreBytes)
            if wsLen == 0, utf8.count > suffixCoreBytes {
                syntheticStrongSuffixLength = suffixCoreBytes
                syntheticStrongCloseStart = nil
                let rawLastByte = rawTrim > rawSource.utf8.startIndex
                    ? rawSource.utf8[rawSource.utf8.index(before: rawTrim)]
                    : 0
                forceSyntheticCandidate = rawLastByte == 0x60 || rawLastByte == 0x7E
                    || rawLastByte == 0x5F || rawLastByte == 0x3B
                    || (isGFMStrippableTrailingPunctByte(rawLastByte) && mayContainGFMAutolink(rawSource))
            } else if wsLen > 0, closeStart > utf8.startIndex {
                syntheticStrongSuffixLength = 0
                syntheticStrongCloseStart = closeStart
                forceSyntheticCandidate = false
            } else {
                syntheticStrongSuffixLength = 0
                syntheticStrongCloseStart = nil
                forceSyntheticCandidate = false
            }
        } else {
            syntheticStrongSuffixLength = 0
            syntheticStrongCloseStart = nil
            forceSyntheticCandidate = false
        }
    } else {
        syntheticStrongSuffixLength = 0
        syntheticStrongCloseStart = nil
        forceSyntheticCandidate = false
    }
    // Sound O(trailing open paragraph) fast reject covering ALL CommonMark/GFM block & inline open-line classes:
    // 1. Fence opener/closer (` ``` ` / `~~~` on last line)
    // 2. Thematic break (`-`/`*`/`_` as last non-space byte)
    // 3. Setext underline (`-`/`=` as last non-space byte)
    // 4. ATX heading empty opener OR trailing closing `#` (`#` anywhere on last line)
    // 5. Empty list marker (`-`/`*`/`+`, or digit + `.`/`)` as last non-space byte)
    // 6. GFM table delimiter (`-`, `:`, or `|` as last non-space byte)
    // 7. Link reference definition (`]:` anywhere in the trailing open paragraph since the last blank line)
    // 8. Unconfirmed inline closing delimiters at EOF (trailing `` ` ``, `~`, `_`, `*`, or bare-URL trailing `;`/entity)
    var hasCandidate = forceSyntheticCandidate
    let trailingByte = utf8[utf8.index(before: utf8.endIndex)]
    if trailingByte == 0x60 || trailingByte == 0x7E || trailingByte == 0x5F || trailingByte == 0x2A
        || trailingByte == 0x3B
        || (isGFMStrippableTrailingPunctByte(trailingByte) && mayContainGFMAutolink(source)) {
        hasCandidate = true
    }
    var scan = utf8.endIndex
    var lastNonSpaceByte: UInt8?
    var prevBeforeLastNonSpace: UInt8?
    var backtickRun = 0
    var tildeRun = 0
    var sawBacktickOnLine = false
    var sawBacktickSensitiveByte = false
    var prevByte: UInt8 = 0
    while scan > utf8.startIndex {
        let prev = utf8.index(before: scan)
        let b = utf8[prev]
        if b == 0x0A || b == 0x0D { break }
        if lastNonSpaceByte == nil {
            if b != 0x20 && b != 0x09 {
                lastNonSpaceByte = b
            }
        } else if prevBeforeLastNonSpace == nil {
            prevBeforeLastNonSpace = b
        }
        if b == 0x23 { // '#'
            hasCandidate = true
        } else if b == 0x60 {
            sawBacktickOnLine = true
            backtickRun += 1
            tildeRun = 0
            if backtickRun >= 3 { hasCandidate = true }
        } else if b == 0x7E {
            sawBacktickSensitiveByte = true
            tildeRun += 1
            backtickRun = 0
            if tildeRun >= 3 { hasCandidate = true }
        } else {
            if b == 0x26 || b == 0x5C || b == 0x2A || b == 0x5F
                || b == 0x5B || b == 0x5D || b == 0x21 || b == 0x3C { // '&', '\', '*', '_', '[', ']', '!', '<'
                sawBacktickSensitiveByte = true
            }
            backtickRun = 0
            tildeRun = 0
        }
        if b == 0x5D && prevByte == 0x3A { // "]:"
            hasCandidate = true
        }
        prevByte = b
        scan = prev
    }
    if sawBacktickOnLine && sawBacktickSensitiveByte {
        hasCandidate = true
    }
    if !hasCandidate, let lastNonSpace = lastNonSpaceByte {
        switch lastNonSpace {
        case 0x2D, 0x3D, 0x2A, 0x5F, 0x2B, 0x7C, 0x3A: // '-', '=', '*', '_', '+', '|', ':'
            hasCandidate = true
        case 0x2E, 0x29: // '.', ')' preceded by digit (`1.`, `1)`)
            if let before = prevBeforeLastNonSpace, before >= 0x30 && before <= 0x39 {
                hasCandidate = true
            }
        default:
            break
        }
    }
    if !hasCandidate && scan > utf8.startIndex {
        // Scan earlier lines of the trailing open paragraph (stopping at the first blank line)
        // for `]:` (multi-line link reference definitions) OR an open backtick span with
        // backtick-sensitive bytes (`a `b&amp;\n---x`).
        var lineHasNonBlankContent = false
        var pPrevByte: UInt8 = 0
        var sawBacktickInPara = sawBacktickOnLine
        var sawSensitiveInPara = sawBacktickSensitiveByte
        var pScan = scan
        while pScan > utf8.startIndex {
            let prev = utf8.index(before: pScan)
            let b = utf8[prev]
            if b == 0x0A {
                if !lineHasNonBlankContent && pScan != scan {
                    break
                }
                lineHasNonBlankContent = false
                pPrevByte = 0
            } else if b == 0x0D {
                pPrevByte = 0
            } else {
                if b != 0x20 && b != 0x09 && b != 0x3E {
                    lineHasNonBlankContent = true
                }
                if b == 0x5D && pPrevByte == 0x3A { // "]:"
                    hasCandidate = true
                    break
                }
                if b == 0x60 {
                    sawBacktickInPara = true
                } else if b == 0x26 || b == 0x5C || b == 0x2A || b == 0x5F || b == 0x7E
                    || b == 0x5B || b == 0x5D || b == 0x21 || b == 0x3C {
                    sawSensitiveInPara = true
                }
                if sawBacktickInPara && sawSensitiveInPara {
                    hasCandidate = true
                    break
                }
                pPrevByte = b
            }
            pScan = prev
        }
    }
    guard hasCandidate else { return nil }

    let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
    guard let lastLine = lines.last, !lastLine.hasNewline else { return nil }

    var scanner = MarkdownContainerScanner()
    var lineResults: [MarkdownContainerScanner.LineResult] = []
    lineResults.reserveCapacity(lines.count)
    var lineContainers: [[MarkdownContainerScanner.Container]] = []
    lineContainers.reserveCapacity(lines.count)
    var prevContainerCount = 0
    var tableStartLineIdx: Int?
    for idx in lines.indices {
        if idx == lines.count - 1 {
            prevContainerCount = scanner.containers.count
        }
        let wasInTable = scanner.inTable
        let line = lines[idx]
        let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
        let res = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
        if !wasInTable && scanner.inTable {
            tableStartLineIdx = idx
        } else if !scanner.inTable {
            tableStartLineIdx = nil
        }
        lineResults.append(res)
        lineContainers.append(scanner.containers)
    }
    let lastIdx = lines.count - 1
    let result = lineResults[lastIdx]

    // Compose any line-head block escape (e.g. unclosed fence opener `~~~`/`~~~~`/```` ``` ```` or
    // unconfirmed link reference definition `[id]: ...`) WITH `trailingInlineDelimiterTransform` so
    // neutralizing a line-head block construct NEVER short-circuits past trailing inline delimiter
    // stabilization (`~~~a ~b\~~`, `~~~~a ~b~`, `` ```a `bc` ``, `[id]: https://a.co/x*x*&amp;`).
    func composeLineHeadEscapes(
        _ leadingIndices: [String.Index],
        inlineStartLineIdx: Int,
        lastLineContentStartOverride: String.Index? = nil,
        openFenceBacktickLen: Int = 0
    ) -> StreamingOpenLineTransform? {
        let trailing = trailingInlineDelimiterTransform(
            in: source,
            rawSource: rawSource,
            utf8: utf8,
            lines: lines,
            lineResults: lineResults,
            inlineStartLineIdx: inlineStartLineIdx,
            lastIdx: lastIdx,
            isTableRow: false,
            lastLineContentStartOverride: lastLineContentStartOverride,
            openFenceBacktickLen: openFenceBacktickLen,
            leadingEscapeIndices: leadingIndices,
            trailingSyntheticSuffixLength: syntheticStrongSuffixLength,
            syntheticStrongCloseStart: syntheticStrongCloseStart,
            trailingStarSyntheticClose: trailingStarSyntheticClose,
            trailingStarAuthLookahead: trailingStarAuthLookahead,
            authoritativeSource: authoritativeSource,
            allowNextStepLookahead: allowNextStepLookahead
        )
        guard !leadingIndices.isEmpty else { return trailing }
        func mergeSortedDeduped(_ a: [String.Index], _ b: [String.Index]) -> [String.Index] {
            var combined = a + b
            combined.sort()
            var out: [String.Index] = []
            out.reserveCapacity(combined.count)
            for idx in combined where out.last != idx {
                out.append(idx)
            }
            return out
        }
        switch trailing {
        case nil, .appendCodeSentinel:
            return .escapeIndices(leadingIndices)
        case .insertTrailingBackticks(let count, let beforeSuffixLength, let existingLeading):
            return .insertTrailingBackticks(
                count: count,
                beforeSuffixLength: beforeSuffixLength,
                leadingEscapeIndices: mergeSortedDeduped(leadingIndices, existingLeading)
            )
        case .escapeIndices(let trailingIndices, let preserveTrailingChars, let neutralizeStrippedURLTail):
            return .escapeIndices(
                mergeSortedDeduped(leadingIndices, trailingIndices),
                preserveTrailingChars: preserveTrailingChars,
                neutralizeStrippedURLTail: neutralizeStrippedURLTail
            )
        }
    }

    func openParagraphStartLineIdx() -> Int {
        var paraStart = lastIdx
        while paraStart > 0 {
            if lineResults[paraStart].containerChanged { break }
            let prevIdx = paraStart - 1
            guard lineResults[prevIdx].kind == .paragraph,
                  lineContainers[prevIdx] == lineContainers[lastIdx] else {
                break
            }
            paraStart = prevIdx
        }
        return paraStart
    }

    switch result.kind {
    case .fenceCloser:
        // 1. Inside an open fenced code block, keep unterminated closing-fence candidates open as code
        //    so ordinary code lines like ```` ```x ```` advance strictly 1 rendered char per frame.
        return .appendCodeSentinel("\u{E000}")

    case .fenceOpener:
        // 2. Outside an open fence, an unterminated opening fence (```` ``` ````, ```` ```foo ````, `~~~`)
        //    hides all characters as an empty code block and would burst if it turns into ```` ```foo`bar ````.
        //    Escape the opening fence markers AND compose with `trailingInlineDelimiterTransform` on the
        //    rest of the line so trailing delimiters (`~~~a ~b\~~`, `~~~~a ~b~`, `` ```a `bc` ``) are
        //    never bypassed!
        let marker = utf8[result.innerStart]
        var indices: [String.Index] = []
        var cursor = result.innerStart
        while cursor < lastLine.contentEnd, utf8[cursor] == marker {
            indices.append(cursor)
            cursor = utf8.index(after: cursor)
        }
        guard !indices.isEmpty else { return nil }
        return composeLineHeadEscapes(
            indices,
            inlineStartLineIdx: lastIdx,
            lastLineContentStartOverride: cursor,
            openFenceBacktickLen: marker == 0x60 ? indices.count : 0
        )

    case .thematicBreak:
        // 3. Unterminated `---`, `***`, `___`, `------`, `- - -`, `* * *`: neutralize so `------xyz`,
        //    `***xyz`, `___xyz`, `- - -x`, `* * *x` advance strictly +1 char/frame without hiding as HR.
        //    For non-spaced `*` / `_` runs (`***`, `___`), escape EVERY marker so escaping only the
        //    first (`\***`, `\___`) cannot turn the remaining `**`/`__` into right-flanking closers of
        //    an earlier paragraph opener (`*a\n***x`, `_a\n___x`), and compose with any active open
        //    paragraph (`a `b&amp;\n***x`).
        let marker = utf8[result.innerStart]
        let nextAfterFirst = utf8.index(after: result.innerStart)
        let spacedListLike = (marker == 0x2D || marker == 0x2A)
            && nextAfterFirst < lastLine.contentEnd
            && (utf8[nextAfterFirst] == 0x20 || utf8[nextAfterFirst] == 0x09)
        if spacedListLike {
            var back = lastLine.contentEnd
            while back > result.innerStart {
                back = utf8.index(before: back)
                if utf8[back] == marker {
                    return composeLineHeadEscapes([back], inlineStartLineIdx: lastIdx)
                }
            }
        }
        let paraStart = openParagraphStartLineIdx()
        if marker == 0x2A || marker == 0x5F {
            var indices: [String.Index] = []
            var cursor = result.innerStart
            while cursor < lastLine.contentEnd {
                if utf8[cursor] == marker {
                    indices.append(cursor)
                }
                cursor = utf8.index(after: cursor)
            }
            if !indices.isEmpty {
                return composeLineHeadEscapes(indices, inlineStartLineIdx: paraStart)
            }
        }
        return composeLineHeadEscapes([result.innerStart], inlineStartLineIdx: paraStart)

    case .heading:
        let firstByte = utf8[result.innerStart]
        if firstByte == 0x2D || firstByte == 0x3D {
            // 4. Unterminated Setext heading underline (`Title\n---`, `Title\n===`): keep as literal text
            //    until `\n` confirms Setext so `Title\n---x` / `Title\n===x` never bursts, composing with
            //    any active open paragraph above (`a `b&amp;\n---x`).
            return composeLineHeadEscapes([result.innerStart], inlineStartLineIdx: openParagraphStartLineIdx())
        }
        if firstByte == 0x23 {
            // 5. ATX heading:
            //    (a) Empty ATX opener (`#`, `###`, `###   `): escape leading `#` so `###x` never jumps!
            //    (b) Trailing optional closing `#` sequence (`# Title ###`, `# Title #   `, `# #`, `### ###`):
            //        CommonMark §4.2 strips a trailing `#` run preceded by space/tab, which would burst
            //        when `x` arrives (`# Title ###xy`); escape the first `#` of that closing sequence
            //        AND compose with `trailingInlineDelimiterTransform` (`# a `b&amp; ###x`)!
            var hashEnd = result.innerStart
            while hashEnd < lastLine.contentEnd, utf8[hashEnd] == 0x23 {
                hashEnd = utf8.index(after: hashEnd)
            }
            var afterWs = hashEnd
            while afterWs < lastLine.contentEnd, utf8[afterWs] == 0x20 || utf8[afterWs] == 0x09 {
                afterWs = utf8.index(after: afterWs)
            }
            if afterWs == lastLine.contentEnd {
                return composeLineHeadEscapes([result.innerStart], inlineStartLineIdx: openParagraphStartLineIdx())
            }
            var trimEnd = lastLine.contentEnd
            while trimEnd > hashEnd {
                let prev = utf8.index(before: trimEnd)
                let b = utf8[prev]
                if b == 0x20 || b == 0x09 {
                    trimEnd = prev
                } else {
                    break
                }
            }
            var closeHashStart = trimEnd
            while closeHashStart > hashEnd {
                let prev = utf8.index(before: closeHashStart)
                if utf8[prev] == 0x23 {
                    closeHashStart = prev
                } else {
                    break
                }
            }
            if closeHashStart < trimEnd && closeHashStart > hashEnd {
                let beforeClose = utf8[utf8.index(before: closeHashStart)]
                if beforeClose == 0x20 || beforeClose == 0x09 {
                    return composeLineHeadEscapes([closeHashStart], inlineStartLineIdx: lastIdx)
                }
            }
            return trailingInlineDelimiterTransform(
                in: source,
                rawSource: rawSource,
                utf8: utf8,
                lines: lines,
                lineResults: lineResults,
                inlineStartLineIdx: lastIdx,
                lastIdx: lastIdx,
                isTableRow: false,
                trailingStarSyntheticClose: trailingStarSyntheticClose,
                trailingStarAuthLookahead: trailingStarAuthLookahead,
                authoritativeSource: authoritativeSource,
                allowNextStepLookahead: allowNextStepLookahead
            )
        }
        return nil

    case .blank:
        // 6. Newly opened empty list marker at EOF (`-`, `*`, `+`, `1.`, `1)` with no content yet):
        //    keep as literal text so `-x`, `*x`, `1.x`, `1)x` advance strictly +1 char/frame!
        guard scanner.containers.count > prevContainerCount,
              case .listItem = scanner.containers.last else {
            return nil
        }
        var back = lastLine.contentEnd
        while back > lastLine.start {
            back = utf8.index(before: back)
            let b = utf8[back]
            if b != 0x20 && b != 0x09 {
                var listParaStart = lastIdx
                if lastIdx > 0,
                   lineResults[lastIdx - 1].kind == .paragraph,
                   lineContainers[lastIdx - 1] == Array(lineContainers[lastIdx].dropLast()) {
                    listParaStart = lastIdx - 1
                    while listParaStart > 0 {
                        if lineResults[listParaStart].containerChanged { break }
                        let prevIdx = listParaStart - 1
                        guard lineResults[prevIdx].kind == .paragraph,
                              lineContainers[prevIdx] == lineContainers[lastIdx - 1] else {
                            break
                        }
                        listParaStart = prevIdx
                    }
                }
                return composeLineHeadEscapes([back], inlineStartLineIdx: listParaStart)
            }
        }
        return nil

    case .tableRow:
        // 7a. Unconfirmed GFM table delimiter row (`| a | b |\n| --- | ---` before `\n`):
        //     neutralize the first `-` so `| --- | ---x` advances strictly +1 char/frame without bursting,
        //     composing with the header line turned paragraph (`| `a&amp; | b |\n| --- | ---x`).
        if tableStartLineIdx == lastIdx - 1 {
            var cursor = result.innerStart
            while cursor < lastLine.contentEnd {
                if utf8[cursor] == 0x2D {
                    return composeLineHeadEscapes([cursor], inlineStartLineIdx: lastIdx - 1)
                }
                cursor = utf8.index(after: cursor)
            }
        }
        return trailingInlineDelimiterTransform(
            in: source,
            rawSource: rawSource,
            utf8: utf8,
            lines: lines,
            lineResults: lineResults,
            inlineStartLineIdx: lastIdx,
            lastIdx: lastIdx,
            isTableRow: true,
            trailingStarSyntheticClose: trailingStarSyntheticClose,
            trailingStarAuthLookahead: trailingStarAuthLookahead,
            authoritativeSource: authoritativeSource,
            allowNextStepLookahead: allowNextStepLookahead
        )

    case .paragraph:
        let paraStart = openParagraphStartLineIdx()
        // 7b. Paragraph-interrupting unconfirmed GFM table delimiter row in Apple `cmark-gfm`
        //     (e.g. `Hello\n| a | b |\n| --- | ---` before `\n`), composing with any active open
        //     paragraph above (`| `a&amp; | b |\n| --- | ---x`).
        if lastIdx >= 1,
           result.innerIndent <= 3,
           !result.isLazyContinuation,
           lineContainers[lastIdx - 1] == lineContainers[lastIdx],
           lineResults[lastIdx - 1].kind == .paragraph,
           lineResults[lastIdx - 1].innerIndent <= 3,
           let headerCols = ChatMarkdownBlockSplitter.tableHeaderCellCountAtContent(
               in: utf8,
               contentStart: lineResults[lastIdx - 1].innerStart,
               upperBound: lines[lastIdx - 1].contentEnd
           ),
           let delimCols = ChatMarkdownBlockSplitter.tableDelimiterCellCountAtContent(
               in: utf8,
               contentStart: result.innerStart,
               upperBound: lastLine.contentEnd
           ),
           headerCols == delimCols {
            var cursor = result.innerStart
            while cursor < lastLine.contentEnd {
                if utf8[cursor] == 0x2D {
                    return composeLineHeadEscapes([cursor], inlineStartLineIdx: paraStart)
                }
                cursor = utf8.index(after: cursor)
            }
        }

        // 8. Unconfirmed CommonMark §4.7 link reference definition ending on the open last line
        //    (single-line `[id]: https://example.org`, angle `<...>`, title `"t"`, multi-line label,
        //    2-line destination `[id]:\nhttps://example.org`, or next-line/multi-line title `"title"`).
        //    Neutralizes `[` (or the next-line title opener `"`, `'`, `(`) until `\n` or finalization so
        //    `[id]: https://example.org xy` never hides and bursts +N characters!
        var cur = paraStart
        while cur <= lastIdx {
            guard let match = ChatMarkdownBlockSplitter.matchLinkReferenceDefinition(
                in: utf8,
                lines: lines,
                lineResults: lineResults,
                startLineIdx: cur,
                endLineIdx: lastIdx
            ) else {
                break
            }
            if match.endLineIdx == lastIdx {
                let leadIdx: String.Index
                if let titleLine = match.titleStartLineIdx,
                   let titleIdx = match.titleStartIndex,
                   titleLine > match.destEndLineIdx {
                    leadIdx = titleIdx
                } else {
                    leadIdx = lineResults[match.startLineIdx].innerStart
                }
                return composeLineHeadEscapes([leadIdx], inlineStartLineIdx: paraStart)
            }
            cur = match.endLineIdx + 1
        }
        return trailingInlineDelimiterTransform(
            in: source,
            rawSource: rawSource,
            utf8: utf8,
            lines: lines,
            lineResults: lineResults,
            inlineStartLineIdx: paraStart,
            lastIdx: lastIdx,
            isTableRow: false,
            trailingSyntheticSuffixLength: syntheticStrongSuffixLength,
            syntheticStrongCloseStart: syntheticStrongCloseStart,
            trailingStarSyntheticClose: trailingStarSyntheticClose,
            trailingStarAuthLookahead: trailingStarAuthLookahead,
            authoritativeSource: authoritativeSource,
            allowNextStepLookahead: allowNextStepLookahead
        )

    default:
        return nil
    }
}

/// Returns `true` IFF a closing `*` run of length `closeLen` (preceded by `prevChar` and immediately
/// followed by a non-`*` `nextChar`) permanently satisfies CommonMark §6.2 right-flanking and Rule 9
/// against `openerLen` — so NO subsequent appended character can ever break or retract the match!
private func isClosingStarRunConfirmedSafe(
    openerLen: Int,
    openerBothFlanking: Bool,
    prevChar: Character,
    closeLen: Int,
    nextChar: Character
) -> Bool {
    guard nextChar != "*" else { return false }
    let prevWs = prevChar.isWhitespace || prevChar.isNewline
    guard !prevWs else { return false }
    let nextWs = nextChar.isWhitespace || nextChar.isNewline
    let prevPunct = prevChar.isPunctuation || isASCIIPunctuation(prevChar)
    let nextPunct = nextChar.isPunctuation || isASCIIPunctuation(nextChar)

    // CommonMark §6.2 flanking for the closing `*` run with actual `(prevChar, nextChar)`:
    let rightFlanking = !prevWs && (!prevPunct || nextWs || nextPunct)
    guard rightFlanking else { return false }
    let leftFlanking = !nextWs && (!nextPunct || prevWs || prevPunct)
    let closerBothFlanking = leftFlanking && rightFlanking

    // CommonMark §6.2 Rule 9: if either opener or closer is both-flanking, sum of lengths
    // cannot be a multiple of 3 unless both lengths are multiples of 3.
    if openerBothFlanking || closerBothFlanking {
        let sum = openerLen + closeLen
        if sum % 3 == 0 && (openerLen % 3 != 0 || closeLen % 3 != 0) {
            return false
        }
    }
    return true
}

/// Stabilizes unconfirmed inline closing delimiter runs at EOF during active streaming (`streaming == true`):
/// 1. Backticks (`` ` ``): exact CommonMark §6.1 scanner — if the trailing backtick run closes a code span
///    (any length: `` `abc` ``, `` ``abc`` ``, `` ```abc``` ``, `` `a ``b`` ``), appends `(maxRun + 1 - runLen)`
///    temporary backticks (stripped after parse) so extending `` `abc` `` -> `` `abc`` `` never jumps `+3`/`+5`/`+7`.
/// 2. Asterisks (`*`): exact CommonMark §6.2 delimiter stack — escapes ANY trailing `*` run at EOF that can
///    pair with an opener on the stack UNLESS `authoritativeSource` already confirms its full closing run and
///    following `nextChar` permanently satisfy CommonMark §6.2 right-flanking and Rule 9 (eliminating ALL
///    `**bold*x`, `*bold**x`, `**bold!**x`, `**bold****x`, and intraword `foo**baz***` jumps!).
/// 3. Tildes (`~`, `~~`): if the trailing 1- or 2-tilde run has an earlier unescaped matching tilde run,
///    escapes the trailing run so `~abc~` -> `~abc~~` / `~~abc~~` -> `~~abc~~~` never jumps `+3`/`+5`.
/// 4. Underscores (`_`, `__`, `___`): if the trailing underscore run has an earlier unescaped `_`, escapes the
///    trailing run so intraword `_abc_` -> `_abc_x` / `__abc__` -> `__abc__x` never jumps `+3`/`+5`.
private func trailingInlineDelimiterTransform(
    in source: String,
    rawSource: String? = nil,
    utf8: String.UTF8View,
    lines: [MarkdownLineRecord],
    lineResults: [MarkdownContainerScanner.LineResult],
    inlineStartLineIdx: Int,
    lastIdx: Int,
    isTableRow: Bool,
    lastLineContentStartOverride: String.Index? = nil,
    openFenceBacktickLen: Int = 0,
    openBacktickOnly: Bool = false,
    leadingEscapeIndices: [String.Index] = [],
    trailingSyntheticSuffixLength: Int = 0,
    syntheticStrongCloseStart: String.Index? = nil,
    trailingStarSyntheticClose: Bool = false,
    trailingStarAuthLookahead: (extraStars: Int, trailingTildes: Int, nextChar: Character)? = nil,
    authoritativeSource: String? = nil,
    allowNextStepLookahead: Bool = true
) -> StreamingOpenLineTransform? {
    let lastLine = lines[lastIdx]
    let trailEnd = trailingSyntheticSuffixLength > 0
        ? utf8.index(lastLine.contentEnd, offsetBy: -trailingSyntheticSuffixLength)
        : lastLine.contentEnd
    let effectiveLastInnerStart = lastLineContentStartOverride ?? lineResults[lastIdx].innerStart
    guard effectiveLastInnerStart < trailEnd else { return nil }
    let trailingByte = utf8[utf8.index(before: trailEnd)]
    let isCoreDelimiterByte = !openBacktickOnly
        && (trailingByte == 0x60 || trailingByte == 0x7E || trailingByte == 0x5F || trailingByte == 0x2A)
    let isGFMTrailingPunct = !openBacktickOnly && isGFMStrippableTrailingPunctByte(trailingByte)
    var mayHaveOpenBacktickSpan = openFenceBacktickLen > 0
    if !mayHaveOpenBacktickSpan {
        for idx in inlineStartLineIdx...lastIdx {
            let s = (idx == lastIdx) ? effectiveLastInnerStart : lineResults[idx].innerStart
            let e = (idx == lastIdx) ? trailEnd : lines[idx].contentEnd
            if s < e && source[s..<e].utf8.contains(0x60) {
                mayHaveOpenBacktickSpan = true
                break
            }
        }
    }
    guard isCoreDelimiterByte || isGFMTrailingPunct || mayHaveOpenBacktickSpan else {
        return nil
    }

    // Build contiguous inline segment slices across `inlineStartLineIdx...lastIdx` (for table body rows,
    // restrict to the active last cell after the last unescaped `|` so earlier cells cannot interfere).
    var segments: [Range<String.Index>] = []
    if isTableRow {
        var segStart = effectiveLastInnerStart
        var scan = segStart
        var escaped = false
        while scan < trailEnd {
            let b = utf8[scan]
            if escaped {
                escaped = false
            } else if b == 0x5C {
                escaped = true
            } else if b == 0x7C { // '|'
                segStart = utf8.index(after: scan)
            }
            scan = utf8.index(after: scan)
        }
        guard segStart < trailEnd else { return nil }
        segments = [segStart..<trailEnd]
    } else {
        segments.reserveCapacity(lastIdx - inlineStartLineIdx + 1)
        for idx in inlineStartLineIdx...lastIdx {
            let segEnd = (idx == lastIdx) ? trailEnd : lines[idx].contentEnd
            var segStart = (idx == lastIdx) ? effectiveLastInnerStart : lineResults[idx].innerStart
            if idx == lastIdx, lastLineContentStartOverride == nil,
               lineResults[idx].kind == .heading, segStart < segEnd, utf8[segStart] == 0x23 {
                while segStart < segEnd && utf8[segStart] == 0x23 {
                    segStart = utf8.index(after: segStart)
                }
                while segStart < segEnd && (utf8[segStart] == 0x20 || utf8[segStart] == 0x09) {
                    segStart = utf8.index(after: segStart)
                }
            }
            if segStart < segEnd {
                segments.append(segStart..<segEnd)
            }
        }
    }
    guard !segments.isEmpty else { return nil }

    // Exact Frame N+1 pipeline verifier (bounded O(1) depth via `allowNextStepLookahead: false`):
    // before accepting any folding candidate (`nil` or `keep2`), evaluate our OWN full streaming
    // pipeline on `rawPrefix + nextChar` so prediction drift between Frame N lookahead and actual
    // Frame N+1 escaping (e.g. bare-URL `*`->`~` or mixed `*`->`_`) is impossible by construction!
    func isCandidateSafeAgainstActualNextFrame(_ candidate: StreamingOpenLineTransform?) -> Bool {
        guard allowNextStepLookahead,
              let authoritativeSource else {
            return true
        }
        let baseRaw = rawSource ?? (
            trailingSyntheticSuffixLength > 0
                ? String(source[..<trailEnd])
                : source
        )
        let authNorm = normalizeChatMarkdown(authoritativeSource)
        guard authNorm.utf8.count > baseRaw.utf8.count, authNorm.hasPrefix(baseRaw) else {
            return true
        }
        let nextUtf8Idx = authNorm.utf8.index(authNorm.utf8.startIndex, offsetBy: baseRaw.utf8.count)
        guard nextUtf8Idx < authNorm.utf8.endIndex,
              let nextCharIdx = String.Index(nextUtf8Idx, within: authNorm),
              nextCharIdx < authNorm.endIndex else {
            return true
        }
        let nextChar = authNorm[nextCharIdx]
        let nextNonWs = (nextChar.isWhitespace || nextChar.isNewline) ? 0 : 1
        let nextRawPrefix = String(authNorm[..<authNorm.index(after: nextCharIdx)])
        let effectiveCandidate: StreamingOpenLineTransform?
        if leadingEscapeIndices.isEmpty {
            effectiveCandidate = candidate
        } else {
            switch candidate {
            case nil, .appendCodeSentinel:
                effectiveCandidate = .escapeIndices(leadingEscapeIndices)
            case .insertTrailingBackticks(let c, let b, let existing):
                var merged = leadingEscapeIndices + existing
                merged.sort()
                var deduped: [String.Index] = []
                for idx in merged where deduped.last != idx { deduped.append(idx) }
                effectiveCandidate = .insertTrailingBackticks(count: c, beforeSuffixLength: b, leadingEscapeIndices: deduped)
            case .escapeIndices(let trailingIdx, let p, let n):
                var merged = leadingEscapeIndices + trailingIdx
                merged.sort()
                var deduped: [String.Index] = []
                for idx in merged where deduped.last != idx { deduped.append(idx) }
                effectiveCandidate = .escapeIndices(deduped, preserveTrailingChars: p, neutralizeStrippedURLTail: n)
            }
        }
        guard let curCount = renderedNonWhitespaceCountAfterOpenLineTransform(
            effectiveSource: source,
            transform: effectiveCandidate
        ), let nextCount = actualNextFrameRenderedNonWhitespaceCount(
            rawPrefix: nextRawPrefix,
            authoritativeSource: authoritativeSource
        ) else {
            return true
        }
        return nextCount - curCount <= nextNonWs
    }

    func isASCIIPunct(_ b: UInt8) -> Bool {
        (b >= 0x21 && b <= 0x2F)
            || (b >= 0x3A && b <= 0x40)
            || (b >= 0x5B && b <= 0x60)
            || (b >= 0x7B && b <= 0x7E)
    }

    func isWordByte(_ b: UInt8) -> Bool {
        (b >= 0x30 && b <= 0x39)
            || (b >= 0x41 && b <= 0x5A)
            || (b >= 0x61 && b <= 0x7A)
            || b >= 0x80
    }

    // Flatten segment byte indices once so CommonMark §6.1 / §6.2 scanning works cleanly across soft line breaks.
    var flatIndices: [String.Index] = []
    var flatBytes: [UInt8] = []
    for (segOffset, range) in segments.enumerated() {
        if segOffset > 0 {
            // Soft line break sentinel (space) separating lines inside a multi-line paragraph.
            flatIndices.append(range.lowerBound)
            flatBytes.append(0x20)
        }
        var cursor = range.lowerBound
        while cursor < range.upperBound {
            flatIndices.append(cursor)
            flatBytes.append(utf8[cursor])
            cursor = utf8.index(after: cursor)
        }
    }
    let count = flatBytes.count
    guard count >= 2 || openFenceBacktickLen > 0 else { return nil }

    // Locate the contiguous trailing delimiter run at EOF.
    var trailRunStart = count
    while trailRunStart > 0 && flatBytes[trailRunStart - 1] == trailingByte {
        trailRunStart -= 1
    }
    var trailRunLen = count - trailRunStart

    // Unified GFM §6.9 stripped-tail stabilization (covering ALL trailing bare-URL stripped intervals
    // `[actualLinkEnd..<tailEnd]` — single or multiple HTML entities `&amp;&amp;`, `&amp;&copy;`,
    // interleaved punctuation `.&amp;`, `&amp;.;`, AND inline emphasis/strikethrough delimiters `.*.*`,
    // `.~.~`, `._._`, `.**!**`, `&amp;*.*` across `https://`, `http://`, `ftp://`, `www.`, paragraphs,
    // headings, tables, and synthetic `**`):
    // Verifies via Apple Foundation that appending `"y"` extends the bare `.link` past `actualLinkEnd`,
    // then escapes EVERY entity `&` and emphasis/strikethrough delimiter (`*`, `~`, `_`) inside
    // `[actualLinkEnd..<tailEnd]` so the entire stripped tail renders exact 1-to-1 literal text!
    func trailingGFMAutolinkEntityTransform() -> StreamingOpenLineTransform? {
        guard isGFMTrailingPunct else { return nil }
        // When `authoritativeSource` already confirms the very next char after a trailing `*` run is
        // whitespace/newline (e.g. `**www.a.co/?x=1**y=2**` before ` xyz`), the bare URL cannot
        // extend past the closing `**` — never escape a confirmed closing `**` as a stripped URL tail!
        if trailingByte == 0x2A,
           let lookahead = trailingStarAuthLookahead,
           lookahead.extraStars == 0,
           lookahead.trailingTildes == 0,
           (lookahead.nextChar.isWhitespace || lookahead.nextChar.isNewline) {
            return nil
        }
        var tokenStart = count
        while tokenStart > 0 && flatBytes[tokenStart - 1] != 0x20 && flatBytes[tokenStart - 1] != 0x09 {
            tokenStart -= 1
        }
        guard tokenStart < count else { return nil }
        let tokenSliceStart = flatIndices[tokenStart]
        let tokenText = String(source[tokenSliceStart..<trailEnd])
        guard mayContainGFMAutolink(tokenText) else { return nil }

        let inlineOptions = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard let parsedToken = try? AttributedString(markdown: tokenText, options: inlineOptions) else {
            return nil
        }
        let parsedLinks: [[Character]] = parsedToken.runs.compactMap { run in
            guard run.link != nil else { return nil }
            return Array(parsedToken[run.range].characters)
        }
        guard !parsedLinks.isEmpty else { return nil }

        var tokenChars: [Character] = []
        var tokenCharIndices: [String.Index] = []
        var idxCursor = tokenSliceStart
        while idxCursor < trailEnd {
            tokenChars.append(source[idxCursor])
            tokenCharIndices.append(idxCursor)
            idxCursor = source.index(after: idxCursor)
        }
        guard let linkSpan = lastParsedGFMLinkSpan(
            in: tokenChars,
            tokenStart: 0,
            tokenEnd: tokenChars.count,
            parsedLinks: parsedLinks
        ), linkSpan.end < tokenChars.count else {
            return nil
        }

        let tailEscapes = strippedTailNeutralizationOffsets(
            in: tokenChars,
            from: linkSpan.end,
            to: tokenChars.count
        )
        guard !tailEscapes.isEmpty else { return nil }

        // Confirm via Apple Foundation whether this bare `.link` can extend past `linkSpan.end` at ANY
        // future prefix of this token:
        // - When `authoritativeSource` already has the full token terminated by whitespace/newline
        //   AND the trailing `.link` run in the active inline segment is already `.stronglyEmphasized`,
        //   query Apple Foundation directly across the unarrived suffix via
        //   `bareLinkExtendsInAuthoritativeToken` (oracle-exact for paired `(...)`, nested `((...))`,
        //   already-balanced `(x)` + excess `)`, `<`, entities, and every GFM §6.9 rule!).
        // - Otherwise, query Apple Foundation conservatively by appending `"y"` or `")"`.
        let sourcePosInlineOptions = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            appliesSourcePositionAttributes: true
        )
        func extendsWith(_ suffix: Character) -> Bool {
            var extendedText = tokenText
            extendedText.append(suffix)
            guard let parsedExtended = try? AttributedString(markdown: extendedText, options: sourcePosInlineOptions) else {
                return false
            }
            let extendedChars = tokenChars + [suffix]
            if let angleEnd = actualParsedAngleAutolinkSourceEnd(
                in: extendedChars,
                tokenStart: 0,
                tokenEnd: extendedChars.count,
                candidateStart: linkSpan.start,
                parsed: parsedExtended
            ), angleEnd > linkSpan.end {
                return true
            }
            let extendedLinks: [[Character]] = parsedExtended.runs.compactMap { run in
                guard run.link != nil else { return nil }
                return Array(parsedExtended[run.range].characters)
            }
            return actualParsedGFMLinkEnd(
                in: extendedChars,
                tokenStart: 0,
                tokenEnd: extendedChars.count,
                candidateStart: linkSpan.start,
                parsedLinks: extendedLinks
            ).map { $0 > linkSpan.end } ?? false
        }

        func extendsWithYOrParen() -> Bool {
            if extendsWith("y") || extendsWith(")") { return true }
            if linkSpan.start > 0 && tokenChars[linkSpan.start - 1] == "<" && extendsWith(">") {
                return true
            }
            return false
        }

        let trailingLinkAlreadyStrong: Bool
        if authoritativeSource != nil, trailingSyntheticSuffixLength == 0 {
            let parsedForStrong: AttributedString? = tokenStart == 0
                ? parsedToken
                : (try? AttributedString(
                    markdown: segments.map { source[$0] }.joined(separator: "\n"),
                    options: inlineOptions
                ))
            trailingLinkAlreadyStrong = parsedForStrong?.runs.last(where: { $0.link != nil })?
                .inlinePresentationIntent?.contains(.stronglyEmphasized) == true
        } else {
            trailingLinkAlreadyStrong = false
        }

        let linkCanExtend: Bool
        if let authoritativeSource,
           trailingSyntheticSuffixLength == 0,
           trailingLinkAlreadyStrong {
            let authNorm = normalizeChatMarkdown(authoritativeSource)
            if authNorm.utf8.count > source.utf8.count, authNorm.hasPrefix(source) {
                let authOffsetStart = source.utf8.distance(from: source.utf8.startIndex, to: tokenSliceStart)
                let authStart = authNorm.utf8.index(authNorm.utf8.startIndex, offsetBy: authOffsetStart)
                var authEnd = authNorm.utf8.index(authNorm.utf8.startIndex, offsetBy: source.utf8.count)
                while authEnd < authNorm.utf8.endIndex {
                    let b = authNorm.utf8[authEnd]
                    if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { break }
                    authEnd = authNorm.utf8.index(after: authEnd)
                }
                let authTokenChars = Array(authNorm[authStart..<authEnd])
                if authTokenChars.count >= tokenChars.count,
                   Array(authTokenChars.prefix(tokenChars.count)) == tokenChars {
                    // When the authoritative token is terminated by whitespace/newline (`authEnd < endIndex`),
                    // probe the exact token; when it reaches EOF without whitespace, append `"y"` so both
                    // `trailingGFMAutolinkEntityTransform` and `isConfirmedStrongCloserRun` agree on whether
                    // a subsequent streaming character can still extend the bare URL (e.g. `**https://a.co/(x)**.)`
                    // vs permanently `<`-stopped `**https://a.co/(x**<.)`)!
                    let probeChars = authEnd < authNorm.utf8.endIndex
                        ? authTokenChars
                        : (authTokenChars + ["y"])
                    linkCanExtend = bareLinkExtendsInAuthoritativeToken(
                        tokenChars: probeChars,
                        bareLinkStart: linkSpan.start,
                        currentLinkEnd: linkSpan.end,
                        from: tokenChars.count
                    )
                } else {
                    linkCanExtend = extendsWithYOrParen()
                }
            } else {
                linkCanExtend = extendsWithYOrParen()
            }
        } else {
            linkCanExtend = extendsWithYOrParen()
        }
        guard linkCanExtend else { return nil }

        return .escapeIndices(
            tailEscapes.map { tokenCharIndices[$0] },
            preserveTrailingChars: trailingSyntheticSuffixLength
        )
    }

    let activeInlineText = segments.map { source[$0] }.joined(separator: "\n")

    // Build a per-flatByte mask of characters strictly inside Foundation-parsed bare GFM autolinks
    // and CommonMark `<...>` angle-bracket autolinks so literal `*`, `~`, `_`, and `` ` `` inside
    // links are never mistaken for CommonMark delimiters.
    let flatInsideBareLink: [Bool]?
    if mayContainGFMAutolink(activeInlineText)
        || (activeInlineText.contains("<") && activeInlineText.contains(">")) {
        let inlineChars = Array(activeInlineText)
        let charMask = bareGFMLinkCharMask(in: inlineChars)
        var byteMask: [Bool] = []
        byteMask.reserveCapacity(count)
        for (charIdx, ch) in inlineChars.enumerated() {
            let isLink = charMask[charIdx]
            for _ in ch.utf8 {
                byteMask.append(isLink)
            }
        }
        flatInsideBareLink = byteMask.count == count ? byteMask : nil
    } else {
        flatInsideBareLink = nil
    }

    // 1. Backticks: exact CommonMark §6.1 code span matching (backslashes do NOT escape closing backticks).
    //    Also stabilizes entities (`&amp;`, `&copy;`, `&quot;`, ...), backslashes before ASCII punct,
    //    inner backticks, and emphasis/strikethrough delimiters inside an active unclosed or EOF-suppressed
    //    backtick span that will close (or may still close when `authoritativeSource == nil`), keeping
    //    rendered text literal so activating the code span never jumps!
    if openFenceBacktickLen > 0 || flatBytes.contains(0x60) {
        let openSpanMaxFlatIdx: Int = {
            guard let closeStart = syntheticStrongCloseStart else { return count }
            for idx in (0..<count).reversed() {
                if flatIndices[idx] < closeStart {
                    return idx + 1
                }
            }
            return 0
        }()

        let authNormForBacktick: String?
        let baseRawForBacktick: String
        if let authoritativeSource {
            baseRawForBacktick = rawSource ?? (
                trailingSyntheticSuffixLength > 0
                    ? String(source[..<trailEnd])
                    : source
            )
            let norm = normalizeChatMarkdown(authoritativeSource)
            authNormForBacktick = norm.hasPrefix(baseRawForBacktick) ? norm : nil
        } else {
            baseRawForBacktick = source
            authNormForBacktick = nil
        }

        // Returns `true` iff an unclosed backtick opener of exact length `openerLen` (ending strictly
        // before EOF of `baseRaw`) can close inside the same inline block in `authoritativeSource`
        // (conservatively `true` when `authoritativeSource == nil`).
        func unclosedBacktickClosesInAuthoritativeBlock(
            openerLen: Int,
            isFenceOpener: Bool,
            allowTrailingCombinedRun: Bool
        ) -> Bool {
            guard authoritativeSource != nil else { return true }
            guard let authNorm = authNormForBacktick else { return true }
            let authUtf8 = authNorm.utf8
            let remStart = authUtf8.index(authUtf8.startIndex, offsetBy: baseRawForBacktick.utf8.count)
            if isFenceOpener {
                // A backtick fence opener ONLY turns into a paragraph code span if at least one `` ` ``
                // arrives on this SAME line before `\n`!
                var lineScan = remStart
                var sawTickOnSameLine = false
                while lineScan < authUtf8.endIndex {
                    let b = authUtf8[lineScan]
                    if b == 0x0A || b == 0x0D { break }
                    if b == 0x60 {
                        sawTickOnSameLine = true
                        break
                    }
                    lineScan = authUtf8.index(after: lineScan)
                }
                guard sawTickOnSameLine else { return false }
            }

            var trailingTicks = 0
            if allowTrailingCombinedRun && !isFenceOpener {
                var back = baseRawForBacktick.utf8.endIndex
                while back > baseRawForBacktick.utf8.startIndex {
                    let prev = baseRawForBacktick.utf8.index(before: back)
                    if baseRawForBacktick.utf8[prev] == 0x60 {
                        trailingTicks += 1
                        back = prev
                    } else {
                        break
                    }
                }
            }

            var cur = remStart
            if trailingTicks > 0 {
                var moreTicks = 0
                while cur < authUtf8.endIndex && authUtf8[cur] == 0x60 {
                    moreTicks += 1
                    cur = authUtf8.index(after: cur)
                }
                if trailingTicks + moreTicks == openerLen {
                    return true
                }
            }

            let singleLineBlock = isTableRow || lineResults[lastIdx].kind == .heading
            func lineStartsParagraphBreak(at lineStartIn: String.Index) -> Bool {
                var indent = 0
                var lineStart = lineStartIn
                while lineStart < authUtf8.endIndex && authUtf8[lineStart] == 0x20 && indent < 4 {
                    indent += 1
                    lineStart = authUtf8.index(after: lineStart)
                }
                // Blank line closes paragraph.
                var wsCheck = lineStart
                while wsCheck < authUtf8.endIndex && (authUtf8[wsCheck] == 0x20 || authUtf8[wsCheck] == 0x09) {
                    wsCheck = authUtf8.index(after: wsCheck)
                }
                if wsCheck == authUtf8.endIndex || authUtf8[wsCheck] == 0x0A || authUtf8[wsCheck] == 0x0D {
                    return true
                }
                // Block-interrupting fence opener (` ``` ` / `~~~`), ATX heading (`#`), blockquote (`>`),
                // or list item (`- `, `* `, `+ `) closes paragraph.
                if indent <= 3 && lineStart < authUtf8.endIndex {
                    let first = authUtf8[lineStart]
                    if first == 0x3E { return true } // '>'
                    if first == 0x60 || first == 0x7E {
                        var run = 0
                        var fScan = lineStart
                        while fScan < authUtf8.endIndex && authUtf8[fScan] == first {
                            run += 1
                            fScan = authUtf8.index(after: fScan)
                        }
                        if run >= 3 { return true }
                    }
                    if first == 0x23 {
                        var hScan = lineStart
                        var hRun = 0
                        while hScan < authUtf8.endIndex && authUtf8[hScan] == 0x23 && hRun < 7 {
                            hRun += 1
                            hScan = authUtf8.index(after: hScan)
                        }
                        if hRun <= 6 && (hScan == authUtf8.endIndex
                            || authUtf8[hScan] == 0x20 || authUtf8[hScan] == 0x09
                            || authUtf8[hScan] == 0x0A || authUtf8[hScan] == 0x0D) {
                            return true
                        }
                    }
                    if first == 0x2D || first == 0x2A || first == 0x2B {
                        let afterFirst = authUtf8.index(after: lineStart)
                        if afterFirst < authUtf8.endIndex
                            && (authUtf8[afterFirst] == 0x20 || authUtf8[afterFirst] == 0x09) {
                            return true
                        }
                    }
                }
                return false
            }
            if openBacktickOnly {
                if singleLineBlock || cur == authUtf8.endIndex || lineStartsParagraphBreak(at: cur) {
                    return false
                }
            }
            while cur < authUtf8.endIndex {
                let b = authUtf8[cur]
                if b == 0x0A {
                    if singleLineBlock { return false }
                    cur = authUtf8.index(after: cur)
                    if lineStartsParagraphBreak(at: cur) {
                        return false
                    }
                    continue
                }
                if b == 0x60 {
                    var runLen = 0
                    while cur < authUtf8.endIndex && authUtf8[cur] == 0x60 {
                        runLen += 1
                        cur = authUtf8.index(after: cur)
                    }
                    if runLen == openerLen {
                        return true
                    }
                    continue
                }
                cur = authUtf8.index(after: cur)
            }
            return false
        }

        func collectOpenCodeSpanEscapes(
            openerRange: Range<Int>?,
            bodyStart: Int,
            spanEnd: Int
        ) -> [String.Index] {
            let clampedEnd = min(spanEnd, openSpanMaxFlatIdx)
            guard bodyStart < clampedEnd else { return [] }
            var bodyEscapes: [String.Index] = []
            var k = bodyStart
            while k < clampedEnd {
                let kb = flatBytes[k]
                if kb == 0x3C { // '<': escape even at angle-bracket autolink start (`<https://a.co/x>`)
                    bodyEscapes.append(flatIndices[k])
                    k += 1
                    continue
                }
                if flatInsideBareLink?[k] == true {
                    k += 1
                    continue
                }
                if kb == 0x5C {
                    if k + 1 < count && isASCIIPunct(flatBytes[k + 1]) {
                        bodyEscapes.append(flatIndices[k])
                    }
                } else if kb == 0x60 || kb == 0x2A || kb == 0x7E || kb == 0x5F
                    || kb == 0x5B || kb == 0x5D || kb == 0x21 {
                    bodyEscapes.append(flatIndices[k])
                } else if kb == 0x26 {
                    var escan = k + 1
                    while escan < clampedEnd {
                        let eb = flatBytes[escan]
                        if (eb >= 0x30 && eb <= 0x39)
                            || (eb >= 0x41 && eb <= 0x5A)
                            || (eb >= 0x61 && eb <= 0x7A)
                            || eb == 0x23 {
                            escan += 1
                        } else {
                            break
                        }
                    }
                    if escan > k + 1 && escan < clampedEnd && flatBytes[escan] == 0x3B {
                        bodyEscapes.append(flatIndices[k])
                    }
                }
                k += 1
            }
            guard !bodyEscapes.isEmpty else { return [] }
            guard let openerRange, openerRange.lowerBound < openerRange.upperBound else {
                return bodyEscapes
            }
            var result: [String.Index] = []
            result.reserveCapacity(openerRange.count + bodyEscapes.count)
            for o in openerRange {
                result.append(flatIndices[o])
            }
            result.append(contentsOf: bodyEscapes)
            return result
        }

        if openFenceBacktickLen > 0 {
            if unclosedBacktickClosesInAuthoritativeBlock(
                openerLen: openFenceBacktickLen,
                isFenceOpener: true,
                allowTrailingCombinedRun: false
            ) {
                let innerEscapes = collectOpenCodeSpanEscapes(
                    openerRange: nil,
                    bodyStart: 0,
                    spanEnd: count
                )
                if !innerEscapes.isEmpty {
                    return .escapeIndices(
                        innerEscapes,
                        preserveTrailingChars: trailingSyntheticSuffixLength,
                        neutralizeStrippedURLTail: trailingGFMAutolinkEntityTransform() != nil
                    )
                }
            }
        } else {
            var maxBacktickRun = (trailingByte == 0x60) ? trailRunLen : 0
            var firstUnclosedOpenerRange: Range<Int>?
            var firstUnclosedBodyStart: Int?
            var i = 0
            while i < count {
                if flatInsideBareLink?[i] == true {
                    i += 1
                    continue
                }
                let b = flatBytes[i]
                if b == 0x5C && i + 1 < count && isASCIIPunct(flatBytes[i + 1]) {
                    i += 2
                    continue
                }
                if b == 0x60 {
                    var end = i
                    while end < count && flatBytes[end] == 0x60 { end += 1 }
                    let openerLen = end - i
                    if openerLen > maxBacktickRun { maxBacktickRun = openerLen }
                    if end == count {
                        if trailingByte == 0x60 {
                            if let openStart = firstUnclosedBodyStart {
                                let innerEscapes = collectOpenCodeSpanEscapes(
                                    openerRange: firstUnclosedOpenerRange,
                                    bodyStart: openStart,
                                    spanEnd: count
                                )
                                if !innerEscapes.isEmpty {
                                    return .escapeIndices(
                                        innerEscapes,
                                        preserveTrailingChars: trailingSyntheticSuffixLength,
                                        neutralizeStrippedURLTail: trailingGFMAutolinkEntityTransform() != nil
                                    )
                                }
                            }
                            return nil // Reached trailing run as an unmatched opener.
                        }
                        break
                    }
                    // Search forward for the first matching run of exact length `openerLen` (raw backticks; `\` is literal).
                    var scan = end
                    var matchedCloseEnd: Int?
                    while scan < count {
                        if flatBytes[scan] == 0x60 {
                            var runEnd = scan
                            while runEnd < count && flatBytes[runEnd] == 0x60 { runEnd += 1 }
                            let len = runEnd - scan
                            if len > maxBacktickRun { maxBacktickRun = len }
                            if len == openerLen {
                                matchedCloseEnd = runEnd
                                break
                            }
                            scan = runEnd
                        } else {
                            scan += 1
                        }
                    }
                    if let closeEnd = matchedCloseEnd {
                        if !openBacktickOnly && closeEnd == count && trailingByte == 0x60 && flatInsideBareLink?[count - 1] != true {
                            // Trailing backtick run closes an inline code span at EOF (or right before synthetic `**`)!
                            // Insert enough backticks so the trailing run exceeds EVERY backtick run in the block,
                            // and keep entities/escapes/delimiters literal ONLY when this span (or an enclosing
                            // unclosed opener) actually closes in `authoritativeSource` (or `auth == nil`).
                            let shouldNeutralize = firstUnclosedBodyStart != nil
                                || unclosedBacktickClosesInAuthoritativeBlock(
                                    openerLen: openerLen,
                                    isFenceOpener: false,
                                    allowTrailingCombinedRun: true
                                )
                            let innerEscapes: [String.Index]
                            if shouldNeutralize {
                                let spanOpenerRange = firstUnclosedOpenerRange ?? (i..<end)
                                let spanBodyStart = firstUnclosedBodyStart ?? end
                                innerEscapes = collectOpenCodeSpanEscapes(
                                    openerRange: spanOpenerRange,
                                    bodyStart: spanBodyStart,
                                    spanEnd: trailRunStart
                                )
                            } else {
                                innerEscapes = []
                            }
                            return .insertTrailingBackticks(
                                count: maxBacktickRun + 1 - openerLen,
                                beforeSuffixLength: trailingSyntheticSuffixLength,
                                leadingEscapeIndices: innerEscapes
                            )
                        }
                        i = closeEnd
                    } else {
                        if firstUnclosedBodyStart == nil,
                           unclosedBacktickClosesInAuthoritativeBlock(
                               openerLen: openerLen,
                               isFenceOpener: false,
                               allowTrailingCombinedRun: !openBacktickOnly
                           ) {
                            firstUnclosedOpenerRange = i..<end
                            firstUnclosedBodyStart = end
                        }
                        i = end
                    }
                } else {
                    i += 1
                }
            }
            if let openStart = firstUnclosedBodyStart {
                let innerEscapes = collectOpenCodeSpanEscapes(
                    openerRange: firstUnclosedOpenerRange,
                    bodyStart: openStart,
                    spanEnd: count
                )
                if !innerEscapes.isEmpty {
                    return .escapeIndices(
                        innerEscapes,
                        preserveTrailingChars: trailingSyntheticSuffixLength,
                        neutralizeStrippedURLTail: !openBacktickOnly && trailingGFMAutolinkEntityTransform() != nil
                    )
                }
            }
            if openBacktickOnly || trailingByte == 0x60 {
                return nil
            }
        }
    }

    if openBacktickOnly {
        return nil
    }

    if !isCoreDelimiterByte {
        return trailingGFMAutolinkEntityTransform()
    }
    guard trailRunStart > 0 else { return nil }

    // For `~`, `_`, and `*`: in CommonMark, `\` escapes ONLY the single immediately-following
    // ASCII punctuation character (`\*`, `\_`, `\~`) when that `\` is NOT a literal character inside
    // a bare GFM autolink (`flatInsideBareLink?[bsIdx] != true`); any remaining characters in the
    // run (`trailRunStart + 1 ..< count`) are live unescaped delimiters (`*a\**`, `**a\***`, `_a\__`, `~a\~~`)!
    var leadingBackslashes = 0
    var bsIdx = trailRunStart
    while bsIdx > 0 && flatBytes[bsIdx - 1] == 0x5C && flatInsideBareLink?[bsIdx - 1] != true {
        leadingBackslashes += 1
        bsIdx -= 1
    }
    if (leadingBackslashes & 1) == 1 {
        trailRunStart += 1
        trailRunLen -= 1
        guard trailRunLen > 0 else { return trailingGFMAutolinkEntityTransform() }
    }

    // 2. Asterisks (`*`): exact CommonMark §6.2 delimiter stack across the open inline block so
    //    already-closed `*first*` / `**first**` spans NEVER suppress Rule-9 intraword protection
    //    on a later independent `foo*bar*` -> `foo*bar**`, while genuine closers of non-intraword
    //    openers (`**bold**`, `**bold*xy**`, `*abc*`) are never broken!
    if trailingByte == 0x2A {
        struct StarRun {
            var remaining: Int
            let origLen: Int
            let canOpen: Bool
            let isBothFlanking: Bool
        }
        var stack: [StarRun] = []
        var i = 0
        while i < trailRunStart {
            if flatInsideBareLink?[i] == true {
                i += 1
                continue
            }
            let b = flatBytes[i]
            if b == 0x5C && i + 1 < trailRunStart && isASCIIPunct(flatBytes[i + 1]) {
                i += 2
                continue
            }
            if b == 0x60 {
                var end = i
                while end < trailRunStart && flatBytes[end] == 0x60 { end += 1 }
                let openerLen = end - i
                var scan = end
                var closedAt: Int?
                while scan < trailRunStart {
                    if flatBytes[scan] == 0x60 {
                        var runEnd = scan
                        while runEnd < trailRunStart && flatBytes[runEnd] == 0x60 { runEnd += 1 }
                        if runEnd - scan == openerLen {
                            closedAt = runEnd
                            break
                        }
                        scan = runEnd
                    } else {
                        scan += 1
                    }
                }
                i = closedAt ?? end
                continue
            }
            if b == 0x2A {
                var end = i
                while end < trailRunStart && flatBytes[end] == 0x2A { end += 1 }
                let origLen = end - i
                let beforeByte: UInt8 = i > 0 ? flatBytes[i - 1] : 0x20
                let afterByte: UInt8 = end < trailRunStart ? flatBytes[end] : 0x20
                let beforeWs = beforeByte == 0x20 || beforeByte == 0x09
                let afterWs = afterByte == 0x20 || afterByte == 0x09
                let beforePunct = isASCIIPunct(beforeByte)
                let afterPunct = isASCIIPunct(afterByte)
                let leftFlanking = !afterWs && (!afterPunct || beforeWs || beforePunct)
                let rightFlanking = !beforeWs && (!beforePunct || afterWs || afterPunct)
                let isBothFlanking = leftFlanking && rightFlanking

                var remaining = origLen
                if rightFlanking {
                    var stackIdx = stack.count - 1
                    while remaining > 0 && stackIdx >= 0 {
                        let opener = stack[stackIdx]
                        let rule9Blocked = (opener.isBothFlanking || isBothFlanking)
                            && ((opener.origLen + origLen) % 3 == 0)
                            && (opener.origLen % 3 != 0 || origLen % 3 != 0)
                        if opener.canOpen && opener.remaining > 0 && !rule9Blocked {
                            let use = (opener.remaining >= 2 && remaining >= 2) ? 2 : 1
                            stack[stackIdx].remaining -= use
                            remaining -= use
                            // CommonMark §6.2: remove any unclosed delimiters strictly between opener and closer.
                            if stackIdx + 1 < stack.count {
                                stack.removeSubrange((stackIdx + 1)...)
                            }
                            if stack[stackIdx].remaining == 0 {
                                stack.remove(at: stackIdx)
                                stackIdx -= 1
                            }
                        } else {
                            stackIdx -= 1
                        }
                    }
                }
                if remaining > 0 && leftFlanking {
                    stack.append(StarRun(
                        remaining: remaining,
                        origLen: origLen,
                        canOpen: true,
                        isBothFlanking: isBothFlanking
                    ))
                }
                i = end
                continue
            }
            i += 1
        }

        // Evaluate the trailing `*` run at EOF (`afterWs == true`, so `rightFlanking == !beforeWs` and
        // `leftFlanking == false`). Escape ANY trailing `*` run that pairs with an opener on `stack`
        // UNLESS:
        // - It was synthetically appended by `effectiveChatMarkdownSource` (`trailingStarSyntheticClose`), OR
        // - `authoritativeSource` lookahead `(extraStars, nextChar)` proves via Foundation's inline parser
        //   that keeping the run unescaped (or keeping only the first 2 `*`s unescaped while `extraStars > 0`
        //   for an already-stabilized `**` opener) cannot cause a >1 visible-char jump on subsequent `*`s
        //   or on `nextChar`.
        let beforeTrail = flatBytes[trailRunStart - 1]
        let trailBeforeWs = beforeTrail == 0x20 || beforeTrail == 0x09
        if trailingStarSyntheticClose {
            return nil
        }
        if trailBeforeWs {
            return trailingGFMAutolinkEntityTransform()
        }
        let hasPairableOpener = stack.contains { opener in
            guard opener.canOpen && opener.remaining > 0 else { return false }
            let rule9BlockedNow = opener.isBothFlanking
                && ((opener.origLen + trailRunLen) % 3 == 0)
                && (opener.origLen % 3 != 0 || trailRunLen % 3 != 0)
            return !rule9BlockedNow
        }
        guard hasPairableOpener else { return trailingGFMAutolinkEntityTransform() }

        let hasExtensibleGFMStrippedTail = trailingGFMAutolinkEntityTransform() != nil

        func escapeRange(_ startOffset: Int) -> StreamingOpenLineTransform {
            var escapePositions: [String.Index] = []
            escapePositions.reserveCapacity(count - startOffset)
            for idx in startOffset..<count {
                escapePositions.append(flatIndices[idx])
            }
            return .escapeIndices(
                escapePositions,
                preserveTrailingChars: trailingSyntheticSuffixLength,
                neutralizeStrippedURLTail: hasExtensibleGFMStrippedTail
            )
        }

        if let lookahead = trailingStarAuthLookahead {
            let inlineOptions = AttributedString.MarkdownParsingOptions(
                interpretedSyntax: .inlineOnlyPreservingWhitespace
            )
            func nonWhitespaceCount(_ text: String) -> Int? {
                guard let attr = try? AttributedString(markdown: text, options: inlineOptions) else {
                    return nil
                }
                var total = 0
                for ch in attr.characters where !ch.isWhitespace && !ch.isNewline {
                    total += 1
                }
                return total
            }

            let baseInline = segments.map { source[$0] }.joined(separator: "\n")
            let nextNonWs = (lookahead.nextChar.isWhitespace || lookahead.nextChar.isNewline) ? 0 : 1
            let starSuffix = String(repeating: "*", count: lookahead.extraStars)
            let tildeSuffix = String(repeating: "~", count: lookahead.trailingTildes)
            let finalInline = baseInline + starSuffix + tildeSuffix + String(lookahead.nextChar)

            // When `trailingTildes > 0` and either `nextChar` is `*`/`_` (e.g. `*<https://a.co/x>**~~~*`,
            // where streaming escapes the trailing `*`/`_` into literal punctuation) OR `baseInline`
            // contains an earlier `~` (e.g. `~pre **a!*~*`, where streaming escapes the next `~` so it
            // does not pair with `~pre`), also probe with `"!"` substituting for the escaped tildes and
            // punctuation successor. Take the max non-whitespace count across both probes.
            var resolvedCountFinal = nonWhitespaceCount(finalInline)
            if let rawFinal = resolvedCountFinal,
               lookahead.trailingTildes > 0,
               (lookahead.nextChar == "*" || lookahead.nextChar == "_" || baseInline.contains("~")) {
                let punctTildes = baseInline.contains("~")
                    ? String(repeating: "!", count: lookahead.trailingTildes)
                    : tildeSuffix
                let punctNext = nextNonWs > 0 ? "!" : " "
                let punctProbe = baseInline + starSuffix + punctTildes + punctNext
                if let punctCount = nonWhitespaceCount(punctProbe), punctCount > rawFinal {
                    resolvedCountFinal = punctCount
                }
            }

            if let countFinal = resolvedCountFinal {
                let hasStabilizedStrongOpener = stack.contains {
                    $0.canOpen && $0.remaining > 0 && !$0.isBothFlanking && $0.origLen == 2
                }
                func escapedKeep2Inline(excess: Int) -> String {
                    guard excess > 0 else { return baseInline }
                    var indices: [String.Index] = []
                    indices.reserveCapacity(excess)
                    var cursor = baseInline.index(baseInline.endIndex, offsetBy: -excess)
                    while cursor < baseInline.endIndex {
                        indices.append(cursor)
                        cursor = baseInline.index(after: cursor)
                    }
                    return applyStreamingOpenLineEscapes(
                        baseInline,
                        at: indices,
                        neutralizeStrippedURLTail: hasExtensibleGFMStrippedTail
                    )
                }
                // When `nextChar` is non-whitespace AND this trailing `*` sits inside an active
                // GFM §6.9 bare-URL stripped tail whose `.link` WILL extend in `authoritativeSource`
                // (`https://a.co/?x=1)*.*)` or `**https://a.co/?x=1***x***~y=2 xyz`), do NOT collapse
                // or `keep2`-close early — escape the full run so later `y` never pops opening `**` out!
                let insideActiveGFMStrippedTail = nextNonWs > 0 && hasExtensibleGFMStrippedTail
                let allowedDelta = lookahead.trailingTildes + nextNonWs
                if !insideActiveGFMStrippedTail {
                    if lookahead.extraStars == 0 {
                        if let countNow = nonWhitespaceCount(baseInline),
                           countFinal - countNow <= allowedDelta,
                           isCandidateSafeAgainstActualNextFrame(nil) {
                            return nil
                        }
                        if trailRunLen > 2, hasStabilizedStrongOpener {
                            let excess = trailRunLen - 2
                            let keep2Inline = escapedKeep2Inline(excess: excess)
                            let keep2Transform = escapeRange(trailRunStart + 2)
                            if let countKeep2 = nonWhitespaceCount(keep2Inline),
                               countFinal - countKeep2 <= allowedDelta,
                               isCandidateSafeAgainstActualNextFrame(keep2Transform) {
                                return keep2Transform
                            }
                        }
                    } else if trailRunLen >= 2, hasStabilizedStrongOpener {
                        let excess = trailRunLen - 2
                        let keep2Inline = escapedKeep2Inline(excess: excess)
                        let candidate: StreamingOpenLineTransform? = excess == 0 ? nil : escapeRange(trailRunStart + 2)
                        if let countKeep2 = nonWhitespaceCount(keep2Inline),
                           countFinal - countKeep2 <= lookahead.extraStars + allowedDelta,
                           isCandidateSafeAgainstActualNextFrame(candidate) {
                            return candidate
                        }
                    }
                }
            }
        }
        return escapeRange(trailRunStart)
    }

    // 3. Tildes (`~`, `~~`) and underscores (`_`, `__`, `___`): walk earlier tokens outside closed
    //    code spans, bare GFM autolinks, and backslash escapes to check for a matching opener.
    var hasMatchingEarlierOpener = false
    var i = 0
    while i < trailRunStart {
        if flatInsideBareLink?[i] == true {
            i += 1
            continue
        }
        let b = flatBytes[i]
        if b == 0x5C && i + 1 < trailRunStart && isASCIIPunct(flatBytes[i + 1]) {
            i += 2
            continue
        }
        // Skip closed inline code spans cleanly so delimiters inside `` `...` `` do not false-trigger.
        if b == 0x60 {
            var end = i
            while end < trailRunStart && flatBytes[end] == 0x60 { end += 1 }
            let openerLen = end - i
            var scan = end
            var closedAt: Int?
            while scan < trailRunStart {
                if flatBytes[scan] == 0x60 {
                    var runEnd = scan
                    while runEnd < trailRunStart && flatBytes[runEnd] == 0x60 { runEnd += 1 }
                    if runEnd - scan == openerLen {
                        closedAt = runEnd
                        break
                    }
                    scan = runEnd
                } else {
                    scan += 1
                }
            }
            i = closedAt ?? end
            continue
        }
        if b == trailingByte {
            var end = i
            while end < trailRunStart && flatBytes[end] == trailingByte { end += 1 }
            let runLen = end - i
            if end < trailRunStart {
                switch trailingByte {
                case 0x7E: // '~': GFM strikethrough matches length 1 or 2 only.
                    if trailRunLen <= 2 && runLen == trailRunLen {
                        hasMatchingEarlierOpener = true
                    }
                case 0x5F: // '_': any earlier unescaped `_` can close emphasis/strong and break intraword on next char.
                    hasMatchingEarlierOpener = true
                default:
                    break
                }
            }
            if hasMatchingEarlierOpener { break }
            i = end
            continue
        }
        i += 1
    }

    // Unified Apple Foundation oracle for `cmark-gfm`'s transparent-tilde-run quirk:
    // In Apple `cmark-gfm`, ANY-length `~+` run (1...N) immediately following a `*+` or `_+` run is
    // transparent to that `*+`/`_+` run's flanking/Rule-9 evaluation, so `**a!**~~~`, `**a!*~~~`,
    // `*<url>**~~~`, `_a_~~~`, and `__a!__~~~` transiently fold at EOF and then un-fold (+3/+5) when
    // a non-`~` char (`a`, `!`, or escaped `*`) follows the `~+` run!
    // Probe Foundation directly across the full `~+` run + authoritative successor (or `"a"`/`"!"`
    // when `authoritativeSource == nil` / EOF inside `~+`); if the preceding `*+`/`_+` run would
    // un-fold, escape that preceding `*+`/`_+` run (`prevRunStart..<trailRunStart`) so the rendered
    // width advances strictly +1 char across the entire `~+` run and its successor!
    var unstablePrecedingDelimRange: Range<Int>?
    if trailingByte == 0x7E, trailRunStart > 0 {
        let prevDelimByte = flatBytes[trailRunStart - 1]
        if prevDelimByte == 0x2A || prevDelimByte == 0x5F {
            var prevRunStart = trailRunStart
            while prevRunStart > 0 && flatBytes[prevRunStart - 1] == prevDelimByte {
                prevRunStart -= 1
            }
            var prevBackslashes = 0
            var pbs = prevRunStart
            while pbs > 0 && flatBytes[pbs - 1] == 0x5C && flatInsideBareLink?[pbs - 1] != true {
                prevBackslashes += 1
                pbs -= 1
            }
            if (prevBackslashes & 1) == 1 {
                // `\` (outside a bare GFM autolink) escapes ONLY the first `*`/`_` in the run
                // (`*a\***~` has live `**` after `\*`, while `\**ftp://a.co/x\***~` has literal `\` in URL!).
                prevRunStart += 1
            }
            if prevRunStart < trailRunStart && flatInsideBareLink?[prevRunStart] != true {
                let inlineOptions = AttributedString.MarkdownParsingOptions(
                    interpretedSyntax: .inlineOnlyPreservingWhitespace
                )
                func nonWhitespaceCount(_ text: String) -> Int? {
                    guard let attr = try? AttributedString(markdown: text, options: inlineOptions) else {
                        return nil
                    }
                    var total = 0
                    for ch in attr.characters where !ch.isWhitespace && !ch.isNewline {
                        total += 1
                    }
                    return total
                }
                // When `hasMatchingEarlierOpener` is already true, this prefix will already escape
                // the trailing `~` run (`~pre **a!**\~`), so measure `countNow` against that exact
                // tilde-escaped baseline rather than raw unescaped `activeInlineText` (where `~pre ~`
                // transiently hides 2 tildes and would otherwise falsely blame `**`!).
                let baselineInline: String
                if hasMatchingEarlierOpener {
                    var tildeIndices: [String.Index] = []
                    tildeIndices.reserveCapacity(trailRunLen)
                    var cursor = activeInlineText.index(activeInlineText.endIndex, offsetBy: -trailRunLen)
                    while cursor < activeInlineText.endIndex {
                        tildeIndices.append(cursor)
                        cursor = activeInlineText.index(after: cursor)
                    }
                    baselineInline = applyStreamingOpenLineEscapes(
                        activeInlineText,
                        at: tildeIndices,
                        neutralizeStrippedURLTail: false
                    )
                } else {
                    baselineInline = activeInlineText
                }
                if let countNow = nonWhitespaceCount(baselineInline) {
                    var wouldUnfold = false
                    var checkedAuthSuccessor = false
                    if let authoritativeSource {
                        let baseForAuth = trailingSyntheticSuffixLength > 0
                            ? String(source[..<trailEnd])
                            : source
                        let authNorm = normalizeChatMarkdown(authoritativeSource)
                        if authNorm.utf8.count > baseForAuth.utf8.count, authNorm.hasPrefix(baseForAuth) {
                            var idx = authNorm.utf8.index(authNorm.utf8.startIndex, offsetBy: baseForAuth.utf8.count)
                            var extraTildes = 0
                            while idx < authNorm.utf8.endIndex && authNorm.utf8[idx] == 0x7E {
                                extraTildes += 1
                                idx = authNorm.utf8.index(after: idx)
                            }
                            if idx < authNorm.utf8.endIndex,
                               let charIdx = String.Index(idx, within: authNorm),
                               charIdx < authNorm.endIndex {
                                checkedAuthSuccessor = true
                                let succChar = authNorm[charIdx]
                                let nextNonWs = (succChar.isWhitespace || succChar.isNewline) ? 0 : 1
                                let tildeExt = String(repeating: "~", count: extraTildes)
                                let hasEarlierTilde = flatBytes[..<trailRunStart].contains(0x7E)
                                if let cSucc = nonWhitespaceCount(activeInlineText + tildeExt + String(succChar)),
                                   cSucc - countNow > extraTildes + nextNonWs {
                                    wouldUnfold = true
                                } else if (succChar == "*" || succChar == "_" || hasEarlierTilde) {
                                    let punctTildes = hasEarlierTilde
                                        ? String(repeating: "!", count: extraTildes)
                                        : tildeExt
                                    let punctNext = nextNonWs > 0 ? "!" : " "
                                    if let cPunct = nonWhitespaceCount(activeInlineText + punctTildes + punctNext),
                                       cPunct - countNow > extraTildes + nextNonWs {
                                        wouldUnfold = true
                                    }
                                }
                            }
                        }
                    }
                    if !checkedAuthSuccessor {
                        if let cWord = nonWhitespaceCount(activeInlineText + "a"), cWord - countNow > 1 {
                            wouldUnfold = true
                        } else if let cPunct = nonWhitespaceCount(activeInlineText + "!"), cPunct - countNow > 1 {
                            wouldUnfold = true
                        }
                    } else if !wouldUnfold {
                        // Also verify against actual Frame N+1 pipeline output so no mixed delimiter
                        // or bare-URL escape on the next char can unfold the preceding `*+`/`_+` run.
                        let baselineCandidate: StreamingOpenLineTransform?
                        if hasMatchingEarlierOpener {
                            var tildeEscapes: [String.Index] = []
                            tildeEscapes.reserveCapacity(trailRunLen)
                            for idx in trailRunStart..<count {
                                tildeEscapes.append(flatIndices[idx])
                            }
                            baselineCandidate = .escapeIndices(
                                tildeEscapes,
                                preserveTrailingChars: trailingSyntheticSuffixLength,
                                neutralizeStrippedURLTail: trailingGFMAutolinkEntityTransform() != nil
                            )
                        } else {
                            baselineCandidate = trailingGFMAutolinkEntityTransform()
                        }
                        if !isCandidateSafeAgainstActualNextFrame(baselineCandidate) {
                            wouldUnfold = true
                        }
                    }
                    if wouldUnfold {
                        unstablePrecedingDelimRange = prevRunStart..<trailRunStart
                    }
                }
            }
        }
    }

    if !hasMatchingEarlierOpener && unstablePrecedingDelimRange == nil {
        return trailingGFMAutolinkEntityTransform()
    }
    var escapePositions: [String.Index] = []
    if let prevRange = unstablePrecedingDelimRange {
        escapePositions.reserveCapacity(prevRange.count + (hasMatchingEarlierOpener ? trailRunLen : 0))
        for idx in prevRange {
            escapePositions.append(flatIndices[idx])
        }
    }
    if hasMatchingEarlierOpener {
        for idx in trailRunStart..<count {
            escapePositions.append(flatIndices[idx])
        }
    }
    return .escapeIndices(
        escapePositions,
        preserveTrailingChars: trailingSyntheticSuffixLength,
        neutralizeStrippedURLTail: trailingGFMAutolinkEntityTransform() != nil
    )
}

/// Kept as a focused predicate for callers checking closing-fence deferral specifically.
func hasUnconfirmedTrailingClosingFence(in source: String) -> Bool {
    if case .appendCodeSentinel = streamingOpenLineTransform(in: source) {
        return true
    }
    return false
}

/// Compute the effective Markdown text rendered on screen so phase flips without visible text changes keep view identity.
/// Uses the shared container/fence scanner and applies temporary synthetic strong closing (`**`) ONLY for
/// confirmable unclosed emphasis in the active trailing open paragraph (`docs/spec/client-and-media.md` §4.1.2:
/// "仅对正在输出的最后一个正文段落内可确认的未闭合强调做临时显示修正"): `authoritativeSource` must confirm
/// a matching closing `**` inside the exact same paragraph before any blank line or block break.
/// Because an unconfirmed `**` opener is never speculatively hidden, a subsequent blank line (`\n\n` / `\n \n`)
/// can NEVER withdraw synthetic `**` and jump `+2`/`+3` visible graphemes mid-stream (§5.7).
func effectiveChatMarkdownSource(
    _ source: String,
    streaming: Bool,
    normalized: String? = nil,
    authoritativeSource: String? = nil
) -> String {
    let display = normalized ?? normalizeChatMarkdown(source)
    guard streaming,
          display.contains("**"),
          !display.isEmpty,
          let authoritativeSource,
          authoritativeSource.contains("**") else {
        return display
    }

    guard let region = trailingOpenParagraphRegion(in: display),
          let authPara = authoritativeParagraphChars(
              display: display,
              region: region,
              authoritativeSource: authoritativeSource
          ),
          let plan = analyzeUnclosedTrailingStrong(
              in: region.paragraphChars,
              authChars: authPara.chars,
              authLastLineHasNewline: authPara.lastLineHasNewline
          ),
          isStrongOpenerConfirmedClosedInSameParagraph(
              authChars: authPara.chars,
              lastLineHasNewline: authPara.lastLineHasNewline,
              openerCharOffset: plan.openerCharOffset
          ) else {
        return display
    }

    // Build candidate open paragraph (and matching full display string) by escaping only any
    // conflicting trailing `*` / non-closing interior `*` / unclosed inner `*` / whitespace-preceded
    // trailing `~` / unterminated Setext `-`/`=` (with full bare GFM autolink protection via
    // `planAutolinkProtectedInsertions`), and inserting synthetic `**` (or `\\**` after an odd
    // trailing backslash) immediately before any trailing whitespace.
    var paraEscapeOffsets = plan.escapeCharOffsets
    if let setextOffset = region.setextEscapeCharOffset {
        paraEscapeOffsets.append(setextOffset)
    }
    paraEscapeOffsets.sort()
    var uniqueOffsets: [Int] = []
    uniqueOffsets.reserveCapacity(paraEscapeOffsets.count)
    for offset in paraEscapeOffsets where uniqueOffsets.last != offset {
        uniqueOffsets.append(offset)
    }

    let insertions: [AutolinkProtectedInsertion]
    if !uniqueOffsets.isEmpty && mayContainGFMAutolink(region.paragraphText) {
        insertions = planAutolinkProtectedInsertions(
            in: region.paragraphChars,
            escapeOffsets: uniqueOffsets
        )
    } else {
        insertions = uniqueOffsets.map { AutolinkProtectedInsertion(offset: $0, order: 2, text: "\\") }
    }

    let closingSuffix = plan.hasOddTrailingBackslash ? "\\**" : "**"

    var openParagraphAfter = ""
    openParagraphAfter.reserveCapacity(region.paragraphText.utf8.count + insertions.count * 2 + closingSuffix.utf8.count)
    var pCursor = 0
    for ins in insertions {
        if ins.offset > pCursor {
            openParagraphAfter.append(contentsOf: region.paragraphChars[pCursor..<ins.offset])
        }
        openParagraphAfter.append(ins.text)
        pCursor = ins.offset
    }
    if pCursor < region.paragraphChars.count {
        openParagraphAfter.append(contentsOf: region.paragraphChars[pCursor...])
    }
    openParagraphAfter.append(closingSuffix)

    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full, appliesSourcePositionAttributes: true
    )
    guard let before = try? AttributedString(markdown: region.paragraphText, options: options),
          let after = try? AttributedString(markdown: openParagraphAfter, options: options),
          after.runs.last?.presentationIntent?.components.last?.kind == .paragraph else {
        return display
    }

    let beforeStrong = strongCharacterCount(in: before)
    let afterStrong = strongCharacterCount(in: after)
    guard afterStrong > beforeStrong else {
        return display
    }

    func specialCharCounts(in attr: AttributedString) -> (backslashes: Int, angleBrackets: Int) {
        var backslashes = 0
        var angles = 0
        for ch in attr.characters {
            if ch == "\\" { backslashes += 1 }
            else if ch == "<" || ch == ">" { angles += 1 }
        }
        return (backslashes, angles)
    }
    let beforeSpecial = specialCharCounts(in: before)
    let afterSpecial = specialCharCounts(in: after)
    // Never accept a transform that leaked a visible backslash or angle bracket into rendered text.
    guard afterSpecial.backslashes <= beforeSpecial.backslashes,
          afterSpecial.angleBrackets <= beforeSpecial.angleBrackets else {
        return display
    }

    let beforeCount = before.characters.count
    let afterCount = after.characters.count
    let hasSetextEscape = region.setextEscapeCharOffset != nil
    let hasEscapeAdjustment = !insertions.isEmpty
    if hasSetextEscape {
        // When `before` hid the entire Setext underline line (`**bold\n---` -> H2 `**bold`),
        // `after` reveals those literal `-`/`=` characters inside the bold paragraph; verifying
        // `.paragraph` + increased `strongCharacterCount` is already sufficient and exact.
    } else if hasEscapeAdjustment {
        // Escaping non-closing `*` runs and GFM-stripped HTML entities (e.g. `&copy;` -> 6 chars vs
        // 1 decoded char in `before`, or `**bold**` inside `**bold****x** xx`) can reveal more than
        // 2 chars per escaped offset while remaining strictly bounded by `region.paragraphChars.count - 2`
        // (every source char renders at most 1 char minus the 2 consumed opening `**` delimiters).
        let maxExpectedAfterCount = max(beforeCount + 2 * insertions.count, region.paragraphChars.count - 2)
        guard afterCount <= maxExpectedAfterCount && afterCount >= beforeCount - 2 else {
            return display
        }
    } else {
        guard before.runs.last?.presentationIntent?.components.last?.kind == .paragraph,
              beforeCount >= 2,
              afterCount == beforeCount - 2 else {
            return display
        }
    }

    // Apply the exact same insertions + synthetic closing suffix to `display` (touching ONLY the trailing open paragraph).
    var displayResult = ""
    displayResult.reserveCapacity(display.utf8.count + insertions.count * 2 + closingSuffix.utf8.count)
    var dCursor = display.startIndex
    for ins in insertions {
        let idx = region.displayIndices[ins.offset]
        if idx > dCursor {
            displayResult.append(contentsOf: display[dCursor..<idx])
        }
        displayResult.append(ins.text)
        dCursor = idx
    }
    if region.insertIndex > dCursor {
        displayResult.append(contentsOf: display[dCursor..<region.insertIndex])
    }
    displayResult.append(closingSuffix)
    if region.insertIndex < display.endIndex {
        displayResult.append(contentsOf: display[region.insertIndex...])
    }
    return displayResult
}

private struct TrailingOpenParagraphRegion {
    let paragraphText: String
    let paragraphChars: [Character]
    /// Exact index in `display` corresponding to each character in `paragraphChars` (newlines map to line end).
    let displayIndices: [String.Index]
    /// Exact index in `display` right after the last non-whitespace character of the open paragraph.
    let insertIndex: String.Index
    /// 0-based line index of the first line of this open paragraph in `display`.
    let firstLineIndex: Int
    /// Active container stack owning this open paragraph.
    let activeContainers: [MarkdownContainerScanner.Container]
    /// Character offset inside `paragraphChars` of an unterminated Setext `-`/`=` underline to escape, if any.
    let setextEscapeCharOffset: Int?
}

private func trailingOpenParagraphRegion(in source: String) -> TrailingOpenParagraphRegion? {
    let utf8 = source.utf8
    let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
    guard !lines.isEmpty else { return nil }

    // A blank line at EOF (two trailing line endings or whitespace-only last line after `\n`)
    // permanently closes the preceding paragraph in CommonMark.
    if let last = lines.last {
        if last.hasNewline {
            // Check whether the final line itself was blank (e.g. `**bold\n\n`).
            let lastTrim = source[last.contentRange].trimmingCharacters(in: .whitespaces)
            if lastTrim.isEmpty { return nil }
            // Also check for an explicit blank line right after `last.end` when `source` ends with `\n\n`.
            if last.contentEnd == last.start { return nil }
        }
    }

    var scanner = MarkdownContainerScanner()
    var activeLines: [(range: Range<String.Index>, isSetextEscape: Bool)] = []
    var activeContainers: [MarkdownContainerScanner.Container] = []
    var activeFirstLineIndex = 0

    for idx in lines.indices {
        let line = lines[idx]
        let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
        let result = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)

        if result.kind == .paragraph {
            if result.containerChanged || activeLines.isEmpty {
                activeLines = [(result.innerStart..<line.contentEnd, false)]
                activeContainers = scanner.containers
                activeFirstLineIndex = idx
            } else {
                activeLines.append((result.innerStart..<line.contentEnd, false))
            }
        } else if idx == lines.count - 1,
                  !line.hasNewline,
                  !activeLines.isEmpty,
                  result.kind == .blank,
                  scanner.containers == activeContainers {
            // Unterminated trailing whitespace-only line (`**bold\n `, `**bold\n   `, `> **bold\n> `)
            // has NOT closed a blank line yet (the next character may continue the same paragraph, e.g.
            // `**bold\n a`); keep `activeLines` intact so synthetic `**` is never withdrawn mid-stream!
            continue
        } else if idx == lines.count - 1,
                  !line.hasNewline,
                  !activeLines.isEmpty,
                  result.kind == .heading,
                  result.innerStart < line.contentEnd,
                  (utf8[result.innerStart] == 0x2D || utf8[result.innerStart] == 0x3D) {
            // Unterminated Setext underline (`**bold\n-`, `**bold\n===`) stays part of the open paragraph.
            activeLines.append((result.innerStart..<line.contentEnd, true))
        } else {
            activeLines.removeAll(keepingCapacity: true)
            activeContainers.removeAll(keepingCapacity: true)
        }
    }

    guard !activeLines.isEmpty, scanner.openFence == nil else { return nil }

    // Trim trailing horizontal whitespace on the final line so synthetic `**` inserts before trailing spaces/tabs/newline.
    var lastRange = activeLines[activeLines.count - 1].range
    var trimmedEnd = lastRange.upperBound
    while trimmedEnd > lastRange.lowerBound {
        let prev = source.index(before: trimmedEnd)
        let ch = source[prev]
        if ch == " " || ch == "\t" {
            trimmedEnd = prev
        } else {
            break
        }
    }
    while trimmedEnd == lastRange.lowerBound && activeLines.count > 1 {
        activeLines.removeLast()
        lastRange = activeLines[activeLines.count - 1].range
        trimmedEnd = lastRange.upperBound
        while trimmedEnd > lastRange.lowerBound {
            let prev = source.index(before: trimmedEnd)
            let ch = source[prev]
            if ch == " " || ch == "\t" {
                trimmedEnd = prev
            } else {
                break
            }
        }
    }
    guard trimmedEnd > lastRange.lowerBound else { return nil }
    activeLines[activeLines.count - 1].range = lastRange.lowerBound..<trimmedEnd

    var paragraphText = ""
    var paragraphChars: [Character] = []
    var displayIndices: [String.Index] = []
    var setextEscapeCharOffset: Int?

    for (lineOffset, entry) in activeLines.enumerated() {
        if lineOffset > 0 {
            paragraphText.append("\n")
            paragraphChars.append("\n")
            displayIndices.append(entry.range.lowerBound)
        }
        if entry.isSetextEscape {
            setextEscapeCharOffset = paragraphChars.count
        }
        var cursor = entry.range.lowerBound
        while cursor < entry.range.upperBound {
            let ch = source[cursor]
            paragraphText.append(ch)
            paragraphChars.append(ch)
            displayIndices.append(cursor)
            cursor = source.index(after: cursor)
        }
    }

    return TrailingOpenParagraphRegion(
        paragraphText: paragraphText,
        paragraphChars: paragraphChars,
        displayIndices: displayIndices,
        insertIndex: trimmedEnd,
        firstLineIndex: activeFirstLineIndex,
        activeContainers: activeContainers,
        setextEscapeCharOffset: setextEscapeCharOffset
    )
}

/// Extracts the full character array of the same active paragraph from `authoritativeSource`
/// (ensuring `region.paragraphChars` is its exact prefix so every character offset matches 1-to-1).
private func authoritativeParagraphChars(
    display: String,
    region: TrailingOpenParagraphRegion,
    authoritativeSource: String
) -> (chars: [Character], lastLineHasNewline: Bool)? {
    let authDisplay = normalizeChatMarkdown(authoritativeSource)
    guard authDisplay.utf8.count > display.utf8.count, authDisplay.hasPrefix(display) else {
        return nil
    }
    let authUtf8 = authDisplay.utf8
    let authLines = ChatMarkdownBlockSplitter.scanLines(authUtf8)
    guard region.firstLineIndex < authLines.count else { return nil }

    var scanner = MarkdownContainerScanner()
    var paraChars: [Character] = []
    var inTargetParagraph = false
    var lastLineHasNewline = false

    for idx in authLines.indices {
        let line = authLines[idx]
        let nextRange = (idx + 1 < authLines.count) ? authLines[idx + 1].contentRange : nil
        let result = scanner.advanceLine(in: authUtf8, range: line.contentRange, nextLineRange: nextRange)

        if idx < region.firstLineIndex { continue }
        if idx == region.firstLineIndex {
            guard result.kind == .paragraph, scanner.containers == region.activeContainers else {
                return nil
            }
            inTargetParagraph = true
            paraChars.append(contentsOf: authDisplay[result.innerStart..<line.contentEnd])
            lastLineHasNewline = line.hasNewline
        } else if inTargetParagraph {
            guard result.kind == .paragraph,
                  !result.containerChanged,
                  scanner.containers == region.activeContainers else {
                break
            }
            paraChars.append("\n")
            paraChars.append(contentsOf: authDisplay[result.innerStart..<line.contentEnd])
            lastLineHasNewline = line.hasNewline
        }
    }

    guard inTargetParagraph, paraChars.starts(with: region.paragraphChars) else {
        return nil
    }
    return (paraChars, lastLineHasNewline)
}

/// Shared single-oracle closing-run validity check used by BOTH `analyzeUnclosedTrailingStrong` and
/// `isStrongOpenerConfirmedClosedInSameParagraph`:
/// Returns `true` iff the contiguous `*` run starting at `runStart` in `authChars` (1) has a real
/// confirming `nextChar` (or `lastLineHasNewline` -> `"\n"`), (2) permanently satisfies CommonMark
/// §6.2 right-flanking + Rule 9 (`isClosingStarRunConfirmedSafe`), AND (3) actually closes the `**`
/// opener at `openerCharOffset` as strong emphasis in Apple Foundation's inline `cmark-gfm` parser
/// by `runEnd` (catching `openers_bottom` interactions such as `**foo*bar**** x** xx`, nested/re-opened
/// `**` runs such as `**bold!**x**y** xx`, and GFM autolinks swallowing `**xyz`).
private func isConfirmedStrongCloserRun(
    in authChars: [Character],
    lastLineHasNewline: Bool,
    openerCharOffset: Int,
    runStart: Int
) -> Bool {
    guard runStart > openerCharOffset + 2, runStart < authChars.count, authChars[runStart] == "*" else {
        return false
    }
    let authCount = authChars[runStart...].prefix { $0 == "*" }.count
    guard authCount >= 2 else { return false }
    let authEnd = runStart + authCount
    let prevChar = authChars[runStart - 1]
    // In Apple `cmark-gfm`, any `~+` run immediately after `*+` is transparent to `*+`'s
    // right-flanking/Rule-9 evaluation (`**a!**~~~a` folds on `~..~~~`, then un-folds on `a`!),
    // so advance past any `~+` run to find the true confirming successor character.
    var checkEnd = authEnd
    while checkEnd < authChars.count && authChars[checkEnd] == "~" {
        checkEnd += 1
    }
    let nextChar: Character
    if checkEnd < authChars.count {
        nextChar = authChars[checkEnd]
    } else if lastLineHasNewline {
        nextChar = "\n"
    } else {
        return false
    }
    guard isClosingStarRunConfirmedSafe(
        openerLen: 2,
        openerBothFlanking: false,
        prevChar: prevChar,
        closeLen: authCount,
        nextChar: nextChar
    ) else {
        return false
    }
    let inlineOptions = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .inlineOnlyPreservingWhitespace
    )
    // If `runStart` falls strictly inside a bare GFM autolink in the FULL authoritative token
    // (e.g. `**` inside `**https://a.co/?x=1.**!**y** xyz`), it is literal URL text rather than a
    // strong closing delimiter!
    var tokStart = runStart
    while tokStart > 0 && !authChars[tokStart - 1].isWhitespace && !authChars[tokStart - 1].isNewline {
        tokStart -= 1
    }
    var tokEnd = authEnd
    while tokEnd < authChars.count && !authChars[tokEnd].isWhitespace && !authChars[tokEnd].isNewline {
        tokEnd += 1
    }
    let fullTokenText = String(authChars[tokStart..<tokEnd])
    let mayHaveAngleAutolink = fullTokenText.contains("<") && fullTokenText.contains(">")
    if (mayContainGFMAutolink(fullTokenText) || mayHaveAngleAutolink),
       let parsedFullToken = try? AttributedString(
           markdown: fullTokenText,
           options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace, appliesSourcePositionAttributes: true)
       ) {
        // Reject `*` runs strictly inside a Foundation-parsed CommonMark `<...>` angle-bracket
        // autolink (e.g. `**` inside `**<https://a.co/x**&copy;>** xyz`) via exact source offsets!
        if mayHaveAngleAutolink,
           isOffsetInsideParsedAngleAutolink(
               runStart,
               in: authChars,
               tokenStart: tokStart,
               tokenEnd: tokEnd,
               parsed: parsedFullToken
           ) {
            return false
        }
        let fullTokenLinks: [[Character]] = parsedFullToken.runs.compactMap { run in
            guard run.link != nil else { return nil }
            return Array(parsedFullToken[run.range].characters)
        }
        if let linkSpan = lastParsedGFMLinkSpan(
            in: authChars,
            tokenStart: tokStart,
            tokenEnd: tokEnd,
            parsedLinks: fullTokenLinks
        ) {
            if linkSpan.start <= runStart && runStart < linkSpan.end {
                return false
            }
            // If `runStart` sits in the stripped tail right after a bare GFM autolink AND Apple
            // Foundation extends that bare `.link` at ANY future prefix in `(authEnd + 1)...tokEnd`
            // (e.g. `...**.&` before `;` arrives in `.&amp;`, or a paired `)` closing an earlier `(`,
            // or promotion to `<...>` angle-bracket autolink with decoded entities, or a future `"y"`
            // when the bare-URL token reaches EOF without trailing whitespace/newline),
            // an intermediate streaming prefix will swallow `runStart` back into the URL — so
            // `runStart` is NOT a stable permanent closer!
            if runStart >= linkSpan.end {
                let tokenTerminatedByBoundary = tokEnd < authChars.count || lastLineHasNewline
                let tokenSlice = Array(authChars[tokStart..<tokEnd])
                let probeChars = tokenTerminatedByBoundary ? tokenSlice : (tokenSlice + ["y"])
                if authEnd - tokStart < probeChars.count,
                   bareLinkExtendsInAuthoritativeToken(
                       tokenChars: probeChars,
                       bareLinkStart: linkSpan.start - tokStart,
                       currentLinkEnd: linkSpan.end - tokStart,
                       from: authEnd - tokStart
                   ) {
                    return false
                }
            }
        }
    }
    var prefixText = String(authChars[..<checkEnd])
    prefixText.append(nextChar)
    var escapedPrefix = ""
    escapedPrefix.reserveCapacity(prefixText.utf8.count + 2)
    if openerCharOffset > 0 {
        escapedPrefix.append(contentsOf: authChars[..<openerCharOffset])
    }
    escapedPrefix.append("\\*\\*")
    escapedPrefix.append(contentsOf: authChars[(openerCharOffset + 2)..<checkEnd])
    escapedPrefix.append(nextChar)
    guard let prefixAttr = try? AttributedString(markdown: prefixText, options: inlineOptions),
          let escapedAttr = try? AttributedString(markdown: escapedPrefix, options: inlineOptions) else {
        return false
    }
    return strongCharacterCount(in: prefixAttr) > strongCharacterCount(in: escapedAttr)
}

/// Verifies that the unclosed `**` opener at `openerCharOffset` is genuinely closed by a confirmed
/// `*` run (using the exact same `isConfirmedStrongCloserRun` oracle as `analyzeUnclosedTrailingStrong`)
/// inside the **exact same paragraph** in `authoritativeSource`. Guarantees synthetic `**` can NEVER be
/// withdrawn mid-stream on `\n\n`, invalid intermediate `*` runs (`**bold****x** xx`, `**foo!**x**** x`),
/// or paragraph end (§5.7 + §4.1.2).
private func isStrongOpenerConfirmedClosedInSameParagraph(
    authChars: [Character],
    lastLineHasNewline: Bool,
    openerCharOffset: Int
) -> Bool {
    guard openerCharOffset + 2 < authChars.count,
          authChars[openerCharOffset] == "*",
          authChars[openerCharOffset + 1] == "*" else {
        return false
    }

    let authText = String(authChars)
    let authInsideBareLink: [Bool]? = mayContainGFMAutolink(authText)
        ? bareGFMLinkCharMask(in: authChars)
        : nil

    var index = openerCharOffset + 2
    var sawContent = false
    while index < authChars.count {
        if authInsideBareLink?[index] == true {
            sawContent = true
            index += 1
            continue
        }
        let ch = authChars[index]
        let next = index + 1
        if ch == "\\", next < authChars.count {
            sawContent = true
            index = next + 1
            continue
        }
        if ch == "`" {
            if let end = scanCodeSpan(in: authChars, from: index) {
                sawContent = true
                index = end
            } else {
                sawContent = true
                while index < authChars.count && authChars[index] == "`" { index += 1 }
            }
            continue
        }
        if ch == "]" && next < authChars.count && authChars[next] == "(" {
            if let linkScan = scanInlineLinkDestination(in: authChars, openParenIndex: next),
               linkScan.isComplete {
                sawContent = true
                index = linkScan.end
                continue
            }
            sawContent = true
            index = next
            continue
        }
        if ch == "<", let spanEnd = scanAngleBracketProtectedSpan(in: authChars, from: index) {
            sawContent = true
            index = spanEnd
            continue
        }
        if ch == "*" {
            let count = authChars[index...].prefix { $0 == "*" }.count
            let end = index + count
            if count >= 2, sawContent,
               isConfirmedStrongCloserRun(
                   in: authChars,
                   lastLineHasNewline: lastLineHasNewline,
                   openerCharOffset: openerCharOffset,
                   runStart: index
               ) {
                return true
            }
            sawContent = true
            index = end
            continue
        }
        if !ch.isWhitespace && !ch.isNewline {
            sawContent = true
        }
        index = next
    }
    return false
}

private struct UnclosedStrongPlan {
    let openerCharOffset: Int
    let escapeCharOffsets: [Int]
    let hasOddTrailingBackslash: Bool
}

private func analyzeUnclosedTrailingStrong(
    in characters: [Character],
    authChars: [Character],
    authLastLineHasNewline: Bool
) -> UnclosedStrongPlan? {
    guard characters.count >= 3 else { return nil }

    let displayText = String(characters)
    let insideBareLink: [Bool]? = mayContainGFMAutolink(displayText)
        ? bareGFMLinkCharMask(in: characters)
        : nil

    var index = 0
    var strongOpener: Int?
    var unclosedInnerItalics: [Int] = []
    var nonClosingInnerStrongOffsets: [Int] = []
    var trailingStarRunStart: Int?
    var inOpenAuthCodeSpan = false

    while index < characters.count {
        if insideBareLink?[index] == true {
            index += 1
            continue
        }
        let character = characters[index]
        let next = index + 1

        if character == "\\", next < characters.count {
            index = next + 1
            continue
        }

        if character == "`" {
            if let end = scanCodeSpan(in: characters, from: index) {
                index = end
            } else if scanCodeSpan(in: authChars, from: index) != nil {
                // This backtick opener closes later in `authChars`, so the entire remaining tail of
                // `characters` lies inside that open code span: leave inner delimiters untouched here
                // so `trailingInlineDelimiterTransform` stabilizes them once without double-escaping.
                inOpenAuthCodeSpan = true
                break
            } else {
                // Unclosed backtick run inside open strong (`**bold\``, `**bold \`code`): skip the
                // entire unmatched backtick run so we never step into the middle of ```` ``` ````.
                while index < characters.count && characters[index] == "`" { index += 1 }
            }
            continue
        }

        if character == "]" && next < characters.count && characters[next] == "(" {
            if let linkScan = scanInlineLinkDestination(in: characters, openParenIndex: next),
               linkScan.isComplete {
                index = linkScan.end
                continue
            }
            index = next
            continue
        }

        if character == "<", let spanEnd = scanAngleBracketProtectedSpan(in: characters, from: index) {
            index = spanEnd
            continue
        }

        if character == "*" {
            let count = characters[index...].prefix { $0 == "*" }.count
            let end = index + count
            let before: Character? = index > 0 ? characters[index - 1] : nil
            let after: Character? = end < characters.count ? characters[end] : nil
            let beforeWs = before.map { $0.isWhitespace || $0.isNewline } ?? true
            let afterWs = after.map { $0.isWhitespace || $0.isNewline } ?? true
            let beforePunct = before.map { $0.isPunctuation || isASCIIPunctuation($0) } ?? false
            let afterPunct = after.map { $0.isPunctuation || isASCIIPunctuation($0) } ?? false
            let leftFlanking = !afterWs && (!afterPunct || beforeWs || beforePunct)
            let rightFlanking = !beforeWs && (!beforePunct || afterWs || afterPunct)

            if strongOpener == nil {
                // Only stabilize non-intraword left-flanking `**` openers (`leftFlanking && !rightFlanking`,
                // matching CommonMark §6.2 & Android): intraword `foo**baz` is subject to Rule 9 and
                // must never receive synthetic closing `**`.
                if count == 2, leftFlanking && !rightFlanking {
                    strongOpener = index
                    unclosedInnerItalics.removeAll(keepingCapacity: true)
                    nonClosingInnerStrongOffsets.removeAll(keepingCapacity: true)
                }
            } else if end == characters.count {
                // Trailing `*` run at the very end of the open strong span:
                // Close `strongOpener` ONLY when `count >= 2` AND the exact same authoritative
                // closing-run oracle confirms this run actually closes `strongOpener` (preventing
                // premature withdrawal on intermediate non-closing runs like `**bold****x** xx` or
                // `**foo!**x**** x`!).
                if let opener = strongOpener,
                   count >= 2,
                   isConfirmedStrongCloserRun(
                       in: authChars,
                       lastLineHasNewline: authLastLineHasNewline,
                       openerCharOffset: opener,
                       runStart: index
                   ) {
                    strongOpener = nil
                    unclosedInnerItalics.removeAll(keepingCapacity: true)
                    nonClosingInnerStrongOffsets.removeAll(keepingCapacity: true)
                } else {
                    trailingStarRunStart = index
                }
            } else {
                // Interior `*` run while `strongOpener != nil`.
                if count >= 2 {
                    if let opener = strongOpener,
                       isConfirmedStrongCloserRun(
                           in: authChars,
                           lastLineHasNewline: authLastLineHasNewline,
                           openerCharOffset: opener,
                           runStart: index
                       ) {
                        strongOpener = nil
                        unclosedInnerItalics.removeAll(keepingCapacity: true)
                        nonClosingInnerStrongOffsets.removeAll(keepingCapacity: true)
                    } else {
                        // Non-closing interior `**`+ inside open strong (`**bold****x** xx`,
                        // `**foo!**x**** x`, `**bold **x**`): escape all `*`s in this run so
                        // synthetic closing `**` stays intact until the real confirmed closer arrives.
                        for offset in index..<end {
                            nonClosingInnerStrongOffsets.append(offset)
                        }
                    }
                } else if count == 1 {
                    if !unclosedInnerItalics.isEmpty && rightFlanking {
                        unclosedInnerItalics.removeLast()
                    } else if leftFlanking {
                        unclosedInnerItalics.append(index)
                    } else if rightFlanking {
                        // Standalone right-flanking `*` inside open strong (`1*.` in
                        // `**ftp://a.co/?x=1*.*&amp;`): escape it so it cannot prematurely consume
                        // 1 star of the opening `**` or break synthetic `**`!
                        nonClosingInnerStrongOffsets.append(index)
                    }
                }
            }
            index = end
            continue
        }

        index = next
    }

    guard let opener = strongOpener, opener + 2 < characters.count else { return nil }
    let trailing = characters[(opener + 2)...]
    guard trailing.contains(where: { !$0.isWhitespace && !$0.isNewline }) else { return nil }

    var escapeOffsets = nonClosingInnerStrongOffsets
    if !unclosedInnerItalics.isEmpty {
        escapeOffsets.append(contentsOf: unclosedInnerItalics)
    }
    if let trailStarStart = trailingStarRunStart {
        for offset in trailStarStart..<characters.count {
            escapeOffsets.append(offset)
        }
    }

    // Apple Foundation's `cmark-gfm` strikethrough extension treats a trailing `~` run preceded by
    // whitespace/newline (`**foo ~**`, `**foo ~~**`, `**foo\n~**`) as a left-flanking `~` delimiter
    // that prevents the immediately following synthetic `**` from closing strong emphasis — and a
    // trailing `~`/`~~` matching an earlier unclosed `~`/`~~` BEFORE `opener` (`~pre **ftp://a.co/x<~`)
    // cross-pairs `<del>` over `opener` before a longer `~~~+` run finishes! Escaping that trailing
    // `~` run keeps bold active continuously with zero withdrawal.
    if !inOpenAuthCodeSpan && characters.last == "~" {
        var tildeStart = characters.count
        while tildeStart > opener + 2 && characters[tildeStart - 1] == "~" {
            tildeStart -= 1
        }
        if tildeStart > opener + 2 {
            var leadingTildeBackslashes = 0
            var tbs = tildeStart
            while tbs > opener + 2 && characters[tbs - 1] == "\\" && insideBareLink?[tbs - 1] != true {
                leadingTildeBackslashes += 1
                tbs -= 1
            }
            if (leadingTildeBackslashes & 1) == 1 {
                // `\` escapes only the first `~` (`~pre **foo\~~` still has a live trailing `~`!).
                tildeStart += 1
            }
        }
        if tildeStart > opener + 2 && tildeStart < characters.count {
            let prev = characters[tildeStart - 1]
            let tildeLen = characters.count - tildeStart
            let matchesEarlierTildeBeforeOpener: Bool
            if tildeLen <= 2 {
                var found = false
                var scan = 0
                while scan < opener {
                    if insideBareLink?[scan] == true { scan += 1; continue }
                    if characters[scan] == "\\", scan + 1 < opener { scan += 2; continue }
                    if characters[scan] == "~" {
                        var runEnd = scan
                        while runEnd < opener && characters[runEnd] == "~" { runEnd += 1 }
                        if runEnd - scan <= 2 {
                            found = true
                            break
                        }
                        scan = runEnd
                        continue
                    }
                    scan += 1
                }
                matchesEarlierTildeBeforeOpener = found
            } else {
                matchesEarlierTildeBeforeOpener = false
            }
            if prev.isWhitespace || prev.isNewline || matchesEarlierTildeBeforeOpener {
                for offset in tildeStart..<characters.count {
                    escapeOffsets.append(offset)
                }
            }
        }
    }

    var trailingBackslashes = 0
    var backIndex = characters.count - 1
    while backIndex >= 0 && characters[backIndex] == "\\" && insideBareLink?[backIndex] != true {
        trailingBackslashes += 1
        if backIndex == 0 { break }
        backIndex -= 1
    }
    let hasOddTrailingBackslash = (trailingBackslashes & 1) == 1

    return UnclosedStrongPlan(
        openerCharOffset: opener,
        escapeCharOffsets: escapeOffsets,
        hasOddTrailingBackslash: hasOddTrailingBackslash
    )
}

private func strongCharacterCount(in attributed: AttributedString) -> Int {
    attributed.runs.reduce(into: 0) { count, run in
        if run.inlinePresentationIntent?.contains(.stronglyEmphasized) == true {
            count += attributed[run.range].characters.count
        }
    }
}

private struct MarkdownParagraphLine {
    let prefix: Substring
    let inner: Substring
    let newline: Substring
    let innerIndent: Int
    let chars: [Character]
}

private func isASCIIPunctuation(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1,
          let scalar = character.unicodeScalars.first?.value else {
        return false
    }
    return (0x21...0x2F).contains(scalar)
        || (0x3A...0x40).contains(scalar)
        || (0x5B...0x60).contains(scalar)
        || (0x7B...0x7E).contains(scalar)
}

private func isASCIIControl(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1,
          let scalar = character.unicodeScalars.first?.value else {
        return false
    }
    return scalar <= 0x1F || scalar == 0x7F
}

private func isASCIILetter(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1,
          let scalar = character.unicodeScalars.first?.value else {
        return false
    }
    return (0x41...0x5A).contains(scalar) || (0x61...0x7A).contains(scalar)
}

private func isASCIIDigit(_ character: Character) -> Bool {
    guard character.unicodeScalars.count == 1,
          let scalar = character.unicodeScalars.first?.value else {
        return false
    }
    return (0x30...0x39).contains(scalar)
}

private func isMarkdownHorizontalSpace(_ character: Character) -> Bool {
    character == " " || character == "\t"
}

private func isMarkdownWhitespace(_ character: Character) -> Bool {
    character == " " || character == "\t" || character == "\n" || character == "\r"
}

/// Scans a CommonMark code span starting at `start` (`characters[start] == "`"`).
/// Backslashes are literal inside code spans; returns the index immediately after the matching closing run.
private func scanCodeSpan(in characters: [Character], from start: Int) -> Int? {
    let tickCount = characters[start...].prefix { $0 == "`" }.count
    var scan = start + tickCount
    while scan < characters.count {
        if characters[scan] == "`" {
            let closeCount = characters[scan...].prefix { $0 == "`" }.count
            if closeCount == tickCount {
                return scan + closeCount
            }
            scan += closeCount
        } else {
            scan += 1
        }
    }
    return nil
}

private func normalizeMarkdownLinkLabel(_ characters: ArraySlice<Character>) -> String {
    var result: [Character] = []
    result.reserveCapacity(characters.count)
    var inSpace = true
    for ch in characters {
        if isMarkdownWhitespace(ch) || ch.isWhitespace {
            if !inSpace {
                result.append(" ")
                inSpace = true
            }
        } else {
            result.append(ch)
            inSpace = false
        }
    }
    if result.last == " " {
        result.removeLast()
    }
    return String(result).lowercased()
}

/// Invariant projection `g(s)` for CJK strong normalization: since normalization only ever inserts
/// `" "` immediately after `"**"`, `g(normalized(s)) == g(s)` always holds. Comparing candidate
/// reference keys under `g` prevents both losing an existing target and creating a spurious target
/// when a definition already contains a space after `"**"`.
private func stripSpacesAfterDoubleStar(_ normalizedLabel: String) -> String {
    guard normalizedLabel.contains("** ") else { return normalizedLabel }
    let chars = Array(normalizedLabel)
    var out: [Character] = []
    out.reserveCapacity(chars.count)
    var i = 0
    while i < chars.count {
        let ch = chars[i]
        out.append(ch)
        if ch == "*" && out.count >= 2 && out[out.count - 2] == "*" {
            while i + 1 < chars.count && chars[i + 1] == " " {
                i += 1
            }
        }
        i += 1
    }
    return String(out)
}

/// Scans a CommonMark reference link label `[...]` (including collapsed `[]`) starting at
/// `characters[openBracketIndex] == "["`. Returns the index of the closing `]`, or `nil`.
private func scanReferenceLinkLabelEnd(
    in characters: [Character],
    from openBracketIndex: Int,
    stopAtUnescapedPipe: Bool = false
) -> Int? {
    guard openBracketIndex < characters.count, characters[openBracketIndex] == "[" else { return nil }
    var cursor = openBracketIndex + 1
    if cursor < characters.count && characters[cursor] == "]" {
        return cursor // collapsed `[]`
    }
    var length = 0
    var hasNonWhitespace = false
    while cursor < characters.count && length <= 999 {
        let ch = characters[cursor]
        if stopAtUnescapedPipe && ch == "|" {
            return nil
        }
        if ch == "\\", cursor + 1 < characters.count, isASCIIPunctuation(characters[cursor + 1]) {
            hasNonWhitespace = true
            length += 2
            cursor += 2
            continue
        }
        if ch == "[" {
            return nil
        }
        if ch == "]" {
            return hasNonWhitespace ? cursor : nil
        }
        if !isMarkdownWhitespace(ch) && !ch.isWhitespace {
            hasNonWhitespace = true
        }
        length += 1
        cursor += 1
    }
    return nil
}

/// Parses a CommonMark link destination (`<...>` or bare destination with balanced parentheses and escapes).
/// When a bare destination terminates at an unmatched `)` (closing an enclosing inline link), `closedOuterParen` is `true`
/// and `end` points at that closing `)`.
private func parseMarkdownLinkDestination(
    in characters: [Character],
    from start: Int,
    stopAtUnescapedPipe: Bool = false
) -> (end: Int, closedOuterParen: Bool)? {
    guard start < characters.count else { return nil }
    if characters[start] == "<" {
        var cursor = start + 1
        while cursor < characters.count {
            let ch = characters[cursor]
            if stopAtUnescapedPipe && ch == "|" {
                return nil
            }
            if ch == "\\", cursor + 1 < characters.count, isASCIIPunctuation(characters[cursor + 1]) {
                cursor += 2
                continue
            }
            if ch == ">" {
                return (end: cursor + 1, closedOuterParen: false)
            }
            if ch == "<" || ch == "\n" || ch == "\r" {
                return nil
            }
            cursor += 1
        }
        return nil
    }

    var cursor = start
    var parenDepth = 0
    while cursor < characters.count {
        let ch = characters[cursor]
        if stopAtUnescapedPipe && ch == "|" {
            return nil
        }
        if ch == "\\", cursor + 1 < characters.count, isASCIIPunctuation(characters[cursor + 1]) {
            cursor += 2
            continue
        }
        if isMarkdownWhitespace(ch) || isASCIIControl(ch) {
            break
        }
        if ch == "(" {
            parenDepth += 1
            if parenDepth > 32 { return nil }
            cursor += 1
        } else if ch == ")" {
            if parenDepth == 0 {
                guard cursor > start else { return nil }
                return (end: cursor, closedOuterParen: true)
            }
            parenDepth -= 1
            cursor += 1
        } else {
            cursor += 1
        }
    }
    guard cursor > start, parenDepth == 0 else { return nil }
    return (end: cursor, closedOuterParen: false)
}

private func parseMarkdownLinkTitle(
    in characters: [Character],
    from start: Int,
    allowLineBreaks: Bool,
    stopAtUnescapedPipe: Bool = false
) -> Int? {
    guard start < characters.count else { return nil }
    let opener = characters[start]
    let closer: Character
    switch opener {
    case "\"": closer = "\""
    case "'": closer = "'"
    case "(": closer = ")"
    default: return nil
    }

    var cursor = start + 1
    while cursor < characters.count {
        let ch = characters[cursor]
        if stopAtUnescapedPipe && ch == "|" {
            return nil
        }
        if ch == "\\", cursor + 1 < characters.count, isASCIIPunctuation(characters[cursor + 1]) {
            cursor += 2
            continue
        }
        if ch == "\n" || ch == "\r" {
            guard allowLineBreaks else { return nil }
        } else if opener == "(" && ch == "(" {
            return nil
        } else if ch == closer {
            return cursor + 1
        }
        cursor += 1
    }
    return nil
}

/// Scans an inline link/image destination (`(...)` immediately after `]`), supporting `<...>` targets,
/// backslash escapes (`\)`), nested balanced parentheses (`(v)`), whitespace, and optional titles.
private func scanInlineLinkDestination(
    in characters: [Character],
    openParenIndex: Int,
    stopAtUnescapedPipe: Bool = false
) -> (end: Int, isComplete: Bool)? {
    guard openParenIndex < characters.count, characters[openParenIndex] == "(" else { return nil }
    var cursor = openParenIndex + 1
    while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
        cursor += 1
    }
    if cursor < characters.count && characters[cursor] == ")" {
        return (end: cursor + 1, isComplete: true)
    }
    guard let dest = parseMarkdownLinkDestination(
        in: characters,
        from: cursor,
        stopAtUnescapedPipe: stopAtUnescapedPipe
    ) else {
        return nil
    }
    if dest.closedOuterParen {
        return (end: dest.end + 1, isComplete: true)
    }
    cursor = dest.end
    let afterDest = cursor
    while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
        cursor += 1
    }
    if cursor < characters.count && characters[cursor] == ")" {
        return (end: cursor + 1, isComplete: true)
    }
    if cursor > afterDest,
       let titleEnd = parseMarkdownLinkTitle(
           in: characters,
           from: cursor,
           allowLineBreaks: true,
           stopAtUnescapedPipe: stopAtUnescapedPipe
       ) {
        cursor = titleEnd
        while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
            cursor += 1
        }
        if cursor < characters.count && characters[cursor] == ")" {
            return (end: cursor + 1, isComplete: true)
        }
    }
    return (end: afterDest, isComplete: false)
}

/// Scans a CommonMark URI/email autolink (`<https://...>`, `<user@host>`) or raw HTML tag/comment/instruction
/// starting at `start` (`characters[start] == "<"`), while avoiding false positives on bare `<` comparisons.
private func scanAngleBracketProtectedSpan(in characters: [Character], from start: Int) -> Int? {
    guard start + 2 < characters.count, characters[start] == "<" else { return nil }
    let first = characters[start + 1]

    // 1. URI autolink: `<scheme:rest>`
    if isASCIILetter(first) {
        var cursor = start + 2
        var schemeLen = 1
        while cursor < characters.count && schemeLen < 32 {
            let ch = characters[cursor]
            if isASCIILetter(ch) || isASCIIDigit(ch) || ch == "+" || ch == "-" || ch == "." {
                schemeLen += 1
                cursor += 1
            } else {
                break
            }
        }
        if schemeLen >= 2, cursor < characters.count, characters[cursor] == ":" {
            cursor += 1
            while cursor < characters.count {
                let ch = characters[cursor]
                if ch == ">" {
                    return cursor + 1
                }
                if ch == "<" || isMarkdownWhitespace(ch) || isASCIIControl(ch) {
                    break
                }
                cursor += 1
            }
        }
    }

    // 2. Email autolink: `<local@domain>`
    do {
        var cursor = start + 1
        var atCount = 0
        var beforeAt = 0
        var afterAt = 0
        var valid = true
        while cursor < characters.count {
            let ch = characters[cursor]
            if ch == ">" {
                if valid && atCount == 1 && beforeAt > 0 && afterAt > 0 {
                    return cursor + 1
                }
                break
            }
            if ch == "<" || isMarkdownWhitespace(ch) || isASCIIControl(ch) {
                valid = false
                break
            }
            if ch == "@" {
                atCount += 1
                if atCount > 1 {
                    valid = false
                    break
                }
            } else if atCount == 0 {
                beforeAt += 1
            } else {
                afterAt += 1
            }
            cursor += 1
        }
    }

    // 3. Raw HTML constructs (comments, instructions, CDATA, declarations, open/close tags).
    if first == "!" {
        if start + 3 < characters.count,
           characters[start + 2] == "-",
           characters[start + 3] == "-" {
            var cursor = start + 4
            while cursor + 2 < characters.count {
                if characters[cursor] == "-" && characters[cursor + 1] == "-" && characters[cursor + 2] == ">" {
                    return cursor + 3
                }
                cursor += 1
            }
            return nil
        }
        let cdataPrefix: [Character] = ["<", "!", "[", "C", "D", "A", "T", "A", "["]
        if start + cdataPrefix.count <= characters.count,
           Array(characters[start..<(start + cdataPrefix.count)]) == cdataPrefix {
            var cursor = start + cdataPrefix.count
            while cursor + 2 < characters.count {
                if characters[cursor] == "]" && characters[cursor + 1] == "]" && characters[cursor + 2] == ">" {
                    return cursor + 3
                }
                cursor += 1
            }
            return nil
        }
        if start + 2 < characters.count, isASCIILetter(characters[start + 2]) {
            var cursor = start + 3
            while cursor < characters.count {
                if characters[cursor] == ">" { return cursor + 1 }
                cursor += 1
            }
        }
        return nil
    }

    if first == "?" {
        var cursor = start + 2
        while cursor + 1 < characters.count {
            if characters[cursor] == "?" && characters[cursor + 1] == ">" {
                return cursor + 2
            }
            cursor += 1
        }
        return nil
    }

    if first == "/" {
        guard start + 2 < characters.count, isASCIILetter(characters[start + 2]) else { return nil }
        var cursor = start + 3
        while cursor < characters.count {
            let ch = characters[cursor]
            if isASCIILetter(ch) || isASCIIDigit(ch) || ch == "-" {
                cursor += 1
            } else {
                break
            }
        }
        while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
            cursor += 1
        }
        return (cursor < characters.count && characters[cursor] == ">") ? (cursor + 1) : nil
    }

    if isASCIILetter(first) {
        var cursor = start + 2
        while cursor < characters.count {
            let ch = characters[cursor]
            if isASCIILetter(ch) || isASCIIDigit(ch) || ch == "-" {
                cursor += 1
            } else {
                break
            }
        }
        while cursor < characters.count {
            let beforeSpace = cursor
            while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
                cursor += 1
            }
            guard cursor < characters.count else { return nil }
            if characters[cursor] == ">" {
                return cursor + 1
            }
            if characters[cursor] == "/" {
                if cursor + 1 < characters.count && characters[cursor + 1] == ">" {
                    return cursor + 2
                }
                return nil
            }
            guard cursor > beforeSpace else { return nil }
            let attrStart = characters[cursor]
            guard isASCIILetter(attrStart) || attrStart == "_" || attrStart == ":" else { return nil }
            cursor += 1
            while cursor < characters.count {
                let ch = characters[cursor]
                if isASCIILetter(ch) || isASCIIDigit(ch) || ch == "_" || ch == "." || ch == ":" || ch == "-" {
                    cursor += 1
                } else {
                    break
                }
            }
            let afterAttrName = cursor
            while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
                cursor += 1
            }
            if cursor < characters.count && characters[cursor] == "=" {
                cursor += 1
                while cursor < characters.count && isMarkdownWhitespace(characters[cursor]) {
                    cursor += 1
                }
                guard cursor < characters.count else { return nil }
                let quote = characters[cursor]
                if quote == "\"" || quote == "'" {
                    cursor += 1
                    while cursor < characters.count && characters[cursor] != quote {
                        cursor += 1
                    }
                    guard cursor < characters.count else { return nil }
                    cursor += 1
                } else {
                    let valStart = cursor
                    while cursor < characters.count {
                        let ch = characters[cursor]
                        if isMarkdownWhitespace(ch) || ch == "\"" || ch == "'" || ch == "="
                            || ch == "<" || ch == ">" || ch == "`" {
                            break
                        }
                        cursor += 1
                    }
                    guard cursor > valStart else { return nil }
                }
            } else {
                cursor = afterAttrName
            }
        }
    }

    return nil
}

private func parseLinkReferenceTitle(
    in lines: [MarkdownParagraphLine],
    startLine: Int,
    startChar: Int
) -> Int? {
    guard startLine < lines.count, startChar < lines[startLine].chars.count else { return nil }
    let opener = lines[startLine].chars[startChar]
    let closer: Character
    switch opener {
    case "\"": closer = "\""
    case "'": closer = "'"
    case "(": closer = ")"
    default: return nil
    }

    var lineIdx = startLine
    var charIdx = startChar + 1
    while lineIdx < lines.count {
        let lineChars = lines[lineIdx].chars
        while charIdx < lineChars.count {
            let ch = lineChars[charIdx]
            if ch == "\\", charIdx + 1 < lineChars.count, isASCIIPunctuation(lineChars[charIdx + 1]) {
                charIdx += 2
                continue
            }
            if opener == "(" && ch == "(" {
                return nil
            }
            if ch == closer {
                var tail = charIdx + 1
                while tail < lineChars.count && isMarkdownHorizontalSpace(lineChars[tail]) {
                    tail += 1
                }
                return tail == lineChars.count ? lineIdx : nil
            }
            charIdx += 1
        }
        lineIdx += 1
        charIdx = 0
    }
    return nil
}

/// Matches a CommonMark §4.7 link reference definition (`[label]: <dest>` / `[label]: bare-dest`,
/// including multiline `[multi\nline]: dest`, next-line destinations, and optional titles) at the
/// start of a container's paragraph-line run. Returns the number of lines consumed and normalized label, or `nil`.
private func matchLeadingLinkReferenceDefinition(
    in lines: [MarkdownParagraphLine],
    from startLine: Int
) -> (linesConsumed: Int, normalizedLabel: String)? {
    guard startLine < lines.count,
          lines[startLine].innerIndent <= 3,
          lines[startLine].chars.first == "[" else {
        return nil
    }

    var labelLine = startLine
    var labelChar = 1
    var hasNonWhitespace = false
    var labelLength = 0
    var rawLabelChars: [Character] = []
    var labelEnd: (line: Int, afterColon: Int)?

    labelScan: while labelLine < lines.count {
        let lineChars = lines[labelLine].chars
        while labelChar < lineChars.count {
            let ch = lineChars[labelChar]
            if ch == "\\", labelChar + 1 < lineChars.count, isASCIIPunctuation(lineChars[labelChar + 1]) {
                hasNonWhitespace = true
                labelLength += 2
                if labelLength > 999 { return nil }
                rawLabelChars.append(ch)
                rawLabelChars.append(lineChars[labelChar + 1])
                labelChar += 2
                continue
            }
            if ch == "[" {
                return nil
            }
            if ch == "]" {
                guard hasNonWhitespace,
                      labelLength <= 999,
                      labelChar + 1 < lineChars.count,
                      lineChars[labelChar + 1] == ":" else {
                    return nil
                }
                labelEnd = (line: labelLine, afterColon: labelChar + 2)
                break labelScan
            }
            if !isMarkdownWhitespace(ch) && !ch.isWhitespace {
                hasNonWhitespace = true
            }
            labelLength += 1
            if labelLength > 999 { return nil }
            rawLabelChars.append(ch)
            labelChar += 1
        }
        labelLength += 1
        if labelLength > 999 { return nil }
        rawLabelChars.append("\n")
        labelLine += 1
        labelChar = 0
    }

    guard let resolvedLabelEnd = labelEnd else { return nil }

    var destLine = resolvedLabelEnd.line
    var destChar = resolvedLabelEnd.afterColon
    while destChar < lines[destLine].chars.count && isMarkdownHorizontalSpace(lines[destLine].chars[destChar]) {
        destChar += 1
    }
    if destChar == lines[destLine].chars.count {
        destLine += 1
        guard destLine < lines.count else { return nil }
        destChar = 0
        while destChar < lines[destLine].chars.count && isMarkdownHorizontalSpace(lines[destLine].chars[destChar]) {
            destChar += 1
        }
        guard destChar < lines[destLine].chars.count else { return nil }
    }

    let destLineChars = lines[destLine].chars
    guard let dest = parseMarkdownLinkDestination(in: destLineChars, from: destChar),
          !dest.closedOuterParen else {
        return nil
    }

    var cursor = dest.end
    let hadSpace = cursor < destLineChars.count && isMarkdownHorizontalSpace(destLineChars[cursor])
    while cursor < destLineChars.count && isMarkdownHorizontalSpace(destLineChars[cursor]) {
        cursor += 1
    }

    let normalizedLabel = normalizeMarkdownLinkLabel(rawLabelChars[...])

    if cursor == destLineChars.count {
        if destLine + 1 < lines.count,
           let titleEndLine = parseLinkReferenceTitle(in: lines, startLine: destLine + 1, startChar: 0) {
            return (linesConsumed: titleEndLine - startLine + 1, normalizedLabel: normalizedLabel)
        }
        return (linesConsumed: destLine - startLine + 1, normalizedLabel: normalizedLabel)
    }

    guard hadSpace,
          let titleEndLine = parseLinkReferenceTitle(in: lines, startLine: destLine, startChar: cursor) else {
        return nil
    }
    return (linesConsumed: titleEndLine - startLine + 1, normalizedLabel: normalizedLabel)
}

private func appendNormalizedInlineLines(
    _ slice: ArraySlice<MarkdownParagraphLine>,
    punctuation: String,
    definedRefLabels: Set<String>,
    stopAtUnescapedPipe: Bool,
    into output: inout String
) {
    guard let firstLine = slice.first, let lastLine = slice.last else { return }
    output.append(contentsOf: firstLine.prefix)

    let characters: [Character]
    let breakReplacements: [Int: String]
    if slice.count == 1 {
        characters = firstLine.chars
        breakReplacements = [:]
    } else {
        var combined: [Character] = []
        var breaks: [Int: String] = [:]
        var previousLine: MarkdownParagraphLine?
        for line in slice {
            if let prev = previousLine {
                breaks[combined.count] = String(prev.newline) + String(line.prefix)
                combined.append("\n")
            }
            combined.append(contentsOf: line.chars)
            previousLine = line
        }
        characters = combined
        breakReplacements = breaks
    }

    func appendCharacters(_ range: Range<Int>, into target: inout String) {
        if breakReplacements.isEmpty {
            target.append(contentsOf: characters[range])
            return
        }
        for idx in range {
            if let replacement = breakReplacements[idx] {
                target.append(replacement)
            } else {
                target.append(characters[idx])
            }
        }
    }

    var openerIndex: Int?
    var strongHasCJK = false
    var bracketStack: [Int] = []
    var index = 0

    while index < characters.count {
        let character = characters[index]
        let next = index + 1

        if character == "\\", next < characters.count, characters[next] != "\n" {
            if openerIndex != nil, characters[next].unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
                strongHasCJK = true
            }
            appendCharacters(index..<(next + 1), into: &output)
            index = next + 1
            continue
        }

        if character == "`" {
            if let closeEnd = scanCodeSpan(in: characters, from: index) {
                appendCharacters(index..<closeEnd, into: &output)
                index = closeEnd
            } else {
                let tickCount = characters[index...].prefix { $0 == "`" }.count
                appendCharacters(index..<(index + tickCount), into: &output)
                index += tickCount
            }
            continue
        }

        if stopAtUnescapedPipe && character == "|" {
            openerIndex = nil
            strongHasCJK = false
            bracketStack.removeAll(keepingCapacity: true)
            appendCharacters(index..<next, into: &output)
            index = next
            continue
        }

        if (character == "!" && next < characters.count && characters[next] == "[") || character == "[" {
            let bracketIndex = character == "!" ? next : index
            if !definedRefLabels.isEmpty,
               let closeBracket = scanReferenceLinkLabelEnd(
                   in: characters,
                   from: bracketIndex,
                   stopAtUnescapedPipe: stopAtUnescapedPipe
               ),
               closeBracket > bracketIndex + 1 {
                let collisionKey = stripSpacesAfterDoubleStar(
                    normalizeMarkdownLinkLabel(characters[(bracketIndex + 1)..<closeBracket])
                )
                if definedRefLabels.contains(collisionKey) {
                    let afterClose = closeBracket + 1
                    let hasValidInlineTail = afterClose < characters.count
                        && characters[afterClose] == "("
                        && scanInlineLinkDestination(
                            in: characters,
                            openParenIndex: afterClose,
                            stopAtUnescapedPipe: stopAtUnescapedPipe
                        )?.isComplete == true
                    let secondBracketClose: Int? = (afterClose < characters.count && characters[afterClose] == "[")
                        ? scanReferenceLinkLabelEnd(
                            in: characters,
                            from: afterClose,
                            stopAtUnescapedPipe: stopAtUnescapedPipe
                        )
                        : nil
                    let isCollapsed = secondBracketClose == afterClose + 1
                    let hasValidFullRefLabel = (secondBracketClose ?? -1) > afterClose + 1
                    if isCollapsed, let secondClose = secondBracketClose {
                        // Preserve collapsed `[label][]` / `![label][]` reference key verbatim.
                        appendCharacters(index..<(secondClose + 1), into: &output)
                        index = secondClose + 1
                        continue
                    }
                    if !hasValidInlineTail && !hasValidFullRefLabel {
                        // Preserve shortcut `[label]` / `![label]` reference key verbatim
                        // (including fallback when followed by invalid `(...)` or unclosed `[`).
                        appendCharacters(index..<afterClose, into: &output)
                        index = afterClose
                        continue
                    }
                }
            }
            bracketStack.append(index)
            appendCharacters(index..<(bracketIndex + 1), into: &output)
            index = bracketIndex + 1
            continue
        }

        if character == "]" {
            if next < characters.count && characters[next] == "(",
               let linkScan = scanInlineLinkDestination(
                   in: characters,
                   openParenIndex: next,
                   stopAtUnescapedPipe: stopAtUnescapedPipe
               ) {
                if linkScan.isComplete, let bracketPos = bracketStack.popLast(), let opener = openerIndex, opener > bracketPos {
                    openerIndex = nil
                    strongHasCJK = false
                }
                appendCharacters(index..<linkScan.end, into: &output)
                index = linkScan.end
                continue
            }
            if !definedRefLabels.isEmpty && next < characters.count && characters[next] == "[",
               let secondClose = scanReferenceLinkLabelEnd(
                   in: characters,
                   from: next,
                   stopAtUnescapedPipe: stopAtUnescapedPipe
               ) {
                let isCollapsed = secondClose == next + 1
                let matchesDef = isCollapsed
                    || definedRefLabels.contains(
                        stripSpacesAfterDoubleStar(normalizeMarkdownLinkLabel(characters[(next + 1)..<secondClose]))
                    )
                if matchesDef {
                    if let bracketPos = bracketStack.popLast(), let opener = openerIndex, opener > bracketPos {
                        openerIndex = nil
                        strongHasCJK = false
                    }
                    appendCharacters(index..<(secondClose + 1), into: &output)
                    index = secondClose + 1
                    continue
                }
            }
            _ = bracketStack.popLast()
            appendCharacters(index..<next, into: &output)
            index = next
            continue
        }

        if character == "<",
           let spanEnd = scanAngleBracketProtectedSpan(in: characters, from: index) {
            appendCharacters(index..<spanEnd, into: &output)
            index = spanEnd
            continue
        }

        if character == "*" {
            let count = characters[index...].prefix { $0 == "*" }.count
            let end = index + count
            appendCharacters(index..<end, into: &output)
            if count == 2 {
                let before = index > 0 ? characters[index - 1] : nil
                let after = end < characters.count ? characters[end] : nil
                if openerIndex != nil, let before, let after, punctuation.contains(before),
                   after.isLetter || after.isNumber,
                   strongHasCJK {
                    output.append(" ")
                    openerIndex = nil
                    strongHasCJK = false
                } else if openerIndex != nil, let before, !before.isWhitespace,
                          after == nil || after?.isWhitespace == true || !punctuation.contains(before) ||
                              after.map(punctuation.contains) == true {
                    openerIndex = nil
                    strongHasCJK = false
                } else if after?.isWhitespace == false {
                    openerIndex = index
                    strongHasCJK = false
                }
            }
            index = end
            continue
        }

        if openerIndex != nil,
           character.unicodeScalars.contains(where: { (0x3400...0x9fff).contains($0.value) }) {
            strongHasCJK = true
        }
        appendCharacters(index..<next, into: &output)
        index = next
    }

    output.append(contentsOf: lastLine.newline)
}

/// Match the Android display normalization for strong text ending in CJK punctuation.
/// Shares `MarkdownContainerScanner` so fenced/indented code inside lists or blockquotes,
/// inline link/image destinations, link reference definitions and keys, autolinks, and code spans stay literal.
func normalizeChatMarkdown(_ source: String) -> String {
    let punctuation = "。，！？：；、）》】」』”’"
    guard source.contains("**"), source.contains(where: punctuation.contains) else { return source }

    enum NormalizedSegment {
        case literal(Substring)
        case paragraph([MarkdownParagraphLine])
        case singleInline(MarkdownParagraphLine, stopAtUnescapedPipe: Bool)
    }

    let utf8 = source.utf8
    let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
    var scanner = MarkdownContainerScanner()
    var segments: [NormalizedSegment] = []
    segments.reserveCapacity(lines.count)
    var paragraphLines: [MarkdownParagraphLine] = []

    func finishParagraph() {
        guard !paragraphLines.isEmpty else { return }
        segments.append(.paragraph(paragraphLines))
        paragraphLines.removeAll(keepingCapacity: true)
    }

    for idx in lines.indices {
        let line = lines[idx]
        let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
        let result = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)

        if result.isCode || result.kind == .blank || result.kind == .thematicBreak {
            finishParagraph()
            segments.append(.literal(source[line.start..<line.end]))
            continue
        }

        if result.kind == .paragraph {
            if result.containerChanged {
                finishParagraph()
            }
            paragraphLines.append(MarkdownParagraphLine(
                prefix: source[line.start..<result.innerStart],
                inner: source[result.innerStart..<line.contentEnd],
                newline: source[line.contentEnd..<line.end],
                innerIndent: result.innerIndent,
                chars: Array(source[result.innerStart..<line.contentEnd])
            ))
            continue
        }

        // Single-line inline blocks (.heading, .tableRow).
        finishParagraph()
        let singleLine = MarkdownParagraphLine(
            prefix: source[line.start..<result.innerStart],
            inner: source[result.innerStart..<line.contentEnd],
            newline: source[line.contentEnd..<line.end],
            innerIndent: result.innerIndent,
            chars: Array(source[result.innerStart..<line.contentEnd])
        )
        segments.append(.singleInline(singleLine, stopAtUnescapedPipe: result.kind == .tableRow))
    }
    finishParagraph()

    // Collect collision keys for all defined link reference labels across the entire document
    // (forward or backward refs) before normalizing inline segments so normalization neither
    // breaks an existing reference key nor collides an undefined label with a spaced definition.
    var definedRefLabels: Set<String> = []
    if source.contains("]:") {
        for segment in segments {
            guard case .paragraph(let pLines) = segment else { continue }
            var start = 0
            while start < pLines.count,
                  let match = matchLeadingLinkReferenceDefinition(in: pLines, from: start) {
                definedRefLabels.insert(stripSpacesAfterDoubleStar(match.normalizedLabel))
                start += match.linesConsumed
            }
        }
    }

    var output = ""
    output.reserveCapacity(source.utf8.count + 16)

    for segment in segments {
        switch segment {
        case .literal(let raw):
            output.append(contentsOf: raw)
        case .singleInline(let singleLine, let stopAtUnescapedPipe):
            appendNormalizedInlineLines(
                [singleLine][...],
                punctuation: punctuation,
                definedRefLabels: definedRefLabels,
                stopAtUnescapedPipe: stopAtUnescapedPipe,
                into: &output
            )
        case .paragraph(let pLines):
            var start = 0
            var consumedRefDef = false
            while start < pLines.count,
                  let match = matchLeadingLinkReferenceDefinition(in: pLines, from: start) {
                for lineIdx in start..<(start + match.linesConsumed) {
                    let defLine = pLines[lineIdx]
                    output.append(contentsOf: defLine.prefix)
                    output.append(contentsOf: defLine.inner)
                    output.append(contentsOf: defLine.newline)
                }
                start += match.linesConsumed
                consumedRefDef = true
            }
            while consumedRefDef && start < pLines.count && pLines[start].innerIndent >= 4 {
                let codeLine = pLines[start]
                output.append(contentsOf: codeLine.prefix)
                output.append(contentsOf: codeLine.inner)
                output.append(contentsOf: codeLine.newline)
                start += 1
            }
            if start < pLines.count {
                appendNormalizedInlineLines(
                    pLines[start...],
                    punctuation: punctuation,
                    definedRefLabels: definedRefLabels,
                    stopAtUnescapedPipe: false,
                    into: &output
                )
            }
        }
    }

    return output
}
