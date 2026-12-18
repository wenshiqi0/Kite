import SwiftUI

func chatExtra(_ key: String) -> String { NSLocalizedString(key, tableName: "ChatExtras", comment: "") }

struct ChatMarkdownTableData {
    typealias Block = ChatMarkdownDocument.Block

    let columns: [PresentationIntent.TableColumn]
    let rows: [Block]

    var header: Block? { rows.first.flatMap { $0.kind == .tableHeaderRow ? $0 : nil } }
    var bodyRows: ArraySlice<Block> { rows.dropFirst(header == nil ? 0 : 1) }
    var dimensions: String { String(format: chatExtra("table_dimensions"), bodyRows.count, columns.count) }

    var copyText: String {
        rows.map { row in
            let values = cells(in: row)
            return columns.indices.map { String((values[$0] ?? AttributedString()).characters) }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    func cells(in row: Block) -> [Int: AttributedString] {
        Dictionary(uniqueKeysWithValues: row.children.compactMap { cell in
            guard case .tableCell(let index) = cell.kind else { return nil }
            return (index, cell.text)
        })
    }

    var needsViewer: Bool {
        columns.count >= 4 || bodyRows.count > 10 || rows.contains { row in
            row.children.contains { $0.text.characters.prefix(161).count > 160 }
        }
    }

    var viewerWidths: [CGFloat] {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize - 1)
        let headerFont = NSFont.systemFont(ofSize: font.pointSize, weight: .semibold)
        var widths = Array(repeating: CGFloat(92), count: columns.count)
        // Bounded sampling keeps opening the viewer independent of the total row count.
        for row in rows.prefix(40) {
            for (index, cell) in cells(in: row) where widths.indices.contains(index) {
                let text = String(cell.characters.prefix(64)) as NSString
                let measure = text.size(withAttributes: [.font: row.kind == .tableHeaderRow ? headerFont : font]).width
                widths[index] = min(270, max(widths[index], ceil(measure) + 24))
            }
        }
        return widths
    }

    static func pinsFirstColumn(widths: [CGFloat], viewport: CGFloat) -> Bool {
        guard let first = widths.first else { return false }
        return first <= viewport * 0.38 && widths.reduce(0, +) > viewport + 1
    }
}

struct ExpandableChatMarkdownTable: View {
    let table: ChatMarkdownTableData
    let inspect: () -> Void
    @Environment(\.chatAttachmentLinks) private var attachmentLinks
    @Environment(\.openChatReadingPage) private var openPage

    var body: some View {
        Button {
            inspect()
            openPage(ChatReadingPage(title: chatExtra("table_title"), preferredWidth: 780) {
                ChatMarkdownTableViewer(table: table).chatAttachmentLinks(attachmentLinks)
            })
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 7) {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                    Text(chatExtra("table_expand")).fontWeight(.medium)
                    Spacer(minLength: 5)
                    Text(table.dimensions).foregroundStyle(.secondary)
                }
                .font(.caption).foregroundStyle(.tint).padding(.horizontal, 10).padding(.vertical, 8)
                ForEach(table.rows.prefix(3)) { row in
                    Divider()
                    let values = table.cells(in: row)
                    let isHeader = row.kind == .tableHeaderRow
                    HStack(spacing: 10) {
                        ForEach(table.columns.indices.prefix(3), id: \.self) { index in
                            Text(verbatim: String((values[index] ?? AttributedString()).characters))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .font(.caption.weight(isHeader ? .semibold : .regular))
                    .foregroundStyle(isHeader ? .primary : .secondary)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(isHeader ? Color.primary.opacity(0.05) : Color.clear)
                }
            }
            .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(chatExtra("table_expand"))
        .accessibilityValue(table.dimensions)
    }
}

struct ChatMarkdownTableViewer: View {
    let table: ChatMarkdownTableData

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Label(table.dimensions, systemImage: "tablecells").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button {
                    copyChatText(table.copyText)
                } label: {
                    Label(chatExtra("table_copy"), systemImage: "doc.on.doc")
                }
            }
            ChatMarkdownTableGrid(table: table)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct ChatMarkdownTableGrid: View {
    let table: ChatMarkdownTableData
    private let naturalWidths: [CGFloat]
    @Namespace private var scrollSpace
    @State private var horizontalOffset: CGFloat = 0
    @State private var headerHeight: CGFloat = 36

    init(table: ChatMarkdownTableData) {
        self.table = table
        naturalWidths = table.viewerWidths
    }

    var body: some View {
        GeometryReader { viewport in
            let share = max(0, viewport.size.width - naturalWidths.reduce(0, +)) / CGFloat(max(1, naturalWidths.count))
            let widths = naturalWidths.map { $0 + share }
            let total = widths.reduce(0, +)
            let offset = min(max(0, horizontalOffset), max(0, total - viewport.size.width))
            let pin = ChatMarkdownTableData.pinsFirstColumn(widths: widths, viewport: viewport.size.width)
            VStack(spacing: 0) {
                if let header = table.header {
                    ScrollView(.vertical) {
                        row(header, widths: widths, firstOffset: pin ? offset : 0)
                            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { headerHeight = $0 }
                            .offset(x: -offset)
                            .frame(width: viewport.size.width, alignment: .leading)
                            .clipped()
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .vertical)
                    .scrollIndicators(.hidden)
                    .frame(height: min(headerHeight, viewport.size.height * 0.32))
                }
                ScrollView([.horizontal, .vertical]) {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(table.bodyRows) { block in
                            row(block, widths: widths, firstOffset: pin ? offset : 0)
                        }
                    }
                    .frame(width: total, alignment: .leading)
                    .frame(minHeight: 1)
                    .onGeometryChange(for: CGFloat.self) { -$0.frame(in: .named(scrollSpace)).minX } action: {
                        horizontalOffset = $0
                    }
                }
                .coordinateSpace(name: scrollSpace)
                .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
            }
        }
        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.quaternary).allowsHitTesting(false) }
    }

    private func row(_ block: ChatMarkdownDocument.Block, widths: [CGFloat], firstOffset: CGFloat) -> some View {
        let values = table.cells(in: block)
        let header = block.kind == .tableHeaderRow
        return ChatMarkdownTableRowLayout(widths: widths) {
            ForEach(table.columns.indices, id: \.self) { index in
                let value = values[index] ?? AttributedString(" ")
                let alignment = table.columns[index].alignment
                let cell = Text(value)
                    .font(.callout.weight(header ? .semibold : .regular))
                    .multilineTextAlignment(alignment == .right ? .trailing : alignment == .center ? .center : .leading)
                    .fixedSize(horizontal: false, vertical: true)
                Group {
                    if value.runs.contains(where: { $0.link != nil }) { cell }
                    else { cell.textSelection(.enabled) }
                }
                .padding(.horizontal, 11).padding(.vertical, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity,
                       alignment: alignment == .right ? .topTrailing : alignment == .center ? .top : .topLeading)
                .background(Color(nsColor: header ? .controlBackgroundColor : .textBackgroundColor))
                .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
                .overlay(alignment: .trailing) {
                    Rectangle().fill(Color.primary.opacity(0.10)).frame(width: 1).allowsHitTesting(false)
                }
                .accessibilityAddTraits(header ? .isHeader : [])
                .offset(x: index == 0 ? firstOffset : 0)
                .zIndex(index == 0 ? 1 : 0)
            }
        }
    }
}

private struct ChatMarkdownTableRowLayout: Layout {
    let widths: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = zip(widths, subviews).map { width, cell in
            cell.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
        }.max() ?? 0
        return CGSize(width: widths.reduce(0, +), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (width, cell) in zip(widths, subviews) {
            cell.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                       proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width
        }
    }
}
