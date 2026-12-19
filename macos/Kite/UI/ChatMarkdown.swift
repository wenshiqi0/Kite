import SwiftUI

/// SwiftUI lays out each block from Foundation's Markdown parser.
struct ChatMarkdown: View, Equatable {
    let source: String
    var streaming = false
    var allowsAttachmentLinks = false
    var expandedSpacing = false
    var inspect: () -> Void = {}

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.allowsAttachmentLinks == rhs.allowsAttachmentLinks,
              lhs.expandedSpacing == rhs.expandedSpacing else { return false }
        if lhs.source == rhs.source && lhs.streaming == rhs.streaming { return true }
        return effectiveChatMarkdownSource(lhs.source, streaming: lhs.streaming)
            == effectiveChatMarkdownSource(rhs.source, streaming: rhs.streaming)
    }

    var body: some View {
        let rawDisplay = normalizeChatMarkdown(source)
        EquatableView(content: MarkdownDrawing(
            displaySource: effectiveChatMarkdownSource(source, streaming: streaming, normalized: rawDisplay),
            rawDisplaySource: rawDisplay,
            allowsAttachmentLinks: allowsAttachmentLinks,
            expandedSpacing: expandedSpacing,
            inspect: inspect
        ))
    }

    private struct MarkdownDrawing: View, Equatable {
        let displaySource: String
        let rawDisplaySource: String
        let allowsAttachmentLinks: Bool
        let expandedSpacing: Bool
        let inspect: () -> Void

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.displaySource == rhs.displaySource
                && lhs.allowsAttachmentLinks == rhs.allowsAttachmentLinks
                && lhs.expandedSpacing == rhs.expandedSpacing
        }

        var body: some View {
            let document = ChatMarkdownDocument.cached(
                effectiveSource: displaySource,
                rawDisplaySource: rawDisplaySource,
                allowsAttachmentLinks: allowsAttachmentLinks
            )
            VStack(alignment: .leading, spacing: expandedSpacing ? 21 : 9) {
                ForEach(document.sections) { section in
                    MarkdownBlocks(blocks: section.blocks, spacing: expandedSpacing ? 13 : 9, inspect: inspect)
                }
            }
            .chatTextActions(enabled: !document.blocks.isEmpty, inspect: inspect) { document.selectionText }
        }
    }
}

extension EnvironmentValues {
    @Entry var chatOnUserBubble = false
}

extension View {
    func chatTextActions(enabled: Bool = true, inspect: @escaping () -> Void = {}, text: @escaping () -> String) -> some View {
        modifier(ChatTextActions(enabled: enabled, inspect: inspect, text: text))
    }
}

private struct ChatTextActions: ViewModifier {
    let enabled: Bool
    let inspect: () -> Void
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
                    openPage(ChatReadingPage(title: tr("chat_select_text")) {
                        ChatTextSelectionView(text: value)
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
    struct Block: Identifiable {
        let id: Int
        let kind: PresentationIntent.Kind
        var text = AttributedString()
        var children: [Block] = []
        var taskChecked: Bool?
        var tableColumnWidths: [CGFloat] = []
        var tableNeedsViewer = false

        fileprivate mutating func append(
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

        fileprivate mutating func precomputeTableWidths() {
            if case .table(let columns) = kind {
                let table = ChatMarkdownTableData(columns: columns, rows: children)
                tableNeedsViewer = table.needsViewer
                if !tableNeedsViewer {
                    tableColumnWidths = MarkdownTable.measureColumnWidths(count: columns.count, rows: children)
                }
            }
            for index in children.indices {
                children[index].precomputeTableWidths()
            }
        }
    }

    struct Section: Identifiable {
        let id: Int
        let blocks: ArraySlice<Block>
    }

    private final class CachedDocument: NSObject {
        let document: ChatMarkdownDocument
        init(_ document: ChatMarkdownDocument) { self.document = document }
    }

    private static let documentCache: NSCache<NSString, CachedDocument> = {
        let cache = NSCache<NSString, CachedDocument>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    let blocks: [Block]
    let sections: [Section]

    var selectionText: String {
        blocks.map(\.selectionText).joined(separator: "\n\n")
    }

    static func cached(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool
    ) -> ChatMarkdownDocument {
        let prefix = allowsAttachmentLinks ? "1\u{0}" : "0\u{0}"
        let key: NSString
        if effectiveSource == rawDisplaySource {
            key = (prefix + effectiveSource) as NSString
        } else {
            key = (prefix + effectiveSource + "\u{0}" + rawDisplaySource) as NSString
        }
        if let hit = documentCache.object(forKey: key) {
            return hit.document
        }
        let document = ChatMarkdownDocument(
            effectiveSource: effectiveSource,
            rawDisplaySource: rawDisplaySource,
            allowsAttachmentLinks: allowsAttachmentLinks
        )
        let cost = max(64, effectiveSource.utf8.count * 4)
        documentCache.setObject(CachedDocument(document), forKey: key, cost: cost)
        return document
    }

    init(source: String, streaming: Bool = false, allowsAttachmentLinks: Bool = false) {
        let rawDisplay = normalizeChatMarkdown(source)
        let effective = effectiveChatMarkdownSource(source, streaming: streaming, normalized: rawDisplay)
        self.init(effectiveSource: effective, rawDisplaySource: rawDisplay, allowsAttachmentLinks: allowsAttachmentLinks)
    }

    init(effectiveSource: String, rawDisplaySource: String, allowsAttachmentLinks: Bool = false) {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .full, appliesSourcePositionAttributes: true
        )
        let parsed = (try? AttributedString(markdown: effectiveSource, options: options)) ?? AttributedString(rawDisplaySource)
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
        root.precomputeTableWidths()
        blocks = root.children
        sections = Self.buildSections(from: blocks)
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

private struct MarkdownBlocks: View {
    let blocks: ArraySlice<ChatMarkdownDocument.Block>
    var spacing: CGFloat = 9
    let inspect: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(blocks) { block in MarkdownBlock(block: block, inspect: inspect) }
        }
    }
}

private struct MarkdownBlock: View {
    let block: ChatMarkdownDocument.Block
    let inspect: () -> Void
    @Environment(\.chatOnUserBubble) private var onUserBubble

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
            MarkdownBlocks(blocks: block.children[...], inspect: inspect)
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
                        MarkdownBlocks(blocks: item.children[...], inspect: inspect)
                            .accessibilityElement(children: .contain)
                    }
                }
            }
        }
        .padding(.leading, 3)
    }

    private func code(language: String?) -> some View {
        let literal = String(block.text.characters).trimmingOneTrailingNewline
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
                    copyChatText(literal)
                } label: {
                    Image(systemName: "doc.on.doc").font(.caption)
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 22, cornerRadius: 6))
                .disabled(literal.isEmpty)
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
        .chatTextActions(inspect: inspect) { literal }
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
            : Self.measureColumnWidths(count: columns.count, rows: rows)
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

    fileprivate static func measureColumnWidths(count: Int, rows: [ChatMarkdownDocument.Block]) -> [CGFloat] {
        let minimumWidth: CGFloat = 48
        let maximumWidth: CGFloat = 340
        let calloutSize = NSFont.systemFontSize - 1
        let regular = NSFont.systemFont(ofSize: calloutSize)
        let semibold = NSFont.systemFont(ofSize: calloutSize, weight: .semibold)
        var widths = Array(repeating: minimumWidth, count: count)
        for row in rows {
            let font = row.kind == .tableHeaderRow ? semibold : regular
            for cell in row.children {
                guard case .tableCell(let index) = cell.kind, widths.indices.contains(index),
                      widths[index] < maximumWidth else { continue }
                let text = String(cell.text.characters.prefix(160)) as NSString
                let width = ceil(text.size(withAttributes: [.font: font]).width) + 14
                widths[index] = min(maximumWidth, max(width, widths[index]))
            }
        }

        // Reserve one point per separator and two for the border. Let short columns use
        // their measured width first, then share the remaining space among longer ones.
        let separatorsAndBorder = CGFloat(count + 1)
        var available = max(358 - separatorsAndBorder, 122 * CGFloat(count))
        var remainingColumns = count
        for width in widths.sorted() {
            let share = available / CGFloat(remainingColumns)
            if width > share { return widths.map { min($0, floor(share)) } }
            available -= width
            remainingColumns -= 1
        }
        return widths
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

/// Compute the effective Markdown text rendered on screen so phase flips without visible text changes keep view identity.
func effectiveChatMarkdownSource(_ source: String, streaming: Bool, normalized: String? = nil) -> String {
    let display = normalized ?? normalizeChatMarkdown(source)
    guard streaming else { return display }
    let start = display.range(of: "\n\n", options: .backwards)?.upperBound ?? display.startIndex
    let paragraph = display[start...]
    guard paragraph.hasPrefix("**"),
          let first = paragraph.dropFirst(2).first, !first.isWhitespace,
          !paragraph.dropFirst(2).contains("**") else {
        return display
    }
    let options = AttributedString.MarkdownParsingOptions(
        interpretedSyntax: .full, appliesSourcePositionAttributes: true
    )
    guard let parsed = try? AttributedString(markdown: display, options: options),
          parsed.runs.last?.presentationIntent?.components.last?.kind == .paragraph,
          (try? AttributedString(markdown: display + "**", options: options)) != nil else {
        return display
    }
    return display + "**"
}

/// Match the Android display normalization for strong text ending in CJK punctuation.
func normalizeChatMarkdown(_ source: String) -> String {
    let punctuation = "。，！？：；、）》】」』”’"
    guard source.contains("**"), source.contains(where: punctuation.contains) else { return source }

    let characters = Array(source)
    var output = ""
    var index = 0
    var lineStart = true
    var opener: Int?
    var inlineTicks = 0
    var fence: (marker: Character, length: Int)?

    while index < characters.count {
        if lineStart {
            var indentEnd = index
            while indentEnd < characters.count, characters[indentEnd] == " " { indentEnd += 1 }
            let indent = indentEnd - index
            if indent < 4, indentEnd < characters.count {
                let marker = characters[indentEnd]
                if marker == "`" || marker == "~" {
                    let length = characters[indentEnd...].prefix { $0 == marker }.count
                    if length >= 3, fence == nil || (fence?.marker == marker && length >= (fence?.length ?? 0)) {
                        fence = fence == nil ? (marker, length) : nil
                        let end = characters[index...].firstIndex(where: \.isNewline).map { $0 + 1 } ?? characters.count
                        output += String(characters[index..<end])
                        index = end
                        opener = nil
                        inlineTicks = 0
                        continue
                    }
                }
            }
            if fence != nil || indent >= 4 {
                let end = characters[index...].firstIndex(where: \.isNewline).map { $0 + 1 } ?? characters.count
                output += String(characters[index..<end])
                index = end
                opener = nil
                continue
            }
            lineStart = false
        }

        let character = characters[index]
        let next = index + 1
        if character.isNewline {
            lineStart = true
            if next < characters.count, characters[next].isNewline { opener = nil }
        } else if character == "\\", next < characters.count {
            output += String(characters[index...next])
            index = next + 1
            continue
        } else if character == "`" {
            let count = characters[index...].prefix { $0 == "`" }.count
            if inlineTicks == 0 { inlineTicks = count }
            else if inlineTicks == count { inlineTicks = 0 }
            output += String(characters[index..<(index + count)])
            index += count
            continue
        } else if inlineTicks == 0,
                  character == "<" || (character == "]" && next < characters.count && characters[next] == "("),
                  let end = characters[next...].firstIndex(of: character == "<" ? ">" : ")") {
            output += String(characters[index...end])
            index = end + 1
            continue
        } else if inlineTicks == 0, character == "*" {
            let count = characters[index...].prefix { $0 == "*" }.count
            let end = index + count
            output += String(characters[index..<end])
            if count == 2 {
                let before = index > 0 ? characters[index - 1] : nil
                let after = end < characters.count ? characters[end] : nil
                if let opening = opener, let before, let after, punctuation.contains(before),
                   after.isLetter || after.isNumber,
                   characters[(opening + 2)..<index].contains(where: { character in
                       character.unicodeScalars.contains { (0x3400...0x9fff).contains($0.value) }
                   }) {
                    output += " "
                    opener = nil
                } else if opener != nil, let before, !before.isWhitespace,
                          after == nil || after?.isWhitespace == true || !punctuation.contains(before) ||
                              after.map(punctuation.contains) == true {
                    opener = nil
                } else if after?.isWhitespace == false {
                    opener = index
                }
            }
            index = end
            continue
        }
        output.append(character)
        index = next
    }
    return output
}
