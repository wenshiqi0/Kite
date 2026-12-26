import AppKit
import Observation
import SwiftUI

struct SlashSkillTrigger: Equatable, Sendable {
    let start: Int
    let end: Int
    let query: String
}

struct SlashRemovalResult: Equatable, Sendable {
    let text: String
    let cursor: Int
}

extension ChatSkillInfo {
    var presentationName: String {
        if let displayName, !displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return displayName
        }
        return name
    }

    var presentationDescription: String {
        if let shortDescription, !shortDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return shortDescription
        }
        return description
    }

    func matchesSearch(_ query: String) -> Bool {
        let fields = [displayName, shortDescription, name, description].compactMap { $0 }
        return fields.contains { $0.localizedCaseInsensitiveContains(query) }
    }
}

enum SlashSkillMatcher {
    private static func isWhitespace(_ unit: unichar) -> Bool {
        guard let scalar = UnicodeScalar(unit) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar)
    }

    static func findTrigger(in text: String, selection: NSRange) -> SlashSkillTrigger? {
        guard selection.length == 0 else { return nil }
        let ns = text as NSString
        let length = ns.length
        let cursor = max(0, min(selection.location, length))
        guard cursor > 0 else { return nil }
        if cursor < length && !isWhitespace(ns.character(at: cursor)) {
            return nil
        }
        var tokenStart = cursor
        while tokenStart > 0 && !isWhitespace(ns.character(at: tokenStart - 1)) {
            tokenStart -= 1
        }
        guard tokenStart < cursor, ns.character(at: tokenStart) == 0x2F else { return nil }
        let query = ns.substring(with: NSRange(location: tokenStart + 1, length: cursor - tokenStart - 1))
        if query.contains("/") { return nil }
        return SlashSkillTrigger(start: tokenStart, end: cursor, query: query)
    }

    static func removeTrigger(from text: String, trigger: SlashSkillTrigger) -> SlashRemovalResult {
        let ns = text as NSString
        let length = ns.length
        let start = max(0, min(trigger.start, length))
        let end = max(start, min(trigger.end, length))
        let before = ns.substring(to: start)
        var after = ns.substring(from: end)
        if before.isEmpty && after.hasPrefix(" ") {
            after.removeFirst()
        } else if before.hasSuffix(" ") && after.hasPrefix(" ") {
            after.removeFirst()
        }
        return SlashRemovalResult(text: before + after, cursor: (before as NSString).length)
    }

    static func filter(_ available: [ChatSkillInfo], query: String) -> [ChatSkillInfo] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !search.isEmpty else { return available }
        var prefixMatches: [ChatSkillInfo] = []
        var nameMatches: [ChatSkillInfo] = []
        var descriptionMatches: [ChatSkillInfo] = []
        for skill in available {
            let names = [
                skill.displayName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false ? skill.displayName : nil,
                skill.name
            ].compactMap { $0 }
            if names.contains(where: { $0.range(of: search, options: [.caseInsensitive, .anchored]) != nil }) {
                prefixMatches.append(skill)
            } else if names.contains(where: { $0.localizedCaseInsensitiveContains(search) }) {
                nameMatches.append(skill)
            } else if skill.matchesSearch(search) {
                descriptionMatches.append(skill)
            }
        }
        return prefixMatches + nameMatches + descriptionMatches
    }

    static func stepIndex(current: Int, count: Int, delta: Int) -> Int {
        guard count > 0 else { return -1 }
        let base = (0..<count).contains(current) ? current : 0
        return ((base + delta) % count + count) % count
    }

    static func isDismissedSlashStillPresent(in text: String, dismissedStart: Int) -> Bool {
        let ns = text as NSString
        guard dismissedStart >= 0, dismissedStart < ns.length else { return false }
        guard ns.character(at: dismissedStart) == 0x2F else { return false }
        return dismissedStart == 0 || isWhitespace(ns.character(at: dismissedStart - 1))
    }

    private static func regionsEqual(
        _ a: NSString,
        _ aStart: Int,
        _ b: NSString,
        _ bStart: Int,
        length: Int
    ) -> Bool {
        if length <= 0 { return true }
        for i in 0..<length {
            if a.character(at: aStart + i) != b.character(at: bStart + i) {
                return false
            }
        }
        return true
    }

    static func reconcileDismissedSlashStarts(
        _ dismissedStarts: Set<Int>,
        previousText: String,
        previousSelection: NSRange,
        newText: String,
        newSelection: NSRange
    ) -> Set<Int> {
        guard !dismissedStarts.isEmpty else { return [] }
        if newText == previousText { return dismissedStarts }
        let oldNS = previousText as NSString
        let newNS = newText as NSString
        let oldLen = oldNS.length
        let newLen = newNS.length
        let prevMin = max(0, min(previousSelection.location, oldLen))
        let prevMax = max(prevMin, min(previousSelection.location + previousSelection.length, oldLen))
        let newMin = max(0, min(newSelection.location, newLen))
        let newMax = max(newMin, min(newSelection.location + newSelection.length, newLen))

        let oldEditStart: Int
        let oldEditEnd: Int
        if newMin == newMax && newMax >= prevMin &&
            oldLen - prevMax == newLen - newMax &&
            regionsEqual(oldNS, 0, newNS, 0, length: prevMin) &&
            regionsEqual(oldNS, prevMax, newNS, newMax, length: oldLen - prevMax) {
            oldEditStart = prevMin
            oldEditEnd = prevMax
        } else if prevMin == prevMax && newMin == newMax && newMax < prevMin &&
            oldLen - prevMax == newLen - newMax &&
            regionsEqual(oldNS, 0, newNS, 0, length: newMax) &&
            regionsEqual(oldNS, prevMax, newNS, newMax, length: oldLen - prevMax) {
            oldEditStart = newMax
            oldEditEnd = prevMax
        } else if prevMin == prevMax && newMin == newMax && newMax == prevMin && newLen < oldLen &&
            regionsEqual(oldNS, 0, newNS, 0, length: prevMin) &&
            regionsEqual(oldNS, prevMin + (oldLen - newLen), newNS, prevMin, length: newLen - prevMin) {
            oldEditStart = prevMin
            oldEditEnd = prevMin + (oldLen - newLen)
        } else {
            var prefix = 0
            let minLen = min(oldLen, newLen)
            while prefix < minLen && oldNS.character(at: prefix) == newNS.character(at: prefix) {
                prefix += 1
            }
            var suffix = 0
            let maxSuffix = min(oldLen - prefix, newLen - prefix)
            while suffix < maxSuffix &&
                oldNS.character(at: oldLen - 1 - suffix) == newNS.character(at: newLen - 1 - suffix) {
                suffix += 1
            }
            oldEditStart = prefix
            oldEditEnd = oldLen - suffix
        }

        let delta = newLen - oldLen
        var next: Set<Int> = []
        next.reserveCapacity(dismissedStarts.count)
        for dismissedStart in dismissedStarts {
            let mapped: Int
            if dismissedStart < oldEditStart {
                mapped = dismissedStart
            } else if dismissedStart >= oldEditEnd {
                mapped = dismissedStart + delta
            } else {
                continue
            }
            if isDismissedSlashStillPresent(in: newText, dismissedStart: mapped) {
                next.insert(mapped)
            }
        }
        return next
    }
}

@MainActor
final class ComposerEditorController {
    weak var textView: ComposerTextView?

    func replaceDraft(_ text: String, cursor: Int, focus: Bool = true) {
        guard let textView else { return }
        textView.applyDraft(text, selection: NSRange(location: cursor, length: 0))
        if focus, let window = textView.window, window.firstResponder !== textView {
            window.makeFirstResponder(textView)
        }
    }

    func focusEditor() {
        guard let textView, let window = textView.window, window.firstResponder !== textView else { return }
        window.makeFirstResponder(textView)
    }
}

@MainActor
@Observable
final class ComposerSkillMenuState {
    var manualOpen = false
    var dismissedSlashStarts: Set<Int> = []
    var activeText = ""
    var activeSelection = NSRange(location: 0, length: 0)
    var hasMarkedText = false
    var highlightedPath: String? = nil
    var highlightScrollToken: UInt64 = 0
    @ObservationIgnored let editorController = ComposerEditorController()
    @ObservationIgnored private var lastReconciledText = ""
    @ObservationIgnored private var lastReconciledSelection = NSRange(location: 0, length: 0)

    func reset(draft: String = "") {
        manualOpen = false
        dismissedSlashStarts = []
        activeText = draft
        activeSelection = NSRange(location: (draft as NSString).length, length: 0)
        lastReconciledText = activeText
        lastReconciledSelection = activeSelection
        hasMarkedText = false
        highlightedPath = nil
    }

    func syncExternalDraft(_ draft: String) {
        activeText = draft
        activeSelection = NSRange(location: (draft as NSString).length, length: 0)
        guard !hasMarkedText else { return }
        dismissedSlashStarts = SlashSkillMatcher.reconcileDismissedSlashStarts(
            dismissedSlashStarts,
            previousText: lastReconciledText,
            previousSelection: lastReconciledSelection,
            newText: activeText,
            newSelection: activeSelection
        )
        if activeText != lastReconciledText {
            manualOpen = false
        }
        lastReconciledText = activeText
        lastReconciledSelection = activeSelection
    }

    func updateEditor(text: String, selection: NSRange, hasMarkedText: Bool) {
        activeText = text
        activeSelection = selection
        self.hasMarkedText = hasMarkedText
        guard !hasMarkedText else { return }
        dismissedSlashStarts = SlashSkillMatcher.reconcileDismissedSlashStarts(
            dismissedSlashStarts,
            previousText: lastReconciledText,
            previousSelection: lastReconciledSelection,
            newText: text,
            newSelection: selection
        )
        if text != lastReconciledText {
            manualOpen = false
        }
        lastReconciledText = text
        lastReconciledSelection = selection
    }

    func activeSlashTrigger(canUseSkills: Bool) -> SlashSkillTrigger? {
        guard canUseSkills, !hasMarkedText else { return nil }
        guard let raw = SlashSkillMatcher.findTrigger(in: activeText, selection: activeSelection) else { return nil }
        return dismissedSlashStarts.contains(raw.start) ? nil : raw
    }

    func isOpen(canUseSkills: Bool) -> Bool {
        canUseSkills && (manualOpen || activeSlashTrigger(canUseSkills: canUseSkills) != nil)
    }

    func query(canUseSkills: Bool) -> String {
        activeSlashTrigger(canUseSkills: canUseSkills)?.query ?? ""
    }

    func matches(for available: [ChatSkillInfo], canUseSkills: Bool) -> [ChatSkillInfo] {
        SlashSkillMatcher.filter(available, query: query(canUseSkills: canUseSkills))
    }

    func highlightedIndex(in matches: [ChatSkillInfo]) -> Int {
        guard !matches.isEmpty else { return -1 }
        if let highlightedPath, let idx = matches.firstIndex(where: { $0.path == highlightedPath }) {
            return idx
        }
        return 0
    }

    func openManual() {
        if !hasMarkedText {
            lastReconciledText = activeText
            lastReconciledSelection = activeSelection
        }
        let raw = SlashSkillMatcher.findTrigger(in: activeText, selection: activeSelection)
        if let raw {
            dismissedSlashStarts.remove(raw.start)
        }
        manualOpen = raw == nil
        editorController.focusEditor()
    }

    func dismiss() {
        if let raw = SlashSkillMatcher.findTrigger(in: activeText, selection: activeSelection) {
            dismissedSlashStarts.insert(raw.start)
        }
        if !hasMarkedText {
            lastReconciledText = activeText
            lastReconciledSelection = activeSelection
        }
        manualOpen = false
    }

    func close() {
        manualOpen = false
        highlightedPath = nil
    }

    func moveHighlight(in matches: [ChatSkillInfo], delta: Int) {
        let next = SlashSkillMatcher.stepIndex(current: highlightedIndex(in: matches), count: matches.count, delta: delta)
        guard matches.indices.contains(next) else { return }
        highlightedPath = matches[next].path
        highlightScrollToken &+= 1
    }

    func pick(_ skill: ChatSkillInfo, model: ClientModel, target: Destination) {
        guard model.destination == target, model.canChooseSkills else { return }
        let trigger = activeSlashTrigger(canUseSkills: model.canChooseSkills)
        let alreadySelected = model.snapshot?.composer.skills.selected.contains(where: { $0.path == skill.path }) == true
        if let trigger {
            let previousText = activeText
            let cleaned = SlashSkillMatcher.removeTrigger(from: previousText, trigger: trigger)
            let removedLength = (previousText as NSString).length - (cleaned.text as NSString).length
            dismissedSlashStarts = SlashSkillMatcher.reconcileDismissedSlashStarts(
                dismissedSlashStarts,
                previousText: previousText,
                previousSelection: NSRange(location: trigger.start, length: max(0, removedLength)),
                newText: cleaned.text,
                newSelection: NSRange(location: cleaned.cursor, length: 0)
            )
            activeText = cleaned.text
            activeSelection = NSRange(location: cleaned.cursor, length: 0)
            lastReconciledText = activeText
            lastReconciledSelection = activeSelection
            model.draft = cleaned.text
            editorController.replaceDraft(cleaned.text, cursor: cleaned.cursor, focus: true)
            if !alreadySelected {
                model.selectSkill(skill.path, selected: true, for: target)
            }
        } else {
            model.selectSkill(skill.path, selected: !alreadySelected, for: target)
            editorController.focusEditor()
        }
        close()
    }

    func handleKeyDown(_ event: NSEvent, model: ClientModel, target: Destination) -> Bool {
        guard model.destination == target,
              !hasMarkedText,
              isOpen(canUseSkills: model.canChooseSkills),
              event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if event.keyCode == 53 {
            dismiss()
            return true
        }
        guard modifiers.isEmpty else { return false }
        let available = model.snapshot?.composer.skills.available ?? []
        let filtered = matches(for: available, canUseSkills: model.canChooseSkills)
        switch event.keyCode {
        case 125: // Down Arrow
            if !filtered.isEmpty { moveHighlight(in: filtered, delta: 1) }
            return true
        case 126: // Up Arrow
            if !filtered.isEmpty { moveHighlight(in: filtered, delta: -1) }
            return true
        case 36, 76, 48: // Return, Numpad Enter, Tab
            let idx = highlightedIndex(in: filtered)
            guard filtered.indices.contains(idx) else { return false }
            if !event.isARepeat {
                pick(filtered[idx], model: model, target: target)
            }
            return true
        default:
            return false
        }
    }

    func handleCancel(canUseSkills: Bool) -> Bool {
        guard isOpen(canUseSkills: canUseSkills) else { return false }
        dismiss()
        return true
    }
}

struct SkillSlashMenuView: View {
    let model: ClientModel
    let target: Destination
    @Bindable var state: ComposerSkillMenuState

    var body: some View {
        if model.destination == target, let skills = model.snapshot?.composer.skills {
            let canUse = model.canChooseSkills
            let query = state.query(canUseSkills: canUse)
            let matches = state.matches(for: skills.available, canUseSkills: canUse)
            let highlightedIndex = state.highlightedIndex(in: matches)
            let selectedPaths = Set(skills.selected.map(\.path))
            let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitePalette.link)
                        .accessibilityHidden(true)
                    Text(query.isEmpty ? tr("choose_skills") : "/\(query)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 6)
                    if skills.loading && !skills.available.isEmpty {
                        ProgressView().controlSize(.mini).tint(KitePalette.running)
                    }
                    Button {
                        model.refreshSkills(for: target)
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 20, cornerRadius: 6))
                    .disabled(!canUse || skills.loading)
                    .help(chatExtra("skills_refresh"))
                    .accessibilityLabel(chatExtra("skills_refresh"))
                    Button {
                        state.dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .buttonStyle(KiteIconButtonStyle(hitSize: 24, visualSize: 20, cornerRadius: 6))
                    .help(chatExtra("skills_close"))
                    .accessibilityLabel(chatExtra("skills_close"))
                }
                .padding(.leading, 10)
                .padding(.trailing, 6)
                .padding(.vertical, 6)

                Rectangle()
                    .fill(KitePalette.line)
                    .frame(height: 1)

                if skills.loading && skills.available.isEmpty {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(KitePalette.running)
                        Text(chatExtra("skills_loading"))
                            .font(.caption)
                            .foregroundStyle(KitePalette.muted)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 12)
                }

                if !skills.details.isEmpty {
                    Text(chatExtra(skills.loaded ? "skills_partial_error" : "skills_load_error"))
                        .font(.caption)
                        .foregroundStyle(KitePalette.error)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                }

                if !skills.loading && skills.loaded && matches.isEmpty {
                    Text(chatExtra(query.isEmpty ? "skills_empty" : "skills_no_match"))
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 12)
                }

                if !matches.isEmpty {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(Array(matches.enumerated()), id: \.element.path) { index, skill in
                                    let isHighlighted = index == highlightedIndex
                                    let isSelected = selectedPaths.contains(skill.path)
                                    SkillSlashMenuRow(
                                        skill: skill,
                                        highlighted: isHighlighted,
                                        selected: isSelected,
                                        enabled: canUse,
                                        onHover: { hovering in
                                            if hovering { state.highlightedPath = skill.path }
                                        },
                                        onPick: {
                                            state.pick(skill, model: model, target: target)
                                        }
                                    )
                                    .id(skill.path)
                                }
                            }
                            .padding(6)
                        }
                        .frame(maxHeight: 220)
                        .scrollBounceBehavior(.basedOnSize)
                        .onChange(of: state.highlightScrollToken) { _, _ in
                            let idx = state.highlightedIndex(in: matches)
                            if matches.indices.contains(idx) {
                                proxy.scrollTo(matches[idx].path)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(KitePalette.surface, in: shape)
            .clipShape(shape)
            .overlay {
                shape.strokeBorder(KitePalette.outline, lineWidth: 1)
                    .allowsHitTesting(false)
            }
            .shadow(color: .black.opacity(0.35), radius: 12, x: 0, y: 4)
            .accessibilityIdentifier("chat-skill-slash-menu")
        }
    }
}

private struct SkillSlashMenuRow: View {
    let skill: ChatSkillInfo
    let highlighted: Bool
    let selected: Bool
    let enabled: Bool
    let onHover: (Bool) -> Void
    let onPick: () -> Void

    var body: some View {
        let rowShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        let description = skill.presentationDescription
        Button(action: onPick) {
            HStack(alignment: .top, spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(highlighted ? KitePalette.focus : Color.clear)
                    .frame(width: 3, height: 16)
                    .padding(.top, 2)
                Image(systemName: "sparkles")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(selected || highlighted ? KitePalette.link : KitePalette.muted)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(skill.presentationName)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(KitePalette.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(description.isEmpty ? chatExtra("skills_no_description") : description)
                        .font(.caption)
                        .foregroundStyle(KitePalette.muted)
                        .lineLimit(2)
                        .truncationMode(.tail)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(KitePalette.link)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(highlighted ? KitePalette.selected : Color.clear, in: rowShape)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(!enabled)
        .onHover(perform: onHover)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("chat-skill-option-\(skill.name)")
    }
}

struct ComposerSkillChips: View {
    let skills: [ChatSkillInfo]
    let enabled: Bool
    let onRemove: (ChatSkillInfo) -> Void

    var body: some View {
        ScrollView(.vertical) {
            SkillChipFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                ForEach(skills, id: \.path) { skill in
                    Button { onRemove(skill) } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(KitePalette.link)
                                .accessibilityHidden(true)
                            Text(skill.presentationName)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(KitePalette.text)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(maxWidth: 180, alignment: .leading)
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(KitePalette.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(KitePalette.selected, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(KitePalette.link.opacity(0.32), lineWidth: 1)
                                .allowsHitTesting(false)
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .focusEffectDisabled()
                    .disabled(!enabled)
                    .accessibilityLabel(String(format: chatExtra("skills_remove"), skill.presentationName))
                    .accessibilityIdentifier("chat-skill-chip-\(skill.name)")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(maxHeight: 68)
    }
}

struct SkillChipFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var maxRowWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            x += size.width
            maxRowWidth = max(maxRowWidth, x)
            x += horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? maxRowWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + horizontalSpacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
