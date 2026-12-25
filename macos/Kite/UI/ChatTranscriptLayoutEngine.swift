import CoreGraphics
import Foundation

// MARK: - Content-Aware Row Height Estimation

/// Pure Swift, layout-constant-grounded height estimator for chat transcript rows.
/// Operates in a single allocation-free pass over text scalars so initial layout and
/// width recalculations stay fast even across thousands of offscreen rows.
enum ChatRowHeightEstimator {
    static let defaultContentWidth: CGFloat = 480
    static let minRowHeight: CGFloat = 24

    static let userBubbleMaxWidth: CGFloat = 340
    static let userBubbleHorizontalPadding: CGFloat = 24
    static let userBubbleVerticalPadding: CGFloat = 20

    static let assistantBubbleMaxWidth: CGFloat = 640
    static let assistantBubbleHorizontalPadding: CGFloat = 30
    static let assistantBubbleVerticalPadding: CGFloat = 22

    static let collapsedToolGroupHeight: CGFloat = 54
    static let globalInstructionsHeight: CGFloat = 24
    static let olderHistoryButtonHeight: CGFloat = 32
    static let phaseRowHeight: CGFloat = 24
    static let emptyStateHeight: CGFloat = 96
    static let approvalCardDefaultHeight: CGFloat = 180
    static let questionCardDefaultHeight: CGFloat = 200
    static let skillContextCardBaseHeight: CGFloat = 62
    static let embedPlaceholderHeight: CGFloat = 22
    static let singleImageAttachmentHeight: CGFloat = 156
    static let nonImageAttachmentCardHeight: CGFloat = 48

    private static let narrowCharWidth: CGFloat = 7.5
    private static let bodyFirstLineHeight: CGFloat = 17
    private static let bodyLineStep: CGFloat = 20
    private static let codeHeaderAndPaddingHeight: CGFloat = 34
    private static let codeLineHeight: CGFloat = 18
    private static let inlineTableRowHeight: CGFloat = 30
    private static let expandableTableHeaderHeight: CGFloat = 32
    private static let expandableTablePreviewRowHeight: CGFloat = 26

    /// Estimates the rendered height (excluding table row top/bottom insets) of a `ChatEntry`
    /// at the given `contentWidth`.
    static func estimateEntryHeight(_ entry: ChatEntry, contentWidth: CGFloat) -> CGFloat {
        let effectiveWidth = contentWidth > 0 ? contentWidth : defaultContentWidth
        switch entry {
        case .work:
            return collapsedToolGroupHeight
        case .message(let item):
            return estimateMessageHeight(item, contentWidth: effectiveWidth)
        }
    }

    /// Estimates the rendered height of a `ChatTurnFailure` view for `details`.
    static func estimateFailureHeight(_ details: String, contentWidth: CGFloat) -> CGFloat {
        let effectiveWidth = contentWidth > 0 ? contentWidth : defaultContentWidth
        let trimmed = details.trimmingCharacters(in: .whitespacesAndNewlines)
        let capacity = ["serverOverloaded", "server_overloaded", "Selected model is at capacity"]
            .contains { trimmed.localizedCaseInsensitiveContains($0) }
        let textWidth = max(120, effectiveWidth - 8)
        let detailLines = trimmed.isEmpty
            ? 1
            : estimateWrappedLineCount(trimmed[...], maxWidth: textWidth, narrowCharWidth: 7.2)
        // Header label (18) + spacing (6) + vertical padding (12) + details lines + optional capacity hint
        let hintHeight: CGFloat = capacity ? 24 : 0
        return max(minRowHeight, ceil(36 + CGFloat(detailLines) * 18 + hintHeight))
    }

    /// Estimates the rendered height of a `ChatMarkdown` block sequence inside `width`.
    static func estimateMarkdownHeight(_ source: String, width: CGFloat, expandedSpacing: Bool) -> CGFloat {
        let effectiveWidth = max(80, width)
        let blockSpacing: CGFloat = expandedSpacing ? 13 : 9
        let sectionSpacing: CGFloat = expandedSpacing ? 21 : 9
        let unitsPerLine = max(8.0, effectiveWidth / narrowCharWidth)

        var totalHeight: CGFloat = 0
        var blockCount = 0

        var inFence: (marker: UInt8, length: Int)? = nil
        var fenceLineCount = 0

        var inTable = false
        var tableColumns = 0
        var tableDataRows = 0
        var tableHasLongCell = false

        var inList = false
        var inQuote = false
        var paragraphUnits: CGFloat = 0
        var paragraphHardLines = 0

        func addBlock(height: CGFloat, isHeader: Bool = false) {
            if blockCount > 0 {
                totalHeight += isHeader ? sectionSpacing : blockSpacing
            }
            totalHeight += height
            blockCount += 1
        }

        func flushParagraph() {
            guard paragraphUnits > 0 || paragraphHardLines > 0 else { return }
            let trailingLines = paragraphUnits > 0 ? max(1, Int(ceil(paragraphUnits / unitsPerLine))) : 0
            let lines = max(1, paragraphHardLines + trailingLines)
            addBlock(height: bodyFirstLineHeight + CGFloat(lines - 1) * bodyLineStep)
            paragraphUnits = 0
            paragraphHardLines = 0
        }

        func flushFence() {
            let lines = max(1, fenceLineCount)
            addBlock(height: codeHeaderAndPaddingHeight + CGFloat(lines) * codeLineHeight)
            inFence = nil
            fenceLineCount = 0
        }

        func flushTable() {
            let dataRows = max(1, tableDataRows)
            let needsViewer = tableColumns >= 4 || dataRows > 11 || tableHasLongCell
            if needsViewer {
                let previewRows = min(3, dataRows)
                addBlock(height: expandableTableHeaderHeight + CGFloat(previewRows) * expandableTablePreviewRowHeight)
            } else {
                addBlock(height: 2 + CGFloat(dataRows) * inlineTableRowHeight)
            }
            inTable = false
            tableColumns = 0
            tableDataRows = 0
            tableHasLongCell = false
        }

        var cursor = source.startIndex
        while cursor < source.endIndex {
            let (rawLine, nextCursor) = nextLineSlice(in: source, from: cursor)
            cursor = nextCursor

            let (indent, trimmedStart) = leadingSpaces(in: rawLine)
            let trimmed = rawLine[trimmedStart...]

            if let fence = inFence {
                if indent < 4, isClosingFence(trimmed, marker: fence.marker, minLength: fence.length) {
                    flushFence()
                } else {
                    fenceLineCount += 1
                }
                continue
            }

            if indent < 4, let opened = openingFence(trimmed) {
                flushParagraph()
                if inTable { flushTable() }
                inList = false
                inQuote = false
                inFence = opened
                fenceLineCount = 0
                continue
            }

            if isBlankLine(trimmed) {
                flushParagraph()
                if inTable { flushTable() }
                inList = false
                inQuote = false
                continue
            }

            if inTable {
                if trimmed.contains("|") {
                    if !isTableSeparatorLine(trimmed) {
                        tableDataRows += 1
                        let metrics = tableRowMetrics(trimmed)
                        tableColumns = max(tableColumns, metrics.columns)
                        if metrics.hasLongCell { tableHasLongCell = true }
                    }
                    continue
                } else {
                    flushTable()
                }
            }

            if trimmed.contains("|"), cursor < source.endIndex {
                let (peekLine, _) = nextLineSlice(in: source, from: cursor)
                let (_, peekStart) = leadingSpaces(in: peekLine)
                if isTableSeparatorLine(peekLine[peekStart...]) {
                    flushParagraph()
                    inList = false
                    inQuote = false
                    inTable = true
                    let metrics = tableRowMetrics(trimmed)
                    tableColumns = max(1, metrics.columns)
                    tableDataRows = 1
                    tableHasLongCell = metrics.hasLongCell
                    continue
                }
            }

            if indent < 4, isThematicBreak(trimmed) {
                flushParagraph()
                inList = false
                inQuote = false
                addBlock(height: 1)
                continue
            }

            if indent < 4, let heading = parseHeading(trimmed) {
                flushParagraph()
                inList = false
                inQuote = false
                let (fontScale, lineHeight) = headingMetrics(level: heading.level)
                let lines = estimateWrappedLineCount(
                    heading.text,
                    maxWidth: effectiveWidth,
                    narrowCharWidth: narrowCharWidth * fontScale
                )
                let height = lineHeight + CGFloat(max(0, lines - 1)) * (lineHeight + 4)
                addBlock(height: height, isHeader: true)
                continue
            }

            if indent < 4, trimmed.first == ">" {
                flushParagraph()
                inList = false
                var quoteStart = trimmed.index(after: trimmed.startIndex)
                if quoteStart < trimmed.endIndex && trimmed[quoteStart] == " " {
                    quoteStart = trimmed.index(after: quoteStart)
                }
                let quoteText = trimmed[quoteStart...]
                let quoteWidth = max(60, effectiveWidth - 14)
                let lines = estimateWrappedLineCount(quoteText, maxWidth: quoteWidth)
                if inQuote {
                    totalHeight += CGFloat(lines) * bodyLineStep
                } else {
                    addBlock(height: bodyFirstLineHeight + CGFloat(max(0, lines - 1)) * bodyLineStep)
                    inQuote = true
                }
                continue
            }

            inQuote = false

            if let listContent = parseListItemContent(trimmed) {
                flushParagraph()
                let itemWidth = max(60, effectiveWidth - 26)
                let lines = estimateWrappedLineCount(listContent, maxWidth: itemWidth)
                let itemHeight = bodyFirstLineHeight + CGFloat(max(0, lines - 1)) * bodyLineStep
                if inList {
                    totalHeight += 5 + itemHeight
                } else {
                    addBlock(height: itemHeight)
                    inList = true
                }
                continue
            }

            inList = false

            let lineUnits = visualWidthUnits(of: trimmed)
            let hardBreak = hasHardLineBreak(rawLine)
            if paragraphUnits > 0 {
                paragraphUnits += 1.0
            }
            paragraphUnits += lineUnits
            if hardBreak {
                paragraphHardLines += max(1, Int(ceil(paragraphUnits / unitsPerLine)))
                paragraphUnits = 0
            }
        }

        if inFence != nil { flushFence() }
        if inTable { flushTable() }
        flushParagraph()

        return blockCount == 0 ? 0 : ceil(totalHeight)
    }

    /// Estimates how many wrapped lines `text` occupies in `maxWidth`, respecting explicit
    /// newlines and counting wide CJK/fullwidth/emoji scalars at 2x narrow ASCII width.
    static func estimateWrappedLineCount(
        _ text: Substring,
        maxWidth: CGFloat,
        narrowCharWidth: CGFloat = 7.5
    ) -> Int {
        let unitsPerLine = max(8.0, maxWidth / max(1.0, narrowCharWidth))
        var totalLines = 0
        var lineUnits: CGFloat = 0
        var sawLineContent = false

        for scalar in text.unicodeScalars {
            if scalar == "\n" {
                totalLines += max(1, Int(ceil(lineUnits / unitsPerLine)))
                lineUnits = 0
                sawLineContent = true
            } else if scalar == "\r" {
                continue
            } else {
                lineUnits += visualUnitWidth(of: scalar)
                sawLineContent = true
            }
        }
        if lineUnits > 0 || !sawLineContent {
            totalLines += max(1, Int(ceil(lineUnits / unitsPerLine)))
        }
        return max(1, totalLines)
    }

    /// Approximate horizontal advance in ASCII-character units:
    /// ASCII/Latin = 1.0, CJK / Fullwidth / Hangul / Emoji = 2.0, combining/ZWJ = 0.0.
    static func visualUnitWidth(of scalar: Unicode.Scalar) -> CGFloat {
        let v = scalar.value
        if v < 0x80 {
            if v == 0x09 { return 4.0 }
            return v < 0x20 ? 0.0 : 1.0
        }
        switch v {
        case 0x0300...0x036F, 0x200B...0x200F, 0xFE00...0xFE0F, 0x1F3FB...0x1F3FF:
            return 0.0
        case 0x1100...0x115F,
             0x2E80...0x303E,
             0x3040...0xA4CF,
             0xAC00...0xD7A3,
             0xF900...0xFAFF,
             0xFE10...0xFE19,
             0xFE30...0xFE6F,
             0xFF00...0xFF60,
             0xFFE0...0xFFE6,
             0x1F000...0x1FAFF,
             0x20000...0x3FFFF:
            return 2.0
        default:
            return 1.0
        }
    }

    // MARK: - Message & Segment Helpers

    private static func estimateMessageHeight(_ message: ItemInfo, contentWidth: CGFloat) -> CGFloat {
        if message.isGlobalChatInstructions {
            return globalInstructionsHeight
        }
        if message.role == .error {
            return estimateFailureHeight(message.chatText, contentWidth: contentWidth)
        }
        let runs = chatItemRuns(message.blocks)
        if message.isChatSkillContextOnly || message.role == .tool {
            let h = estimateRunsHeight(runs, innerWidth: contentWidth, expandedSpacing: false)
            return max(minRowHeight, ceil(h))
        }

        let isUser = message.role == .user
        let bubbleMax = min(isUser ? userBubbleMaxWidth : assistantBubbleMaxWidth, max(120, contentWidth))
        let bubbleInner = max(80, bubbleMax - (isUser ? userBubbleHorizontalPadding : assistantBubbleHorizontalPadding))
        let bubbleVerticalPadding = isUser ? userBubbleVerticalPadding : assistantBubbleVerticalPadding

        var segmentHeights: [CGFloat] = []
        var pendingBubbleRuns: [ChatItemRun] = []

        func flushBubble() {
            guard !pendingBubbleRuns.isEmpty else { return }
            let inner = estimateRunsHeight(pendingBubbleRuns, innerWidth: bubbleInner, expandedSpacing: !isUser)
            segmentHeights.append(max(minRowHeight, bubbleVerticalPadding + max(bodyFirstLineHeight, inner)))
            pendingBubbleRuns.removeAll(keepingCapacity: true)
        }

        for run in runs where isVisibleRun(run) {
            if case .block(let block) = run.content {
                switch block {
                case .tool, .skillContext:
                    flushBubble()
                    segmentHeights.append(estimateBlockHeight(block, width: contentWidth))
                case .questionReply:
                    flushBubble()
                    segmentHeights.append(estimateBlockHeight(block, width: bubbleMax))
                default:
                    pendingBubbleRuns.append(run)
                }
            } else {
                pendingBubbleRuns.append(run)
            }
        }
        flushBubble()

        guard !segmentHeights.isEmpty else { return minRowHeight }
        let spacingTotal = CGFloat(max(0, segmentHeights.count - 1)) * 8
        return max(minRowHeight, ceil(segmentHeights.reduce(0, +) + spacingTotal))
    }

    private static func isVisibleRun(_ run: ChatItemRun) -> Bool {
        switch run.content {
        case .prose(let markdown, let files):
            return !files.isEmpty || !markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .media(let files):
            return !files.isEmpty
        case .block(let block):
            switch block {
            case .attachment, .text: return false
            default: return true
            }
        }
    }

    private static func estimateRunsHeight(
        _ runs: [ChatItemRun],
        innerWidth: CGFloat,
        expandedSpacing: Bool
    ) -> CGFloat {
        let spacing: CGFloat = expandedSpacing ? 13 : 9
        var total: CGFloat = 0
        var count = 0

        for run in runs where isVisibleRun(run) {
            let runHeight: CGFloat
            switch run.content {
            case .prose(let markdown, let files):
                let mdHeight = estimateMarkdownHeight(markdown, width: innerWidth, expandedSpacing: expandedSpacing)
                if mdHeight > 0 {
                    runHeight = mdHeight
                } else if !files.isEmpty {
                    runHeight = bodyFirstLineHeight
                } else {
                    continue
                }
            case .media(let files):
                runHeight = estimateMediaHeight(files, innerWidth: innerWidth)
            case .block(let block):
                runHeight = estimateBlockHeight(block, width: innerWidth)
            }
            if count > 0 { total += spacing }
            total += runHeight
            count += 1
        }
        return total
    }

    private static func estimateBlockHeight(_ block: BlockInfo, width: CGFloat) -> CGFloat {
        switch block {
        case .tool:
            return collapsedToolGroupHeight
        case .skillContext(let name, _, _):
            let lines = min(2, estimateWrappedLineCount(name[...], maxWidth: max(80, width - 56), narrowCharWidth: 7.2))
            return lines > 1 ? skillContextCardBaseHeight + 16 : skillContextCardBaseHeight
        case .skillSelection(let names):
            guard !names.isEmpty else { return minRowHeight }
            let estimatedRowWidth = names.reduce(CGFloat(0)) { acc, name in
                acc + max(52, visualWidthUnits(of: name[...]) * 6.5 + 34) + 6
            }
            if estimatedRowWidth <= width {
                return 24
            }
            return CGFloat(names.count) * 24 + CGFloat(max(0, names.count - 1)) * 5
        case .questionReply(let reply):
            let innerWidth = max(80, width - 20)
            let questionHeight = max(bodyFirstLineHeight, estimateMarkdownHeight(reply.question, width: innerWidth, expandedSpacing: false))
            let answerLines = estimateWrappedLineCount(reply.answer[...], maxWidth: innerWidth)
            let answerHeight = bodyFirstLineHeight + CGFloat(max(0, answerLines - 1)) * bodyLineStep
            return ceil(81 + questionHeight + answerHeight)
        case .embed:
            return embedPlaceholderHeight
        case .attachment, .text:
            return 0
        }
    }

    private static func estimateMediaHeight(_ files: [AttachmentInfo], innerWidth: CGFloat) -> CGFloat {
        guard !files.isEmpty else { return 0 }
        var groupHeights: [CGFloat] = []
        var imageRunCount = 0

        func flushImages() {
            guard imageRunCount > 0 else { return }
            if imageRunCount == 1 {
                groupHeights.append(singleImageAttachmentHeight)
            } else {
                let columns = (imageRunCount == 2 || imageRunCount == 4) ? 2 : 3
                let cellSize = max(48, (innerWidth - CGFloat(columns - 1) * 5) / CGFloat(columns))
                let gridRows = (imageRunCount + columns - 1) / columns
                let height = CGFloat(gridRows) * cellSize + CGFloat(max(0, gridRows - 1)) * 5
                groupHeights.append(height)
            }
            imageRunCount = 0
        }

        for file in files {
            if ChatAttachmentKind(file) == .image {
                imageRunCount += 1
            } else {
                flushImages()
                groupHeights.append(nonImageAttachmentCardHeight)
            }
        }
        flushImages()

        let spacing = CGFloat(max(0, groupHeights.count - 1)) * 6
        return ceil(groupHeights.reduce(0, +) + spacing)
    }

    // MARK: - Line-Scanning Primitives

    private static func nextLineSlice(in source: String, from start: String.Index) -> (Substring, String.Index) {
        var idx = start
        while idx < source.endIndex {
            let ch = source[idx]
            if ch == "\n" || ch == "\r\n" || ch == "\r" {
                return (source[start..<idx], source.index(after: idx))
            }
            idx = source.index(after: idx)
        }
        return (source[start..<source.endIndex], source.endIndex)
    }

    private static func leadingSpaces(in line: Substring) -> (Int, Substring.Index) {
        var idx = line.startIndex
        var count = 0
        while idx < line.endIndex && line[idx] == " " {
            count += 1
            idx = line.index(after: idx)
        }
        return (count, idx)
    }

    private static func isBlankLine(_ line: Substring) -> Bool {
        for scalar in line.unicodeScalars {
            if scalar != " " && scalar != "\t" && scalar != "\r" {
                return false
            }
        }
        return true
    }

    private static func openingFence(_ trimmed: Substring) -> (marker: UInt8, length: Int)? {
        guard let first = trimmed.utf8.first, first == UInt8(ascii: "`") || first == UInt8(ascii: "~") else {
            return nil
        }
        let fenceChar: Character = first == UInt8(ascii: "`") ? "`" : "~"
        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == fenceChar {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= 3 else { return nil }
        if first == UInt8(ascii: "`"), trimmed[idx...].contains("`") {
            return nil
        }
        return (marker: first, length: count)
    }

    private static func isClosingFence(_ trimmed: Substring, marker: UInt8, minLength: Int) -> Bool {
        let ch: Character = marker == UInt8(ascii: "`") ? "`" : "~"
        var count = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == ch {
            count += 1
            idx = trimmed.index(after: idx)
        }
        guard count >= minLength else { return false }
        return isBlankLine(trimmed[idx...])
    }

    private static func isThematicBreak(_ trimmed: Substring) -> Bool {
        guard let first = trimmed.first, first == "-" || first == "*" || first == "_" else { return false }
        var count = 0
        for ch in trimmed {
            if ch == first {
                count += 1
            } else if ch != " " && ch != "\t" {
                return false
            }
        }
        return count >= 3
    }

    private static func parseHeading(_ trimmed: Substring) -> (level: Int, text: Substring)? {
        guard trimmed.first == "#" else { return nil }
        var level = 0
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex && trimmed[idx] == "#" && level < 6 {
            level += 1
            idx = trimmed.index(after: idx)
        }
        guard level > 0 else { return nil }
        if idx == trimmed.endIndex {
            return (level: level, text: trimmed[idx...])
        }
        guard trimmed[idx] == " " || trimmed[idx] == "\t" else { return nil }
        while idx < trimmed.endIndex && (trimmed[idx] == " " || trimmed[idx] == "\t") {
            idx = trimmed.index(after: idx)
        }
        return (level: level, text: trimmed[idx...])
    }

    private static func headingMetrics(level: Int) -> (fontScale: CGFloat, lineHeight: CGFloat) {
        switch level {
        case 1: return (1.55, 26)
        case 2: return (1.35, 23)
        case 3: return (1.20, 21)
        case 4: return (1.10, 19)
        default: return (1.05, 19)
        }
    }

    private static func parseListItemContent(_ trimmed: Substring) -> Substring? {
        guard let first = trimmed.first else { return nil }
        if first == "-" || first == "*" || first == "+" {
            let afterMarker = trimmed.index(after: trimmed.startIndex)
            guard afterMarker < trimmed.endIndex, trimmed[afterMarker] == " " || trimmed[afterMarker] == "\t" else {
                return nil
            }
            var contentStart = trimmed.index(after: afterMarker)
            while contentStart < trimmed.endIndex && (trimmed[contentStart] == " " || trimmed[contentStart] == "\t") {
                contentStart = trimmed.index(after: contentStart)
            }
            let rest = trimmed[contentStart...]
            if rest.hasPrefix("[ ] ") || rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                return rest.dropFirst(4)
            }
            return rest
        }
        if first.isASCII && first.isNumber {
            var idx = trimmed.startIndex
            var digits = 0
            while idx < trimmed.endIndex && trimmed[idx].isASCII && trimmed[idx].isNumber && digits < 9 {
                digits += 1
                idx = trimmed.index(after: idx)
            }
            guard digits > 0, idx < trimmed.endIndex, trimmed[idx] == "." || trimmed[idx] == ")" else {
                return nil
            }
            let afterPunct = trimmed.index(after: idx)
            guard afterPunct < trimmed.endIndex, trimmed[afterPunct] == " " || trimmed[afterPunct] == "\t" else {
                return nil
            }
            return trimmed[trimmed.index(after: afterPunct)...]
        }
        return nil
    }

    private static func isTableSeparatorLine(_ trimmed: Substring) -> Bool {
        var sawDash = false
        var sawPipe = false
        for scalar in trimmed.unicodeScalars {
            switch scalar {
            case "-":
                sawDash = true
            case "|":
                sawPipe = true
            case ":", " ", "\t", "\r":
                break
            default:
                return false
            }
        }
        return sawDash && sawPipe
    }

    private static func tableRowMetrics(_ trimmed: Substring) -> (columns: Int, hasLongCell: Bool) {
        var slice = trimmed
        if slice.first == "|" { slice = slice.dropFirst() }
        if slice.last == "|" { slice = slice.dropLast() }
        var columns = 1
        var currentCellChars = 0
        var hasLongCell = false
        for ch in slice {
            if ch == "|" {
                columns += 1
                currentCellChars = 0
            } else {
                currentCellChars += 1
                if currentCellChars > 160 { hasLongCell = true }
            }
        }
        return (columns: columns, hasLongCell: hasLongCell)
    }

    private static func visualWidthUnits(of text: Substring) -> CGFloat {
        var units: CGFloat = 0
        for scalar in text.unicodeScalars {
            units += visualUnitWidth(of: scalar)
        }
        return units
    }

    private static func hasHardLineBreak(_ rawLine: Substring) -> Bool {
        rawLine.hasSuffix("  ") || rawLine.hasSuffix("\\")
    }
}

// MARK: - Fenwick Tree for Row Heights & Prefix Offsets

/// Binary Indexed Tree (Fenwick tree) storing non-negative row heights for
/// O(log n) updates, prefix sums, total-height queries, and vertical-offset lookups.
struct RowHeightFenwick {
    private var values: [CGFloat]
    private var tree: [CGFloat]

    var count: Int { values.count }
    var isEmpty: Bool { values.isEmpty }
    var totalHeight: CGFloat { prefixSum(values.count) }

    init(heights: [CGFloat] = []) {
        values = []
        tree = [0]
        rebuild(heights: heights)
    }

    subscript(index: Int) -> CGFloat {
        values[index]
    }

    /// Rebuilds the tree from `heights` in O(n) time.
    mutating func rebuild(heights: [CGFloat]) {
        let n = heights.count
        values = heights.map { $0.isFinite ? max(0, $0) : 0 }
        tree = Array(repeating: 0, count: n + 1)
        guard n > 0 else { return }
        for i in 1...n {
            tree[i] += values[i - 1]
            let parent = i + (i & -i)
            if parent <= n {
                tree[parent] += tree[i]
            }
        }
    }

    /// Updates row height at `index` in O(log n) time.
    mutating func set(_ height: CGFloat, at index: Int) {
        precondition(values.indices.contains(index), "RowHeightFenwick index out of bounds")
        let clamped: CGFloat = height.isFinite ? max(0, height) : 0
        let delta = clamped - values[index]
        guard delta != 0 else { return }
        values[index] = clamped
        addTree(delta, atOneBased: index + 1)
    }

    /// Adjusts row height at `index` by `delta` (clamped at 0) in O(log n) time.
    mutating func add(_ delta: CGFloat, at index: Int) {
        precondition(values.indices.contains(index), "RowHeightFenwick index out of bounds")
        guard delta.isFinite else { return }
        set(values[index] + delta, at: index)
    }

    /// Returns the sum of heights in `0..<prefixCount` in O(log n) time.
    func prefixSum(_ prefixCount: Int) -> CGFloat {
        let clamped = max(0, min(values.count, prefixCount))
        guard clamped > 0 else { return 0 }
        var sum: CGFloat = 0
        var idx = clamped
        while idx > 0 {
            sum += tree[idx]
            idx -= idx & -idx
        }
        return sum
    }

    /// Returns the vertical start offset (`minY`) of `row` in O(log n) time.
    func offset(ofRow row: Int) -> CGFloat {
        prefixSum(row)
    }

    /// Returns the sum of heights in `range` in O(log n) time.
    func rangeSum(_ range: Range<Int>) -> CGFloat {
        let lower = max(0, min(values.count, range.lowerBound))
        let upper = max(lower, min(values.count, range.upperBound))
        guard lower < upper else { return 0 }
        return prefixSum(upper) - prefixSum(lower)
    }

    /// Finds the row index spanning vertical coordinate `y` in O(log n) time
    /// via binary lifting over the Fenwick tree.
    func rowIndex(atOffset y: CGFloat) -> Int? {
        let n = values.count
        guard n > 0 else { return nil }
        if !y.isFinite || y <= 0 { return 0 }

        var idx = 0
        var accumulated: CGFloat = 0
        var bit = 1
        while (bit << 1) <= n {
            bit <<= 1
        }
        while bit > 0 {
            let next = idx + bit
            if next <= n && accumulated + tree[next] <= y {
                accumulated += tree[next]
                idx = next
            }
            bit >>= 1
        }
        return min(idx, n - 1)
    }

    private mutating func addTree(_ delta: CGFloat, atOneBased start: Int) {
        let n = values.count
        var idx = start
        while idx <= n {
            tree[idx] += delta
            idx += idx & -idx
        }
    }
}

// MARK: - Idle Premeasurement Planner

/// Selects offscreen uncached rows adjacent to the visible viewport for bounded idle premeasurement.
/// Prioritizes rows immediately above the viewport (matching upward history scrolling)
/// before scanning rows below the viewport.
enum IdlePremeasurePlanner {
    static func selectRows(
        visibleRows: Range<Int>,
        totalRows: Int,
        isCached: (Int) -> Bool,
        budget: Int = 4,
        maxAboveDistance: Int = 48,
        maxBelowDistance: Int = 24
    ) -> [Int] {
        guard totalRows > 0, budget > 0 else { return [] }
        let lower = max(0, min(totalRows, visibleRows.lowerBound))
        let upper = max(lower, min(totalRows, visibleRows.upperBound))

        var selected: [Int] = []
        selected.reserveCapacity(budget)

        if lower > 0 && maxAboveDistance > 0 {
            let minAbove = max(0, lower - maxAboveDistance)
            var row = lower - 1
            while row >= minAbove && selected.count < budget {
                if !isCached(row) {
                    selected.append(row)
                }
                row -= 1
            }
        }

        if upper < totalRows && maxBelowDistance > 0 && selected.count < budget {
            let maxBelow = min(totalRows, upper + maxBelowDistance)
            var row = upper
            while row < maxBelow && selected.count < budget {
                if !isCached(row) {
                    selected.append(row)
                }
                row += 1
            }
        }

        return selected
    }

    static func selectRows(
        visibleRows: Range<Int>,
        totalRows: Int,
        cachedRows: Set<Int>,
        budget: Int = 4,
        maxAboveDistance: Int = 48,
        maxBelowDistance: Int = 24
    ) -> [Int] {
        selectRows(
            visibleRows: visibleRows,
            totalRows: totalRows,
            isCached: { cachedRows.contains($0) },
            budget: budget,
            maxAboveDistance: maxAboveDistance,
            maxBelowDistance: maxBelowDistance
        )
    }
}

// MARK: - Incremental Head-Prepend Detection

/// Fast-path structural classification for older-history page prepends.
enum ChatHeadPrependPlan: Equatable {
    /// `insertedCount` new rows inserted at `0..<insertedCount`; `oldRows` matches `newRows[insertedCount...]`.
    case pureHead(insertedCount: Int)
    /// Leading row (e.g. `.olderHistory`) stays at index 0; `insertedCount` rows inserted at `1..<(1 + insertedCount)`;
    /// `oldRows[1...]` matches `newRows[(1 + insertedCount)...]`.
    case afterPreservedLeading(insertedCount: Int)
    /// Leading row (e.g. `.olderHistory`) was removed from index 0; `insertedCount` rows inserted at `0..<insertedCount`;
    /// `oldRows[1...]` matches `newRows[insertedCount...]`.
    case replacingRemovedLeading(insertedCount: Int)
}

enum ChatTranscriptRowDiff {
    /// Detects whether transitioning from `oldRows` to `newRows` is a head-prepend
    /// (with or without a pinned/removed leading row such as `.olderHistory`),
    /// avoiding O(N) `CollectionDifference` / dictionary allocation on older-history loads.
    static func detectHeadPrepend<Row: Identifiable>(
        oldRows: [Row],
        newRows: [Row]
    ) -> ChatHeadPrependPlan? {
        guard !oldRows.isEmpty, !newRows.isEmpty else { return nil }
        // Fast O(1) rejection: all head-prepend forms preserve the final row ID.
        guard oldRows[oldRows.count - 1].id == newRows[newRows.count - 1].id else { return nil }

        // Form B1: leading row stays at index 0, new rows inserted right after it.
        if oldRows.count >= 2 && newRows.count > oldRows.count && oldRows[0].id == newRows[0].id {
            let insertedCount = newRows.count - oldRows.count
            var matches = true
            for oldIndex in 1..<oldRows.count {
                if oldRows[oldIndex].id != newRows[oldIndex + insertedCount].id {
                    matches = false
                    break
                }
            }
            if matches {
                return .afterPreservedLeading(insertedCount: insertedCount)
            }
        }

        // Form A: pure prepend at index 0.
        if newRows.count > oldRows.count {
            let insertedCount = newRows.count - oldRows.count
            var matches = true
            for oldIndex in 0..<oldRows.count {
                if oldRows[oldIndex].id != newRows[oldIndex + insertedCount].id {
                    matches = false
                    break
                }
            }
            if matches {
                return .pureHead(insertedCount: insertedCount)
            }
        }

        // Form B2: leading row at index 0 removed and replaced by `insertedCount` prepended rows.
        let survivingCount = oldRows.count - 1
        if oldRows.count >= 2 && newRows.count > survivingCount && oldRows[0].id != newRows[0].id {
            let insertedCount = newRows.count - survivingCount
            let removedLeadingID = oldRows[0].id
            var matches = true
            for oldIndex in 1..<oldRows.count {
                if oldRows[oldIndex].id != newRows[oldIndex - 1 + insertedCount].id {
                    matches = false
                    break
                }
            }
            if matches {
                // Ensure the old leading row was genuinely removed rather than moved into the inserted prefix.
                var movedIntoPrefix = false
                for prefixIndex in 0..<insertedCount {
                    if newRows[prefixIndex].id == removedLeadingID {
                        movedIntoPrefix = true
                        break
                    }
                }
                if !movedIntoPrefix {
                    return .replacingRemovedLeading(insertedCount: insertedCount)
                }
            }
        }

        return nil
    }
}
