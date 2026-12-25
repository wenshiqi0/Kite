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

    enum ID: Hashable {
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

/// The conversation mirror keeps display identities across updates of the same conversation.
/// The usual streaming replacement and append only touch the affected rows.
struct ChatTimeline {
    private(set) var entries: [ChatEntry] = []
    private var items: [ItemInfo] = []
    private var rowByItem: [String: Int] = [:]
    private var rowIndexOffset = 0

    var lastAssistantID: String? { items.last { $0.role == .assistant }?.id }

    static func project(_ items: [ItemInfo]) -> [ChatEntry] {
        var timeline = ChatTimeline()
        timeline.appendEntries(for: items)
        return timeline.entries
    }

    @discardableResult
    mutating func apply(_ delta: ConversationDeltaInfo, changingConversation: Bool = false) -> Bool {
        let replaceAll = changingConversation || delta.reset
        var count = replaceAll ? 0 : UInt64(items.count)
        for edit in delta.edits {
            guard edit.at <= count, edit.remove <= count - edit.at else { return false }
            count = count - edit.remove + UInt64(edit.items.count)
        }

        if replaceAll {
            var next: [ItemInfo] = []
            for edit in delta.edits {
                next.replaceSubrange(Int(edit.at)..<Int(edit.at + edit.remove), with: edit.items)
            }
            if changingConversation || next != items {
                items = next
                rebuild(keepingIdentity: !changingConversation)
            }
        } else {
            for edit in delta.edits {
                splice(at: Int(edit.at), removing: Int(edit.remove), adding: edit.items)
            }
        }
        return true
    }

    private mutating func splice(at index: Int, removing: Int, adding: [ItemInfo]) {
        if removing == 0 && adding.isEmpty { return }
        if index == items.count {
            items.append(contentsOf: adding)
            appendEntries(for: adding)
            return
        }
        if index == 0, removing == 0, !adding.isEmpty, prependEntries(for: adding) {
            return
        }
        if removing == 1, adding.count == 1, replaceInRow(old: items[index], new: adding[0]) {
            items[index] = adding[0]
            return
        }
        items.replaceSubrange(index..<(index + removing), with: adding)
        rebuild(keepingIdentity: true)
    }

    /// Incremental O(K) projection for head prepends (`loadOlderHistory`), preserving boundary
    /// tool-group anchor identity and shifting existing `rowByItem` indices in O(1) via `rowIndexOffset`.
    private mutating func prependEntries(for adding: [ItemInfo]) -> Bool {
        // Fall back to full rebuild if any prepended item ID collides with an existing item.
        guard !adding.contains(where: { rowByItem[$0.id] != nil }) else { return false }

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
            combinedEntries.reserveCapacity(shift + entries.count)
            combinedEntries.append(contentsOf: leadingEntries.dropLast())
            combinedEntries.append(.work(mergedGroup))
            combinedEntries.append(contentsOf: entries.dropFirst())
        } else {
            shift = leadingEntries.count
            combinedEntries.reserveCapacity(shift + entries.count)
            combinedEntries.append(contentsOf: leadingEntries)
            combinedEntries.append(contentsOf: entries)
        }
        entries = combinedEntries

        rowIndexOffset += shift
        for (itemID, localRow) in leadingRowMap {
            rowByItem[itemID] = localRow - rowIndexOffset
        }
        return true
    }

    private mutating func replaceInRow(old: ItemInfo, new: ItemInfo) -> Bool {
        guard old.id == new.id, let storedIndex = rowByItem[old.id] else { return false }
        let rowIndex = storedIndex + rowIndexOffset
        guard entries.indices.contains(rowIndex) else { return false }
        switch entries[rowIndex] {
        case .message where new.chatTool == nil:
            entries[rowIndex] = .message(new)
        case .work(var group):
            guard let tool = new.chatTool, let callIndex = group.calls.firstIndex(where: { $0.id == new.id }) else { return false }
            group.calls[callIndex] = ChatToolCall(id: new.id, tool: tool)
            entries[rowIndex] = .work(group)
        default:
            return false
        }
        return true
    }

    private mutating func rebuild(keepingIdentity: Bool) {
        let anchors = keepingIdentity ? Set(entries.compactMap { entry -> String? in
            if case .work(let group) = entry { return group.anchor }
            return nil
        }) : []
        entries.removeAll(keepingCapacity: true)
        rowByItem.removeAll(keepingCapacity: true)
        rowIndexOffset = 0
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
                rowByItem[item.id] = entries.count - rowIndexOffset
                if work == nil { work = ChatWorkGroup(anchor: item.id, calls: []) }
                work?.calls.append(ChatToolCall(id: item.id, tool: tool))
            } else {
                if let group = work {
                    addWork(group, preserving: anchors)
                    work = nil
                }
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
