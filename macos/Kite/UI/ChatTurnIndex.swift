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
                guard !item.isGlobalChatInstructions, !item.isChatSkillContextOnly else { continue }
                let preview = userQuestionPreview(from: item.blocks)
                guard !preview.isEmpty else { continue }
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
                if !item.isGlobalChatInstructions && !item.isChatSkillContextOnly && !userQuestionPreview(from: item.blocks).isEmpty {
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

    /// Collapses runs of whitespace/newlines to single spaces and truncates to `maxLength`
    /// in O(maxLength) time so huge messages never stall turn indexing.
    static func collapsedPreview(_ text: String, maxLength: Int) -> String {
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

        let attachmentNames = blocks.compactMap { block -> String? in
            guard case .attachment(let file) = block else { return nil }
            let trimmed = file.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if !attachmentNames.isEmpty {
            return collapsedPreview(attachmentNames.joined(separator: ", "), maxLength: maxQuestionPreviewLength)
        }

        let skills = blocks.flatMap { block -> [String] in
            guard case .skillSelection(let names) = block else { return [] }
            return names.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        if !skills.isEmpty {
            return collapsedPreview(skills.joined(separator: ", "), maxLength: maxQuestionPreviewLength)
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
            return collapsedPreview(attachmentNames.joined(separator: ", "), maxLength: maxAnswerPreviewLength)
        }

        return ""
    }

    private static func extractProsePreview(from blocks: [BlockInfo], maxLength: Int) -> String {
        var collected = ""
        collected.reserveCapacity(maxLength + 1)
        var count = 0
        var pendingSpace = false
        var truncated = false

        outer: for block in blocks {
            guard case .text(let text) = block else { continue }
            var sawNonWhitespaceInBlock = false
            for character in text {
                if character.isWhitespace || character.isNewline {
                    if count > 0 {
                        pendingSpace = true
                    }
                    continue
                }
                if !sawNonWhitespaceInBlock && count > 0 {
                    pendingSpace = true
                }
                sawNonWhitespaceInBlock = true
                if count >= maxLength {
                    truncated = true
                    break outer
                }
                if pendingSpace {
                    if count + 1 >= maxLength {
                        truncated = true
                        break outer
                    }
                    collected.append(" ")
                    count += 1
                    pendingSpace = false
                }
                collected.append(character)
                count += 1
            }
        }

        if truncated {
            while collected.last == " " {
                collected.removeLast()
            }
            collected.append("…")
        }
        return collected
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
            var seenMetadata = Set<String>()
            let metadataCandidates = [tool.chatActionLabel, tool.label, tool.name, tool.summary]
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

// MARK: - Right-Edge Mini Turn Navigation Rail

struct ChatTurnRail: View {
    static let minimumTurns = 3
    static let minimumViewportWidth: CGFloat = 400
    static let minimumViewportHeight: CGFloat = 200
    static let railVerticalPadding: CGFloat = 12
    static let compactTickHitHeight: CGFloat = 8
    static let compactTickSpacing: CGFloat = 2
    static let regularTickHitHeight: CGFloat = 11
    static let regularTickSpacing: CGFloat = 3
    static let defaultVerticalChromeInset: CGFloat = 98

    let stops: [ChatTurnStop]
    let activeStopID: ChatEntry.ID?
    let bookmarkedIDs: Set<ChatEntry.ID>
    var availableHeight: CGFloat? = nil
    let onSelect: (ChatEntry.ID) -> Void
    let onToggleBookmark: (ChatEntry.ID) -> Void

    @Environment(\.kiteMotion) private var motion
    @State private var hoveredStopID: ChatEntry.ID?
    @State private var railHovered = false
    @State private var cardHovered = false
    @State private var hideTask: Task<Void, Never>?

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
        verticalChromeInset: CGFloat = defaultVerticalChromeInset
    ) -> Bool {
        stopCount >= minimumTurns
            && viewportSize.width >= minimumViewportWidth
            && viewportSize.height >= minimumViewportHeight
            && maxVisibleStops(forAvailableHeight: viewportSize.height - verticalChromeInset) >= minimumTurns
    }

    private var effectiveMaxVisibleStops: Int {
        guard let availableHeight else { return ChatTurnIndex.maxVisibleStops }
        return Self.maxVisibleStops(forAvailableHeight: availableHeight)
    }

    private var visibleStops: [ChatTurnStop] {
        var pinned = bookmarkedIDs
        if let activeStopID {
            pinned.insert(activeStopID)
        }
        return ChatTurnIndex.sampleStops(
            stops,
            limit: effectiveMaxVisibleStops,
            prioritizing: pinned
        )
    }

    private var previewStop: ChatTurnStop? {
        guard let hoveredStopID else { return nil }
        return stops.first { $0.id == hoveredStopID }
    }

    private var isInteracting: Bool {
        railHovered || cardHovered || hoveredStopID != nil
    }

    var body: some View {
        let sampled = visibleStops
        let metrics = Self.tickMetrics(forStopCount: sampled.count, availableHeight: availableHeight)
        let railShape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        HStack(alignment: .center, spacing: 6) {
            if let stop = previewStop {
                previewCard(for: stop)
                    .transition(.opacity)
            }

            VStack(alignment: .trailing, spacing: metrics.spacing) {
                ForEach(sampled) { stop in
                    tickButton(for: stop, hitHeight: metrics.hitHeight)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .background(isInteracting ? KitePalette.surface : Color.clear, in: railShape)
            .overlay {
                if isInteracting {
                    railShape
                        .strokeBorder(KitePalette.line, lineWidth: 1)
                        .allowsHitTesting(false)
                }
            }
            .onHover { hovering in
                railHovered = hovering
                if hovering {
                    cancelPendingHide()
                } else {
                    scheduleHideIfIdle()
                }
            }
        }
        .animation(motion.micro, value: hoveredStopID)
        .animation(motion.micro, value: isInteracting)
        .onChange(of: stops) { _, nextStops in
            if let hoveredStopID, !nextStops.contains(where: { $0.id == hoveredStopID }) {
                self.hoveredStopID = nil
            }
        }
        .onDisappear {
            cancelPendingHide()
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(chatExtra("turn_rail_accessibility_label"))
        .accessibilityIdentifier("chat-turn-rail")
    }

    private func tickButton(for stop: ChatTurnStop, hitHeight: CGFloat) -> some View {
        let isBookmarked = bookmarkedIDs.contains(stop.id)
        let isActive = activeStopID == stop.id
        let isHovered = hoveredStopID == stop.id

        let barWidth: CGFloat = if isHovered {
            15
        } else if isActive {
            13
        } else if isBookmarked {
            11
        } else {
            7
        }
        let barHeight: CGFloat = if isHovered || isBookmarked {
            4
        } else if isActive {
            3.5
        } else {
            3
        }
        let barColor: Color = if isBookmarked {
            KitePalette.action
        } else if isActive || isHovered {
            KitePalette.link
        } else if isInteracting {
            KitePalette.muted
        } else {
            KitePalette.outline
        }

        let ordinalLabel = String(format: chatExtra("turn_rail_ordinal"), stop.ordinal)
        let accessibilityValue = isBookmarked
            ? "\(chatExtra("turn_rail_bookmarked")) · \(stop.questionPreview)"
            : stop.questionPreview

        return Button {
            onSelect(stop.id)
        } label: {
            Capsule()
                .fill(barColor)
                .frame(width: barWidth, height: barHeight)
                .overlay {
                    if isBookmarked && (isActive || isHovered) {
                        Capsule()
                            .strokeBorder(KitePalette.link, lineWidth: 1)
                    }
                }
                .frame(width: 20, height: hitHeight, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .onHover { hovering in
            if hovering {
                cancelPendingHide()
                hoveredStopID = stop.id
            } else if hoveredStopID == stop.id {
                scheduleHideIfIdle()
            }
        }
        .contextMenu {
            Button(chatExtra("turn_rail_jump")) {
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

    private func previewCard(for stop: ChatTurnStop) -> some View {
        let isBookmarked = bookmarkedIDs.contains(stop.id)
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let ordinalLabel = String(format: chatExtra("turn_rail_ordinal"), stop.ordinal)
        let totalLabel = String(format: chatExtra("turn_rail_total_count"), stops.count)
        let bookmarkLabel = chatExtra(isBookmarked ? "turn_rail_remove_bookmark" : "turn_rail_add_bookmark")

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(ordinalLabel)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(KitePalette.link)
                Text(totalLabel)
                    .font(.caption2.monospacedDigit())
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
                onSelect(stop.id)
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: stop.questionPreview)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    Text(verbatim: stop.answerPreview.isEmpty ? chatExtra("turn_rail_no_reply") : stop.answerPreview)
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(2)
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
        .padding(10)
        .frame(width: 232, alignment: .leading)
        .background(KitePalette.surface, in: shape)
        .overlay {
            shape.strokeBorder(KitePalette.line, lineWidth: 1)
                .allowsHitTesting(false)
        }
        .shadow(color: Color.black.opacity(0.28), radius: 10, x: 0, y: 4)
        .onHover { hovering in
            cardHovered = hovering
            if hovering {
                cancelPendingHide()
            } else {
                scheduleHideIfIdle()
            }
        }
        .accessibilityIdentifier("chat-turn-rail-preview")
    }

    private func cancelPendingHide() {
        hideTask?.cancel()
        hideTask = nil
    }

    private func scheduleHideIfIdle() {
        cancelPendingHide()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 160_000_000)
            guard !Task.isCancelled else { return }
            if !railHovered && !cardHovered {
                hoveredStopID = nil
            }
        }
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
                .foregroundStyle(bookmarked ? KitePalette.action : (hovering ? KitePalette.text : KitePalette.muted))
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
