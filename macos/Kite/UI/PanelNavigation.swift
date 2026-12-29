import SwiftUI

struct PanelRowCursor<ID: Hashable> {
    private(set) var row: ID?

    mutating func start(at row: ID?) {
        self.row = row
    }

    mutating func reconcile(with rows: [ID]) {
        if let row, !rows.contains(row) { self.row = nil }
    }

    mutating func move(in rows: [ID], forward: Bool) {
        guard let row, let index = rows.firstIndex(of: row) else {
            row = forward ? rows.first : rows.last
            return
        }
        let destination = index + (forward ? 1 : -1)
        if rows.indices.contains(destination) { self.row = rows[destination] }
    }

    func confirmedRow(in rows: [ID]) -> ID? {
        guard let row, rows.contains(row) else { return nil }
        return row
    }
}

struct PanelResultList<ID: Hashable, Content: View>: View {
    let rows: [ID]
    @Binding var cursor: PanelRowCursor<ID>
    let focus: FocusState<Bool>.Binding
    let allowsKeyboardFocus: Bool
    let canOpen: Bool
    let label: String
    let open: (ID) -> Void
    var escape: (() -> Void)? = nil
    @ViewBuilder let content: (ID?) -> Content

    var body: some View {
        let focused = focus.wrappedValue && allowsKeyboardFocus
        ScrollViewReader { scroll in
            ScrollView {
                content(focused ? cursor.confirmedRow(in: rows) : nil)
            }
            .focusable(allowsKeyboardFocus, interactions: .edit)
            .focused(focus)
            .focusEffectDisabled()
            .overlay {
                if focused && cursor.confirmedRow(in: rows) == nil {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(KitePalette.focus, lineWidth: 2)
                        .padding(.horizontal, 4)
                        .allowsHitTesting(false)
                }
            }
            .onKeyPress(keys: [.upArrow, .downArrow]) { press in
                guard focused, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                cursor.move(in: rows, forward: press.key == .downArrow)
                return .handled
            }
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard focused, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                if canOpen, let row = cursor.confirmedRow(in: rows) { open(row) }
                return .handled
            }
            .onExitCommand(perform: focused ? escape : nil)
            .onChange(of: focused) { _, value in
                if value, cursor.row == nil { cursor.start(at: rows.first) }
                if value, let row = cursor.confirmedRow(in: rows) { scroll.scrollTo(row) }
            }
            .onChange(of: cursor.row) { _, row in
                if focused, let row { scroll.scrollTo(row) }
            }
            .onChange(of: rows) { _, rows in
                cursor.reconcile(with: rows)
                if focused, let row = cursor.row { scroll.scrollTo(row) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(label)
        }
        .frame(minHeight: 0, maxHeight: .infinity)
    }
}

struct PanelFilterOption<ID: Hashable>: Identifiable {
    let id: ID
    let label: String
    let count: Int?
    let identifier: String
    var hint = ""
}

struct PanelFilterStrip<ID: Hashable>: View {
    let options: [PanelFilterOption<ID>]
    let selection: ID
    var compact = false
    var scrolls = false
    var allowsKeyboardFocus = true
    let select: (ID) -> Void

    @FocusState private var hasFocus: Bool
    @State private var focusedOption: ID?
    @Environment(\.kiteMotion) private var motion
    @Namespace private var underlineNamespace

    var body: some View {
        ScrollViewReader { scroll in
            Group {
                if scrolls {
                    ScrollView(.horizontal) { buttons }
                        .scrollIndicators(.hidden)
                } else {
                    buttons
                }
            }
            .focusable(allowsKeyboardFocus, interactions: .edit)
            .focused($hasFocus)
            .focusEffectDisabled()
            .onKeyPress(keys: [.leftArrow, .rightArrow, .home, .end]) { press in
                guard hasFocus, allowsKeyboardFocus,
                      press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
                let ids = options.map(\.id)
                guard !ids.isEmpty else { return .ignored }
                let index = ids.firstIndex(of: focusedOption ?? selection) ?? 0
                switch press.key {
                case .leftArrow: focusedOption = ids[(index + ids.count - 1) % ids.count]
                case .rightArrow: focusedOption = ids[(index + 1) % ids.count]
                case .home: focusedOption = ids.first
                case .end: focusedOption = ids.last
                default: return .ignored
                }
                return .handled
            }
            .onKeyPress(keys: [.return, .space], phases: .down) { press in
                guard hasFocus, allowsKeyboardFocus, press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty,
                      let focusedOption, options.contains(where: { $0.id == focusedOption }) else { return .ignored }
                withAnimation(motion.micro) {
                    select(focusedOption)
                }
                return .handled
            }
            .onChange(of: hasFocus) { _, value in
                focusedOption = value ? selection : nil
            }
            .onChange(of: options.map(\.id)) { _, ids in
                if let focusedOption, !ids.contains(focusedOption) {
                    self.focusedOption = selection
                    if scrolls { scroll.scrollTo(selection) }
                }
            }
            .onChange(of: selection, initial: true) { _, selected in
                if scrolls, !hasFocus { scroll.scrollTo(selected) }
            }
            .onChange(of: focusedOption) { _, focused in
                if scrolls { scroll.scrollTo(focused ?? selection) }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(tr("panel_status_filters"))
        }
    }

    private var buttons: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let selected = selection == option.id
                let focused = allowsKeyboardFocus && hasFocus && (focusedOption ?? selection) == option.id
                Button {
                    withAnimation(motion.micro) {
                        select(option.id)
                    }
                    if hasFocus { focusedOption = option.id }
                } label: {
                    PanelFilterLabel(
                        label: option.label, count: option.count, selected: selected,
                        focused: focused, compact: compact,
                        underlineNamespace: underlineNamespace
                    )
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityLabel(option.label)
                .accessibilityValue(option.count.map { "\($0)" } ?? "")
                .accessibilityHint(option.hint)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .accessibilityIdentifier(option.identifier)
                .id(option.id)
            }
        }
        .fixedSize(horizontal: !compact, vertical: false)
        .padding(.vertical, 1)
    }
}

private struct PanelFilterLabel: View {
    let label: String
    let count: Int?
    let selected: Bool
    let focused: Bool
    let compact: Bool
    let underlineNamespace: Namespace.ID
    @Environment(\.kiteMotion) private var motion
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let layout = compact ? AnyLayout(VStackLayout(spacing: 3)) : AnyLayout(HStackLayout(spacing: 4))
        let countColor: Color = selected ? KitePalette.link : (hovering || focused ? KitePalette.muted : KitePalette.muted.opacity(0.7))
        let textColor: Color = selected || hovering || focused ? KitePalette.text : KitePalette.muted

        layout {
            Text(label)
                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                .lineLimit(compact ? 2 : 1)
                .multilineTextAlignment(.center)
            if let count {
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(countColor)
                    .fixedSize()
            }
        }
        .foregroundStyle(textColor)
        .padding(.horizontal, 8)
        .frame(minWidth: compact ? 0 : nil, maxWidth: compact ? .infinity : nil, minHeight: compact ? 44 : 28)
        .background(hovering ? KitePalette.filterHover : .clear, in: shape)
        .overlay(alignment: .bottom) {
            if selected {
                Capsule()
                    .fill(KitePalette.link)
                    .frame(height: 2)
                    .matchedGeometryEffect(id: "panelFilterUnderline", in: underlineNamespace)
                    .padding(.horizontal, compact ? 12 : 8)
                    .padding(.bottom, 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .kiteFocusRing(active: focused, cornerRadius: 6, lineWidth: 1.5)
        .contentShape(Rectangle())
        .animation(motion.micro, value: selected)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovering)
        .onHover { hovering = $0 }
    }
}
