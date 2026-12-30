import AppKit
import CoreText
import Foundation
import SwiftUI

/// A top-level Markdown block boundary detected by `ChatMarkdownBlockSplitter`.
struct ChatMarkdownBlockSlice: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case heading
        case fencedCodeBlock(closed: Bool)
        case indentedCodeBlock
        case table
        case list
        case blockQuote
        case thematicBreak
        case paragraph
    }

    /// Exact slice text of this top-level block (without trailing inter-block blank lines).
    let source: String
    /// 1-based starting line number in the full document.
    let startLine: Int
    /// Coarse top-level Markdown construct classification.
    let kind: Kind
    /// True when subsequent appended text cannot alter this block's AST.
    let isClosed: Bool
}

/// Result of splitting a Markdown document into a frozen prefix of closed top-level blocks
/// and a trailing open tail of 0–2 blocks that may still evolve while streaming.
struct ChatMarkdownSplitResult: Equatable, Sendable {
    let stableBlocks: [ChatMarkdownBlockSlice]
    let openTailBlocks: [ChatMarkdownBlockSlice]
    let stablePrefix: String
    let openTail: String
    /// True when the document contains link/footnote reference definitions (`[label]: ...`)
    /// that can affect resolution across top-level blocks and require full-document parsing.
    let requiresFullDocumentParse: Bool
}

/// Lightweight counters exposed internally for unit tests and benchmarks to verify
/// frozen-block reuse vs newly parsed blocks during streaming.
struct ChatMarkdownParseMetrics: Equatable, Sendable {
    var documentCacheHits: Int = 0
    var blockCacheHits: Int = 0
    var blocksParsed: Int = 0
    var fullDocumentParses: Int = 0
    var parsedCharacterCount: Int = 0
    var reusedCharacterCount: Int = 0
}

/// Byte-indexed line slice within a Markdown UTF-8 source buffer.
struct MarkdownLineRecord {
    let start: String.Index
    let contentEnd: String.Index
    let end: String.Index
    let lineNumber: Int
    let hasNewline: Bool

    var contentRange: Range<String.Index> { start..<contentEnd }
}

/// Shared CommonMark container-stack and fenced/indented code scanner used by
/// link-reference definition detection (M2), CJK normalization (M3), and trailing-strong
/// stabilization (M3).
struct MarkdownContainerScanner {
    enum Container: Equatable {
        case blockQuote
        case listItem(requiredIndent: Int)
    }

    struct OpenFence: Equatable {
        let marker: UInt8
        let length: Int
        let containerDepth: Int
    }

    enum LineKind: Equatable {
        case blank
        case fenceOpener
        case fenceBody
        case fenceCloser
        case indentedCode
        case heading
        case thematicBreak
        case tableRow
        case paragraph
    }

    struct LineResult: Equatable {
        let innerStart: String.Index
        let innerIndent: Int
        let kind: LineKind
        let containerChanged: Bool
        let containerDepth: Int
        let isLazyContinuation: Bool

        var isCode: Bool {
            switch kind {
            case .fenceOpener, .fenceBody, .fenceCloser, .indentedCode:
                return true
            default:
                return false
            }
        }
    }

    private struct LineCursor {
        struct IndentPeek {
            let spaces: Int
            let isBlank: Bool
            let nextIndex: String.Index
            let nextColumn: Int
        }

        var index: String.Index
        let upperBound: String.Index
        var column: Int
        var virtualSpaces: Int = 0

        func peekIndent(in utf8: String.UTF8View) -> IndentPeek {
            var spaces = virtualSpaces
            var col = column + virtualSpaces
            var idx = index
            while idx < upperBound {
                let byte = utf8[idx]
                if byte == 0x20 {
                    spaces += 1
                    col += 1
                    idx = utf8.index(after: idx)
                } else if byte == 0x09 {
                    let advance = 4 - (col % 4)
                    spaces += advance
                    col += advance
                    idx = utf8.index(after: idx)
                } else {
                    return IndentPeek(spaces: spaces, isBlank: false, nextIndex: idx, nextColumn: col)
                }
            }
            return IndentPeek(spaces: spaces, isBlank: true, nextIndex: upperBound, nextColumn: col)
        }

        mutating func consumeColumns(_ count: Int, in utf8: String.UTF8View) -> Bool {
            guard count > 0 else { return true }
            var remaining = count
            var idx = index
            var col = column
            var vSpaces = virtualSpaces

            if vSpaces >= remaining {
                virtualSpaces = vSpaces - remaining
                column = col + remaining
                return true
            }
            remaining -= vSpaces
            col += vSpaces
            vSpaces = 0

            while remaining > 0 && idx < upperBound {
                let byte = utf8[idx]
                if byte == 0x20 {
                    remaining -= 1
                    col += 1
                    idx = utf8.index(after: idx)
                } else if byte == 0x09 {
                    let advance = 4 - (col % 4)
                    idx = utf8.index(after: idx)
                    if advance <= remaining {
                        remaining -= advance
                        col += advance
                    } else {
                        vSpaces = advance - remaining
                        col += remaining
                        remaining = 0
                    }
                } else {
                    return false
                }
            }
            guard remaining == 0 else { return false }
            index = idx
            column = col
            virtualSpaces = vSpaces
            return true
        }
    }

    private struct ScannedListMarker {
        let requiredIndent: Int
        let afterCursor: LineCursor
        let canInterruptParagraph: Bool
    }

    private(set) var containers: [Container] = []
    private(set) var openFence: OpenFence?
    private(set) var insideParagraph = false
    private(set) var inTable = false

    mutating func advanceLine(
        in utf8: String.UTF8View,
        range: Range<String.Index>,
        nextLineRange: Range<String.Index>? = nil
    ) -> LineResult {
        var cursor = LineCursor(index: range.lowerBound, upperBound: range.upperBound, column: 0)
        var matchedDepth = 0
        var containerChanged = false

        // Phase 1: Match active outer containers in order.
        containerLoop: for container in containers {
            let peek = cursor.peekIndent(in: utf8)
            switch container {
            case .blockQuote:
                if !peek.isBlank, peek.spaces <= 3, utf8[peek.nextIndex] == 0x3E { // '>'
                    consumeBlockQuoteMarker(in: utf8, peek: peek, cursor: &cursor)
                    matchedDepth += 1
                } else {
                    break containerLoop
                }
            case .listItem(let requiredIndent):
                if peek.isBlank {
                    cursor.index = cursor.upperBound
                    cursor.column = peek.nextColumn
                    cursor.virtualSpaces = 0
                    matchedDepth += 1
                } else if peek.spaces >= requiredIndent {
                    _ = cursor.consumeColumns(requiredIndent, in: utf8)
                    matchedDepth += 1
                } else {
                    break containerLoop
                }
            }
        }

        // Phase 2: Resolve open fenced code blocks and unmatched containers.
        if let fence = openFence {
            if matchedDepth >= fence.containerDepth {
                let innerPeek = cursor.peekIndent(in: utf8)
                if innerPeek.isBlank {
                    return LineResult(
                        innerStart: innerPeek.nextIndex,
                        innerIndent: innerPeek.spaces,
                        kind: .fenceBody,
                        containerChanged: false,
                        containerDepth: containers.count,
                        isLazyContinuation: false
                    )
                }
                if innerPeek.spaces <= 3 && ChatMarkdownBlockSplitter.isClosingFenceAtContent(
                    in: utf8,
                    contentStart: innerPeek.nextIndex,
                    upperBound: cursor.upperBound,
                    marker: fence.marker,
                    minLength: fence.length
                ) {
                    openFence = nil
                    insideParagraph = false
                    inTable = false
                    return LineResult(
                        innerStart: innerPeek.nextIndex,
                        innerIndent: innerPeek.spaces,
                        kind: .fenceCloser,
                        containerChanged: false,
                        containerDepth: containers.count,
                        isLazyContinuation: false
                    )
                }
                return LineResult(
                    innerStart: innerPeek.nextIndex,
                    innerIndent: innerPeek.spaces,
                    kind: .fenceBody,
                    containerChanged: false,
                    containerDepth: containers.count,
                    isLazyContinuation: false
                )
            } else {
                // Exiting a container automatically closes any fenced code block owned inside it.
                openFence = nil
                containers.removeSubrange(matchedDepth...)
                containerChanged = true
                insideParagraph = false
                inTable = false
            }
        } else if matchedDepth < containers.count {
            let peek = cursor.peekIndent(in: utf8)
            if peek.isBlank {
                containers.removeSubrange(matchedDepth...)
                insideParagraph = false
                inTable = false
                return LineResult(
                    innerStart: cursor.upperBound,
                    innerIndent: 0,
                    kind: .blank,
                    containerChanged: true,
                    containerDepth: containers.count,
                    isLazyContinuation: false
                )
            }
            let startsBlock = peek.spaces <= 3 && startsContainerOrInterruptingLeaf(
                at: cursor,
                peek: peek,
                in: utf8
            )
            if insideParagraph && !startsBlock {
                return LineResult(
                    innerStart: peek.nextIndex,
                    innerIndent: peek.spaces,
                    kind: .paragraph,
                    containerChanged: false,
                    containerDepth: containers.count,
                    isLazyContinuation: true
                )
            }
            containers.removeSubrange(matchedDepth...)
            containerChanged = true
            insideParagraph = false
            inTable = false
        }

        // Phase 3: Open any new containers (blockquotes and list items) at the current cursor.
        while true {
            let peek = cursor.peekIndent(in: utf8)
            if peek.isBlank || peek.spaces > 3 { break }
            if utf8[peek.nextIndex] == 0x3E { // '>'
                consumeBlockQuoteMarker(in: utf8, peek: peek, cursor: &cursor)
                containers.append(.blockQuote)
                containerChanged = true
                insideParagraph = false
                inTable = false
                continue
            }
            if let marker = parseListMarker(at: cursor, peek: peek, in: utf8),
               (!insideParagraph || marker.canInterruptParagraph) {
                cursor = marker.afterCursor
                containers.append(.listItem(requiredIndent: marker.requiredIndent))
                containerChanged = true
                insideParagraph = false
                inTable = false
                continue
            }
            break
        }

        // Phase 4: Classify the leaf content inside the innermost container.
        let innerPeek = cursor.peekIndent(in: utf8)
        if innerPeek.isBlank {
            insideParagraph = false
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .blank,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if innerPeek.spaces >= 4 && !insideParagraph {
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .indentedCode,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if innerPeek.spaces <= 3,
           let fence = ChatMarkdownBlockSplitter.parseOpeningFenceSpecAtContent(
               in: utf8,
               contentStart: innerPeek.nextIndex,
               upperBound: cursor.upperBound
           ) {
            openFence = OpenFence(
                marker: fence.marker,
                length: fence.length,
                containerDepth: containers.count
            )
            insideParagraph = false
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .fenceOpener,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if innerPeek.spaces <= 3 && ChatMarkdownBlockSplitter.isATXHeadingAtContent(
            in: utf8,
            contentStart: innerPeek.nextIndex,
            upperBound: cursor.upperBound
        ) {
            insideParagraph = false
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .heading,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if insideParagraph && innerPeek.spaces <= 3 && ChatMarkdownBlockSplitter.isSetextUnderlineAtContent(
            in: utf8,
            contentStart: innerPeek.nextIndex,
            upperBound: cursor.upperBound
        ) {
            insideParagraph = false
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .heading,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if innerPeek.spaces <= 3 && ChatMarkdownBlockSplitter.isThematicBreakAtContent(
            in: utf8,
            contentStart: innerPeek.nextIndex,
            upperBound: cursor.upperBound
        ) {
            insideParagraph = false
            inTable = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .thematicBreak,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if inTable {
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .tableRow,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        if !insideParagraph,
           innerPeek.spaces <= 3,
           let nextLineRange,
           startsTableHere(
               in: utf8,
               currentContentStart: innerPeek.nextIndex,
               currentUpperBound: cursor.upperBound,
               nextLineRange: nextLineRange
           ) {
            inTable = true
            insideParagraph = false
            return LineResult(
                innerStart: innerPeek.nextIndex,
                innerIndent: innerPeek.spaces,
                kind: .tableRow,
                containerChanged: containerChanged,
                containerDepth: containers.count,
                isLazyContinuation: false
            )
        }

        insideParagraph = true
        inTable = false
        return LineResult(
            innerStart: innerPeek.nextIndex,
            innerIndent: innerPeek.spaces,
            kind: .paragraph,
            containerChanged: containerChanged,
            containerDepth: containers.count,
            isLazyContinuation: false
        )
    }

    private func consumeBlockQuoteMarker(
        in utf8: String.UTF8View,
        peek: LineCursor.IndentPeek,
        cursor: inout LineCursor
    ) {
        cursor.index = utf8.index(after: peek.nextIndex)
        cursor.column = peek.nextColumn + 1
        cursor.virtualSpaces = 0
        if cursor.index < cursor.upperBound {
            let nextByte = utf8[cursor.index]
            if nextByte == 0x20 {
                cursor.index = utf8.index(after: cursor.index)
                cursor.column += 1
            } else if nextByte == 0x09 {
                let advance = 4 - (cursor.column % 4)
                cursor.index = utf8.index(after: cursor.index)
                cursor.column += 1
                cursor.virtualSpaces = advance - 1
            }
        }
    }

    private func startsContainerOrInterruptingLeaf(
        at cursor: LineCursor,
        peek: LineCursor.IndentPeek,
        in utf8: String.UTF8View
    ) -> Bool {
        guard !peek.isBlank, peek.spaces <= 3 else { return false }
        if utf8[peek.nextIndex] == 0x3E { return true } // '>'
        if ChatMarkdownBlockSplitter.isThematicBreakAtContent(
            in: utf8, contentStart: peek.nextIndex, upperBound: cursor.upperBound
        ) {
            return true
        }
        if ChatMarkdownBlockSplitter.isATXHeadingAtContent(
            in: utf8, contentStart: peek.nextIndex, upperBound: cursor.upperBound
        ) {
            return true
        }
        if ChatMarkdownBlockSplitter.parseOpeningFenceSpecAtContent(
            in: utf8, contentStart: peek.nextIndex, upperBound: cursor.upperBound
        ) != nil {
            return true
        }
        if parseListMarker(at: cursor, peek: peek, in: utf8) != nil {
            return true
        }
        return false
    }

    private func parseListMarker(
        at cursor: LineCursor,
        peek: LineCursor.IndentPeek,
        in utf8: String.UTF8View
    ) -> ScannedListMarker? {
        guard peek.spaces <= 3, !peek.isBlank else { return nil }
        guard !ChatMarkdownBlockSplitter.isThematicBreakAtContent(
            in: utf8, contentStart: peek.nextIndex, upperBound: cursor.upperBound
        ) else {
            return nil
        }

        let first = utf8[peek.nextIndex]
        let startNumber: Int?
        let afterMarker: String.Index
        let markerWidth: Int

        if first == 0x2D || first == 0x2A || first == 0x2B { // '-', '*', '+'
            startNumber = nil
            afterMarker = utf8.index(after: peek.nextIndex)
            markerWidth = 1
        } else if first >= 0x30 && first <= 0x39 {
            var idx = peek.nextIndex
            var digits = 0
            var number = 0
            while idx < cursor.upperBound {
                let byte = utf8[idx]
                guard byte >= 0x30 && byte <= 0x39 else { break }
                digits += 1
                if digits > 9 { return nil }
                number = number * 10 + Int(byte - 0x30)
                idx = utf8.index(after: idx)
            }
            guard digits >= 1, idx < cursor.upperBound else { return nil }
            let delimiter = utf8[idx]
            guard delimiter == 0x2E || delimiter == 0x29 else { return nil } // '.' or ')'
            startNumber = number
            afterMarker = utf8.index(after: idx)
            markerWidth = digits + 1
        } else {
            return nil
        }

        if afterMarker < cursor.upperBound {
            let next = utf8[afterMarker]
            guard next == 0x20 || next == 0x09 else { return nil }
        }

        let markerEndColumn = peek.nextColumn + markerWidth
        var col = markerEndColumn
        var scan = afterMarker
        while scan < cursor.upperBound {
            let byte = utf8[scan]
            if byte == 0x20 {
                col += 1
                scan = utf8.index(after: scan)
            } else if byte == 0x09 {
                col += 4 - (col % 4)
                scan = utf8.index(after: scan)
            } else {
                break
            }
        }
        let hasContent = scan < cursor.upperBound
        let spacesAfter = col - markerEndColumn
        let effectiveSpacesAfter = (!hasContent || spacesAfter >= 5) ? 1 : max(1, spacesAfter)
        let requiredIndent = peek.spaces + markerWidth + effectiveSpacesAfter

        var afterCursor = LineCursor(
            index: afterMarker,
            upperBound: cursor.upperBound,
            column: markerEndColumn,
            virtualSpaces: 0
        )
        if hasContent {
            _ = afterCursor.consumeColumns(effectiveSpacesAfter, in: utf8)
        } else {
            afterCursor.index = cursor.upperBound
        }

        return ScannedListMarker(
            requiredIndent: requiredIndent,
            afterCursor: afterCursor,
            canInterruptParagraph: hasContent && (startNumber == nil || startNumber == 1)
        )
    }

    private func startsTableHere(
        in utf8: String.UTF8View,
        currentContentStart: String.Index,
        currentUpperBound: String.Index,
        nextLineRange: Range<String.Index>
    ) -> Bool {
        guard let headerCols = ChatMarkdownBlockSplitter.tableHeaderCellCountAtContent(
            in: utf8,
            contentStart: currentContentStart,
            upperBound: currentUpperBound
        ) else {
            return false
        }
        var nextCursor = LineCursor(
            index: nextLineRange.lowerBound,
            upperBound: nextLineRange.upperBound,
            column: 0
        )
        for container in containers {
            let peek = nextCursor.peekIndent(in: utf8)
            switch container {
            case .blockQuote:
                guard !peek.isBlank, peek.spaces <= 3, utf8[peek.nextIndex] == 0x3E else { return false }
                consumeBlockQuoteMarker(in: utf8, peek: peek, cursor: &nextCursor)
            case .listItem(let requiredIndent):
                guard !peek.isBlank, peek.spaces >= requiredIndent else { return false }
                _ = nextCursor.consumeColumns(requiredIndent, in: utf8)
            }
        }
        let nextPeek = nextCursor.peekIndent(in: utf8)
        guard !nextPeek.isBlank, nextPeek.spaces <= 3,
              let delimCols = ChatMarkdownBlockSplitter.tableDelimiterCellCountAtContent(
                  in: utf8,
                  contentStart: nextPeek.nextIndex,
                  upperBound: nextCursor.upperBound
              ) else {
            return false
        }
        return headerCols == delimCols
    }
}

/// Deterministic, O(N) linear top-level Markdown block boundary splitter.
enum ChatMarkdownBlockSplitter {
    private typealias LineRecord = MarkdownLineRecord

    private struct IndentInfo {
        let columns: Int
        let contentStart: String.Index
        let isBlank: Bool
    }

    private enum ListStyle: Equatable {
        case unordered(UInt8) // '-', '*', '+'
        case ordered(UInt8)   // '.', ')'
    }

    private struct ListMarker {
        let style: ListStyle
        let startNumber: Int?
        let contentIndent: Int
        let contentStart: String.Index
        let hasContent: Bool

        var canInterruptParagraph: Bool {
            hasContent && (startNumber == nil || startNumber == 1)
        }
    }

    private struct FenceInfo {
        let marker: UInt8
        let length: Int
    }

    private struct NestedFenceInfo {
        let marker: UInt8
        let length: Int
        let minIndent: Int
    }

    private enum HTMLCloser {
        case comment        // -->
        case processing     // ?>
        case declaration    // >
        case cdata          // ]]>
        case rawTag         // </pre>, </script>, </style>, </textarea>
    }

    private enum ActiveBlock {
        case fencedCode(startLineIndex: Int, fence: FenceInfo)
        case htmlBlock(startLineIndex: Int, closer: HTMLCloser)
        case indentedCode(startLineIndex: Int, lastContentLineIndex: Int)
        case list(
            startLineIndex: Int,
            lastContentLineIndex: Int,
            style: ListStyle,
            contentIndent: Int,
            nestedFence: NestedFenceInfo?,
            sawBlankSinceContent: Bool
        )
        case blockQuote(
            startLineIndex: Int,
            lastContentLineIndex: Int,
            canLazyContinue: Bool,
            nestedFence: FenceInfo?
        )
        case table(startLineIndex: Int, lastContentLineIndex: Int)
        case paragraph(startLineIndex: Int, lastContentLineIndex: Int)
    }

    private struct RawBlock {
        let startLineIndex: Int
        let endLineIndex: Int
        let kind: ChatMarkdownBlockSlice.Kind
        var explicitlyClosed: Bool
        let canContinueAcrossBlankLine: Bool

        var canAbsorbAdjacentLine: Bool {
            switch kind {
            case .paragraph, .list, .blockQuote, .table, .indentedCodeBlock:
                return true
            case .heading, .thematicBreak, .fencedCodeBlock:
                return false
            }
        }
    }

    static func split(_ source: String, streaming: Bool) -> ChatMarkdownSplitResult {
        guard !source.isEmpty else {
            return ChatMarkdownSplitResult(
                stableBlocks: [],
                openTailBlocks: [],
                stablePrefix: "",
                openTail: "",
                requiresFullDocumentParse: false
            )
        }

        let utf8 = source.utf8
        let lines = scanLines(utf8)
        var rawBlocks: [RawBlock] = []
        var active: ActiveBlock?
        let requiresFullDocumentParse = containsLinkReferenceDefinition(in: utf8, lines: lines)

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let range = line.contentRange
            let indent = leadingIndent(in: utf8, range: range)

            if let current = active {
                switch current {
                case .fencedCode(let startLineIndex, let fence):
                    if isClosingFence(in: utf8, range: range, indent: indent, fence: fence)
                        && (!streaming || line.hasNewline) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: index,
                            kind: .fencedCodeBlock(closed: true),
                            explicitlyClosed: line.hasNewline,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                    }
                    index += 1

                case .htmlBlock(let startLineIndex, let closer):
                    if matchesHTMLCloser(in: utf8, range: range, closer: closer) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: index,
                            kind: .paragraph,
                            explicitlyClosed: line.hasNewline,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                    }
                    index += 1

                case .indentedCode(let startLineIndex, let lastContentLineIndex):
                    if indent.isBlank {
                        index += 1
                    } else if indent.columns >= 4 {
                        active = .indentedCode(startLineIndex: startLineIndex, lastContentLineIndex: index)
                        index += 1
                    } else {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .indentedCodeBlock,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: true
                        ))
                        active = nil
                        // Reprocess this non-indented line as a new top-level block.
                    }

                case .list(
                    let startLineIndex,
                    let lastContentLineIndex,
                    let style,
                    let contentIndent,
                    let nestedFence,
                    let sawBlank
                ):
                    if let nestedFence {
                        if indent.isBlank {
                            index += 1
                            continue
                        } else if indent.columns >= nestedFence.minIndent {
                            let relativeIndent = indent.columns - nestedFence.minIndent
                            let closed = relativeIndent <= 3 && isClosingFenceAtContent(
                                in: utf8,
                                contentStart: indent.contentStart,
                                upperBound: range.upperBound,
                                fence: FenceInfo(marker: nestedFence.marker, length: nestedFence.length)
                            )
                            active = .list(
                                startLineIndex: startLineIndex,
                                lastContentLineIndex: index,
                                style: style,
                                contentIndent: contentIndent,
                                nestedFence: closed ? nil : nestedFence,
                                sawBlankSinceContent: false
                            )
                            index += 1
                            continue
                        }
                        // Unindented non-blank line closes the nested fence; fall through to list checks.
                    }

                    if indent.isBlank {
                        active = .list(
                            startLineIndex: startLineIndex,
                            lastContentLineIndex: lastContentLineIndex,
                            style: style,
                            contentIndent: contentIndent,
                            nestedFence: nil,
                            sawBlankSinceContent: true
                        )
                        index += 1
                    } else if indent.columns >= contentIndent {
                        let relativeIndent = indent.columns - contentIndent
                        var openedNestedFence: NestedFenceInfo?
                        if relativeIndent <= 3,
                           let fence = parseOpeningFenceAtContent(
                               in: utf8,
                               contentStart: indent.contentStart,
                               upperBound: range.upperBound
                           ) {
                            openedNestedFence = NestedFenceInfo(
                                marker: fence.marker,
                                length: fence.length,
                                minIndent: contentIndent
                            )
                        }
                        active = .list(
                            startLineIndex: startLineIndex,
                            lastContentLineIndex: index,
                            style: style,
                            contentIndent: contentIndent,
                            nestedFence: openedNestedFence,
                            sawBlankSinceContent: false
                        )
                        index += 1
                    } else if indent.columns <= 3 && isThematicBreak(in: utf8, range: range, indent: indent) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .list,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: true
                        ))
                        active = nil
                    } else if indent.columns <= 3,
                              let marker = parseListMarker(in: utf8, range: range, indent: indent) {
                        if marker.style == style {
                            let openedNestedFence = parseListItemInlineFence(
                                in: utf8,
                                marker: marker,
                                upperBound: range.upperBound
                            )
                            active = .list(
                                startLineIndex: startLineIndex,
                                lastContentLineIndex: index,
                                style: style,
                                contentIndent: marker.contentIndent,
                                nestedFence: openedNestedFence,
                                sawBlankSinceContent: false
                            )
                            index += 1
                        } else {
                            rawBlocks.append(RawBlock(
                                startLineIndex: startLineIndex,
                                endLineIndex: lastContentLineIndex,
                                kind: .list,
                                explicitlyClosed: true,
                                canContinueAcrossBlankLine: true
                            ))
                            active = nil
                        }
                    } else if sawBlank {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .list,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: true
                        ))
                        active = nil
                    } else if indent.columns <= 3 && startsBlockInterruptingList(in: utf8, range: range, indent: indent) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .list,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: true
                        ))
                        active = nil
                    } else {
                        // Lazy continuation line inside the current list item.
                        active = .list(
                            startLineIndex: startLineIndex,
                            lastContentLineIndex: index,
                            style: style,
                            contentIndent: contentIndent,
                            nestedFence: nil,
                            sawBlankSinceContent: false
                        )
                        index += 1
                    }

                case .blockQuote(let startLineIndex, let lastContentLineIndex, let canLazyContinue, let nestedFence):
                    if indent.isBlank {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .blockQuote,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                        index += 1
                    } else if isBlockQuoteStart(in: utf8, range: range, indent: indent) {
                        let inner = updateBlockQuoteInnerState(
                            in: utf8,
                            range: range,
                            indent: indent,
                            nestedFence: nestedFence
                        )
                        active = .blockQuote(
                            startLineIndex: startLineIndex,
                            lastContentLineIndex: index,
                            canLazyContinue: inner.canLazyContinue,
                            nestedFence: inner.nestedFence
                        )
                        index += 1
                    } else if !canLazyContinue
                        || (indent.columns <= 3 && startsBlockInterruptingBlockQuote(in: utf8, range: range, indent: indent)) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .blockQuote,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                    } else {
                        active = .blockQuote(
                            startLineIndex: startLineIndex,
                            lastContentLineIndex: index,
                            canLazyContinue: true,
                            nestedFence: nil
                        )
                        index += 1
                    }

                case .table(let startLineIndex, let lastContentLineIndex):
                    if indent.isBlank {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .table,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                        index += 1
                    } else if indent.columns <= 3 && startsBlockInterruptingTable(in: utf8, range: range, indent: indent) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .table,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                    } else {
                        active = .table(startLineIndex: startLineIndex, lastContentLineIndex: index)
                        index += 1
                    }

                case .paragraph(let startLineIndex, let lastContentLineIndex):
                    if indent.isBlank {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .paragraph,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                        index += 1
                    } else if isSetextUnderline(in: utf8, range: range, indent: indent) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: index,
                            kind: .heading,
                            explicitlyClosed: false,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                        index += 1
                    } else if indent.columns <= 3 && startsBlockInterruptingParagraph(in: utf8, range: range, indent: indent) {
                        rawBlocks.append(RawBlock(
                            startLineIndex: startLineIndex,
                            endLineIndex: lastContentLineIndex,
                            kind: .paragraph,
                            explicitlyClosed: true,
                            canContinueAcrossBlankLine: false
                        ))
                        active = nil
                    } else {
                        active = .paragraph(startLineIndex: startLineIndex, lastContentLineIndex: index)
                        index += 1
                    }
                }
                continue
            }

            // No active block: skip blank lines or start a new top-level block.
            if indent.isBlank {
                if !rawBlocks.isEmpty && !rawBlocks[rawBlocks.count - 1].canContinueAcrossBlankLine {
                    rawBlocks[rawBlocks.count - 1].explicitlyClosed = true
                }
                index += 1
                continue
            }

            // Starting a new top-level block seals the preceding top-level block.
            if !rawBlocks.isEmpty {
                rawBlocks[rawBlocks.count - 1].explicitlyClosed = true
            }

            if indent.columns >= 4 {
                active = .indentedCode(startLineIndex: index, lastContentLineIndex: index)
                index += 1
            } else if let fence = parseOpeningFence(in: utf8, range: range, indent: indent) {
                active = .fencedCode(startLineIndex: index, fence: fence)
                index += 1
            } else if isATXHeading(in: utf8, range: range, indent: indent) {
                rawBlocks.append(RawBlock(
                    startLineIndex: index,
                    endLineIndex: index,
                    kind: .heading,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
                index += 1
            } else if isThematicBreak(in: utf8, range: range, indent: indent) {
                rawBlocks.append(RawBlock(
                    startLineIndex: index,
                    endLineIndex: index,
                    kind: .thematicBreak,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
                index += 1
            } else if isBlockQuoteStart(in: utf8, range: range, indent: indent) {
                let inner = updateBlockQuoteInnerState(
                    in: utf8,
                    range: range,
                    indent: indent,
                    nestedFence: nil
                )
                active = .blockQuote(
                    startLineIndex: index,
                    lastContentLineIndex: index,
                    canLazyContinue: inner.canLazyContinue,
                    nestedFence: inner.nestedFence
                )
                index += 1
            } else if let marker = parseListMarker(in: utf8, range: range, indent: indent) {
                let openedNestedFence = parseListItemInlineFence(
                    in: utf8,
                    marker: marker,
                    upperBound: range.upperBound
                )
                active = .list(
                    startLineIndex: index,
                    lastContentLineIndex: index,
                    style: marker.style,
                    contentIndent: marker.contentIndent,
                    nestedFence: openedNestedFence,
                    sawBlankSinceContent: false
                )
                index += 1
            } else if let htmlCloser = parseHTMLBlockOpener(in: utf8, range: range, indent: indent) {
                if matchesHTMLCloser(in: utf8, range: range, closer: htmlCloser) {
                    rawBlocks.append(RawBlock(
                        startLineIndex: index,
                        endLineIndex: index,
                        kind: .paragraph,
                        explicitlyClosed: false,
                        canContinueAcrossBlankLine: false
                    ))
                } else {
                    active = .htmlBlock(startLineIndex: index, closer: htmlCloser)
                }
                index += 1
            } else if startsTable(at: index, lines: lines, utf8: utf8, indent: indent) {
                active = .table(startLineIndex: index, lastContentLineIndex: index + 1)
                index += 2
            } else {
                active = .paragraph(startLineIndex: index, lastContentLineIndex: index)
                index += 1
            }
        }

        // Flush any block still open at EOF.
        if let active {
            switch active {
            case .fencedCode(let startLineIndex, _):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lines.count - 1,
                    kind: .fencedCodeBlock(closed: false),
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
            case .htmlBlock(let startLineIndex, _):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lines.count - 1,
                    kind: .paragraph,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
            case .indentedCode(let startLineIndex, let lastContentLineIndex):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lastContentLineIndex,
                    kind: .indentedCodeBlock,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: true
                ))
            case .list(let startLineIndex, let lastContentLineIndex, _, _, _, _):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lastContentLineIndex,
                    kind: .list,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: true
                ))
            case .blockQuote(let startLineIndex, let lastContentLineIndex, _, _):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lastContentLineIndex,
                    kind: .blockQuote,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
            case .table(let startLineIndex, let lastContentLineIndex):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lastContentLineIndex,
                    kind: .table,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
            case .paragraph(let startLineIndex, let lastContentLineIndex):
                rawBlocks.append(RawBlock(
                    startLineIndex: startLineIndex,
                    endLineIndex: lastContentLineIndex,
                    kind: .paragraph,
                    explicitlyClosed: false,
                    canContinueAcrossBlankLine: false
                ))
            }
        }

        guard !rawBlocks.isEmpty else {
            return ChatMarkdownSplitResult(
                stableBlocks: [],
                openTailBlocks: [],
                stablePrefix: streaming ? "" : source,
                openTail: streaming ? source : "",
                requiresFullDocumentParse: requiresFullDocumentParse
            )
        }

        let stableCount: Int
        if !streaming {
            stableCount = rawBlocks.count
        } else {
            let last = rawBlocks[rawBlocks.count - 1]
            if last.explicitlyClosed {
                stableCount = rawBlocks.count
            } else {
                var candidateCount = rawBlocks.count - 1
                if candidateCount > 0 {
                    let previous = rawBlocks[candidateCount - 1]
                    let adjacentWithoutBlank = previous.endLineIndex + 1 == last.startLineIndex
                    let lastOpenerIncomplete = !lines[last.startLineIndex].hasNewline
                    if adjacentWithoutBlank && lastOpenerIncomplete && previous.canAbsorbAdjacentLine {
                        candidateCount -= 1
                    }
                }
                stableCount = candidateCount
            }
        }

        func makeSlice(_ raw: RawBlock, closed: Bool) -> ChatMarkdownBlockSlice {
            let start = lines[raw.startLineIndex].start
            let end = lines[raw.endLineIndex].contentEnd
            return ChatMarkdownBlockSlice(
                source: String(source[start..<end]),
                startLine: lines[raw.startLineIndex].lineNumber,
                kind: raw.kind,
                isClosed: closed
            )
        }

        let stableBlocks = rawBlocks[..<stableCount].map { makeSlice($0, closed: true) }
        let openTailBlocks = rawBlocks[stableCount...].map { makeSlice($0, closed: false) }

        let stablePrefix: String
        let openTail: String
        if stableCount == 0 {
            stablePrefix = ""
            openTail = source
        } else if stableCount == rawBlocks.count {
            stablePrefix = source
            openTail = ""
        } else {
            let splitIndex = lines[rawBlocks[stableCount].startLineIndex].start
            stablePrefix = String(source[..<splitIndex])
            openTail = String(source[splitIndex...])
        }

        return ChatMarkdownSplitResult(
            stableBlocks: stableBlocks,
            openTailBlocks: openTailBlocks,
            stablePrefix: stablePrefix,
            openTail: openTail,
            requiresFullDocumentParse: requiresFullDocumentParse
        )
    }

    // MARK: - Line Scanning & Classifiers

    static func scanLines(_ utf8: String.UTF8View) -> [MarkdownLineRecord] {
        var lines: [MarkdownLineRecord] = []
        var index = utf8.startIndex
        var lineNumber = 1
        while index < utf8.endIndex {
            let lineStart = index
            while index < utf8.endIndex {
                let byte = utf8[index]
                if byte == 0x0A || byte == 0x0D { break }
                index = utf8.index(after: index)
            }
            let contentEnd = index
            var hasNewline = false
            if index < utf8.endIndex {
                hasNewline = true
                let byte = utf8[index]
                index = utf8.index(after: index)
                if byte == 0x0D, index < utf8.endIndex, utf8[index] == 0x0A {
                    index = utf8.index(after: index)
                }
            }
            lines.append(MarkdownLineRecord(
                start: lineStart,
                contentEnd: contentEnd,
                end: index,
                lineNumber: lineNumber,
                hasNewline: hasNewline
            ))
            lineNumber += 1
        }
        return lines
    }

    private static func leadingIndent(in utf8: String.UTF8View, range: Range<String.Index>) -> IndentInfo {
        var columns = 0
        var index = range.lowerBound
        while index < range.upperBound {
            let byte = utf8[index]
            if byte == 0x20 { // space
                columns += 1
                index = utf8.index(after: index)
            } else if byte == 0x09 { // tab
                columns += 4 - (columns % 4)
                index = utf8.index(after: index)
            } else {
                return IndentInfo(columns: columns, contentStart: index, isBlank: false)
            }
        }
        return IndentInfo(columns: columns, contentStart: range.upperBound, isBlank: true)
    }

    private static func parseOpeningFence(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> FenceInfo? {
        guard indent.columns <= 3, !indent.isBlank else { return nil }
        return parseOpeningFenceAtContent(in: utf8, contentStart: indent.contentStart, upperBound: range.upperBound)
    }

    static func parseOpeningFenceSpecAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> (marker: UInt8, length: Int)? {
        parseOpeningFenceAtContent(in: utf8, contentStart: contentStart, upperBound: upperBound)
            .map { ($0.marker, $0.length) }
    }

    private static func parseOpeningFenceAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> FenceInfo? {
        guard contentStart < upperBound else { return nil }
        let marker = utf8[contentStart]
        guard marker == 0x60 || marker == 0x7E else { return nil } // '`' or '~'
        var index = contentStart
        var length = 0
        while index < upperBound && utf8[index] == marker {
            length += 1
            index = utf8.index(after: index)
        }
        guard length >= 3 else { return nil }
        // CommonMark 4.5: backtick fence info strings cannot contain backtick characters.
        if marker == 0x60 {
            var scan = index
            while scan < upperBound {
                if utf8[scan] == 0x60 { return nil }
                scan = utf8.index(after: scan)
            }
        }
        return FenceInfo(marker: marker, length: length)
    }

    private static func isClosingFence(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo, fence: FenceInfo
    ) -> Bool {
        guard indent.columns <= 3, !indent.isBlank else { return false }
        return isClosingFenceAtContent(
            in: utf8,
            contentStart: indent.contentStart,
            upperBound: range.upperBound,
            fence: fence
        )
    }

    static func isClosingFenceAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index, marker: UInt8, minLength: Int
    ) -> Bool {
        isClosingFenceAtContent(
            in: utf8,
            contentStart: contentStart,
            upperBound: upperBound,
            fence: FenceInfo(marker: marker, length: minLength)
        )
    }

    private static func isClosingFenceAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index, fence: FenceInfo
    ) -> Bool {
        guard contentStart < upperBound, utf8[contentStart] == fence.marker else { return false }
        var index = contentStart
        var length = 0
        while index < upperBound && utf8[index] == fence.marker {
            length += 1
            index = utf8.index(after: index)
        }
        guard length >= fence.length else { return false }
        while index < upperBound {
            let byte = utf8[index]
            if byte != 0x20 && byte != 0x09 { return false }
            index = utf8.index(after: index)
        }
        return true
    }

    private static func isATXHeading(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        guard indent.columns <= 3, !indent.isBlank else { return false }
        return isATXHeadingAtContent(in: utf8, contentStart: indent.contentStart, upperBound: range.upperBound)
    }

    static func isATXHeadingAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Bool {
        var index = contentStart
        var count = 0
        while index < upperBound && utf8[index] == 0x23 { // '#'
            count += 1
            if count > 6 { return false }
            index = utf8.index(after: index)
        }
        guard count >= 1 else { return false }
        if index == upperBound { return true }
        let next = utf8[index]
        return next == 0x20 || next == 0x09
    }

    private static func isThematicBreak(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        guard indent.columns <= 3, !indent.isBlank else { return false }
        return isThematicBreakAtContent(in: utf8, contentStart: indent.contentStart, upperBound: range.upperBound)
    }

    static func isThematicBreakAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Bool {
        guard contentStart < upperBound else { return false }
        let marker = utf8[contentStart]
        guard marker == 0x2D || marker == 0x2A || marker == 0x5F else { return false } // '-', '*', '_'
        var index = contentStart
        var count = 0
        while index < upperBound {
            let byte = utf8[index]
            if byte == marker {
                count += 1
            } else if byte != 0x20 && byte != 0x09 {
                return false
            }
            index = utf8.index(after: index)
        }
        return count >= 3
    }

    private static func isSetextUnderline(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        guard indent.columns <= 3, !indent.isBlank else { return false }
        return isSetextUnderlineAtContent(in: utf8, contentStart: indent.contentStart, upperBound: range.upperBound)
    }

    static func isSetextUnderlineAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Bool {
        guard contentStart < upperBound else { return false }
        let marker = utf8[contentStart]
        guard marker == 0x3D || marker == 0x2D else { return false } // '=' or '-'
        var index = contentStart
        while index < upperBound && utf8[index] == marker {
            index = utf8.index(after: index)
        }
        while index < upperBound {
            let byte = utf8[index]
            if byte != 0x20 && byte != 0x09 { return false }
            index = utf8.index(after: index)
        }
        return true
    }

    private static func isBlockQuoteStart(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        guard indent.columns <= 3, !indent.isBlank else { return false }
        return utf8[indent.contentStart] == 0x3E // '>'
    }

    private static func updateBlockQuoteInnerState(
        in utf8: String.UTF8View,
        range: Range<String.Index>,
        indent: IndentInfo,
        nestedFence: FenceInfo?
    ) -> (canLazyContinue: Bool, nestedFence: FenceInfo?) {
        var innerStart = utf8.index(after: indent.contentStart)
        if innerStart < range.upperBound && (utf8[innerStart] == 0x20 || utf8[innerStart] == 0x09) {
            innerStart = utf8.index(after: innerStart)
        }
        let innerRange = innerStart..<range.upperBound
        let innerIndent = leadingIndent(in: utf8, range: innerRange)

        if let nestedFence {
            if isClosingFence(in: utf8, range: innerRange, indent: innerIndent, fence: nestedFence) {
                return (false, nil)
            }
            return (false, nestedFence)
        }

        if innerIndent.isBlank {
            return (false, nil)
        }
        if let fence = parseOpeningFence(in: utf8, range: innerRange, indent: innerIndent) {
            return (false, fence)
        }
        if isATXHeading(in: utf8, range: innerRange, indent: innerIndent)
            || isThematicBreak(in: utf8, range: innerRange, indent: innerIndent) {
            return (false, nil)
        }
        return (true, nil)
    }

    private static func parseListMarker(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> ListMarker? {
        guard indent.columns <= 3, !indent.isBlank else { return nil }
        guard !isThematicBreak(in: utf8, range: range, indent: indent) else { return nil }

        let first = utf8[indent.contentStart]
        let style: ListStyle
        let startNumber: Int?
        var afterMarker: String.Index
        let markerWidth: Int

        if first == 0x2D || first == 0x2A || first == 0x2B { // '-', '*', '+'
            style = .unordered(first)
            startNumber = nil
            afterMarker = utf8.index(after: indent.contentStart)
            markerWidth = 1
        } else if first >= 0x30 && first <= 0x39 {
            var index = indent.contentStart
            var digits = 0
            var number = 0
            while index < range.upperBound {
                let byte = utf8[index]
                guard byte >= 0x30 && byte <= 0x39 else { break }
                digits += 1
                if digits > 9 { return nil }
                number = number * 10 + Int(byte - 0x30)
                index = utf8.index(after: index)
            }
            guard digits >= 1, index < range.upperBound else { return nil }
            let delimiter = utf8[index]
            guard delimiter == 0x2E || delimiter == 0x29 else { return nil } // '.' or ')'
            style = .ordered(delimiter)
            startNumber = number
            afterMarker = utf8.index(after: index)
            markerWidth = digits + 1
        } else {
            return nil
        }

        // Must be followed by space, tab, or end of line.
        if afterMarker < range.upperBound {
            let next = utf8[afterMarker]
            guard next == 0x20 || next == 0x09 else { return nil }
        }

        let markerEndColumn = indent.columns + markerWidth
        var column = markerEndColumn
        var scan = afterMarker
        while scan < range.upperBound {
            let byte = utf8[scan]
            if byte == 0x20 {
                column += 1
                scan = utf8.index(after: scan)
            } else if byte == 0x09 {
                column += 4 - (column % 4)
                scan = utf8.index(after: scan)
            } else {
                break
            }
        }
        let hasContent = scan < range.upperBound
        let spacesAfter = column - markerEndColumn
        let contentIndent: Int
        if !hasContent || spacesAfter >= 5 {
            contentIndent = markerEndColumn + 1
        } else {
            contentIndent = markerEndColumn + max(1, spacesAfter)
        }
        return ListMarker(
            style: style,
            startNumber: startNumber,
            contentIndent: contentIndent,
            contentStart: scan,
            hasContent: hasContent
        )
    }

    private static func parseListItemInlineFence(
        in utf8: String.UTF8View, marker: ListMarker, upperBound: String.Index
    ) -> NestedFenceInfo? {
        guard marker.hasContent,
              let fence = parseOpeningFenceAtContent(
                  in: utf8,
                  contentStart: marker.contentStart,
                  upperBound: upperBound
              ) else {
            return nil
        }
        return NestedFenceInfo(marker: fence.marker, length: fence.length, minIndent: marker.contentIndent)
    }

    private static func startsBlockInterruptingParagraph(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        if isATXHeading(in: utf8, range: range, indent: indent)
            || parseOpeningFence(in: utf8, range: range, indent: indent) != nil
            || isBlockQuoteStart(in: utf8, range: range, indent: indent)
            || isThematicBreak(in: utf8, range: range, indent: indent)
            || parseHTMLBlockOpener(in: utf8, range: range, indent: indent) != nil {
            return true
        }
        if let marker = parseListMarker(in: utf8, range: range, indent: indent),
           marker.canInterruptParagraph {
            return true
        }
        return false
    }

    private static func startsBlockInterruptingList(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        isATXHeading(in: utf8, range: range, indent: indent)
            || parseOpeningFence(in: utf8, range: range, indent: indent) != nil
            || isBlockQuoteStart(in: utf8, range: range, indent: indent)
            || parseHTMLBlockOpener(in: utf8, range: range, indent: indent) != nil
    }

    private static func startsBlockInterruptingBlockQuote(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        isATXHeading(in: utf8, range: range, indent: indent)
            || parseOpeningFence(in: utf8, range: range, indent: indent) != nil
            || isThematicBreak(in: utf8, range: range, indent: indent)
            || parseListMarker(in: utf8, range: range, indent: indent) != nil
            || parseHTMLBlockOpener(in: utf8, range: range, indent: indent) != nil
    }

    private static func startsBlockInterruptingTable(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Bool {
        if isATXHeading(in: utf8, range: range, indent: indent)
            || parseOpeningFence(in: utf8, range: range, indent: indent) != nil
            || isBlockQuoteStart(in: utf8, range: range, indent: indent)
            || isThematicBreak(in: utf8, range: range, indent: indent)
            || parseHTMLBlockOpener(in: utf8, range: range, indent: indent) != nil {
            return true
        }
        if let marker = parseListMarker(in: utf8, range: range, indent: indent),
           marker.canInterruptParagraph {
            return true
        }
        return false
    }

    // MARK: - GFM Table Detection

    private static func startsTable(
        at index: Int, lines: [LineRecord], utf8: String.UTF8View, indent: IndentInfo
    ) -> Bool {
        guard index + 1 < lines.count else { return false }
        let range = lines[index].contentRange
        guard let headerCols = tableHeaderCellCount(in: utf8, range: range, indent: indent) else {
            return false
        }
        let nextRange = lines[index + 1].contentRange
        let nextIndent = leadingIndent(in: utf8, range: nextRange)
        guard let delimCols = tableDelimiterCellCount(in: utf8, range: nextRange, indent: nextIndent) else {
            return false
        }
        return headerCols == delimCols
    }

    private static func trimTrailingHorizontalSpace(
        in utf8: String.UTF8View, from start: String.Index, to end: String.Index
    ) -> String.Index {
        var cursor = end
        while cursor > start {
            let prev = utf8.index(before: cursor)
            let byte = utf8[prev]
            if byte == 0x20 || byte == 0x09 {
                cursor = prev
            } else {
                break
            }
        }
        return cursor
    }

    private static func tableDelimiterCellCount(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Int? {
        guard indent.columns <= 3, !indent.isBlank else { return nil }
        return tableDelimiterCellCountAtContent(
            in: utf8,
            contentStart: indent.contentStart,
            upperBound: range.upperBound
        )
    }

    static func tableDelimiterCellCountAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Int? {
        let trimmedEnd = trimTrailingHorizontalSpace(in: utf8, from: contentStart, to: upperBound)
        guard contentStart < trimmedEnd else { return nil }

        var start = contentStart
        var end = trimmedEnd
        var hasPipe = false

        if utf8[start] == 0x7C { // '|'
            hasPipe = true
            start = utf8.index(after: start)
        }
        if start < end {
            let last = utf8.index(before: end)
            if utf8[last] == 0x7C {
                hasPipe = true
                end = last
            }
        }
        guard start < end else { return nil }

        var cellCount = 0
        var segmentStart = start
        var cursor = start
        while true {
            let atEnd = cursor == end
            if atEnd || utf8[cursor] == 0x7C {
                if !atEnd { hasPipe = true }
                guard isValidTableDelimiterCell(in: utf8, from: segmentStart, to: cursor) else {
                    return nil
                }
                cellCount += 1
                if atEnd { break }
                cursor = utf8.index(after: cursor)
                segmentStart = cursor
            } else {
                let byte = utf8[cursor]
                if byte != 0x2D && byte != 0x3A && byte != 0x20 && byte != 0x09 {
                    return nil
                }
                cursor = utf8.index(after: cursor)
            }
        }

        if cellCount == 0 || (cellCount == 1 && !hasPipe) { return nil }
        return cellCount
    }

    private static func isValidTableDelimiterCell(
        in utf8: String.UTF8View, from start: String.Index, to end: String.Index
    ) -> Bool {
        var left = start
        while left < end && (utf8[left] == 0x20 || utf8[left] == 0x09) {
            left = utf8.index(after: left)
        }
        var right = trimTrailingHorizontalSpace(in: utf8, from: left, to: end)
        guard left < right else { return false }

        if utf8[left] == 0x3A { // ':'
            left = utf8.index(after: left)
        }
        if left < right {
            let last = utf8.index(before: right)
            if utf8[last] == 0x3A {
                right = last
            }
        }
        guard left < right else { return false }

        var cursor = left
        while cursor < right {
            if utf8[cursor] != 0x2D { return false } // '-'
            cursor = utf8.index(after: cursor)
        }
        return true
    }

    private static func tableHeaderCellCount(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> Int? {
        guard indent.columns <= 3, !indent.isBlank else { return nil }
        return tableHeaderCellCountAtContent(
            in: utf8,
            contentStart: indent.contentStart,
            upperBound: range.upperBound
        )
    }

    static func tableHeaderCellCountAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Int? {
        let trimmedEnd = trimTrailingHorizontalSpace(in: utf8, from: contentStart, to: upperBound)
        guard contentStart < trimmedEnd else { return nil }

        var start = contentStart
        var end = trimmedEnd

        if utf8[start] == 0x7C {
            start = utf8.index(after: start)
        }
        if start < end {
            let last = utf8.index(before: end)
            if utf8[last] == 0x7C && !isEscaped(in: utf8, at: last, lowerBound: start) {
                end = last
            }
        }
        guard start < end else { return nil }

        var cellCount = 1
        var cursor = start
        var escaped = false
        while cursor < end {
            let byte = utf8[cursor]
            if escaped {
                escaped = false
            } else if byte == 0x5C { // '\'
                escaped = true
            } else if byte == 0x7C { // '|'
                cellCount += 1
            }
            cursor = utf8.index(after: cursor)
        }
        return cellCount
    }

    private static func isEscaped(
        in utf8: String.UTF8View, at target: String.Index, lowerBound: String.Index
    ) -> Bool {
        var backslashes = 0
        var cursor = target
        while cursor > lowerBound {
            cursor = utf8.index(before: cursor)
            if utf8[cursor] == 0x5C {
                backslashes += 1
            } else {
                break
            }
        }
        return (backslashes & 1) == 1
    }

    // MARK: - Link Reference Definitions & Multi-Line HTML Blocks

    struct LinkReferenceDefinitionMatch: Equatable {
        let startLineIdx: Int
        let destEndLineIdx: Int
        let titleStartLineIdx: Int?
        let titleStartIndex: String.Index?
        let endLineIdx: Int
    }

    private static func isASCIIPunctuation(_ byte: UInt8) -> Bool {
        (byte >= 0x21 && byte <= 0x2F)
            || (byte >= 0x3A && byte <= 0x40)
            || (byte >= 0x5B && byte <= 0x60)
            || (byte >= 0x7B && byte <= 0x7E)
    }

    /// Strict CommonMark §4.7 link reference definition parser over lines `startLineIdx...endLineIdx`
    /// belonging to the same open paragraph and container chain.
    /// Handles single-line and multi-line labels (`<= 999` chars, non-whitespace content, backslash escapes),
    /// `<...>` and balanced-parenthesis bare destinations (same line or next line), and optional
    /// `"..."`, `'...'`, or `(...)` titles (same line, next line, or multi-line with strict EOL check).
    static func matchLinkReferenceDefinition(
        in utf8: String.UTF8View,
        lines: [MarkdownLineRecord],
        lineResults: [MarkdownContainerScanner.LineResult],
        startLineIdx: Int,
        endLineIdx: Int
    ) -> LinkReferenceDefinitionMatch? {
        guard startLineIdx <= endLineIdx,
              lineResults[startLineIdx].kind == .paragraph,
              lineResults[startLineIdx].innerIndent <= 3 else {
            return nil
        }

        var lineIdx = startLineIdx
        var cursor = lineResults[lineIdx].innerStart
        var lineEnd = lines[lineIdx].contentEnd
        guard cursor < lineEnd, utf8[cursor] == 0x5B else { return nil } // '['
        cursor = utf8.index(after: cursor)

        // 1. Link label (`[...]`, up to 999 characters, at least 1 non-whitespace character, no unescaped `[`/`]`).
        var labelChars = 0
        var hasNonWhitespace = false
        var labelClosed = false
        while true {
            if cursor >= lineEnd {
                lineIdx += 1
                guard lineIdx <= endLineIdx, lineResults[lineIdx].kind == .paragraph else { return nil }
                cursor = lineResults[lineIdx].innerStart
                lineEnd = lines[lineIdx].contentEnd
                labelChars += 1
                if labelChars > 999 { return nil }
                continue
            }
            let b = utf8[cursor]
            if b == 0x5C { // '\'
                let next = utf8.index(after: cursor)
                if next < lineEnd && isASCIIPunctuation(utf8[next]) {
                    cursor = utf8.index(after: next)
                    labelChars += 2
                    hasNonWhitespace = true
                } else {
                    cursor = next
                    labelChars += 1
                    hasNonWhitespace = true
                }
                if labelChars > 999 { return nil }
                continue
            }
            if b == 0x5B { return nil } // unescaped '[' forbidden in label
            if b == 0x5D { // ']'
                cursor = utf8.index(after: cursor)
                labelClosed = true
                break
            }
            if b != 0x20 && b != 0x09 {
                hasNonWhitespace = true
            }
            labelChars += 1
            if labelChars > 999 { return nil }
            cursor = utf8.index(after: cursor)
        }
        guard labelClosed, hasNonWhitespace, cursor < lineEnd, utf8[cursor] == 0x3A else { return nil } // ':'
        cursor = utf8.index(after: cursor)

        // 2. Optional spaces/tabs + at most 1 line ending before link destination.
        while cursor < lineEnd && (utf8[cursor] == 0x20 || utf8[cursor] == 0x09) {
            cursor = utf8.index(after: cursor)
        }
        if cursor >= lineEnd {
            lineIdx += 1
            guard lineIdx <= endLineIdx, lineResults[lineIdx].kind == .paragraph else { return nil }
            cursor = lineResults[lineIdx].innerStart
            lineEnd = lines[lineIdx].contentEnd
            guard cursor < lineEnd else { return nil }
        }

        // 3. Link destination (`<...>` or balanced-paren bare destination on a single line).
        if utf8[cursor] == 0x3C { // '<'
            cursor = utf8.index(after: cursor)
            var closed = false
            while cursor < lineEnd {
                let b = utf8[cursor]
                if b == 0x3E { // '>'
                    cursor = utf8.index(after: cursor)
                    closed = true
                    break
                }
                if b == 0x3C { return nil }
                if b == 0x5C {
                    let next = utf8.index(after: cursor)
                    if next < lineEnd && isASCIIPunctuation(utf8[next]) {
                        cursor = utf8.index(after: next)
                        continue
                    }
                }
                cursor = utf8.index(after: cursor)
            }
            guard closed else { return nil }
        } else {
            let destStart = cursor
            var parenDepth = 0
            while cursor < lineEnd {
                let b = utf8[cursor]
                if b <= 0x20 || b == 0x7F { break }
                if b == 0x5C {
                    let next = utf8.index(after: cursor)
                    if next < lineEnd && isASCIIPunctuation(utf8[next]) {
                        cursor = utf8.index(after: next)
                        continue
                    }
                } else if b == 0x28 { // '('
                    parenDepth += 1
                    if parenDepth > 32 { return nil }
                } else if b == 0x29 { // ')'
                    if parenDepth == 0 { return nil }
                    parenDepth -= 1
                }
                cursor = utf8.index(after: cursor)
            }
            // Apple's `cmark-gfm` (CommonMark 0.29) accepts unbalanced `(` in bare link reference
            // destinations (`[id]: a(`, `[id]: ftp://a.co/x(&copy;`) while rejecting unbalanced `)`.
            guard cursor > destStart else { return nil }
        }
        let destEndLineIdx = lineIdx

        // 4. Whitespace after destination; record whether the definition is already valid without a title.
        let afterDestCursor = cursor
        while cursor < lineEnd && (utf8[cursor] == 0x20 || utf8[cursor] == 0x09) {
            cursor = utf8.index(after: cursor)
        }
        let hadSpaceAfterDest = cursor > afterDestCursor
        let canEndWithoutTitle = (cursor == lineEnd)

        // 5. Try optional link title (must be preceded by whitespace on same line or by a single line break).
        var titleCandidateLineIdx: Int?
        var titleCandidateCursor: String.Index?
        if cursor < lineEnd {
            if hadSpaceAfterDest {
                titleCandidateLineIdx = lineIdx
                titleCandidateCursor = cursor
            }
        } else if lineIdx + 1 <= endLineIdx, lineResults[lineIdx + 1].kind == .paragraph {
            let nextStart = lineResults[lineIdx + 1].innerStart
            if nextStart < lines[lineIdx + 1].contentEnd {
                titleCandidateLineIdx = lineIdx + 1
                titleCandidateCursor = nextStart
            }
        }

        if let tStartLine = titleCandidateLineIdx, let tStartCursor = titleCandidateCursor {
            let opener = utf8[tStartCursor]
            let closer: UInt8?
            switch opener {
            case 0x22: closer = 0x22 // '"'
            case 0x27: closer = 0x27 // '\''
            case 0x28: closer = 0x29 // '(' -> ')'
            default: closer = nil
            }
            if let closer {
                var tLine = tStartLine
                var tCursor = utf8.index(after: tStartCursor)
                var tLineEnd = lines[tLine].contentEnd
                var titleValid = false
                while true {
                    if tCursor >= tLineEnd {
                        tLine += 1
                        guard tLine <= endLineIdx, lineResults[tLine].kind == .paragraph else { break }
                        tCursor = lineResults[tLine].innerStart
                        tLineEnd = lines[tLine].contentEnd
                        continue
                    }
                    let b = utf8[tCursor]
                    if b == 0x5C {
                        let next = utf8.index(after: tCursor)
                        if next < tLineEnd && isASCIIPunctuation(utf8[next]) {
                            tCursor = utf8.index(after: next)
                            continue
                        }
                    } else if b == closer {
                        tCursor = utf8.index(after: tCursor)
                        // After closing delimiter, only optional spaces/tabs may appear on the line.
                        while tCursor < tLineEnd && (utf8[tCursor] == 0x20 || utf8[tCursor] == 0x09) {
                            tCursor = utf8.index(after: tCursor)
                        }
                        if tCursor == tLineEnd {
                            titleValid = true
                        }
                        break
                    } else if opener == 0x28 && b == 0x28 {
                        // CommonMark §4.7: unescaped '(' is forbidden inside parenthesized title.
                        break
                    }
                    tCursor = utf8.index(after: tCursor)
                }
                if titleValid {
                    return LinkReferenceDefinitionMatch(
                        startLineIdx: startLineIdx,
                        destEndLineIdx: destEndLineIdx,
                        titleStartLineIdx: tStartLine,
                        titleStartIndex: tStartCursor,
                        endLineIdx: tLine
                    )
                }
            }
        }

        if canEndWithoutTitle {
            return LinkReferenceDefinitionMatch(
                startLineIdx: startLineIdx,
                destEndLineIdx: destEndLineIdx,
                titleStartLineIdx: nil,
                titleStartIndex: nil,
                endLineIdx: destEndLineIdx
            )
        }
        return nil
    }

    /// Scans all lines outside fenced/indented code blocks (including inside nested blockquotes
    /// and lists) for link/footnote reference definitions (`[label]: ...`, `[^id]: ...`, or
    /// multiline `[multi\nline]: ...`) using the shared `MarkdownContainerScanner`.
    private static func containsLinkReferenceDefinition(
        in utf8: String.UTF8View, lines: [LineRecord]
    ) -> Bool {
        var scanner = MarkdownContainerScanner()
        var openLabelActive = false

        for idx in lines.indices {
            let line = lines[idx]
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            let result = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)

            if result.isCode || result.kind == .blank {
                openLabelActive = false
                continue
            }

            if result.containerChanged {
                openLabelActive = false
            }

            if result.kind == .heading || result.kind == .thematicBreak || result.kind == .tableRow {
                openLabelActive = false
                continue
            }

            guard result.innerStart < line.contentEnd else {
                openLabelActive = false
                continue
            }

            if result.innerIndent <= 3,
               isPotentialLinkReferenceDefinitionAtContent(
                   in: utf8,
                   contentStart: result.innerStart,
                   upperBound: line.contentEnd
               ) {
                return true
            }

            if openLabelActive {
                if hasUnescapedClosingBracketColon(in: utf8, from: result.innerStart, to: line.contentEnd) {
                    return true
                }
                if containsUnescapedByte(0x5B, in: utf8, from: result.innerStart, to: line.contentEnd)
                    || containsUnescapedByte(0x5D, in: utf8, from: result.innerStart, to: line.contentEnd) {
                    openLabelActive = false
                }
            }

            if result.innerIndent <= 3, utf8[result.innerStart] == 0x5B { // '['
                let afterOpen = utf8.index(after: result.innerStart)
                if !containsUnescapedByte(0x5B, in: utf8, from: afterOpen, to: line.contentEnd)
                    && !containsUnescapedByte(0x5D, in: utf8, from: afterOpen, to: line.contentEnd) {
                    openLabelActive = true
                }
            }
        }
        return false
    }

    private static func hasUnescapedClosingBracketColon(
        in utf8: String.UTF8View, from start: String.Index, to end: String.Index
    ) -> Bool {
        var cursor = start
        var escaped = false
        while cursor < end {
            let byte = utf8[cursor]
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x5B {
                return false
            } else if byte == 0x5D {
                let next = utf8.index(after: cursor)
                return next < end && utf8[next] == 0x3A
            }
            cursor = utf8.index(after: cursor)
        }
        return false
    }

    private static func containsUnescapedByte(
        _ target: UInt8, in utf8: String.UTF8View, from start: String.Index, to end: String.Index
    ) -> Bool {
        var cursor = start
        var escaped = false
        while cursor < end {
            let byte = utf8[cursor]
            if escaped {
                escaped = false
            } else if byte == 0x5C {
                escaped = true
            } else if byte == target {
                return true
            }
            cursor = utf8.index(after: cursor)
        }
        return false
    }

    private static func isPotentialLinkReferenceDefinitionAtContent(
        in utf8: String.UTF8View, contentStart: String.Index, upperBound: String.Index
    ) -> Bool {
        guard contentStart < upperBound, utf8[contentStart] == 0x5B else { // '['
            return false
        }
        var cursor = utf8.index(after: contentStart)
        var labelChars = 0
        var escaped = false
        while cursor < upperBound {
            let byte = utf8[cursor]
            if escaped {
                escaped = false
                labelChars += 1
            } else if byte == 0x5C {
                escaped = true
            } else if byte == 0x5B { // unescaped '[' cannot appear inside link label
                return false
            } else if byte == 0x5D { // ']'
                let next = utf8.index(after: cursor)
                return labelChars > 0 && next < upperBound && utf8[next] == 0x3A // ':'
            } else {
                labelChars += 1
            }
            cursor = utf8.index(after: cursor)
        }
        return false
    }

    private static let htmlRawTags: [StaticString] = ["<pre", "<script", "<style", "<textarea"]

    private static func parseHTMLBlockOpener(
        in utf8: String.UTF8View, range: Range<String.Index>, indent: IndentInfo
    ) -> HTMLCloser? {
        guard indent.columns <= 3, !indent.isBlank, utf8[indent.contentStart] == 0x3C else { // '<'
            return nil
        }
        let sub = utf8[indent.contentStart..<range.upperBound]
        if startsWithASCII(sub, "<!--") { return .comment }
        if startsWithASCII(sub, "<?") { return .processing }
        if startsWithASCII(sub, "<![CDATA[") { return .cdata }
        if sub.count >= 3 {
            let secondIdx = utf8.index(after: indent.contentStart)
            let thirdIdx = utf8.index(after: secondIdx)
            if utf8[secondIdx] == 0x21 { // '!'
                let third = utf8[thirdIdx]
                if third >= 0x41 && third <= 0x5A { return .declaration } // A-Z
            }
        }
        for tag in htmlRawTags {
            if startsWithASCIICaseInsensitiveTag(sub, tag) {
                return .rawTag
            }
        }
        return nil
    }

    private static func matchesHTMLCloser(
        in utf8: String.UTF8View, range: Range<String.Index>, closer: HTMLCloser
    ) -> Bool {
        let sub = utf8[range]
        switch closer {
        case .comment:
            return containsASCII(sub, "-->")
        case .processing:
            return containsASCII(sub, "?>")
        case .declaration:
            return sub.contains(0x3E) // '>'
        case .cdata:
            return containsASCII(sub, "]]>")
        case .rawTag:
            return containsASCIICaseInsensitive(sub, "</pre>")
                || containsASCIICaseInsensitive(sub, "</script>")
                || containsASCIICaseInsensitive(sub, "</style>")
                || containsASCIICaseInsensitive(sub, "</textarea>")
        }
    }

    private static func startsWithASCII(_ slice: String.UTF8View.SubSequence, _ needle: StaticString) -> Bool {
        needle.withUTF8Buffer { buffer in
            guard slice.count >= buffer.count else { return false }
            var idx = slice.startIndex
            for byte in buffer {
                if slice[idx] != byte { return false }
                idx = slice.index(after: idx)
            }
            return true
        }
    }

    private static func startsWithASCIICaseInsensitiveTag(
        _ slice: String.UTF8View.SubSequence, _ tag: StaticString
    ) -> Bool {
        tag.withUTF8Buffer { buffer in
            guard slice.count >= buffer.count else { return false }
            var idx = slice.startIndex
            for byte in buffer {
                if asciiLowercased(slice[idx]) != byte { return false }
                idx = slice.index(after: idx)
            }
            if idx == slice.endIndex { return true }
            let boundary = slice[idx]
            return boundary == 0x20 || boundary == 0x09 || boundary == 0x3E // ' ', '\t', '>'
        }
    }

    private static func containsASCII(_ slice: String.UTF8View.SubSequence, _ needle: StaticString) -> Bool {
        needle.withUTF8Buffer { buffer in
            guard !buffer.isEmpty, slice.count >= buffer.count else { return false }
            var start = slice.startIndex
            let limit = slice.index(slice.endIndex, offsetBy: -(buffer.count - 1))
            while start < limit {
                var idx = start
                var matched = true
                for byte in buffer {
                    if slice[idx] != byte {
                        matched = false
                        break
                    }
                    idx = slice.index(after: idx)
                }
                if matched { return true }
                start = slice.index(after: start)
            }
            return false
        }
    }

    private static func containsASCIICaseInsensitive(
        _ slice: String.UTF8View.SubSequence, _ needle: StaticString
    ) -> Bool {
        needle.withUTF8Buffer { buffer in
            guard !buffer.isEmpty, slice.count >= buffer.count else { return false }
            var start = slice.startIndex
            let limit = slice.index(slice.endIndex, offsetBy: -(buffer.count - 1))
            while start < limit {
                var idx = start
                var matched = true
                for byte in buffer {
                    if asciiLowercased(slice[idx]) != byte {
                        matched = false
                        break
                    }
                    idx = slice.index(after: idx)
                }
                if matched { return true }
                start = slice.index(after: start)
            }
            return false
        }
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (byte >= 0x41 && byte <= 0x5A) ? (byte + 32) : byte
    }
}

// MARK: - Thread-Safe CoreText Table Measurement

/// Non-isolated, thread-safe table column measurement using CoreText (`CTLine`) instead of AppKit `NSStringDrawing`.
enum ChatMarkdownTableMetrics {
    private static let measureFonts: (regular: NSFont, semibold: NSFont) = {
        let calloutSize = NSFont.systemFontSize - 1
        return (
            NSFont.systemFont(ofSize: calloutSize),
            NSFont.systemFont(ofSize: calloutSize, weight: .semibold)
        )
    }()

    static func measureColumnWidths(count: Int, rows: [ChatMarkdownDocument.Block]) -> [CGFloat] {
        guard count > 0 else { return [] }
        let minimumWidth: CGFloat = 48
        let maximumWidth: CGFloat = 340
        let fonts = measureFonts
        var widths = Array(repeating: minimumWidth, count: count)

        for row in rows {
            let font = row.kind == .tableHeaderRow ? fonts.semibold : fonts.regular
            for cell in row.children {
                guard case .tableCell(let index) = cell.kind, widths.indices.contains(index),
                      widths[index] < maximumWidth else { continue }
                let text = String(cell.text.characters.prefix(160))
                guard !text.isEmpty else { continue }
                let width = ceil(measureTextWidth(text, font: font)) + 14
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

    private static func measureTextWidth(_ text: String, font: NSFont) -> CGFloat {
        if !text.contains(where: \.isNewline) {
            let attributed = NSAttributedString(string: text, attributes: [.font: font])
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
        }
        var widest: CGFloat = 0
        for segment in text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline) {
            let attributed = NSAttributedString(string: String(segment), attributes: [.font: font])
            let line = CTLineCreateWithAttributedString(attributed as CFAttributedString)
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
            if width > widest { widest = width }
        }
        return widest
    }
}

// MARK: - Block Indexing, Caching & Prewarm

extension ChatMarkdownDocument.Block {
    func reindexed(topIndex: Int) -> Self {
        var localIndex = 0
        return Self.assignStableIDs(self, topIndex: topIndex, localIndex: &localIndex)
    }

    private static func assignStableIDs(_ block: Self, topIndex: Int, localIndex: inout Int) -> Self {
        let assignedID = ChatMarkdownDocument.stableBlockID(topIndex: topIndex, localIndex: localIndex)
        localIndex += 1
        let reindexedChildren = block.children.map {
            assignStableIDs($0, topIndex: topIndex, localIndex: &localIndex)
        }
        return Self(
            id: assignedID,
            kind: block.kind,
            text: block.text,
            children: reindexedChildren,
            taskChecked: block.taskChecked,
            tableColumnWidths: block.tableColumnWidths,
            tableNeedsViewer: block.tableNeedsViewer
        )
    }
}

extension ChatMarkdownDocument {
    private final class CachedDocument: NSObject {
        let document: ChatMarkdownDocument
        init(_ document: ChatMarkdownDocument) { self.document = document }
    }

    /// Thread-safe cached entry for a parsed top-level block slice.
    /// Keeps an immutable lock-free fast path for its primary `topIndex` so repeated streaming deltas
    /// reuse frozen prefix blocks in O(1) with zero tree traversal or allocations.
    private final class CachedBlockEntry: NSObject {
        private let lock = NSLock()
        let primaryTopIndex: Int
        let primaryBlocks: [Block]
        private var secondaryTopIndex: Int?
        private var secondaryBlocks: [Block]?

        init(topIndex: Int, blocks: [Block]) {
            self.primaryTopIndex = topIndex
            self.primaryBlocks = blocks
        }

        func blocks(atBaseTopIndex baseTopIndex: Int) -> [Block] {
            if baseTopIndex == primaryTopIndex {
                return primaryBlocks
            }
            lock.lock()
            if secondaryTopIndex == baseTopIndex, let secondaryBlocks {
                lock.unlock()
                return secondaryBlocks
            }
            lock.unlock()
            let reindexed = primaryBlocks.enumerated().map { offset, block in
                block.reindexed(topIndex: baseTopIndex + offset)
            }
            lock.lock()
            secondaryTopIndex = baseTopIndex
            secondaryBlocks = reindexed
            lock.unlock()
            return reindexed
        }
    }

    private static let documentCache: NSCache<NSString, CachedDocument> = {
        let cache = NSCache<NSString, CachedDocument>()
        cache.countLimit = 256
        cache.totalCostLimit = 8 * 1024 * 1024
        return cache
    }()

    /// Small dedicated cache for active streaming snapshots so high-frequency deltas do not evict
    /// historical completed messages from `documentCache`.
    private static let streamingDocumentCache: NSCache<NSString, CachedDocument> = {
        let cache = NSCache<NSString, CachedDocument>()
        cache.countLimit = 16
        cache.totalCostLimit = 2 * 1024 * 1024
        return cache
    }()

    /// Thread-safe cache of individual sealed top-level blocks keyed by `(allowsAttachmentLinks, sliceSource)`.
    private static let blockCache: NSCache<NSString, CachedBlockEntry> = {
        let cache = NSCache<NSString, CachedBlockEntry>()
        cache.countLimit = 2048
        cache.totalCostLimit = 12 * 1024 * 1024
        return cache
    }()

    private static let maxCacheableBlockBytes = 512 * 1024

    private final class ParseMetricsState: @unchecked Sendable {
        var enabled = false
        let lock = NSLock()
        var metrics = ChatMarkdownParseMetrics()
    }

    private static let metricsState = ParseMetricsState()

    /// Whether test/benchmark parse metric counters are active. Off by default in production
    /// so parsing takes zero metric lock acquisitions or character-count traversals.
    static var parseMetricsEnabled: Bool {
        metricsState.enabled
    }

    static func setParseMetricsEnabled(_ enabled: Bool) {
        metricsState.lock.lock()
        metricsState.enabled = enabled
        metricsState.lock.unlock()
    }

    /// Snapshot of incremental parsing metrics (for unit tests and benchmarks).
    static var parseMetrics: ChatMarkdownParseMetrics {
        metricsState.lock.lock()
        let snapshot = metricsState.metrics
        metricsState.lock.unlock()
        return snapshot
    }

    static func resetParseMetrics() {
        metricsState.lock.lock()
        metricsState.metrics = ChatMarkdownParseMetrics()
        metricsState.lock.unlock()
    }

    static func clearStreamingCacheForTesting() {
        streamingDocumentCache.removeAllObjects()
    }

    static func resetCachesForTesting() {
        documentCache.removeAllObjects()
        streamingDocumentCache.removeAllObjects()
        blockCache.removeAllObjects()
        resetParseMetrics()
    }

    private static func recordMetrics(
        documentCacheHits: Int = 0,
        blockCacheHits: Int = 0,
        blocksParsed: Int = 0,
        fullDocumentParses: Int = 0,
        parsedCharacterCount: Int = 0,
        reusedCharacterCount: Int = 0
    ) {
        guard metricsState.enabled else { return }
        metricsState.lock.lock()
        metricsState.metrics.documentCacheHits += documentCacheHits
        metricsState.metrics.blockCacheHits += blockCacheHits
        metricsState.metrics.blocksParsed += blocksParsed
        metricsState.metrics.fullDocumentParses += fullDocumentParses
        metricsState.metrics.parsedCharacterCount += parsedCharacterCount
        metricsState.metrics.reusedCharacterCount += reusedCharacterCount
        metricsState.lock.unlock()
    }

    /// Promotes an identical cached streaming document into the finalized `documentCache`
    /// with zero parsing. Called outside `EquatableView` drawing short-circuits so
    /// `streaming: true -> false` always promotes even when rendered text is unchanged.
    @discardableResult
    static func promoteCachedIfPresent(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool
    ) -> Bool {
        let key = documentCacheKey(
            effectiveSource: effectiveSource,
            rawDisplaySource: rawDisplaySource,
            allowsAttachmentLinks: allowsAttachmentLinks,
            hasOpenLineTransform: false
        )
        if documentCache.object(forKey: key) != nil {
            return true
        }
        guard let hit = streamingDocumentCache.object(forKey: key) else {
            return false
        }
        let cost = max(64, effectiveSource.utf8.count * 4)
        documentCache.setObject(hit, forKey: key, cost: cost)
        return true
    }

    /// Deterministic block ID derived from the top-level block ordinal (`topIndex`) and its
    /// pre-order position inside that top-level subtree (`localIndex`).
    /// Preserves identical IDs across streaming deltas and across `streaming: true -> false`.
    static func stableBlockID(topIndex: Int, localIndex: Int) -> Int {
        ((topIndex + 1) << 24) | (localIndex & 0xFF_FFFF)
    }

    private static func documentCacheKey(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool,
        hasOpenLineTransform: Bool
    ) -> NSString {
        let flags = (allowsAttachmentLinks ? 1 : 0) | (hasOpenLineTransform ? 2 : 0)
        let prefix = "\(flags)\u{0}"
        if effectiveSource == rawDisplaySource {
            return (prefix + effectiveSource) as NSString
        }
        return (prefix + effectiveSource + "\u{0}" + rawDisplaySource) as NSString
    }

    private static func blockCacheKey(source: String, allowsAttachmentLinks: Bool) -> NSString {
        let prefix = allowsAttachmentLinks ? "1\u{0}" : "0\u{0}"
        return (prefix + source) as NSString
    }

    static func cached(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool,
        streaming: Bool = false,
        authoritativeSource: String? = nil
    ) -> ChatMarkdownDocument {
        let hasOpenLineTransform = streaming
            && hasStreamingOpenLineTransform(
                in: effectiveSource,
                rawSource: rawDisplaySource,
                authoritativeSource: authoritativeSource
            )
        let key = documentCacheKey(
            effectiveSource: effectiveSource,
            rawDisplaySource: rawDisplaySource,
            allowsAttachmentLinks: allowsAttachmentLinks,
            hasOpenLineTransform: hasOpenLineTransform
        )
        if !hasOpenLineTransform, let hit = documentCache.object(forKey: key) {
            recordMetrics(documentCacheHits: 1)
            return hit.document
        }
        if let hit = streamingDocumentCache.object(forKey: key) {
            if !streaming && !hasOpenLineTransform {
                let cost = max(64, effectiveSource.utf8.count * 4)
                documentCache.setObject(hit, forKey: key, cost: cost)
            }
            recordMetrics(documentCacheHits: 1)
            return hit.document
        }

        let document = ChatMarkdownDocument(
            effectiveSource: effectiveSource,
            rawDisplaySource: rawDisplaySource,
            allowsAttachmentLinks: allowsAttachmentLinks,
            streaming: streaming,
            authoritativeSource: authoritativeSource
        )
        let cost = max(64, effectiveSource.utf8.count * 4)
        let entry = CachedDocument(document)
        if streaming {
            streamingDocumentCache.setObject(entry, forKey: key, cost: cost)
        } else {
            documentCache.setObject(entry, forKey: key, cost: cost)
        }
        return document
    }

    /// Thread-safe background prewarm entry point for a single Markdown message.
    /// Populates both block-level and document-level caches, including CoreText table widths.
    static func prewarm(source: String, allowsAttachmentLinks: Bool = false) {
        guard !source.isEmpty else { return }
        let rawDisplay = normalizeChatMarkdown(source)
        _ = cached(
            effectiveSource: rawDisplay,
            rawDisplaySource: rawDisplay,
            allowsAttachmentLinks: allowsAttachmentLinks,
            streaming: false
        )
    }

    /// Thread-safe batch prewarm entry point for multiple messages with per-message link policy.
    static func prewarm(sources: [(source: String, allowsAttachmentLinks: Bool)]) {
        for item in sources {
            prewarm(source: item.source, allowsAttachmentLinks: item.allowsAttachmentLinks)
        }
    }

    /// Thread-safe batch prewarm entry point for multiple messages sharing the same link policy.
    static func prewarm(sources: [String], allowsAttachmentLinks: Bool = false) {
        for source in sources {
            prewarm(source: source, allowsAttachmentLinks: allowsAttachmentLinks)
        }
    }

    static func buildIncrementalBlocks(
        effectiveSource: String,
        rawDisplaySource: String,
        allowsAttachmentLinks: Bool,
        streaming: Bool,
        authoritativeSource: String? = nil
    ) -> [Block] {
        guard !effectiveSource.isEmpty || !rawDisplaySource.isEmpty else { return [] }
        let collectMetrics = metricsState.enabled

        let hasSyntheticTailTransform: Bool
        let splitSource: String
        if effectiveSource == rawDisplaySource {
            hasSyntheticTailTransform = false
            splitSource = rawDisplaySource
        } else if effectiveSource.utf8.count < rawDisplaySource.utf8.count,
                  rawDisplaySource.hasPrefix(effectiveSource) {
            hasSyntheticTailTransform = false
            splitSource = effectiveSource
        } else {
            hasSyntheticTailTransform = true
            splitSource = rawDisplaySource
        }

        let effectiveStreaming = streaming || hasSyntheticTailTransform
        let split = ChatMarkdownBlockSplitter.split(splitSource, streaming: effectiveStreaming)

        if split.requiresFullDocumentParse
            || (hasSyntheticTailTransform && (split.openTail.isEmpty || !effectiveSource.hasPrefix(split.stablePrefix))) {
            if collectMetrics {
                recordMetrics(fullDocumentParses: 1, parsedCharacterCount: effectiveSource.count)
            }
            return parseSliceBlocks(
                effectiveSource: effectiveSource,
                rawDisplaySource: rawDisplaySource,
                allowsAttachmentLinks: allowsAttachmentLinks,
                baseTopIndex: 0,
                deferUnstableOpenLine: streaming,
                authoritativeSource: authoritativeSource
            )
        }

        if split.stableBlocks.isEmpty && split.openTail.isEmpty {
            if collectMetrics {
                recordMetrics(fullDocumentParses: 1, parsedCharacterCount: effectiveSource.count)
            }
            return parseSliceBlocks(
                effectiveSource: effectiveSource,
                rawDisplaySource: rawDisplaySource,
                allowsAttachmentLinks: allowsAttachmentLinks,
                baseTopIndex: 0,
                deferUnstableOpenLine: streaming,
                authoritativeSource: authoritativeSource
            )
        }

        var assembled: [Block] = []
        assembled.reserveCapacity(split.stableBlocks.count + max(1, split.openTailBlocks.count))
        var nextTopIndex = 0
        var blockHits = 0
        var blocksParsed = 0
        var parsedChars = 0
        var reusedChars = 0

        for slice in split.stableBlocks {
            let key = blockCacheKey(source: slice.source, allowsAttachmentLinks: allowsAttachmentLinks)
            if let hit = blockCache.object(forKey: key) {
                let reused = hit.blocks(atBaseTopIndex: nextTopIndex)
                assembled.append(contentsOf: reused)
                nextTopIndex += reused.count
                if collectMetrics {
                    blockHits += 1
                    reusedChars += slice.source.count
                }
            } else {
                let parsed = parseSliceBlocks(
                    effectiveSource: slice.source,
                    rawDisplaySource: slice.source,
                    allowsAttachmentLinks: allowsAttachmentLinks,
                    baseTopIndex: nextTopIndex
                )
                let byteCount = slice.source.utf8.count
                if byteCount <= maxCacheableBlockBytes {
                    let entry = CachedBlockEntry(topIndex: nextTopIndex, blocks: parsed)
                    blockCache.setObject(entry, forKey: key, cost: max(64, byteCount * 4))
                }
                assembled.append(contentsOf: parsed)
                nextTopIndex += parsed.count
                if collectMetrics {
                    blocksParsed += 1
                    parsedChars += slice.source.count
                }
            }
        }

        if !split.openTail.isEmpty {
            let rawTail = split.openTail
            let effectiveTail = hasSyntheticTailTransform
                ? String(effectiveSource.dropFirst(split.stablePrefix.count))
                : rawTail
            let authTail: String?
            if let authoritativeSource, authoritativeSource.hasPrefix(split.stablePrefix) {
                authTail = String(authoritativeSource.dropFirst(split.stablePrefix.count))
            } else {
                authTail = nil
            }
            let tailBlocks = parseSliceBlocks(
                effectiveSource: effectiveTail,
                rawDisplaySource: rawTail,
                allowsAttachmentLinks: allowsAttachmentLinks,
                baseTopIndex: nextTopIndex,
                deferUnstableOpenLine: streaming,
                authoritativeSource: authTail
            )
            assembled.append(contentsOf: tailBlocks)
            nextTopIndex += tailBlocks.count
            if collectMetrics {
                blocksParsed += 1
                parsedChars += effectiveTail.count
            }
        }

        if collectMetrics {
            recordMetrics(
                blockCacheHits: blockHits,
                blocksParsed: blocksParsed,
                parsedCharacterCount: parsedChars,
                reusedCharacterCount: reusedChars
            )
        }
        return assembled
    }
}
