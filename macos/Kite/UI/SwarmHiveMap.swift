import SwiftUI

struct SwarmStatusMark {
    let label: String
    let symbol: String
    let color: Color

    static func codex(_ member: CodexSwarmMember, connected: Bool) -> Self {
        let connection: ConnectionStatus = connected ? .connected : .disconnected
        let (symbol, color): (String, Color) = if !connected {
            ("wifi.slash", SwarmPalette.muted)
        } else if member.completed {
            ("checkmark", SwarmPalette.success)
        } else if member.active {
            ("bolt.fill", SwarmPalette.running)
        } else if member.attention {
            ("exclamationmark", member.status == "failed" || member.status == "error" ? SwarmPalette.issue : SwarmPalette.warning)
        } else {
            ("circle", SwarmPalette.muted)
        }
        return Self(label: sessionStatusLabel(member.status, connection: connection), symbol: symbol, color: color)
    }

    static func task(_ state: String) -> Self {
        switch state {
        case "done": Self(label: swarmText("completed"), symbol: "checkmark", color: SwarmPalette.success)
        case "running": Self(label: swarmText("running"), symbol: "bolt.fill", color: SwarmPalette.running)
        case "blocked", "needs", "waiting": Self(label: swarmText("needs_attention"), symbol: "exclamationmark", color: SwarmPalette.warning)
        case "stuck", "failed": Self(label: swarmText("blocked"), symbol: "exclamationmark.triangle", color: SwarmPalette.issue)
        case "queued": Self(label: swarmText("queued"), symbol: "clock", color: SwarmPalette.muted)
        default: Self(label: swarmText("unknown"), symbol: "circle", color: SwarmPalette.muted)
        }
    }

    static func member(_ member: SwarmMemberInfo) -> Self {
        if member.killed || member.status == "killed" {
            return Self(label: swarmText("retired"), symbol: "stop", color: SwarmPalette.muted)
        }
        return switch member.status {
        case "working": Self(label: swarmText("running"), symbol: "bolt.fill", color: SwarmPalette.running)
        case "waiting_on": Self(label: member.waitingOn.map { swarmFormat("waiting_on", $0) } ?? swarmText("waiting"),
                                symbol: "hourglass", color: SwarmPalette.warning)
        case "needs_you": Self(label: swarmText("needs_attention"), symbol: "exclamationmark", color: SwarmPalette.warning)
        case "issue": Self(label: swarmText("issue"), symbol: "exclamationmark.triangle", color: SwarmPalette.issue)
        default: Self(label: swarmText("waiting"), symbol: "pause", color: SwarmPalette.muted)
        }
    }
}

struct SwarmStatusLabel: View {
    let status: SwarmStatusMark

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: status.symbol).foregroundStyle(status.color).accessibilityHidden(true)
            Text(status.label).foregroundStyle(SwarmPalette.muted)
        }
        .font(.system(size: 10, weight: .medium))
        .lineLimit(1)
    }
}

extension CodexSwarmMember {
    var beeState: SwarmBeeState {
        if active { return .working }
        if status == "stopped" { return .retired }
        if completed || status == "idle" { return .parked }
        return .waiting
    }
}

struct SwarmHiveEntry: Identifiable {
    enum Tone {
        case queen, working, done, waiting, stuck, idle

        var fill: Color {
            switch self {
            case .queen: SwarmPalette.color(0x1D2533)
            case .working: SwarmPalette.runningSurface
            case .done: SwarmPalette.successSurface
            case .waiting: SwarmPalette.warningSurface
            case .stuck: SwarmPalette.issueSurface
            case .idle: SwarmPalette.surface
            }
        }

        var accent: Color {
            switch self {
            case .queen: SwarmPalette.honey
            case .working: SwarmPalette.running
            case .done: SwarmPalette.success
            case .waiting: SwarmPalette.warning
            case .stuck: SwarmPalette.issue
            case .idle: SwarmPalette.muted
            }
        }

        init(state: String) {
            switch state {
            case "running": self = .working
            case "done": self = .done
            case "needs", "waiting", "blocked": self = .waiting
            case "stuck", "failed": self = .stuck
            default: self = .idle
            }
        }
    }

    let id: String
    let title: String
    let caption: String
    let status: String
    let done: Int
    let total: Int
    let tone: Tone
    let members: [String]

    var progress: CGFloat {
        total > 0 ? CGFloat(min(1, max(0, Double(done) / Double(total)))) : (tone == .done ? 1 : 0)
    }
}

struct SwarmHiveLink: Equatable {
    enum Kind { case waiting, post }
    let source: String
    let target: String
    let kind: Kind
}

struct SwarmHiveBoard {
    static let coordinator = SwarmBeeArtwork.coordinator
    let queen: SwarmHiveEntry
    let entries: [SwarmHiveEntry]
    let bees: [String: SwarmBeeState]
    let beeStatuses: [String: String]
    let links: [SwarmHiveLink]
    let showBeeNames: Bool
    let canInspectCoordinator: Bool

    init(codex: CodexSwarmPresentation) {
        queen = Self.queen(title: swarmText("hive_parent"), done: codex.doneCount, total: codex.members.count)
        var visuals = [Self.coordinator: codex.activeCount > 0 ? SwarmBeeState.working : .waiting]
        var labels: [String: String] = [:]
        entries = codex.members.map { member in
            let mark = SwarmStatusMark.codex(member, connected: codex.connected)
            visuals[member.id] = member.beeState
            labels[member.id] = mark.label
            let tone: SwarmHiveEntry.Tone = if member.active {
                .working
            } else if member.completed {
                .done
            } else if ["failed", "error"].contains(member.status) {
                .stuck
            } else {
                member.attention ? .waiting : .idle
            }
            return SwarmHiveEntry(id: member.id, title: member.title, caption: mark.label, status: mark.label,
                                  done: member.completed ? 1 : 0, total: 1, tone: tone, members: [member.id])
        }
        bees = visuals
        beeStatuses = labels
        links = []
        showBeeNames = false
        canInspectCoordinator = true
    }

    init(antigravity snapshot: SwarmSnapshotInfo) {
        let members = Dictionary(snapshot.members.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let coordinator = members[Self.coordinator]
        let needsYou = coordinator?.status == "needs_you"
        queen = Self.queen(title: swarmText("coordinator"), done: Int(snapshot.counts.doneTasks),
                           total: Int(snapshot.counts.totalTasks), needsYou: needsYou)
        bees = members.mapValues(SwarmBeeState.init)
        beeStatuses = members.mapValues { SwarmStatusMark.member($0).label }
        entries = snapshot.threads.map { thread in
            var seen = Set<String>()
            let names = thread.members.filter { members[$0] != nil && seen.insert($0).inserted }
                .sorted { Self.priority(for: members[$0]?.status) < Self.priority(for: members[$1]?.status) }
            let done = Int(thread.doneCount)
            let total = Int(thread.totalCount)
            let caption = names.count > 4 ? "\(done)/\(total) · +\(names.count - 4)" : "\(done)/\(total)"
            return SwarmHiveEntry(id: thread.id, title: thread.title, caption: caption, status: SwarmStatusMark.task(thread.state).label,
                                  done: done, total: total, tone: .init(state: thread.state), members: names)
        }
        var trails = snapshot.members.compactMap { member -> SwarmHiveLink? in
            guard !member.killed, member.status == "waiting_on", let target = member.waitingOn else { return nil }
            return SwarmHiveLink(source: member.name, target: target, kind: .waiting)
        }
        if !snapshot.finished, let post = snapshot.messages.last(where: { !$0.isControl && !$0.agent.isEmpty }) {
            trails += post.mentions.prefix(3).map { SwarmHiveLink(source: post.agent, target: $0, kind: .post) }
        }
        links = trails
        showBeeNames = true
        canInspectCoordinator = coordinator != nil
    }

    private static func queen(title: String, done: Int, total: Int, needsYou: Bool = false) -> SwarmHiveEntry {
        let progress = "\(done)/\(total)"
        let attention = swarmText("needs_attention")
        return SwarmHiveEntry(id: coordinator, title: title, caption: needsYou ? attention : progress,
                              status: needsYou ? attention : "", done: done, total: total,
                              tone: needsYou ? .waiting : .queen, members: [coordinator])
    }

    private static func priority(for status: String?) -> Int {
        switch status {
        case "issue", "needs_you": 0
        case "waiting_on": 1
        case "working": 2
        case "waiting": 3
        default: 4
        }
    }
}

struct SwarmHiveAxial: Equatable, Hashable {
    let q: Int
    let r: Int

    init(_ q: Int, _ r: Int) {
        self.q = q
        self.r = r
    }

    static func slots(count: Int) -> [Self] {
        guard count > 0 else { return [] }
        let ring: [Self] = [.init(0, -1), .init(1, -1), .init(1, 0), .init(0, 1), .init(-1, 1), .init(-1, 0)]
        let small = [[0], [5, 1], [0, 2, 4], [5, 1, 4, 2], [5, 0, 1, 4, 2]]
        if count <= small.count { return small[count - 1].map { ring[$0] } }

        let directions: [Self] = [.init(1, 0), .init(0, 1), .init(-1, 1), .init(-1, 0), .init(0, -1), .init(1, -1)]
        var points: [Self] = []
        var radius = 1
        while points.count < count {
            var p = Self(0, -radius)
            for direction in directions {
                for _ in 0..<radius {
                    points.append(p)
                    if points.count == count { return points }
                    p = Self(p.q + direction.q, p.r + direction.r)
                }
            }
            radius += 1
        }
        return points
    }

    var flatTopPoint: CGPoint {
        CGPoint(x: 1.5 * CGFloat(q), y: sqrt(3) * (CGFloat(r) + CGFloat(q) / 2))
    }
}

struct SwarmHiveGeometry {
    static let verticalRatio = sqrt(CGFloat(3)) / 2

    let radius: CGFloat
    let size: CGSize
    let centers: [CGPoint]

    init(viewport: CGFloat, count: Int, zoom: CGFloat) {
        let coordinates = [CGPoint.zero] + SwarmHiveAxial.slots(count: count).map(\.flatTopPoint)
        let minX = coordinates.map(\.x).min() ?? 0
        let maxX = coordinates.map(\.x).max() ?? 0
        let minY = coordinates.map(\.y).min() ?? 0
        let maxY = coordinates.map(\.y).max() ?? 0
        let ratio = Self.verticalRatio
        let spanX = maxX - minX + 2
        let spanY = maxY - minY + 2 * ratio
        let fit = (viewport - 12) / spanX
        let gap: CGFloat = fit < 46 ? 4 : 7
        let fitRadius = min(viewport < 430 ? 70 : 84, max(34, fit - gap / 2))
        radius = min(112, max(34, fitRadius * zoom))
        let pitch = radius + gap / 2
        size = CGSize(width: max(viewport, spanX * pitch + 16), height: max(190, spanY * pitch + 18))
        let origin = CGPoint(x: size.width / 2 - (minX + maxX) * pitch / 2, y: 9 + ratio * radius - minY * pitch)
        centers = coordinates.map { CGPoint(x: origin.x + $0.x * pitch, y: origin.y + $0.y * pitch) }
    }

    func spots(in board: SwarmHiveBoard) -> [SwarmHiveSpot] {
        let queen = SwarmHiveSpot(name: SwarmHiveBoard.coordinator,
                                 point: CGPoint(x: centers[0].x, y: centers[0].y - radius * 0.10),
                                 width: min(52, max(28, radius * 0.65)), showName: false, isQueen: true)
        var spots = [queen]
        var placed = Set([queen.name])
        let width = min(38, max(22, radius * 0.48))
        let horizontal = min(44, max(22, radius * 0.56))
        let vertical = min(30, max(18, radius * 0.40))
        for (entry, center) in zip(board.entries, centers.dropFirst()) {
            let visible = Array(entry.members.prefix(4))
            guard !visible.isEmpty else { continue }
            let columns = min(2, visible.count)
            let rows = visible.count > 2 ? 2 : 1
            let doubleRowOffset = radius >= 56 ? 0.10 : 0.24
            let y = center.y + radius * (rows == 2 ? doubleRowOffset : 0.23)
            for (index, member) in visible.enumerated() where placed.insert(member).inserted {
                let row = index / columns
                let column = index % columns
                let rowWidth = min(columns, visible.count - row * columns)
                let x = center.x + (CGFloat(column) - CGFloat(rowWidth - 1) / 2) * horizontal
                let point = CGPoint(x: x, y: y + (CGFloat(row) - CGFloat(rows - 1) / 2) * vertical)
                spots.append(SwarmHiveSpot(name: member, point: point, width: width,
                                           showName: board.showBeeNames && radius >= 68 && rows == 1, isQueen: false))
            }
        }
        return spots
    }
}

struct SwarmHiveSpot: Identifiable {
    let name: String
    let point: CGPoint
    let width: CGFloat
    let showName: Bool
    let isQueen: Bool
    var id: String { name }
}

private struct SwarmHiveViewport: Layout {
    let count: Int
    let zoom: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let offeredWidth = proposal.width ?? 440
        let width = offeredWidth.isFinite ? max(0, offeredWidth) : 440
        let geometry = SwarmHiveGeometry(viewport: width, count: count, zoom: zoom)
        return CGSize(width: width, height: geometry.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}

struct SwarmHiveMap: View {
    let board: SwarmHiveBoard
    let selected: String?
    let select: (String) -> Void
    let inspect: (String) -> Void
    let coordinatorAction: () -> Void
    @State private var zoom: CGFloat = 1

    var body: some View {
        let stageShape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(swarmText("hive"))
                        .font(.system(size: 12, weight: .semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(swarmText(board.showBeeNames ? "hive_hint" : "hive_codex_hint"))
                        .font(.system(size: 10))
                        .foregroundStyle(SwarmPalette.muted)
                        .lineLimit(2)
                }
                Spacer(minLength: 2)
                zoomButton("minus", title: "zoom_out", enabled: zoom > 1) { zoom = max(1, zoom / 1.25) }
                zoomButton("arrow.up.left.and.arrow.down.right", title: "zoom_fit", enabled: zoom > 1) { zoom = 1 }
                zoomButton("plus", title: "zoom_in", enabled: zoom < 2.4) { zoom = min(2.4, zoom * 1.25) }
            }
            SwarmHiveViewport(count: board.entries.count, zoom: zoom) {
                GeometryReader { proxy in
                    let geometry = SwarmHiveGeometry(viewport: proxy.size.width, count: board.entries.count, zoom: zoom)
                    ScrollView(.horizontal) {
                        stage(geometry)
                    }
                    .defaultScrollAnchor(.center)
                    .scrollIndicators(.hidden)
                    .clipShape(stageShape)
                    .overlay { stageShape.strokeBorder(SwarmPalette.line, lineWidth: 1).allowsHitTesting(false) }
                }
            }
        }
        .padding(9)
        .modifier(SwarmCard())
        .accessibilityElement(children: .contain)
        .accessibilityLabel(swarmText("hive"))
        .accessibilityIdentifier("swarm-hive")
    }

    private func zoomButton(_ symbol: String, title: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5, style: .continuous)
        return Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(SwarmPalette.muted.opacity(enabled ? 1 : 0.40))
                .iconHitArea(25)
                .background(SwarmPalette.raised, in: shape)
                .overlay { shape.strokeBorder(SwarmPalette.line, lineWidth: 1).allowsHitTesting(false) }
        }
        .buttonStyle(SwarmControlStyle())
        .disabled(!enabled)
        .help(swarmText(title))
        .accessibilityLabel(swarmText(title))
        .accessibilityIdentifier("swarm-\(title)")
    }

    private func stage(_ geometry: SwarmHiveGeometry) -> some View {
        let spots = geometry.spots(in: board)
        let centers = Dictionary(spots.map { ($0.name, $0.point) }, uniquingKeysWith: { first, _ in first })
        let routes = board.links.compactMap { link -> SwarmHiveRoute? in
            guard let start = centers[link.source], let end = centers[link.target] else { return nil }
            return SwarmHiveRoute(kind: link.kind, from: start, to: end)
        }
        let animated = spots.contains { board.bees[$0.name] == .working } || routes.contains { $0.kind == .post }
        return ZStack {
            SwarmHiveBackdrop()
            cell(board.queen, isQueen: true, radius: geometry.radius, center: geometry.centers[0], action: coordinatorAction)
            ForEach(Array(board.entries.enumerated()), id: \.element.id) { index, entry in
                cell(entry, radius: geometry.radius, center: geometry.centers[index + 1]) { select(entry.id) }
            }
            SwarmMotionTimeline(active: animated) { time in
                ZStack {
                    if !routes.isEmpty { SwarmHiveTrails(routes: routes, time: time).allowsHitTesting(false) }
                    ForEach(spots) { spot in
                        sprite(spot, time: time)
                            .position(spot.point)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
        .frame(width: geometry.size.width, height: geometry.size.height)
        .background(SwarmPalette.background)
    }

    private func cell(_ entry: SwarmHiveEntry, isQueen: Bool = false, radius: CGFloat, center: CGPoint,
                      action: @escaping () -> Void) -> some View {
        let isSelected = !isQueen && entry.id == selected
        let canSelect = !isQueen || board.canInspectCoordinator
        let value = [entry.status, entry.caption].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button(action: action) {
            SwarmHiveCell(entry: entry, isQueen: isQueen, radius: radius, selected: isSelected)
        }
        .buttonStyle(.plain)
        .focusEffectDisabled()
        .disabled(!canSelect)
        .accessibilityLabel(entry.title)
        .accessibilityValue(value)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(isQueen ? "swarm-coordinator" : "swarm-thread-\(entry.id)")
        .help("\(entry.title) · \(value)")
        .position(center)
    }

    @ViewBuilder
    private func sprite(_ spot: SwarmHiveSpot, time: TimeInterval?) -> some View {
        let phaseTime = time.map { $0 + Double(SwarmBeeArtwork.workerColorIndex(spot.name)) * 0.013 }
        let sprite = SwarmBeeFrame(name: spot.name, state: board.bees[spot.name] ?? .waiting, width: spot.width, time: phaseTime)
        if board.showBeeNames && !spot.isQueen {
            let status = board.beeStatuses[spot.name] ?? ""
            Button { inspect(spot.name) } label: {
                ZStack(alignment: .bottom) {
                    sprite
                    if spot.showName {
                        Text(spot.name)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(SwarmPalette.muted)
                            .lineLimit(1)
                            .frame(width: max(44, spot.width))
                            .offset(y: 7)
                    }
                }
                .frame(width: max(26, spot.width), height: max(24, spot.width * 18 / 22))
                .contentShape(Rectangle())
            }
            .buttonStyle(SwarmControlStyle())
            .accessibilityLabel(spot.name)
            .accessibilityValue(status)
            .accessibilityIdentifier("swarm-bee-\(spot.name)")
            .help(status.isEmpty ? spot.name : "\(spot.name) · \(status)")
        } else {
            sprite.allowsHitTesting(false)
        }
    }
}

private struct SwarmHiveCell: View {
    let entry: SwarmHiveEntry
    let isQueen: Bool
    let radius: CGFloat
    let selected: Bool
    @Environment(\.isFocused) private var focused
    @State private var hovered = false

    var body: some View {
        let shape = SwarmFlatHexagon()
        let emphasized = selected || focused
        let height = 2 * radius * SwarmHiveGeometry.verticalRatio
        let showStatus = isQueen || radius >= 48 || entry.members.count < 3
        let labelY = isQueen ? height / 2 + radius * 0.36 : showStatus ? min(25, 7 + radius * 0.38) : 13
        let insetDepth = isQueen ? height - labelY - 12 : labelY - (showStatus ? 12 : 6)
        let labelWidth = min(radius * 1.5, radius + max(0, insetDepth) / SwarmHiveGeometry.verticalRatio - 7)
        return ZStack(alignment: .top) {
            shape.fill(entry.tone.fill)
            if isQueen || entry.tone == .working {
                shape.fill(RadialGradient(colors: [entry.tone.accent.opacity(isQueen ? 0.12 : 0.07), .clear],
                                          center: .center, startRadius: 2, endRadius: radius))
            }
            if hovered || selected { shape.fill(entry.tone.accent.opacity(0.09)) }
            shape.stroke(focused ? SwarmPalette.focus : selected ? SwarmPalette.accent : entry.tone.accent.opacity(isQueen ? 0.54 : hovered ? 0.56 : 0.28),
                         style: StrokeStyle(lineWidth: emphasized ? 1.8 : 1, lineJoin: .round))
            if entry.progress > 0 {
                SwarmFlatHexagon(inset: 2.7, startDegrees: -120)
                    .trim(from: 0, to: entry.progress)
                    .stroke(entry.tone.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round, lineJoin: .round))
            }
            VStack(spacing: 2) {
                Text(entry.title)
                    .font(.system(size: radius >= 61 ? 11 : 9, weight: isQueen ? .semibold : .medium))
                    .foregroundStyle(isQueen ? SwarmPalette.honey : SwarmPalette.text)
                    .lineLimit(1)
                if showStatus {
                    Text(entry.caption).font(.system(size: 9, weight: .medium).monospacedDigit())
                        .foregroundStyle(entry.tone == .waiting || entry.tone == .stuck ? entry.tone.accent : SwarmPalette.muted)
                        .lineLimit(1)
                }
            }
            .frame(width: labelWidth)
            .position(x: radius, y: labelY)
            .accessibilityHidden(true)
        }
        .frame(width: radius * 2, height: height)
        .contentShape(shape)
        .onHover { hovered = $0 }
    }
}

private struct SwarmFlatHexagon: Shape {
    var inset: CGFloat = 0
    var startDegrees: Double = 0

    func path(in rect: CGRect) -> Path {
        let radius = max(0, rect.width / 2 - inset)
        var path = Path()
        for step in 0..<6 {
            let angle = (startDegrees + 60 * Double(step)) * .pi / 180
            let horizontal = CGFloat(cos(angle) as Double)
            let vertical = CGFloat(sin(angle) as Double)
            let point = CGPoint(x: rect.midX + radius * horizontal, y: rect.midY + radius * vertical)
            if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        path.closeSubpath()
        return path
    }
}

private struct SwarmHiveBackdrop: View {
    var body: some View {
        Canvas { context, size in
            var dots = Path()
            for y in stride(from: CGFloat(9), to: size.height, by: 16) {
                for x in stride(from: CGFloat(9), to: size.width, by: 16) {
                    dots.addEllipse(in: CGRect(x: x, y: y, width: 1.2, height: 1.2))
                }
            }
            context.fill(dots, with: .color(SwarmPalette.line.opacity(0.52)))
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct SwarmHiveRoute {
    let kind: SwarmHiveLink.Kind
    let start: CGPoint
    let control: CGPoint
    let end: CGPoint

    init?(kind: SwarmHiveLink.Kind, from source: CGPoint, to destination: CGPoint) {
        let dx = destination.x - source.x
        let dy = destination.y - source.y
        let length = hypot(dx, dy)
        guard length >= (kind == .waiting ? 36 : 30) else { return nil }
        self.kind = kind
        let direction = CGPoint(x: dx / length, y: dy / length)
        let outgoing: CGFloat = kind == .waiting ? 16 : 14
        let incoming: CGFloat = kind == .waiting ? 18 : 14
        let bend: CGFloat = kind == .waiting ? 14 : 12
        start = CGPoint(x: source.x + direction.x * outgoing, y: source.y + direction.y * outgoing)
        end = CGPoint(x: destination.x - direction.x * incoming, y: destination.y - direction.y * incoming)
        control = CGPoint(x: (start.x + end.x) / 2 - direction.y * bend, y: (start.y + end.y) / 2 + direction.x * bend)
    }

    var curve: Path {
        var path = Path()
        path.move(to: start)
        path.addQuadCurve(to: end, control: control)
        return path
    }

    func point(at phase: CGFloat) -> CGPoint {
        let inv = 1 - phase
        let controlWeight = 2 * inv * phase
        return CGPoint(x: inv * inv * start.x + controlWeight * control.x + phase * phase * end.x,
                       y: inv * inv * start.y + controlWeight * control.y + phase * phase * end.y)
    }

    var arrowhead: Path {
        let length = max(1, hypot(end.x - control.x, end.y - control.y))
        let dx = (end.x - control.x) / length
        let dy = (end.y - control.y) / length
        let base = CGPoint(x: end.x - dx * 7, y: end.y - dy * 7)
        var path = Path()
        path.addLines([end, CGPoint(x: base.x - dy * 3.5, y: base.y + dx * 3.5),
                       CGPoint(x: base.x + dy * 3.5, y: base.y - dx * 3.5)])
        path.closeSubpath()
        return path
    }
}

private struct SwarmHiveTrails: View {
    let routes: [SwarmHiveRoute]
    let time: TimeInterval?

    var body: some View {
        Canvas { context, _ in
            for route in routes {
                if route.kind == .waiting {
                    context.stroke(route.curve, with: .color(SwarmPalette.warning.opacity(0.82)),
                                   style: StrokeStyle(lineWidth: 1.4, lineCap: .round, dash: [5, 4]))
                    context.fill(route.arrowhead, with: .color(SwarmPalette.warning))
                } else {
                    context.stroke(route.curve, with: .color(SwarmPalette.accent.opacity(0.62)),
                                   style: StrokeStyle(lineWidth: 1.6, lineCap: .round))
                    if let time {
                        let phase = CGFloat(time / 1.8 - floor(time / 1.8))
                        let point = route.point(at: phase)
                        context.fill(Path(ellipseIn: CGRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)),
                                     with: .color(SwarmPalette.accent.opacity(0.20)))
                        context.fill(Path(ellipseIn: CGRect(x: point.x - 2.5, y: point.y - 2.5, width: 5, height: 5)),
                                     with: .color(SwarmPalette.accent))
                    }
                }
            }
        }
        .accessibilityHidden(true)
    }
}
