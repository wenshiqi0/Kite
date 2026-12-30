import Foundation
import SwiftUI

struct ChatTurnStop: Identifiable, Equatable {
    let id: ChatEntry.ID
    let ordinal: Int
    let questionPreview: String
    let answerPreview: String
}

struct ChatTurnIndexUpdateResult: Equatable {
    let stops: [ChatTurnStop]
    let usedTrailingFastPath: Bool
}

enum ChatTurnIndex {
    static let maxQuestionPreviewLength = 80
    static let maxAnswerPreviewLength = 96
    static let maxVisibleStops = 24

    /// Builds a chronological index of real user dialogue turns from projected timeline entries.
    /// Skips tool groups, tool/error roles, global instruction envelopes, and pure tool/skill-context items.
    static func build(from entries: [ChatEntry]) -> [ChatTurnStop] {
        var stops: [ChatTurnStop] = []
        var currentFinalAnswer: String?
        var currentAnyAnswer: String?

        func finalizeCurrentTurn() {
            guard !stops.isEmpty else { return }
            let answer = currentFinalAnswer ?? currentAnyAnswer ?? ""
            if !answer.isEmpty {
                let lastIndex = stops.count - 1
                let previous = stops[lastIndex]
                stops[lastIndex] = ChatTurnStop(
                    id: previous.id,
                    ordinal: previous.ordinal,
                    questionPreview: previous.questionPreview,
                    answerPreview: answer
                )
            }
            currentFinalAnswer = nil
            currentAnyAnswer = nil
        }

        for entry in entries {
            guard case .message(let item) = entry else { continue }
            switch item.role {
            case .user:
                guard isSubstantiveUserTurn(item) else { continue }
                let preview = userQuestionPreview(from: item.blocks)
                finalizeCurrentTurn()
                stops.append(ChatTurnStop(
                    id: entry.id,
                    ordinal: stops.count + 1,
                    questionPreview: preview,
                    answerPreview: ""
                ))
            case .assistant:
                guard !stops.isEmpty, !item.isChatSkillContextOnly else { continue }
                let preview = assistantAnswerPreview(from: item.blocks)
                guard !preview.isEmpty else { continue }
                currentAnyAnswer = preview
                if !item.intermediate {
                    currentFinalAnswer = preview
                }
            case .tool, .error:
                continue
            }
        }

        finalizeCurrentTurn()
        return stops
    }

    /// Updates the turn index from explicit `ChatTimelineChange` provenance.
    /// Uses `updateTrailingTurn` ONLY when `baseVersion` is contiguous (`change.from == baseVersion`),
    /// the change is not a `reset`, `change.tailOnly` is true, and `existing` is non-empty.
    /// Non-tail edits, same-length resets, prepends, role changes, and skipped versions rebuild fully.
    static func applyUpdate(
        _ existing: [ChatTurnStop],
        from baseVersion: ChatTimelineVersion?,
        change: ChatTimelineChange,
        entries: [ChatEntry]
    ) -> ChatTurnIndexUpdateResult {
        if let baseVersion, baseVersion == change.to, change.edits.isEmpty, !change.reset {
            return ChatTurnIndexUpdateResult(stops: existing, usedTrailingFastPath: true)
        }
        let canUseTrailingFastPath = !existing.isEmpty
            && baseVersion != nil
            && change.from == baseVersion
            && !change.reset
            && change.tailOnly
        if canUseTrailingFastPath {
            return ChatTurnIndexUpdateResult(
                stops: updateTrailingTurn(existing, for: entries),
                usedTrailingFastPath: true
            )
        }
        return ChatTurnIndexUpdateResult(
            stops: build(from: entries),
            usedTrailingFastPath: false
        )
    }

    /// Incrementally updates only the trailing turn's answer preview when a live reply updates
    /// in place at the tail of an unchanged entry sequence, avoiding an O(N) scan per delta.
    static func updateTrailingTurn(
        _ existing: [ChatTurnStop],
        for entries: [ChatEntry]
    ) -> [ChatTurnStop] {
        guard !existing.isEmpty,
              let lastStop = existing.last,
              case .message(let tailItem)? = entries.last,
              tailItem.role == .assistant else {
            return build(from: entries)
        }

        // Scan backward only within the final turn back to `lastStop.id`.
        var currentFinalAnswer: String?
        var currentAnyAnswer: String?
        var foundStop = false
        for index in stride(from: entries.count - 1, through: 0, by: -1) {
            let entry = entries[index]
            if entry.id == lastStop.id {
                foundStop = true
                break
            }
            guard case .message(let item) = entry else { continue }
            switch item.role {
            case .user:
                // A newer real user turn exists after `lastStop`; fall back to a full rebuild.
                if isSubstantiveUserTurn(item) {
                    return build(from: entries)
                }
            case .assistant:
                guard !item.isChatSkillContextOnly else { continue }
                let preview = assistantAnswerPreview(from: item.blocks)
                guard !preview.isEmpty else { continue }
                if currentAnyAnswer == nil {
                    currentAnyAnswer = preview
                }
                if !item.intermediate && currentFinalAnswer == nil {
                    currentFinalAnswer = preview
                }
            case .tool, .error:
                continue
            }
        }
        guard foundStop else { return build(from: entries) }

        let nextAnswer = currentFinalAnswer ?? currentAnyAnswer ?? ""
        if nextAnswer == lastStop.answerPreview {
            return existing
        }
        var updated = existing
        updated[updated.count - 1] = ChatTurnStop(
            id: lastStop.id,
            ordinal: lastStop.ordinal,
            questionPreview: lastStop.questionPreview,
            answerPreview: nextAnswer
        )
        return updated
    }

    /// Returns the turn stop ID that owns `entryID`, or nil if `entryID` precedes the first turn.
    static func turnID(
        containing entryID: ChatEntry.ID,
        in entries: [ChatEntry],
        stops: [ChatTurnStop]
    ) -> ChatEntry.ID? {
        guard !stops.isEmpty else { return nil }
        let stopIDs = Set(stops.map(\.id))
        var activeTurn: ChatEntry.ID?
        for entry in entries {
            if stopIDs.contains(entry.id) {
                activeTurn = entry.id
            }
            if entry.id == entryID {
                return activeTurn
            }
        }
        return nil
    }

    /// Computes the current active turn per `docs/spec/client-interaction.md` §4.3:
    /// the last turn whose user message top edge sits at or above the upper third of the viewport.
    static func activeTurnID(
        rowMinYs: [(id: ChatEntry.ID, minY: CGFloat)],
        stops: [ChatTurnStop],
        viewportHeight: CGFloat
    ) -> ChatEntry.ID? {
        guard !stops.isEmpty, viewportHeight > 0 else { return nil }
        let stopIDs = Set(stops.map(\.id))
        let threshold = viewportHeight / 3.0
        var active: ChatEntry.ID?
        var firstVisibleStop: ChatEntry.ID?
        for item in rowMinYs where stopIDs.contains(item.id) {
            if firstVisibleStop == nil && item.minY >= 0 && item.minY <= viewportHeight {
                firstVisibleStop = item.id
            }
            if item.minY <= threshold + 0.5 {
                active = item.id
            }
        }
        return active ?? firstVisibleStop
    }

    /// Samples up to `limit` stops while preserving first/last boundaries, chronological order,
    /// and prioritized IDs (such as bookmarked turns and the active turn).
    static func sampleStops(
        _ stops: [ChatTurnStop],
        limit: Int = maxVisibleStops,
        prioritizing pinnedIDs: Set<ChatEntry.ID> = []
    ) -> [ChatTurnStop] {
        guard limit > 0, !stops.isEmpty else { return [] }
        if stops.count <= limit { return stops }
        if limit == 1 { return [stops[stops.count - 1]] }

        let lastIndex = stops.count - 1
        var selectedIndices: [Int] = []
        selectedIndices.reserveCapacity(limit)
        for slot in 0..<limit {
            let scaled = Double(slot) * Double(lastIndex) / Double(limit - 1)
            selectedIndices.append(Int(scaled.rounded()))
        }

        if !pinnedIDs.isEmpty {
            var selectedSet = Set(selectedIndices)
            let pinnedIndices = stops.indices.filter { pinnedIDs.contains(stops[$0].id) }
            let pinnedSet = Set(pinnedIndices)

            for pinned in pinnedIndices where !selectedSet.contains(pinned) {
                // Prefer replacing the nearest non-pinned interior slot; fall back to any non-pinned slot.
                let replacementPosition = bestReplacementSlot(
                    in: selectedIndices,
                    for: pinned,
                    pinned: pinnedSet,
                    lastIndex: lastIndex,
                    protectEndpoints: true
                ) ?? bestReplacementSlot(
                    in: selectedIndices,
                    for: pinned,
                    pinned: pinnedSet,
                    lastIndex: lastIndex,
                    protectEndpoints: false
                )
                guard let pos = replacementPosition else { break }
                selectedSet.remove(selectedIndices[pos])
                selectedIndices[pos] = pinned
                selectedSet.insert(pinned)
            }
        }

        selectedIndices.sort()
        return selectedIndices.map { stops[$0] }
    }

    /// Strips Markdown syntax (headings, emphasis, backticks, fences, list/quote prefixes, links/images)
    /// and collapses whitespace into a single plain-text preview line bounded to `maxLength` characters (§4.4).
    static func collapsedPreview(_ text: String, maxLength: Int) -> String {
        guard maxLength > 0, !text.isEmpty else { return "" }
        let plain = stripMarkdownForPreview(text, maxSourceCharacters: max(256, maxLength * 6))
        return collapsePlainText(plain, maxLength: maxLength)
    }

    /// Strips common Markdown syntax from a bounded prefix so turn previews render clean plain text (§4.4)
    /// while remaining strictly O(maxSourceCharacters) even for very large or adversarial inputs
    /// (never calls `text.count` on unbounded input and avoids quadratic bracket/backtick rescans).
    static func stripMarkdownForPreview(_ text: String, maxSourceCharacters: Int = 1024) -> String {
        guard !text.isEmpty, maxSourceCharacters > 0 else { return "" }
        let slice = text.prefix(maxSourceCharacters)

        var outputSegments: [String] = []
        var proseBuffer: [String] = []
        var openFence: (char: Character, length: Int)? = nil

        func flushProse() {
            guard !proseBuffer.isEmpty else { return }
            let joined = proseBuffer.joined(separator: " ")
            proseBuffer.removeAll(keepingCapacity: true)
            let stripped = stripInlineMarkdown(joined[...])
            if !stripped.isEmpty {
                outputSegments.append(stripped)
            }
        }

        for rawLine in slice.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let trimmed = rawLine.drop(while: { $0 == " " || $0 == "\t" })
            if let fence = openFence {
                if isClosingCodeFence(trimmed, char: fence.char, minLength: fence.length) {
                    openFence = nil
                } else {
                    let codeLine = trimmed.trimmingCharacters(in: .whitespaces)
                    if !codeLine.isEmpty {
                        outputSegments.append(codeLine)
                    }
                }
                continue
            }

            if let opening = openingCodeFence(trimmed) {
                flushProse()
                openFence = opening
                continue
            }

            if trimmed.isEmpty {
                flushProse()
                continue
            }

            if isHorizontalRule(trimmed) || isReferenceLinkDefinition(trimmed) {
                flushProse()
                continue
            }

            let blockStripped = stripBlockPrefixes(trimmed)
            if !blockStripped.isEmpty {
                proseBuffer.append(String(blockStripped))
            }
        }
        flushProse()
        return outputSegments.joined(separator: " ")
    }

    /// CommonMark §4.5 opening fence: 3+ `` ` `` with NO backtick in the info string, or 3+ `~`.
    /// Inline spans like `` ```ChatPane.swift``` `` contain a backtick after the opening run, so they are NOT fences.
    private static func openingCodeFence(_ line: Substring) -> (char: Character, length: Int)? {
        guard let first = line.first, first == "`" || first == "~" else { return nil }
        let run = line.prefix(while: { $0 == first })
        guard run.count >= 3 else { return nil }
        let rest = line.dropFirst(run.count)
        if first == "`" && rest.contains("`") {
            return nil
        }
        return (first, run.count)
    }

    private static func isClosingCodeFence(_ line: Substring, char: Character, minLength: Int) -> Bool {
        let run = line.prefix(while: { $0 == char })
        guard run.count >= minLength else { return false }
        let rest = line.dropFirst(run.count)
        return rest.allSatisfy { $0 == " " || $0 == "\t" }
    }

    /// CommonMark §4.7 reference link definition: `[label]: destination [optional-title]`.
    private static func isReferenceLinkDefinition(_ line: Substring) -> Bool {
        guard line.first == "[" else { return false }
        var idx = line.index(after: line.startIndex)
        var hasLabelChar = false
        var closeBracket: Substring.Index? = nil
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\\" {
                let next = line.index(after: idx)
                if next < line.endIndex {
                    hasLabelChar = true
                    idx = line.index(after: next)
                    continue
                }
                return false
            }
            if ch == "[" { return false }
            if ch == "]" {
                closeBracket = idx
                break
            }
            if !ch.isWhitespace { hasLabelChar = true }
            idx = line.index(after: idx)
        }
        guard hasLabelChar, let endBracket = closeBracket else { return false }
        let afterBracket = line.index(after: endBracket)
        guard afterBracket < line.endIndex, line[afterBracket] == ":" else { return false }

        var dest = line[line.index(after: afterBracket)...].drop(while: { $0 == " " || $0 == "\t" })
        guard !dest.isEmpty else { return false }

        if dest.first == "<" {
            let inner = dest.dropFirst()
            guard let closeAngle = inner.firstIndex(of: ">") else { return false }
            dest = inner[inner.index(after: closeAngle)...]
        } else {
            // Destination token must have no whitespace (e.g. `https://host/path`).
            let token = dest.prefix(while: { !$0.isWhitespace })
            guard !token.isEmpty else { return false }
            dest = dest.dropFirst(token.count)
        }

        let trailing = dest.drop(while: { $0 == " " || $0 == "\t" })
        if trailing.isEmpty { return true }
        // Allow optional quoted/parenthesized title after the destination URL.
        if let quote = trailing.first, quote == "\"" || quote == "'" || quote == "(" {
            let closing: Character = (quote == "(") ? ")" : quote
            let trimmedTail = trailing.drop(while: { _ in false }).trimmingCharacters(in: .whitespaces)
            return trimmedTail.count >= 2 && trimmedTail.last == closing
        }
        return false
    }

    private static func isHorizontalRule(_ line: Substring) -> Bool {
        let stripped = line.filter { $0 != " " && $0 != "\t" }
        guard stripped.count >= 3, let first = stripped.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return stripped.allSatisfy { $0 == first }
    }

    private static func stripBlockPrefixes(_ line: Substring) -> Substring {
        var s = line
        while true {
            s = s.drop(while: { $0 == " " || $0 == "\t" })
            // Blockquote prefix: `> ` or `>`
            if s.hasPrefix(">") {
                s = s.dropFirst()
                if s.first == " " { s = s.dropFirst() }
                continue
            }
            // ATX heading prefix: `### `
            if s.first == "#" {
                let hashes = s.prefix(while: { $0 == "#" })
                if hashes.count <= 6 {
                    let afterHashes = s.dropFirst(hashes.count)
                    if afterHashes.isEmpty || afterHashes.first == " " || afterHashes.first == "\t" {
                        s = afterHashes.drop(while: { $0 == " " || $0 == "\t" })
                        // Strip optional closing `###`
                        while s.hasSuffix(" ") || s.hasSuffix("\t") { s = s.dropLast() }
                        if s.hasSuffix("#") {
                            let withoutEndHashes = s.prefix(while: { _ in true })
                            var end = withoutEndHashes.endIndex
                            while end > withoutEndHashes.startIndex && withoutEndHashes[withoutEndHashes.index(before: end)] == "#" {
                                end = withoutEndHashes.index(before: end)
                            }
                            if end == withoutEndHashes.startIndex || withoutEndHashes[withoutEndHashes.index(before: end)] == " " {
                                s = withoutEndHashes[..<end]
                            }
                        }
                        continue
                    }
                }
            }
            // Unordered list bullet: `- `, `* `, `+ `, `• `
            if let first = s.first, (first == "-" || first == "*" || first == "+" || first == "•") {
                let rest = s.dropFirst()
                if rest.first == " " || rest.first == "\t" {
                    s = rest.drop(while: { $0 == " " || $0 == "\t" })
                    // Optional task checkbox: `[ ] ` or `[x] ` / `[X] `
                    if s.hasPrefix("[ ] ") || s.hasPrefix("[x] ") || s.hasPrefix("[X] ") {
                        s = s.dropFirst(4)
                    }
                    continue
                }
            }
            // Ordered list prefix: `1. ` or `1) `
            let digits = s.prefix(while: { $0.isASCII && $0.isNumber })
            if !digits.isEmpty && digits.count <= 4 {
                let afterDigits = s.dropFirst(digits.count)
                if (afterDigits.hasPrefix(". ") || afterDigits.hasPrefix(") ")) {
                    s = afterDigits.dropFirst(2)
                    continue
                }
            }
            break
        }
        return s
    }

    private static func stripInlineMarkdown(_ line: Substring) -> String {
        let chars = Array(line)
        let n = chars.count
        var tokens: [(char: Character, literal: Bool)] = []
        tokens.reserveCapacity(n)

        // Precompute code-span close indices and bracket match indices in strictly linear O(n) passes
        // so adversarial inputs like `[[[[[[...` or unmatched backticks never rescan quadratically.
        var backtickRunsByLength: [Int: [Int]] = [:]
        do {
            var k = 0
            while k < n {
                if chars[k] == "`" {
                    var run = 0
                    while k + run < n && chars[k + run] == "`" { run += 1 }
                    backtickRunsByLength[run, default: []].append(k)
                    k += run
                } else {
                    k += 1
                }
            }
        }

        var codeSpanEnd = [Int](repeating: -1, count: n)
        var runCursorByLength: [Int: Int] = [:]
        var matchingBracket = [Int](repeating: -1, count: n)
        do {
            var bracketStack: [Int] = []
            var k = 0
            while k < n {
                let ch = chars[k]
                if ch == "\\", k + 1 < n {
                    k += 2
                    continue
                }
                if ch == "`" {
                    var run = 0
                    while k + run < n && chars[k + run] == "`" { run += 1 }
                    if let positions = backtickRunsByLength[run] {
                        var cursor = runCursorByLength[run] ?? 0
                        while cursor < positions.count && positions[cursor] <= k {
                            cursor += 1
                        }
                        runCursorByLength[run] = cursor
                        if cursor < positions.count {
                            let closeStart = positions[cursor]
                            codeSpanEnd[k] = closeStart + run
                            k = closeStart + run
                            continue
                        }
                    }
                    k += run
                    continue
                }
                if ch == "[" {
                    bracketStack.append(k)
                } else if ch == "]", let openPos = bracketStack.popLast() {
                    matchingBracket[openPos] = k
                }
                k += 1
            }
        }

        func findBalancedClosingParen(from start: Int) -> Int? {
            var depth = 1
            var j = start
            while j < n {
                let ch = chars[j]
                if ch == "\\", j + 1 < n {
                    j += 2
                    continue
                }
                if ch == "(" {
                    depth += 1
                } else if ch == ")" {
                    depth -= 1
                    if depth == 0 { return j }
                }
                j += 1
            }
            return nil
        }

        // Pass 1: escapes, inline code spans, and links/images (supporting nested labels,
        // balanced URL parentheses, and truncated destinations) in linear O(n) time.
        var i = 0
        while i < n {
            let c = chars[i]

            if c == "\\", i + 1 < n {
                let next = chars[i + 1]
                if "*_`~#[]()!>\\-".contains(next) {
                    tokens.append((next, true))
                    i += 2
                    continue
                }
            }

            if c == "`" {
                var ticks = 0
                while i + ticks < n && chars[i + ticks] == "`" { ticks += 1 }
                let endAfterTicks = codeSpanEnd[i]
                if endAfterTicks > i + ticks {
                    let innerEnd = endAfterTicks - ticks
                    let inner = String(chars[(i + ticks)..<innerEnd]).trimmingCharacters(in: .whitespaces)
                    for ch in inner { tokens.append((ch, true)) }
                    i = endAfterTicks
                } else {
                    // Unclosed backtick run (e.g. truncated code span): strip the backticks.
                    i += ticks
                }
                continue
            }

            if c == "[" || (c == "!" && i + 1 < n && chars[i + 1] == "[") {
                let isImage = (c == "!")
                let openBracket = isImage ? i + 1 : i
                let labelStart = openBracket + 1
                let closeBracket = matchingBracket[openBracket]
                if closeBracket >= labelStart {
                    let afterBracket = closeBracket + 1
                    if afterBracket < n && chars[afterBracket] == "(" {
                        let labelSub = String(chars[labelStart..<closeBracket])
                        let strippedLabel = stripInlineMarkdown(labelSub[...])
                        for ch in strippedLabel { tokens.append((ch, true)) }
                        if let closeParen = findBalancedClosingParen(from: afterBracket + 1) {
                            i = closeParen + 1
                        } else {
                            // Truncated destination URL: drop the unclosed `(url...` tail.
                            i = n
                        }
                        continue
                    } else if afterBracket < n && chars[afterBracket] == "[" {
                        let labelSub = String(chars[labelStart..<closeBracket])
                        let strippedLabel = stripInlineMarkdown(labelSub[...])
                        for ch in strippedLabel { tokens.append((ch, true)) }
                        let closeRef = matchingBracket[afterBracket]
                        if closeRef > afterBracket {
                            i = closeRef + 1
                        } else {
                            i = n
                        }
                        continue
                    }
                }
            }

            tokens.append((c, false))
            i += 1
        }

        // Pass 2: paired CommonMark-style emphasis (`*`, `_`) and strikethrough (`~~`).
        // Unpaired/isolated markers (e.g. `2 * 3`, `a * b * c`, intraword `chat_turn_rail`) stay intact.
        let count = tokens.count
        var removed = [Bool](repeating: false, count: count)

        struct DelimRun {
            let marker: Character
            let start: Int
            let end: Int // exclusive
            var remaining: Int
            let canOpen: Bool
            let canClose: Bool
        }

        func isMarkdownPunct(_ c: Character) -> Bool {
            c.isPunctuation || c.isSymbol
        }

        var runs: [DelimRun] = []
        var idx = 0
        while idx < count {
            let tok = tokens[idx]
            if !tok.literal && (tok.char == "*" || tok.char == "_" || tok.char == "~") {
                let marker = tok.char
                var end = idx + 1
                while end < count && !tokens[end].literal && tokens[end].char == marker {
                    end += 1
                }
                let length = end - idx
                if marker == "~" && length != 2 {
                    idx = end
                    continue
                }
                let prev = idx > 0 ? tokens[idx - 1].char : nil
                let next = end < count ? tokens[end].char : nil
                let prevWS = prev.map(\.isWhitespace) ?? true
                let nextWS = next.map(\.isWhitespace) ?? true
                let prevPunct = prev.map(isMarkdownPunct) ?? false
                let nextPunct = next.map(isMarkdownPunct) ?? false

                let leftFlanking = !nextWS && (!nextPunct || prevWS || prevPunct)
                let rightFlanking = !prevWS && (!prevPunct || nextWS || nextPunct)
                let canOpen: Bool
                let canClose: Bool
                switch marker {
                case "*":
                    canOpen = leftFlanking
                    canClose = rightFlanking
                case "_":
                    canOpen = leftFlanking && (!rightFlanking || prevPunct)
                    canClose = rightFlanking && (!leftFlanking || nextPunct)
                default: // "~~"
                    canOpen = !nextWS
                    canClose = !prevWS
                }
                if canOpen || canClose {
                    runs.append(DelimRun(
                        marker: marker, start: idx, end: end,
                        remaining: length, canOpen: canOpen, canClose: canClose
                    ))
                }
                idx = end
            } else {
                idx += 1
            }
        }

        var openStack: [Int] = []
        for rIdx in runs.indices {
            if runs[rIdx].canClose {
                while runs[rIdx].remaining > 0 {
                    guard let stackPos = openStack.lastIndex(where: { openIdx in
                        runs[openIdx].marker == runs[rIdx].marker && runs[openIdx].remaining > 0
                    }) else {
                        break
                    }
                    let openIdx = openStack[stackPos]
                    let take: Int
                    if runs[rIdx].marker == "~" {
                        take = 2
                    } else if runs[openIdx].remaining >= 2 && runs[rIdx].remaining >= 2 {
                        take = 2
                    } else {
                        take = 1
                    }
                    let openRemoveStart = runs[openIdx].start + (runs[openIdx].remaining - take)
                    for p in openRemoveStart..<(openRemoveStart + take) {
                        removed[p] = true
                    }
                    let closeAlreadyRemoved = (runs[rIdx].end - runs[rIdx].start) - runs[rIdx].remaining
                    let closeRemoveStart = runs[rIdx].start + closeAlreadyRemoved
                    for p in closeRemoveStart..<(closeRemoveStart + take) {
                        removed[p] = true
                    }
                    runs[openIdx].remaining -= take
                    runs[rIdx].remaining -= take
                    // Drop any unmatched openers nested between this matched pair.
                    if stackPos + 1 < openStack.count {
                        openStack.removeSubrange((stackPos + 1)..<openStack.count)
                    }
                    if runs[openIdx].remaining == 0 {
                        openStack.remove(at: stackPos)
                    }
                }
            }
            if runs[rIdx].canOpen && runs[rIdx].remaining > 0 {
                openStack.append(rIdx)
            }
        }

        var out = ""
        out.reserveCapacity(count)
        for p in 0..<count where !removed[p] {
            out.append(tokens[p].char)
        }
        return out
    }

    private static func collapsePlainText(_ text: String, maxLength: Int) -> String {
        guard maxLength > 0, !text.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(min(text.utf8.count, maxLength + 1))
        var count = 0
        var pendingSpace = false
        var truncated = false

        for character in text {
            if character.isWhitespace || character.isNewline {
                if count > 0 {
                    pendingSpace = true
                }
                continue
            }
            if count >= maxLength {
                truncated = true
                break
            }
            if pendingSpace {
                if count + 1 >= maxLength {
                    truncated = true
                    break
                }
                result.append(" ")
                count += 1
                pendingSpace = false
            }
            result.append(character)
            count += 1
        }

        if truncated {
            while result.last == " " {
                result.removeLast()
            }
            result.append("…")
        }
        return result
    }

    private static func bestReplacementSlot(
        in selectedIndices: [Int],
        for target: Int,
        pinned: Set<Int>,
        lastIndex: Int,
        protectEndpoints: Bool
    ) -> Int? {
        var bestPos: Int?
        var bestDistance = Int.max
        for (pos, candidate) in selectedIndices.enumerated() {
            if pinned.contains(candidate) { continue }
            if protectEndpoints && (candidate == 0 || candidate == lastIndex) { continue }
            let distance = abs(candidate - target)
            if distance < bestDistance {
                bestDistance = distance
                bestPos = pos
            }
        }
        return bestPos
    }

    /// Returns true if a user message represents a real conversation turn (preserving turn boundaries
    /// even when Markdown sanitization reduces syntax-only content like `![](img.png)` to empty text).
    private static func isSubstantiveUserTurn(_ item: ItemInfo) -> Bool {
        guard !item.isGlobalChatInstructions, !item.isChatSkillContextOnly else { return false }
        return hasSubstantiveUserContent(in: item.blocks)
    }

    private static func hasSubstantiveUserContent(in blocks: [BlockInfo]) -> Bool {
        for block in blocks {
            switch block {
            case .text(let text):
                if text.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
                    return true
                }
            case .questionReply(let reply):
                if reply.answer.contains(where: { !$0.isWhitespace && !$0.isNewline })
                    || reply.question.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
                    return true
                }
            case .attachment(let file):
                if file.name.contains(where: { !$0.isWhitespace && !$0.isNewline }) {
                    return true
                }
            case .skillSelection(let names):
                if names.contains(where: { name in name.contains(where: { !$0.isWhitespace && !$0.isNewline }) }) {
                    return true
                }
            default:
                continue
            }
        }
        return false
    }

    private static func userQuestionPreview(from blocks: [BlockInfo]) -> String {
        let prose = extractProsePreview(from: blocks, maxLength: maxQuestionPreviewLength)
        if !prose.isEmpty { return prose }

        for block in blocks {
            if case .questionReply(let reply) = block {
                let answer = collapsedPreview(reply.answer, maxLength: maxQuestionPreviewLength)
                if !answer.isEmpty { return answer }
                let question = collapsedPreview(reply.question, maxLength: maxQuestionPreviewLength)
                if !question.isEmpty { return question }
            }
        }

        // Literal attachment filenames (e.g. `__init__.py`, `a*b.txt`) must never have Markdown stripped.
        let attachmentNames = blocks.compactMap { block -> String? in
            guard case .attachment(let file) = block else { return nil }
            let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if !attachmentNames.isEmpty {
            return collapsePlainText(attachmentNames.joined(separator: ", "), maxLength: maxQuestionPreviewLength)
        }

        let skills = blocks.flatMap { block -> [String] in
            guard case .skillSelection(let names) = block else { return [] }
            return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if !skills.isEmpty {
            return collapsePlainText(skills.joined(separator: ", "), maxLength: maxQuestionPreviewLength)
        }

        return ""
    }

    private static func assistantAnswerPreview(from blocks: [BlockInfo]) -> String {
        let prose = extractProsePreview(from: blocks, maxLength: maxAnswerPreviewLength)
        if !prose.isEmpty { return prose }

        for block in blocks {
            if case .questionReply(let reply) = block {
                let answer = collapsedPreview(reply.answer, maxLength: maxAnswerPreviewLength)
                if !answer.isEmpty { return answer }
            }
        }

        let attachmentNames = blocks.compactMap { block -> String? in
            guard case .attachment(let file) = block else { return nil }
            let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if !attachmentNames.isEmpty {
            return collapsePlainText(attachmentNames.joined(separator: ", "), maxLength: maxAnswerPreviewLength)
        }

        return ""
    }

    private static func extractProsePreview(from blocks: [BlockInfo], maxLength: Int) -> String {
        guard maxLength > 0 else { return "" }
        let sourceBudget = max(256, maxLength * 6)
        var rawParts: [String] = []
        var collectedSource = 0

        for block in blocks {
            guard case .text(let text) = block, !text.isEmpty else { continue }
            let remaining = sourceBudget - collectedSource
            guard remaining > 0 else { break }
            // Take bounded prefix directly without calling `text.count` on unbounded input (O(remaining)).
            let prefix = text.prefix(remaining)
            let taken = prefix.count
            rawParts.append(String(prefix))
            collectedSource += taken
            if collectedSource >= sourceBudget { break }
        }
        guard !rawParts.isEmpty else { return "" }
        let plain = rawParts
            .map { stripMarkdownForPreview($0, maxSourceCharacters: sourceBudget) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return collapsePlainText(plain, maxLength: maxLength)
    }
}

// MARK: - Local Per-Conversation Turn Bookmarks

/// Local reading-state bookmarks stored strictly in `UserDefaults`, isolated by conversation key
/// and bounded in capacity so host directories and shared core state are never polluted.
final class ChatTurnBookmarkStore: @unchecked Sendable {
    static let shared = ChatTurnBookmarkStore()
    static let defaultStorageKey = "kite.chat.turnBookmarks.v1"
    static let defaultMaxConversations = 64
    static let defaultMaxBookmarksPerConversation = 64

    private struct ConversationRecord: Codable, Equatable {
        var conversation: String
        var entryKeys: [String]
    }

    private struct Payload: Codable, Equatable {
        var conversations: [ConversationRecord]
    }

    private let defaults: UserDefaults
    private let storageKey: String
    private let maxConversations: Int
    private let maxBookmarksPerConversation: Int
    private let lock = NSLock()
    private var loaded = false
    private var records: [ConversationRecord] = []

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = defaultStorageKey,
        maxConversations: Int = defaultMaxConversations,
        maxBookmarksPerConversation: Int = defaultMaxBookmarksPerConversation
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.maxConversations = max(1, maxConversations)
        self.maxBookmarksPerConversation = max(1, maxBookmarksPerConversation)
    }

    /// Legacy joined key format (`host + US + context`) retained only for reading/migrating
    /// bookmarks persisted before switching to opaque Rust `conversationContext` keys.
    static func legacyConversationKey(host: String?, conversation: String) -> String? {
        guard !conversation.isEmpty, let host, !host.isEmpty else { return nil }
        return "\(host)\u{1F}\(conversation)"
    }

    /// Returns the canonical opaque `conversationContext` directly without parsing or re-joining host.
    static func conversationKey(conversationContext: String) -> String {
        conversationContext
    }

    func bookmarks(for conversation: String, legacyHost: String? = nil) -> Set<ChatEntry.ID> {
        guard !conversation.isEmpty else { return [] }
        return lock.withLock {
            loadIfNeededLocked()
            let combined = combinedEntryKeysLocked(for: conversation, legacyHost: legacyHost)
            return Set(combined.compactMap(Self.decodeEntryID))
        }
    }

    func contains(_ id: ChatEntry.ID, in conversation: String, legacyHost: String? = nil) -> Bool {
        guard !conversation.isEmpty else { return false }
        let encoded = Self.encodeEntryID(id)
        return lock.withLock {
            loadIfNeededLocked()
            return combinedEntryKeysLocked(for: conversation, legacyHost: legacyHost).contains(encoded)
        }
    }

    @discardableResult
    func toggle(_ id: ChatEntry.ID, in conversation: String, legacyHost: String? = nil) -> Bool {
        guard !conversation.isEmpty else { return false }
        let encoded = Self.encodeEntryID(id)
        return lock.withLock {
            loadIfNeededLocked()
            var entryKeys = extractAndConsolidateRecordLocked(for: conversation, legacyHost: legacyHost)
            let nowBookmarked: Bool
            if let keyIndex = entryKeys.firstIndex(of: encoded) {
                entryKeys.remove(at: keyIndex)
                nowBookmarked = false
            } else {
                entryKeys.append(encoded)
                trimEntries(&entryKeys)
                nowBookmarked = true
            }
            if !entryKeys.isEmpty {
                records.append(ConversationRecord(conversation: conversation, entryKeys: entryKeys))
                trimConversationsLocked()
            }
            persistLocked()
            return nowBookmarked
        }
    }

    func setBookmarked(_ bookmarked: Bool, id: ChatEntry.ID, in conversation: String, legacyHost: String? = nil) {
        guard !conversation.isEmpty else { return }
        let encoded = Self.encodeEntryID(id)
        lock.withLock {
            loadIfNeededLocked()
            var entryKeys = extractAndConsolidateRecordLocked(for: conversation, legacyHost: legacyHost)
            if bookmarked {
                entryKeys.removeAll { $0 == encoded }
                entryKeys.append(encoded)
                trimEntries(&entryKeys)
            } else {
                entryKeys.removeAll { $0 == encoded }
            }
            if !entryKeys.isEmpty {
                records.append(ConversationRecord(conversation: conversation, entryKeys: entryKeys))
                trimConversationsLocked()
            }
            persistLocked()
        }
    }

    func clear(conversation: String, legacyHost: String? = nil) {
        guard !conversation.isEmpty else { return }
        lock.withLock {
            loadIfNeededLocked()
            let matchingKeys = matchingStorageKeysLocked(for: conversation, legacyHost: legacyHost)
            let before = records.count
            records.removeAll { matchingKeys.contains($0.conversation) }
            if records.count != before {
                persistLocked()
            }
        }
    }

    private func matchingStorageKeysLocked(for conversation: String, legacyHost: String?) -> Set<String> {
        var keys: Set<String> = [conversation]
        if let legacyHost, !legacyHost.isEmpty {
            keys.insert("\(legacyHost)\u{1F}\(conversation)")
            keys.insert("\(legacyHost)::\(conversation)")
        } else {
            let unitSepSuffix = "\u{1F}\(conversation)"
            let colonSuffix = "::\(conversation)"
            let legacyCandidates = records.filter {
                $0.conversation.hasSuffix(unitSepSuffix) || $0.conversation.hasSuffix(colonSuffix)
            }
            if legacyCandidates.count == 1, let only = legacyCandidates.first {
                keys.insert(only.conversation)
            }
        }
        return keys
    }

    private func combinedEntryKeysLocked(for conversation: String, legacyHost: String?) -> [String] {
        let matchingKeys = matchingStorageKeysLocked(for: conversation, legacyHost: legacyHost)
        var ordered: [String] = []
        var seen = Set<String>()
        // Preserve legacy entries first, then canonical entries, so canonical order wins on dedupe/trim.
        for record in records where record.conversation != conversation && matchingKeys.contains(record.conversation) {
            for key in record.entryKeys where seen.insert(key).inserted {
                ordered.append(key)
            }
        }
        if let canonical = records.first(where: { $0.conversation == conversation }) {
            for key in canonical.entryKeys {
                if !seen.insert(key).inserted {
                    ordered.removeAll { $0 == key }
                }
                ordered.append(key)
            }
        }
        trimEntries(&ordered)
        return ordered
    }

    private func extractAndConsolidateRecordLocked(for conversation: String, legacyHost: String?) -> [String] {
        let matchingKeys = matchingStorageKeysLocked(for: conversation, legacyHost: legacyHost)
        let merged = combinedEntryKeysLocked(for: conversation, legacyHost: legacyHost)
        records.removeAll { matchingKeys.contains($0.conversation) }
        return merged
    }

    private func loadIfNeededLocked() {
        guard !loaded else { return }
        loaded = true
        guard let data = defaults.data(forKey: storageKey),
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            records = []
            return
        }
        records = payload.conversations
    }

    private func persistLocked() {
        if records.isEmpty {
            defaults.removeObject(forKey: storageKey)
            return
        }
        if let data = try? JSONEncoder().encode(Payload(conversations: records)) {
            defaults.set(data, forKey: storageKey)
        }
    }

    private func trimEntries(_ keys: inout [String]) {
        if keys.count > maxBookmarksPerConversation {
            keys.removeFirst(keys.count - maxBookmarksPerConversation)
        }
    }

    private func trimConversationsLocked() {
        if records.count > maxConversations {
            records.removeFirst(records.count - maxConversations)
        }
    }

    private static func encodeEntryID(_ id: ChatEntry.ID) -> String {
        switch id {
        case .message(let raw): "m:\(raw)"
        case .work(let anchor): "w:\(anchor)"
        }
    }

    private static func decodeEntryID(_ encoded: String) -> ChatEntry.ID? {
        if encoded.hasPrefix("m:") {
            return .message(String(encoded.dropFirst(2)))
        }
        if encoded.hasPrefix("w:") {
            return .work(String(encoded.dropFirst(2)))
        }
        return nil
    }
}

// MARK: - Transcript Search Engine

struct ChatTranscriptSearchOptions: Equatable, Sendable {
    var includeTools: Bool = false

    init(includeTools: Bool = false) {
        self.includeTools = includeTools
    }
}

struct ChatTranscriptSearchMatch: Equatable, Sendable {
    let entryID: ChatEntry.ID
    let matchCount: Int
    let preview: String
    /// Exact item IDs inside this entry that actually matched the query.
    /// For `.message(item)` this is `[item.id]`; for `.work(group)` only the individual
    /// `ChatToolCall.id`s that matched are recorded.
    let itemIDs: Set<String>

    init(
        entryID: ChatEntry.ID,
        matchCount: Int,
        preview: String,
        itemIDs: Set<String> = []
    ) {
        self.entryID = entryID
        self.matchCount = matchCount
        self.preview = preview
        self.itemIDs = itemIDs
    }
}

enum ChatTranscriptSearcher {
    static let maxPreviewLength = 96

    /// Searches entries case-insensitively in **latest-first** order.
    /// Skips global instruction envelopes; searches prose & question-reply cards by default,
    /// and includes tool metadata/arguments/output (and skill context) when `options.includeTools` is enabled.
    static func search(
        query: String,
        in entries: [ChatEntry],
        options: ChatTranscriptSearchOptions = .init(),
        checkCancellation: Bool = false
    ) -> [ChatTranscriptSearchMatch] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, !entries.isEmpty else { return [] }

        var matches: [ChatTranscriptSearchMatch] = []
        for entry in entries.reversed() {
            if checkCancellation && Task.isCancelled {
                return []
            }
            if let match = matchEntry(
                entry,
                needle: needle,
                options: options,
                checkCancellation: checkCancellation
            ) {
                matches.append(match)
            }
        }
        return matches
    }

    /// Computes the next or previous cyclic index in a match list of size `count`.
    static func steppedIndex(current: Int?, count: Int, forward: Bool) -> Int? {
        guard count > 0 else { return nil }
        guard let current, current >= 0, current < count else {
            return forward ? 0 : count - 1
        }
        if forward {
            return (current + 1) % count
        }
        return (current - 1 + count) % count
    }

    private static func matchEntry(
        _ entry: ChatEntry,
        needle: String,
        options: ChatTranscriptSearchOptions,
        checkCancellation: Bool
    ) -> ChatTranscriptSearchMatch? {
        var totalMatches = 0
        var firstPreview: String?
        var matchedItemIDs = Set<String>()

        func scan(_ text: String) {
            guard !text.isEmpty else { return }
            var searchStart = text.startIndex
            while searchStart < text.endIndex,
                  let range = text.range(of: needle, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
                guard !range.isEmpty else { break }
                totalMatches += 1
                if firstPreview == nil {
                    firstPreview = snippet(in: text, around: range, maxLength: maxPreviewLength)
                }
                searchStart = range.upperBound
            }
        }

        func scanTool(_ tool: ToolInfo) {
            guard !tool.hidden else { return }
            var seenMetadata = Set<String>()
            let metadataCandidates: [String] = [
                tool.chatCallTitle,
                tool.chatTemplateTitle,
                tool.intent ?? "",
                tool.target ?? "",
                tool.extraTarget ?? "",
                tool.formattedDetail ?? "",
                tool.name
            ]
            for candidate in metadataCandidates {
                let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let dedupeKey = trimmed.lowercased()
                if seenMetadata.insert(dedupeKey).inserted {
                    scan(trimmed)
                }
            }
            scan(tool.arguments)
            scan(tool.output)
        }

        func scanBlocks(_ blocks: [BlockInfo]) {
            for block in blocks {
                switch block {
                case .text(let text):
                    scan(text)
                case .questionReply(let reply):
                    scan(reply.question)
                    scan(reply.answer)
                case .skillSelection(let names):
                    for name in names {
                        scan(name)
                    }
                case .attachment(let file):
                    scan(file.name)
                case .tool(let tool):
                    if options.includeTools {
                        scanTool(tool)
                    }
                case .skillContext(let name, let path, let content):
                    if options.includeTools {
                        scan(name)
                        scan(path)
                        scan(content)
                    }
                case .embed(let reference):
                    if case .snapshot(_, _, let nested) = reference {
                        scanBlocks(nested)
                    }
                }
            }
        }

        switch entry {
        case .message(let item):
            guard !item.isGlobalChatInstructions else { return nil }
            scanBlocks(item.blocks)
            if totalMatches > 0 {
                matchedItemIDs.insert(item.id)
            }
        case .work(let group):
            guard options.includeTools else { return nil }
            for call in group.calls {
                if checkCancellation && Task.isCancelled {
                    return nil
                }
                let before = totalMatches
                scanTool(call.tool)
                if totalMatches > before {
                    matchedItemIDs.insert(call.id)
                }
            }
        }

        guard totalMatches > 0 else { return nil }
        return ChatTranscriptSearchMatch(
            entryID: entry.id,
            matchCount: totalMatches,
            preview: firstPreview ?? "",
            itemIDs: matchedItemIDs
        )
    }

    private static func snippet(
        in source: String,
        around range: Range<String.Index>,
        maxLength: Int
    ) -> String {
        let leadingContext = 24
        let start = source.index(range.lowerBound, offsetBy: -leadingContext, limitedBy: source.startIndex) ?? source.startIndex
        let end = source.index(start, offsetBy: maxLength + leadingContext, limitedBy: source.endIndex) ?? source.endIndex
        let slice = String(source[start..<end])
        let collapsed = ChatTurnIndex.collapsedPreview(slice, maxLength: maxLength)
        if start > source.startIndex && !collapsed.hasPrefix("…") {
            return "…" + collapsed
        }
        return collapsed
    }
}

// MARK: - Right-Edge Mini Turn Navigation Rail (§4.1–§4.5)

/// Pure layout & hysteresis model for the desktop turn rail (`docs/spec/client-interaction.md` §4.1–§4.2).
struct ChatTurnRailVisibility: Equatable, Sendable {
    static let minimumTurns = 3
    static let showMinimumWidth: CGFloat = 420
    static let hideBelowWidth: CGFloat = 400
    static let minimumViewportHeight: CGFloat = 240
    static let topChromeInset: CGFloat = 12
    static let bottomChromeInset: CGFloat = 48
    static let defaultVerticalChromeInset: CGFloat = topChromeInset + bottomChromeInset // 60
    static let gutterGap: CGFloat = 12
    static let railWidth: CGFloat = 18
    static let railTrailingInset: CGFloat = 14
    static let contentLeadingInset: CGFloat = 16
    static let contentTrailingInsetWhenHidden: CGFloat = 16
    static let contentTrailingInsetWhenShown: CGFloat = gutterGap + railWidth + railTrailingInset // 44
    static let maxContentWidth: CGFloat = 820

    private(set) var isShown = false

    @discardableResult
    mutating func update(stopCount: Int, viewportSize: CGSize) -> Bool {
        let next = Self.shouldDisplay(
            stopCount: stopCount,
            viewportSize: viewportSize,
            currentlyShown: isShown
        )
        isShown = next
        return next
    }

    static func shouldDisplay(
        stopCount: Int,
        viewportSize: CGSize,
        currentlyShown: Bool = false,
        verticalChromeInset: CGFloat = defaultVerticalChromeInset
    ) -> Bool {
        guard stopCount >= minimumTurns,
              viewportSize.height >= minimumViewportHeight else {
            return false
        }
        let availableHeight = viewportSize.height - verticalChromeInset
        guard ChatTurnRail.maxVisibleStops(forAvailableHeight: availableHeight) >= minimumTurns else {
            return false
        }
        if currentlyShown {
            return viewportSize.width >= hideBelowWidth
        } else {
            return viewportSize.width >= showMinimumWidth
        }
    }

    static func trailingContentInset(railShown: Bool) -> CGFloat {
        railShown ? contentTrailingInsetWhenShown : contentTrailingInsetWhenHidden
    }

    static func railMinX(inViewportWidth width: CGFloat) -> CGFloat {
        width - railTrailingInset - railWidth
    }

    static func horizontalLayout(viewportWidth: CGFloat, railShown: Bool) -> ChatTranscriptHorizontalLayout {
        ChatTranscriptHorizontalLayout.metrics(
            viewportWidth: viewportWidth,
            leadingInset: contentLeadingInset,
            trailingInset: trailingContentInset(railShown: railShown),
            maxContentWidth: maxContentWidth
        )
    }
}

/// Pure positioning geometry for the turn rail hover preview overlay (§4.4).
struct ChatTurnPreviewGeometry: Equatable, Sendable {
    static let preferredWidth: CGFloat = 280
    static let widthReserve: CGFloat = 80
    static let viewportEdgeInset: CGFloat = 8
    static let gapFromRail: CGFloat = 8

    let width: CGFloat
    let originX: CGFloat
    let centerY: CGFloat
    let clampedTop: Bool
    let clampedBottom: Bool

    var minY: CGFloat { centerY - cardHeight / 2 }
    var maxY: CGFloat { centerY + cardHeight / 2 }
    var maxX: CGFloat { originX + width }
    private let cardHeight: CGFloat

    static func layout(
        viewportSize: CGSize,
        railMinX: CGFloat,
        tickMidY: CGFloat,
        cardHeight: CGFloat
    ) -> ChatTurnPreviewGeometry {
        let width = max(160, min(preferredWidth, viewportSize.width - widthReserve))
        let originX = max(viewportEdgeInset, railMinX - gapFromRail - width)
        let safeHeight = max(1, min(cardHeight, max(1, viewportSize.height - 2 * viewportEdgeInset)))
        let halfH = safeHeight / 2
        let minCenterY = viewportEdgeInset + halfH
        let maxCenterY = max(minCenterY, viewportSize.height - viewportEdgeInset - halfH)
        let clampedCenterY = min(maxCenterY, max(minCenterY, tickMidY))
        return ChatTurnPreviewGeometry(
            width: width,
            originX: originX,
            centerY: clampedCenterY,
            clampedTop: tickMidY < minCenterY - 0.01,
            clampedBottom: tickMidY > maxCenterY + 0.01,
            cardHeight: safeHeight
        )
    }
}

/// Visual style of a single turn tick per `docs/spec/client-interaction.md` §4.3.
struct ChatTurnTickStyle: Equatable, Sendable {
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    let color: Color

    static func resolve(
        isHovered: Bool,
        isActive: Bool,
        isBookmarked: Bool,
        railHovered: Bool
    ) -> ChatTurnTickStyle {
        let width: CGFloat
        let color: Color
        if isHovered {
            width = 16
            color = KitePalette.text
        } else if isActive && isBookmarked {
            width = 16
            color = KitePalette.link
        } else if isActive {
            width = 16
            color = KitePalette.text
        } else if isBookmarked {
            width = 12
            color = KitePalette.link
        } else {
            width = 8
            color = railHovered ? KitePalette.muted : KitePalette.outline
        }
        return ChatTurnTickStyle(width: width, height: 2, cornerRadius: 1, color: color)
    }
}

/// Timing & hover state controller for the turn rail preview card (§4.4).
/// - Opens after 120ms continuous hover on a tick.
/// - Switches immediately (0ms) between ticks while already open.
/// - Closes 200ms after leaving both the rail and preview card; cancels if re-entered in time.
/// - Closes immediately on scroll, Esc, or click jump.
@MainActor @Observable
final class ChatTurnPreviewController {
    nonisolated static let defaultOpenDelayNanoseconds: UInt64 = 120_000_000
    nonisolated static let defaultCloseDelayNanoseconds: UInt64 = 200_000_000

    private(set) var displayedStopID: ChatEntry.ID?
    private(set) var hoveredTickID: ChatEntry.ID?
    private(set) var railHovered = false
    private(set) var cardHovered = false

    @ObservationIgnored private let openDelayNanoseconds: UInt64
    @ObservationIgnored private let closeDelayNanoseconds: UInt64
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var closeTask: Task<Void, Never>?

    init(
        openDelayNanoseconds: UInt64 = defaultOpenDelayNanoseconds,
        closeDelayNanoseconds: UInt64 = defaultCloseDelayNanoseconds,
        initialDisplayedStopID: ChatEntry.ID? = nil
    ) {
        self.openDelayNanoseconds = openDelayNanoseconds
        self.closeDelayNanoseconds = closeDelayNanoseconds
        if let initialDisplayedStopID {
            self.displayedStopID = initialDisplayedStopID
            self.hoveredTickID = initialDisplayedStopID
            self.railHovered = true
        }
    }

    var isOpen: Bool { displayedStopID != nil }

    func hoverTick(_ id: ChatEntry.ID) {
        closeTask?.cancel()
        closeTask = nil
        railHovered = true
        hoveredTickID = id

        if displayedStopID != nil {
            openTask?.cancel()
            openTask = nil
            displayedStopID = id
            return
        }

        openTask?.cancel()
        if openDelayNanoseconds == 0 {
            displayedStopID = id
            return
        }
        let delay = openDelayNanoseconds
        openTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self, self.railHovered, self.hoveredTickID == id else { return }
            self.displayedStopID = id
            self.openTask = nil
        }
    }

    func leaveTick(_ id: ChatEntry.ID) {
        if hoveredTickID == id {
            hoveredTickID = nil
            openTask?.cancel()
            openTask = nil
        }
        if !railHovered && !cardHovered {
            scheduleClose()
        }
    }

    func setRailHovered(_ hovering: Bool) {
        railHovered = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            hoveredTickID = nil
            openTask?.cancel()
            openTask = nil
            if !cardHovered {
                scheduleClose()
            }
        }
    }

    func setCardHovered(_ hovering: Bool) {
        cardHovered = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else if !railHovered {
            scheduleClose()
        }
    }

    func dismissImmediately() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
        hoveredTickID = nil
        displayedStopID = nil
    }

    func reconcile(validStopIDs: Set<ChatEntry.ID>) {
        if let id = hoveredTickID, !validStopIDs.contains(id) {
            hoveredTickID = nil
            openTask?.cancel()
            openTask = nil
        }
        if let id = displayedStopID, !validStopIDs.contains(id) {
            displayedStopID = nil
        }
    }

    private func scheduleClose() {
        guard displayedStopID != nil else { return }
        closeTask?.cancel()
        if closeDelayNanoseconds == 0 {
            if !railHovered && !cardHovered {
                displayedStopID = nil
            }
            return
        }
        let delay = closeDelayNanoseconds
        closeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled, let self else { return }
            if !self.railHovered && !self.cardHovered {
                self.displayedStopID = nil
            }
            self.closeTask = nil
        }
    }
}

struct ChatTurnTickMidYPreference: PreferenceKey {
    static let defaultValue: [ChatEntry.ID: CGFloat] = [:]

    static func reduce(value: inout [ChatEntry.ID: CGFloat], nextValue: () -> [ChatEntry.ID: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct ChatTurnRail: View {
    static let minimumTurns = ChatTurnRailVisibility.minimumTurns
    static let minimumViewportWidth = ChatTurnRailVisibility.showMinimumWidth
    static let minimumViewportHeight = ChatTurnRailVisibility.minimumViewportHeight
    static let railVerticalPadding: CGFloat = 0
    static let compactTickHitHeight: CGFloat = 7
    static let compactTickSpacing: CGFloat = 0
    static let regularTickHitHeight: CGFloat = 10
    static let regularTickSpacing: CGFloat = 0
    static let defaultVerticalChromeInset = ChatTurnRailVisibility.defaultVerticalChromeInset
    static let coordinateSpaceName = "chatViewport"

    let stops: [ChatTurnStop]
    let activeStopID: ChatEntry.ID?
    let bookmarkedIDs: Set<ChatEntry.ID>
    var availableHeight: CGFloat? = nil
    @Bindable var previewController: ChatTurnPreviewController
    let onSelect: (ChatEntry.ID) -> Void
    let onToggleBookmark: (ChatEntry.ID) -> Void

    @Environment(\.kiteMotion) private var motion

    static func maxVisibleStops(forAvailableHeight availableHeight: CGFloat) -> Int {
        let usable = availableHeight - railVerticalPadding
        guard usable >= compactTickHitHeight else { return 0 }
        let fit = Int(floor((usable + compactTickSpacing) / (compactTickHitHeight + compactTickSpacing)))
        return max(1, min(ChatTurnIndex.maxVisibleStops, fit))
    }

    static func tickMetrics(forStopCount count: Int, availableHeight: CGFloat?) -> (hitHeight: CGFloat, spacing: CGFloat) {
        guard count > 0 else { return (regularTickHitHeight, regularTickSpacing) }
        if count <= 14 {
            let regularTotal = railVerticalPadding
                + CGFloat(count) * regularTickHitHeight
                + CGFloat(max(0, count - 1)) * regularTickSpacing
            if availableHeight == nil || regularTotal <= (availableHeight ?? .greatestFiniteMagnitude) {
                return (regularTickHitHeight, regularTickSpacing)
            }
        }
        return (compactTickHitHeight, compactTickSpacing)
    }

    static func shouldDisplay(
        stopCount: Int,
        viewportSize: CGSize,
        currentlyShown: Bool = false,
        verticalChromeInset: CGFloat = defaultVerticalChromeInset
    ) -> Bool {
        ChatTurnRailVisibility.shouldDisplay(
            stopCount: stopCount,
            viewportSize: viewportSize,
            currentlyShown: currentlyShown,
            verticalChromeInset: verticalChromeInset
        )
    }

    static func sampledStops(
        from stops: [ChatTurnStop],
        activeStopID: ChatEntry.ID?,
        bookmarkedIDs: Set<ChatEntry.ID>,
        availableHeight: CGFloat?
    ) -> [ChatTurnStop] {
        let limit = availableHeight.map(Self.maxVisibleStops(forAvailableHeight:)) ?? ChatTurnIndex.maxVisibleStops
        var pinned = bookmarkedIDs
        if let activeStopID {
            pinned.insert(activeStopID)
        }
        return ChatTurnIndex.sampleStops(stops, limit: limit, prioritizing: pinned)
    }

    /// Computes deterministic fallback tick midY in viewport coordinates before preference callbacks settle.
    static func estimatedTickMidY(
        stopID: ChatEntry.ID,
        in sampled: [ChatTurnStop],
        viewportHeight: CGFloat,
        availableHeight: CGFloat
    ) -> CGFloat? {
        guard let index = sampled.firstIndex(where: { $0.id == stopID }) else { return nil }
        let metrics = tickMetrics(forStopCount: sampled.count, availableHeight: availableHeight)
        let totalHeight = CGFloat(sampled.count) * metrics.hitHeight
        let bandCenterY = ChatTurnRailVisibility.topChromeInset + availableHeight / 2
        let topY = bandCenterY - totalHeight / 2
        return topY + (CGFloat(index) + 0.5) * metrics.hitHeight
    }

    private var visibleStops: [ChatTurnStop] {
        Self.sampledStops(
            from: stops,
            activeStopID: activeStopID,
            bookmarkedIDs: bookmarkedIDs,
            availableHeight: availableHeight
        )
    }

    var body: some View {
        let sampled = visibleStops
        let metrics = Self.tickMetrics(forStopCount: sampled.count, availableHeight: availableHeight)

        // Pure borderless/plateless rail inside the reserved 18pt gutter (§4.1 & §4.3).
        VStack(alignment: .trailing, spacing: metrics.spacing) {
            ForEach(sampled) { stop in
                tickButton(for: stop, hitHeight: metrics.hitHeight)
            }
        }
        .frame(width: ChatTurnRailVisibility.railWidth)
        .contentShape(Rectangle())
        .onHover { hovering in
            previewController.setRailHovered(hovering)
        }
        .animation(motion.micro, value: previewController.hoveredTickID)
        .animation(motion.micro, value: previewController.displayedStopID)
        .animation(motion.micro, value: previewController.railHovered)
        .animation(motion.micro, value: activeStopID)
        .onChange(of: stops) { _, nextStops in
            previewController.reconcile(validStopIDs: Set(nextStops.map(\.id)))
        }
        .onDisappear {
            previewController.dismissImmediately()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chatExtra("turn_rail_accessibility_label"))
        .accessibilityIdentifier("chat-turn-rail")
    }

    private func tickButton(for stop: ChatTurnStop, hitHeight: CGFloat) -> some View {
        let isBookmarked = bookmarkedIDs.contains(stop.id)
        let isActive = activeStopID == stop.id
        let isHovered = previewController.hoveredTickID == stop.id || previewController.displayedStopID == stop.id
        let style = ChatTurnTickStyle.resolve(
            isHovered: isHovered,
            isActive: isActive,
            isBookmarked: isBookmarked,
            railHovered: previewController.railHovered
        )

        let ordinalLabel = String(format: chatExtra("turn_rail_ordinal"), stop.ordinal)
        let accessibilityValue: String = {
            if isBookmarked {
                return stop.questionPreview.isEmpty
                    ? chatExtra("turn_rail_bookmarked")
                    : "\(chatExtra("turn_rail_bookmarked")) · \(stop.questionPreview)"
            }
            return stop.questionPreview
        }()

        return Button {
            previewController.dismissImmediately()
            onSelect(stop.id)
        } label: {
            RoundedRectangle(cornerRadius: style.cornerRadius, style: .continuous)
                .fill(style.color)
                .frame(width: style.width, height: style.height)
                .frame(width: ChatTurnRailVisibility.railWidth, height: hitHeight, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .background {
            GeometryReader { proxy in
                let midY = (proxy.frame(in: .named(Self.coordinateSpaceName)).midY * 2).rounded() / 2
                Color.clear.preference(
                    key: ChatTurnTickMidYPreference.self,
                    value: [stop.id: midY]
                )
            }
        }
        .onHover { hovering in
            if hovering {
                previewController.hoverTick(stop.id)
            } else {
                previewController.leaveTick(stop.id)
            }
        }
        .contextMenu {
            Button(chatExtra("turn_rail_jump")) {
                previewController.dismissImmediately()
                onSelect(stop.id)
            }
            Button(chatExtra(isBookmarked ? "turn_rail_remove_bookmark" : "turn_rail_add_bookmark")) {
                onToggleBookmark(stop.id)
            }
        }
        .accessibilityLabel(ordinalLabel)
        .accessibilityValue(accessibilityValue)
        .accessibilityIdentifier("chat-turn-rail-stop-\(stop.ordinal)")
    }
}

/// Independent overlay preview card anchored to the hovered tick's midY (§4.4).
/// Never participates in `ChatTurnRail`'s layout so the rail cannot shift on hover.
struct ChatTurnPreviewOverlay: View {
    let stops: [ChatTurnStop]
    let visibleStops: [ChatTurnStop]
    let bookmarkedIDs: Set<ChatEntry.ID>
    let viewportSize: CGSize
    let availableHeight: CGFloat
    let tickMidYs: [ChatEntry.ID: CGFloat]
    @Bindable var controller: ChatTurnPreviewController
    let onSelect: (ChatEntry.ID) -> Void
    let onToggleBookmark: (ChatEntry.ID) -> Void

    @Environment(\.kiteMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var measuredCardHeight: CGFloat = 112

    private var activeStop: ChatTurnStop? {
        guard let id = controller.displayedStopID else { return nil }
        return stops.first { $0.id == id }
    }

    private var answerLineLimit: Int {
        viewportSize.height < 300 ? 2 : 3
    }

    var body: some View {
        let railMinX = ChatTurnRailVisibility.railMinX(inViewportWidth: viewportSize.width)
        let useSlide = motion.offsets && !reduceMotion
        let entryTransition: AnyTransition = useSlide
            ? .asymmetric(
                insertion: .opacity.combined(with: .offset(x: 4)),
                removal: .opacity
            )
            : .opacity

        ZStack(alignment: .topLeading) {
            if let stop = activeStop {
                let tickMidY = tickMidYs[stop.id]
                    ?? ChatTurnRail.estimatedTickMidY(
                        stopID: stop.id,
                        in: visibleStops,
                        viewportHeight: viewportSize.height,
                        availableHeight: availableHeight
                    )
                    ?? (viewportSize.height / 2)
                let geom = ChatTurnPreviewGeometry.layout(
                    viewportSize: viewportSize,
                    railMinX: railMinX,
                    tickMidY: tickMidY,
                    cardHeight: measuredCardHeight
                )

                cardContent(for: stop, width: geom.width)
                    .background {
                        GeometryReader { proxy in
                            Color.clear.onChange(of: proxy.size.height, initial: true) { _, next in
                                if next > 1 && abs(measuredCardHeight - next) > 0.5 {
                                    measuredCardHeight = next
                                }
                            }
                        }
                    }
                    .position(x: geom.originX + geom.width / 2, y: geom.centerY)
                    .transition(entryTransition)
                    .animation(motion.micro, value: geom.centerY)
            }
        }
        .frame(width: viewportSize.width, height: viewportSize.height, alignment: .topLeading)
        .allowsHitTesting(controller.isOpen)
        .animation(activeStop != nil ? motion.micro : KiteMotion.fade, value: activeStop != nil)
    }

    private func cardContent(for stop: ChatTurnStop, width: CGFloat) -> some View {
        let isBookmarked = bookmarkedIDs.contains(stop.id)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ordinalLabel = String(format: chatExtra("turn_rail_ordinal"), stop.ordinal)
        let totalLabel = String(format: chatExtra("turn_rail_total_count"), stops.count)
        let bookmarkLabel = chatExtra(isBookmarked ? "turn_rail_remove_bookmark" : "turn_rail_add_bookmark")

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(ordinalLabel)
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(KitePalette.link)
                Text(totalLabel)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(KitePalette.muted)
                Spacer(minLength: 4)
                ChatTurnBookmarkButton(
                    bookmarked: isBookmarked,
                    label: bookmarkLabel
                ) {
                    onToggleBookmark(stop.id)
                }
            }

            Button {
                controller.dismissImmediately()
                onSelect(stop.id)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    if !stop.questionPreview.isEmpty {
                        Text(verbatim: stop.questionPreview)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Text(verbatim: stop.answerPreview.isEmpty ? chatExtra("turn_rail_no_reply") : stop.answerPreview)
                        .font(.system(size: 12))
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(answerLineLimit)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusEffectDisabled()
            .help(chatExtra("turn_rail_jump"))
            .accessibilityLabel("\(ordinalLabel) · \(chatExtra("turn_rail_jump"))")
        }
        .padding(12)
        .frame(width: width, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .overlay {
            shape.strokeBorder(KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.30), radius: 16, x: 0, y: 6)
        .onHover { hovering in
            controller.setCardHovered(hovering)
        }
        .accessibilityIdentifier("chat-turn-rail-preview")
    }
}

private struct ChatTurnBookmarkButton: View {
    let bookmarked: Bool
    let label: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            Image(systemName: bookmarked ? "star.fill" : "star")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(bookmarked ? KitePalette.link : (hovering ? KitePalette.text : KitePalette.muted))
                .frame(width: 22, height: 22)
                .background(hovering ? KitePalette.iconHover : Color.clear, in: shape)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering = $0 }
        .help(label)
        .accessibilityLabel(label)
        .accessibilityAddTraits(bookmarked ? .isSelected : [])
        .accessibilityIdentifier("chat-turn-rail-bookmark")
    }
}

/// Turns & Bookmarks list view opened from More menu when the desktop turn rail is hidden (§4.2 & §4.5).
struct ChatTurnsAndBookmarksView: View {
    enum Filter: String, CaseIterable {
        case all, bookmarked
    }

    let stops: [ChatTurnStop]
    let activeStopID: ChatEntry.ID?
    let bookmarkedIDs: Set<ChatEntry.ID>
    let onSelect: (ChatEntry.ID) -> Void
    let onToggleBookmark: (ChatEntry.ID) -> Void
    let onClose: () -> Void

    @State private var filter: Filter = .all

    private var filteredStops: [ChatTurnStop] {
        switch filter {
        case .all: stops
        case .bookmarked: stops.filter { bookmarkedIDs.contains($0.id) }
        }
    }

    var body: some View {
        let options: [PanelFilterOption<Filter>] = [
            PanelFilterOption(
                id: .all,
                label: chatExtra("turn_sheet_filter_all"),
                count: stops.count,
                identifier: "chat-turns-filter-all"
            ),
            PanelFilterOption(
                id: .bookmarked,
                label: chatExtra("turn_sheet_filter_bookmarked"),
                count: bookmarkedIDs.count,
                identifier: "chat-turns-filter-bookmarked"
            )
        ]

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "list.bullet.indent")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(KitePalette.link)
                    .accessibilityHidden(true)
                Text(chatExtra("turn_sheet_title"))
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(KitePalette.text)
                Spacer()
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(KiteIconButtonStyle(hitSize: 28, visualSize: 24, cornerRadius: 6))
                .help(tr("chat_attachment_close"))
                .accessibilityLabel(tr("chat_attachment_close"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)

            PanelFilterStrip(options: options, selection: filter, allowsKeyboardFocus: true) {
                filter = $0
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 6)

            Divider().overlay(KitePalette.line)

            if filteredStops.isEmpty {
                Text(chatExtra("turn_sheet_empty_bookmarks"))
                    .font(.callout)
                    .foregroundStyle(KitePalette.muted)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(24)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(filteredStops) { stop in
                                turnRow(for: stop).id(stop.id)
                            }
                        }
                        .padding(8)
                    }
                    .onAppear {
                        if let activeStopID, filteredStops.contains(where: { $0.id == activeStopID }) {
                            proxy.scrollTo(activeStopID, anchor: .center)
                        }
                    }
                }
            }
        }
        .background(KitePalette.surface)
        .accessibilityIdentifier("chat-turns-sheet")
    }

    private func turnRow(for stop: ChatTurnStop) -> some View {
        let isActive = activeStopID == stop.id
        let isBookmarked = bookmarkedIDs.contains(stop.id)
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let ordinalLabel = String(format: chatExtra("turn_rail_ordinal"), stop.ordinal)
        let bookmarkLabel = chatExtra(isBookmarked ? "turn_rail_remove_bookmark" : "turn_rail_add_bookmark")

        return HStack(alignment: .top, spacing: 8) {
            Button {
                onSelect(stop.id)
                onClose()
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(ordinalLabel)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(KitePalette.muted)
                    if !stop.questionPreview.isEmpty {
                        Text(verbatim: stop.questionPreview)
                            .font(.system(size: 13, weight: isActive ? .semibold : .medium))
                            .foregroundStyle(KitePalette.text)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                    Text(verbatim: stop.answerPreview.isEmpty ? chatExtra("turn_rail_no_reply") : stop.answerPreview)
                        .font(.system(size: 12))
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isActive ? "\(ordinalLabel) · \(chatExtra("turn_sheet_current"))" : ordinalLabel)
            .accessibilityValue(stop.questionPreview)
            .accessibilityAddTraits(isActive ? .isSelected : [])

            ChatTurnBookmarkButton(bookmarked: isBookmarked, label: bookmarkLabel) {
                onToggleBookmark(stop.id)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(isActive ? KitePalette.selected : Color.clear, in: shape)
    }
}
