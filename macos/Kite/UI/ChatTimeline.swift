import Foundation

struct ChatToolCall: Identifiable, Equatable {
    let id: String
    let tool: ToolInfo
}

struct ChatWorkGroup: Equatable {
    var anchor: String
    var calls: [ChatToolCall]
}

enum ChatEntry: Identifiable, Equatable {
    case message(ItemInfo)
    case work(ChatWorkGroup)

    enum ID: Hashable, Sendable {
        case message(String)
        case work(String)
    }

    var id: ID {
        switch self {
        case .message(let item): .message(item.id)
        case .work(let work): .work(work.anchor)
        }
    }
}

struct ChatTimelineVersion: Hashable, Sendable {
    let context: String
    let revision: UInt64
    let generation: UInt64
}

struct ChatTimelineRowEdit: Equatable, Sendable {
    let oldRows: Range<Int>
    let newRows: Range<Int>
}

struct ChatTimelineChange: Equatable, Sendable {
    let from: ChatTimelineVersion?
    let to: ChatTimelineVersion
    let reset: Bool
    let edits: [ChatTimelineRowEdit]
    let tailOnly: Bool
    /// Newly prepended item IDs mapped to their final `ChatEntry.ID`
    /// (including tool calls merged into an existing leading `.work` group).
    let prepended: [String: ChatEntry.ID]
}

/// The conversation mirror keeps display identities across updates of the same conversation.
/// The usual streaming replacement and append only touch the affected rows.
struct ChatTimeline {
    static let maxChangeHistory = 64

    private struct SpliceOutcome {
        let rowEdit: ChatTimelineRowEdit
        let tailOnly: Bool
        let prepended: [String: ChatEntry.ID]
        let usedPrependFastPath: Bool
    }

    private(set) var entries: [ChatEntry] = []
    private(set) var version = ChatTimelineVersion(context: "", revision: 0, generation: 0)
    private(set) var lastChange = ChatTimelineChange(
        from: nil,
        to: ChatTimelineVersion(context: "", revision: 0, generation: 0),
        reset: true,
        edits: [],
        tailOnly: false,
        prepended: [:]
    )
    private(set) var lastApplyUsedPrependFastPath = false
    private var items: [ItemInfo] = []
    private var rowByItem: [String: Int] = [:]
    private var rowIndexOffset = 0
    private var hasDuplicateItemIDs = false
    private var generation: UInt64 = 0
    private var changeHistory: [ChatTimelineChange] = []

    var lastAssistantID: String? { items.last { $0.role == .assistant }?.id }

    /// ID of the trailing assistant item when it is the very last item in the conversation.
    /// Earlier finalized assistant replies followed by a new user prompt, tool call, or error return `nil`.
    var streamingAssistantID: String? {
        guard let last = items.last, last.role == .assistant else { return nil }
        return last.id
    }

    static func project(_ items: [ItemInfo]) -> [ChatEntry] {
        var timeline = ChatTimeline()
        timeline.appendEntries(for: items)
        return timeline.entries
    }

    func entryID(forItemID itemID: String) -> ChatEntry.ID? {
        guard !hasDuplicateItemIDs, let storedIndex = rowByItem[itemID] else { return nil }
        let rowIndex = storedIndex + rowIndexOffset
        guard entries.indices.contains(rowIndex) else { return nil }
        return entries[rowIndex].id
    }

    /// Returns the merged change summary between `from` and the current `version`.
    /// When `from` is missing, from another context, or evicted from the bounded history,
    /// returns a `reset: true`, `tailOnly: false`, `prepended: [:]` summary so derived indices rebuild.
    func changeSince(_ from: ChatTimelineVersion?) -> ChatTimelineChange {
        guard let from else {
            return fullRebuildChange()
        }
        if from == version {
            return ChatTimelineChange(
                from: version,
                to: version,
                reset: false,
                edits: [],
                tailOnly: false,
                prepended: [:]
            )
        }
        guard from.context == version.context,
              let startIndex = changeHistory.firstIndex(where: { $0.from == from }) else {
            return fullRebuildChange()
        }

        var expectedFrom = from
        var anyReset = false
        var allTailOnly = true
        var mergedEdits: [ChatTimelineRowEdit] = []
        var mergedPrepended: [String: ChatEntry.ID] = [:]

        for step in changeHistory[startIndex...] {
            guard step.from == expectedFrom else {
                return fullRebuildChange()
            }
            expectedFrom = step.to
            if step.reset {
                anyReset = true
                allTailOnly = false
                mergedPrepended.removeAll()
                mergedEdits = step.edits
            } else {
                allTailOnly = allTailOnly && step.tailOnly
                mergedEdits.append(contentsOf: step.edits)
                if !anyReset {
                    for (itemID, entryID) in step.prepended {
                        mergedPrepended[itemID] = entryID
                    }
                }
            }
        }

        guard expectedFrom == version else {
            return fullRebuildChange()
        }

        if !mergedPrepended.isEmpty {
            if hasDuplicateItemIDs {
                mergedPrepended.removeAll()
            } else {
                var validated: [String: ChatEntry.ID] = [:]
                validated.reserveCapacity(mergedPrepended.count)
                for itemID in mergedPrepended.keys {
                    if let currentEntryID = entryID(forItemID: itemID) {
                        validated[itemID] = currentEntryID
                    }
                }
                mergedPrepended = validated
            }
        }

        return ChatTimelineChange(
            from: from,
            to: version,
            reset: anyReset,
            edits: mergedEdits,
            tailOnly: !anyReset && allTailOnly && !mergedEdits.isEmpty,
            prepended: anyReset ? [:] : mergedPrepended
        )
    }

    mutating func resetEmpty(context: String = "") {
        items.removeAll(keepingCapacity: false)
        entries.removeAll(keepingCapacity: false)
        rowByItem.removeAll(keepingCapacity: false)
        rowIndexOffset = 0
        hasDuplicateItemIDs = false
        lastApplyUsedPrependFastPath = false
        changeHistory.removeAll(keepingCapacity: true)
        generation &+= 1
        let nextVersion = ChatTimelineVersion(context: context, revision: 0, generation: generation)
        let change = ChatTimelineChange(
            from: nil,
            to: nextVersion,
            reset: true,
            edits: [],
            tailOnly: false,
            prepended: [:]
        )
        version = nextVersion
        lastChange = change
        appendChangeHistory(change)
    }

    @discardableResult
    mutating func apply(_ delta: ConversationDeltaInfo, changingConversation: Bool = false) -> Bool {
        let replaceAll = changingConversation || delta.reset
        if !replaceAll, delta.context == version.context, delta.revision <= version.revision {
            return true
        }
        var count = replaceAll ? 0 : UInt64(items.count)
        for edit in delta.edits {
            guard edit.at <= count, edit.remove <= count - edit.at else { return false }
            let remaining = count - edit.remove
            let added = UInt64(edit.items.count)
            guard remaining <= UInt64.max - added, remaining + added <= UInt64(Int.max) else { return false }
            count = remaining + added
        }

        let previousVersion = version

        if replaceAll {
            let oldRowCount = entries.count
            var next: [ItemInfo] = []
            for edit in delta.edits {
                next.replaceSubrange(Int(edit.at)..<Int(edit.at + edit.remove), with: edit.items)
            }
            if changingConversation {
                items = next
                rebuild(keepingIdentity: false)
                changeHistory.removeAll(keepingCapacity: true)
            } else if next != items {
                items = next
                rebuild(keepingIdentity: true)
            }
            generation &+= 1
            let nextVersion = ChatTimelineVersion(
                context: delta.context,
                revision: delta.revision,
                generation: generation
            )
            let rowEdit = ChatTimelineRowEdit(
                oldRows: changingConversation ? 0..<0 : 0..<oldRowCount,
                newRows: 0..<entries.count
            )
            let change = ChatTimelineChange(
                from: changingConversation ? nil : previousVersion,
                to: nextVersion,
                reset: true,
                edits: (rowEdit.oldRows.isEmpty && rowEdit.newRows.isEmpty) ? [] : [rowEdit],
                tailOnly: false,
                prepended: [:]
            )
            version = nextVersion
            lastChange = change
            lastApplyUsedPrependFastPath = false
            appendChangeHistory(change)
            return true
        }

        var batchEdits: [ChatTimelineRowEdit] = []
        var batchAllTailOnly = true
        var batchPrepended: [String: ChatEntry.ID] = [:]
        var batchUsedPrependFastPath = false

        for edit in delta.edits {
            guard let outcome = splice(at: Int(edit.at), removing: Int(edit.remove), adding: edit.items) else {
                continue
            }
            batchEdits.append(outcome.rowEdit)
            batchAllTailOnly = batchAllTailOnly && outcome.tailOnly
            batchUsedPrependFastPath = batchUsedPrependFastPath || outcome.usedPrependFastPath
            if !outcome.prepended.isEmpty {
                for (itemID, entryID) in outcome.prepended {
                    batchPrepended[itemID] = entryID
                }
            } else if !batchPrepended.isEmpty {
                if hasDuplicateItemIDs {
                    batchPrepended.removeAll()
                } else {
                    var validated: [String: ChatEntry.ID] = [:]
                    validated.reserveCapacity(batchPrepended.count)
                    for itemID in batchPrepended.keys {
                        if let currentEntryID = entryID(forItemID: itemID) {
                            validated[itemID] = currentEntryID
                        }
                    }
                    batchPrepended = validated
                }
            }
        }

        // Empty deltas do not rebuild or clear unconsumed change summaries.
        guard !batchEdits.isEmpty else {
            lastApplyUsedPrependFastPath = false
            return true
        }

        generation &+= 1
        let nextVersion = ChatTimelineVersion(
            context: delta.context,
            revision: delta.revision,
            generation: generation
        )
        let change = ChatTimelineChange(
            from: previousVersion,
            to: nextVersion,
            reset: false,
            edits: batchEdits,
            tailOnly: batchAllTailOnly,
            prepended: batchPrepended
        )
        version = nextVersion
        lastChange = change
        lastApplyUsedPrependFastPath = batchUsedPrependFastPath
        appendChangeHistory(change)
        return true
    }

    private func fullRebuildChange() -> ChatTimelineChange {
        ChatTimelineChange(
            from: nil,
            to: version,
            reset: true,
            edits: entries.isEmpty ? [] : [ChatTimelineRowEdit(oldRows: 0..<0, newRows: 0..<entries.count)],
            tailOnly: false,
            prepended: [:]
        )
    }

    private mutating func appendChangeHistory(_ change: ChatTimelineChange) {
        changeHistory.append(change)
        if changeHistory.count > Self.maxChangeHistory {
            changeHistory.removeFirst(changeHistory.count - Self.maxChangeHistory)
        }
    }

    private mutating func splice(at index: Int, removing: Int, adding: [ItemInfo]) -> SpliceOutcome? {
        if removing == 0 && adding.isEmpty { return nil }
        if index == items.count {
            let oldRowCount = entries.count
            let mergesIntoTailWork: Bool
            if adding.first?.chatTool != nil, case .work = entries.last {
                mergesIntoTailWork = true
            } else {
                mergesIntoTailWork = false
            }
            let affectedStart = mergesIntoTailWork ? max(0, oldRowCount - 1) : oldRowCount
            items.append(contentsOf: adding)
            appendEntries(for: adding)
            return SpliceOutcome(
                rowEdit: ChatTimelineRowEdit(oldRows: affectedStart..<oldRowCount, newRows: affectedStart..<entries.count),
                tailOnly: false,
                prepended: [:],
                usedPrependFastPath: false
            )
        }
        if index == 0, removing == 0, !adding.isEmpty,
           let prepend = prependEntries(for: adding) {
            return SpliceOutcome(
                rowEdit: prepend.rowEdit,
                tailOnly: false,
                prepended: prepend.prepended,
                usedPrependFastPath: true
            )
        }
        if removing == 1, adding.count == 1,
           let replacement = replaceInRow(at: index, old: items[index], new: adding[0]) {
            return replacement
        }
        let oldRowCount = entries.count
        items.replaceSubrange(index..<(index + removing), with: adding)
        rebuild(keepingIdentity: true)
        return SpliceOutcome(
            rowEdit: ChatTimelineRowEdit(oldRows: 0..<oldRowCount, newRows: 0..<entries.count),
            tailOnly: false,
            prepended: [:],
            usedPrependFastPath: false
        )
    }

    /// Incremental O(K) projection for head prepends (`loadOlderHistory`), preserving boundary
    /// tool-group anchor identity and shifting existing `rowByItem` indices in O(1) via `rowIndexOffset`.
    /// Exits the fast path if any prepended ID duplicates another item within the page or collides with existing items.
    private mutating func prependEntries(
        for adding: [ItemInfo]
    ) -> (rowEdit: ChatTimelineRowEdit, prepended: [String: ChatEntry.ID])? {
        guard !hasDuplicateItemIDs else { return nil }
        var seenInPage = Set<String>()
        seenInPage.reserveCapacity(adding.count)
        for item in adding {
            if rowByItem[item.id] != nil || !seenInPage.insert(item.id).inserted {
                return nil
            }
        }

        var leadingEntries: [ChatEntry] = []
        leadingEntries.reserveCapacity(adding.count)
        var leadingRowMap: [(String, Int)] = []
        leadingRowMap.reserveCapacity(adding.count)
        var work: ChatWorkGroup?

        for item in adding {
            if let tool = item.chatTool {
                leadingRowMap.append((item.id, leadingEntries.count))
                if work == nil { work = ChatWorkGroup(anchor: item.id, calls: []) }
                work?.calls.append(ChatToolCall(id: item.id, tool: tool))
            } else {
                if let group = work {
                    leadingEntries.append(.work(group))
                    work = nil
                }
                leadingRowMap.append((item.id, leadingEntries.count))
                leadingEntries.append(.message(item))
            }
        }
        if let work {
            leadingEntries.append(.work(work))
        }

        var combinedItems: [ItemInfo] = []
        combinedItems.reserveCapacity(adding.count + items.count)
        combinedItems.append(contentsOf: adding)
        combinedItems.append(contentsOf: items)
        items = combinedItems

        let shift: Int
        let rowEdit: ChatTimelineRowEdit
        var combinedEntries: [ChatEntry] = []
        if case .work(let leadingTail)? = leadingEntries.last,
           case .work(let existingHead)? = entries.first {
            // Merge adjacent tool runs across the prepend boundary while keeping existingHead's anchor identity.
            var mergedCalls: [ChatToolCall] = []
            mergedCalls.reserveCapacity(leadingTail.calls.count + existingHead.calls.count)
            mergedCalls.append(contentsOf: leadingTail.calls)
            mergedCalls.append(contentsOf: existingHead.calls)
            let mergedGroup = ChatWorkGroup(anchor: existingHead.anchor, calls: mergedCalls)

            shift = leadingEntries.count - 1
            rowEdit = ChatTimelineRowEdit(oldRows: 0..<1, newRows: 0..<leadingEntries.count)
            combinedEntries.reserveCapacity(shift + entries.count)
            combinedEntries.append(contentsOf: leadingEntries.dropLast())
            combinedEntries.append(.work(mergedGroup))
            combinedEntries.append(contentsOf: entries.dropFirst())
        } else {
            shift = leadingEntries.count
            rowEdit = ChatTimelineRowEdit(oldRows: 0..<0, newRows: 0..<shift)
            combinedEntries.reserveCapacity(shift + entries.count)
            combinedEntries.append(contentsOf: leadingEntries)
            combinedEntries.append(contentsOf: entries)
        }
        entries = combinedEntries

        rowIndexOffset += shift
        var prependedMap: [String: ChatEntry.ID] = [:]
        prependedMap.reserveCapacity(leadingRowMap.count)
        for (itemID, localRow) in leadingRowMap {
            rowByItem[itemID] = localRow - rowIndexOffset
            prependedMap[itemID] = combinedEntries[localRow].id
        }
        return (rowEdit: rowEdit, prepended: prependedMap)
    }

    private mutating func replaceInRow(at index: Int, old: ItemInfo, new: ItemInfo) -> SpliceOutcome? {
        guard !hasDuplicateItemIDs, old.id == new.id, let storedIndex = rowByItem[old.id] else { return nil }
        let rowIndex = storedIndex + rowIndexOffset
        guard entries.indices.contains(rowIndex) else { return nil }
        switch entries[rowIndex] {
        case .message(let existing) where new.chatTool == nil:
            entries[rowIndex] = .message(new)
            items[index] = new
            let isTailAssistantOnly = rowIndex == entries.count - 1
                && existing.role == .assistant
                && new.role == .assistant
            return SpliceOutcome(
                rowEdit: ChatTimelineRowEdit(oldRows: rowIndex..<(rowIndex + 1), newRows: rowIndex..<(rowIndex + 1)),
                tailOnly: isTailAssistantOnly,
                prepended: [:],
                usedPrependFastPath: false
            )
        case .work(var group):
            guard let tool = new.chatTool, let callIndex = group.calls.firstIndex(where: { $0.id == new.id }) else {
                return nil
            }
            group.calls[callIndex] = ChatToolCall(id: new.id, tool: tool)
            entries[rowIndex] = .work(group)
            items[index] = new
            return SpliceOutcome(
                rowEdit: ChatTimelineRowEdit(oldRows: rowIndex..<(rowIndex + 1), newRows: rowIndex..<(rowIndex + 1)),
                tailOnly: false,
                prepended: [:],
                usedPrependFastPath: false
            )
        default:
            return nil
        }
    }

    private mutating func rebuild(keepingIdentity: Bool) {
        let anchors = keepingIdentity ? Set(entries.compactMap { entry -> String? in
            if case .work(let group) = entry { return group.anchor }
            return nil
        }) : []
        entries.removeAll(keepingCapacity: true)
        rowByItem.removeAll(keepingCapacity: true)
        rowIndexOffset = 0
        hasDuplicateItemIDs = false
        appendEntries(for: items, preserving: anchors)
    }

    private mutating func appendEntries(for added: [ItemInfo], preserving anchors: Set<String> = []) {
        var work: ChatWorkGroup?
        if added.first?.chatTool != nil, case .work(let previous)? = entries.last {
            work = previous
            entries.removeLast()
        }

        for item in added {
            if let tool = item.chatTool {
                if rowByItem[item.id] != nil { hasDuplicateItemIDs = true }
                rowByItem[item.id] = entries.count - rowIndexOffset
                if work == nil { work = ChatWorkGroup(anchor: item.id, calls: []) }
                work?.calls.append(ChatToolCall(id: item.id, tool: tool))
            } else {
                if let group = work {
                    addWork(group, preserving: anchors)
                    work = nil
                }
                if rowByItem[item.id] != nil { hasDuplicateItemIDs = true }
                rowByItem[item.id] = entries.count - rowIndexOffset
                entries.append(.message(item))
            }
        }
        if let work { addWork(work, preserving: anchors) }
    }

    private mutating func addWork(_ group: ChatWorkGroup, preserving anchors: Set<String>) {
        var row = group
        if !anchors.isEmpty, let existing = group.calls.first(where: { anchors.contains($0.id) }) {
            row.anchor = existing.id
        }
        entries.append(.work(row))
    }
}

extension ItemInfo {
    fileprivate var chatTool: ToolInfo? {
        guard blocks.count == 1, case .tool(let tool) = blocks[0] else { return nil }
        return tool
    }

    var chatText: String {
        blocks.compactMap { block in
            if case .text(let text) = block { return text }
            return nil
        }.joined(separator: "\n")
    }

    var isChatSkillContextOnly: Bool {
        !blocks.isEmpty && blocks.allSatisfy { block in
            if case .skillContext = block { return true }
            return false
        }
    }

    var isGlobalChatInstructions: Bool {
        guard role == .user, blocks.allSatisfy({ block in
            if case .text = block { return true }
            return false
        }) else { return false }
        let lines = chatText.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(maxSplits: 1, omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        guard lines.count == 2, lines[0].trimmingCharacters(in: .whitespaces) == "# AGENTS.md instructions" else { return false }
        let body = lines[1].trimmingCharacters(in: .whitespacesAndNewlines)
        guard body.hasPrefix("<INSTRUCTIONS>"), let end = body.range(of: "</INSTRUCTIONS>")?.upperBound else { return false }
        let suffix = body[end...].trimmingCharacters(in: .whitespacesAndNewlines)
        if suffix.isEmpty { return true }
        return suffix.hasPrefix("<environment_context>") &&
            suffix.range(of: "</environment_context>")?.upperBound == suffix.endIndex
    }
}

struct ChatItemRun: Identifiable, Equatable {
    enum Content: Equatable {
        case prose(String, files: [AttachmentInfo])
        case media([AttachmentInfo])
        case block(BlockInfo)
    }

    let id: Int
    let content: Content
}

/// Keep document links with their surrounding prose and display visual media at its block position.
func chatItemRuns(_ blocks: [BlockInfo]) -> [ChatItemRun] {
    var runs: [ChatItemRun] = []
    var index = 0
    while index < blocks.count {
        let start = index
        if blocks[index].isInlineChatContent {
            var markdown = ""
            var files: [AttachmentInfo] = []
            var previousFile = false
            while index < blocks.count, blocks[index].isInlineChatContent {
                switch blocks[index] {
                case .text(let text):
                    markdown += text
                    previousFile = false
                case .attachment(let file):
                    if previousFile { markdown += " " }
                    markdown += "[\(chatAttachmentLabel(file.name))](kite-attachment:\(files.count))"
                    files.append(file)
                    previousFile = true
                default:
                    break
                }
                index += 1
                if index < blocks.count, case .text = blocks[index - 1], case .text = blocks[index] { break }
            }
            runs.append(ChatItemRun(id: start, content: .prose(markdown, files: files)))
        } else if case .attachment(let file) = blocks[index] {
            var files = [file]
            index += 1
            while index < blocks.count {
                var next = index
                while next < blocks.count, case .text(let text) = blocks[next],
                      text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    next += 1
                }
                guard next < blocks.count, case .attachment(let file) = blocks[next],
                      !isInlineChatAttachment(file) else { break }
                files.append(file)
                index = next + 1
            }
            runs.append(ChatItemRun(id: start, content: .media(files)))
        } else {
            runs.append(ChatItemRun(id: start, content: .block(blocks[index])))
            index += 1
        }
    }
    return runs
}

private extension BlockInfo {
    var isInlineChatContent: Bool {
        switch self {
        case .text: true
        case .attachment(let file): isInlineChatAttachment(file)
        default: false
        }
    }
}

private func chatAttachmentLabel(_ name: String) -> String {
    var escaped = ""
    for scalar in name.unicodeScalars {
        switch scalar.value {
        case 10, 13:
            escaped += " "
        case 33...47, 58...64, 91...96, 123...126:
            escaped += "\\"
            escaped.unicodeScalars.append(scalar)
        default:
            escaped.unicodeScalars.append(scalar)
        }
    }
    return escaped
}
