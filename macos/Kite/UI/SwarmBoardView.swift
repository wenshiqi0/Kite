import SwiftUI

struct SwarmPostJump: Equatable {
    let id = UUID()
    let sequence: UInt32
}

struct SwarmBoardView: View {
    let session: WorkspaceSessionKey
    let snapshot: SwarmSnapshotInfo
    @Binding var filter: SwarmMessageFilter
    @Binding var jump: SwarmPostJump?
    let pageFailed: Bool
    let loadingEarlier: Bool
    let canLoadEarlier: Bool
    let loadEarlier: () -> Void
    let inspect: (String) -> Void

    @State private var scrollTo: UInt32?
    @State private var highlight: UInt32?
    @State private var missing: UInt32?
    @FocusState private var searchFocused: Bool

    private struct Row: Identifiable, Equatable {
        let message: SwarmMessageInfo
        let inspectable: Bool
        let grouped: Bool
        let unreadStart: Bool
        let highlighted: Bool
        let citations: [UInt32]
        var id: UInt32 { message.seq }
    }

    var body: some View {
        let visible = filter.apply(to: snapshot.messages)
        return VStack(spacing: 0) {
            filters
            if let missing {
                SwarmNotice(text: swarmFormat(snapshot.messagesOffset > 0 ? "post_not_loaded" : "post_unavailable", Int(missing)),
                            symbol: "text.bubble")
            }
            if pageFailed { SwarmNotice(text: swarmText("page_failed"), symbol: "exclamationmark.triangle") }
            if snapshot.messagesOffset > 0 && !snapshot.messages.isEmpty {
                HStack(spacing: 6) {
                    if loadingEarlier { ProgressView().controlSize(.small).accessibilityLabel(swarmText("loading")) }
                    Button(swarmFormat("load_earlier", Int(snapshot.messagesOffset)), action: loadEarlier)
                        .buttonStyle(KiteSecondaryButtonStyle(minHeight: 24, horizontalPadding: 10))
                        .disabled(!canLoadEarlier)
                        .accessibilityIdentifier("swarm-load-earlier")
                }
                .padding(.vertical, 6)
            }
            if visible.isEmpty {
                SwarmEmptyState(symbol: "text.bubble", title: swarmText(filter.active ? "board_filtered_empty" : "board_no_posts"),
                                button: filter.active ? swarmText("clear_filters") : nil,
                                action: filter.active ? { filter = SwarmMessageFilter() } : nil)
            } else {
                ChatTranscriptViewport(scope: ChatTranscriptScope(host: session.hostId, conversation: snapshot.swarmId),
                                       rows: rows(visible), contentInset: 16, rowSpacing: 6, scrollToID: scrollTo,
                                       didScrollToID: { if scrollTo == $0 { scrollTo = nil } }) { row, _ in
                    messageRow(row)
                }
                .accessibilityIdentifier("swarm-board-transcript")
            }
        }
        .onChange(of: jump, initial: true) { _, request in
            guard let request else { return }
            locate(request.sequence)
            jump = nil
        }
        .onChange(of: snapshot.messages) { _, messages in
            if let missing, messages.contains(where: { $0.seq == missing }) { locate(missing) }
        }
    }

    private var filters: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                search.frame(minWidth: 130)
                filterMenus
            }
            VStack(alignment: .leading, spacing: 6) {
                search
                filterMenus
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
    }

    private var search: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(SwarmPalette.muted)
                .accessibilityHidden(true)
            TextField(swarmText("search"), text: $filter.query)
                .textFieldStyle(.plain)
                .foregroundStyle(SwarmPalette.text)
                .focused($searchFocused)
                .focusEffectDisabled()
                .accessibilityIdentifier("swarm-board-search")
            if !filter.query.isEmpty {
                Button { filter.query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SwarmPalette.muted)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(swarmText("clear_search"))
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(SwarmPalette.raised, in: shape)
        .overlay {
            shape.strokeBorder(
                searchFocused ? SwarmPalette.focus : SwarmPalette.outline,
                lineWidth: searchFocused ? 1.5 : 1
            )
            .allowsHitTesting(false)
        }
    }

    private var filterMenus: some View {
        HStack(spacing: 8) {
            if snapshot.channels.count > 1 {
                Picker(swarmText("channel_filter"), selection: $filter.channel) {
                    Text(swarmText("all_channels")).tag(nil as String?)
                    ForEach(snapshot.channels, id: \.name) { channel in
                        Text("#\(channel.name)").tag(Optional(channel.name))
                    }
                }
                .accessibilityIdentifier("swarm-board-channel-filter")
            }
            if !snapshot.members.isEmpty {
                Picker(swarmText("member_filter"), selection: $filter.member) {
                    Text(swarmText("all_members")).tag(nil as String?)
                    ForEach(snapshot.members, id: \.name) { member in
                        Text(member.name).tag(Optional(member.name))
                    }
                }
                .accessibilityIdentifier("swarm-board-member-filter")
            }
        }
        .labelsHidden()
        .controlSize(.small)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func rows(_ visible: [SwarmMessageInfo]) -> [Row] {
        let members = Set(snapshot.members.map(\.name))
        let firstUnread = snapshot.unreadAfterSeq > 0 ? visible.first {
            !$0.isControl && $0.seq > snapshot.unreadAfterSeq && $0.agent != snapshot.currentMember
        }?.seq : nil
        return visible.enumerated().map { index, post in
            let previous = index > 0 ? visible[index - 1] : nil
            return Row(message: post, inspectable: members.contains(post.agent), grouped: grouped(previous, post),
                       unreadStart: firstUnread == post.seq, highlighted: highlight == post.seq,
                       citations: SwarmMessageFilter.citations(in: post.text, through: snapshot.headSeq).filter { $0 != post.seq })
        }
    }

    private func grouped(_ previous: SwarmMessageInfo?, _ next: SwarmMessageInfo) -> Bool {
        guard let previous, !previous.isControl, !next.isControl, previous.agent == next.agent,
              previous.channel == next.channel, previous.mentions == next.mentions,
              previous.isBroadcast == next.isBroadcast, previous.timeMs > 0, next.timeMs > 0 else { return false }
        return abs(next.timeMs - previous.timeMs) <= 600_000
    }

    private func messageRow(_ row: Row) -> some View {
        let post = row.message
        return VStack(alignment: .leading, spacing: 6) {
            if row.unreadStart {
                Label(swarmText("unread_posts"), systemImage: "circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(SwarmPalette.accent)
                    .padding(.bottom, 2)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    if !row.grouped || row.unreadStart || row.highlighted {
                        if row.inspectable {
                            Button { inspect(post.agent) } label: { author(post.agent) }
                                .buttonStyle(SwarmControlStyle())
                                .help(post.agent)
                                .accessibilityIdentifier("swarm-post-author-\(post.seq)")
                        } else if !post.agent.isEmpty {
                            author(post.agent)
                        }
                        if !post.channel.isEmpty { Text("#\(post.channel)") }
                        if post.isBroadcast { Text(swarmText("broadcast")) }
                        if post.isDone { Text(swarmText("completed")) }
                        if post.isControl { Text(swarmText("control_post")) }
                    }
                    Spacer(minLength: 3)
                    if post.timeMs > 0 {
                        Text(Date(timeIntervalSince1970: Double(post.timeMs) / 1_000), format: .dateTime.month().day().hour().minute())
                    } else if !post.time.isEmpty {
                        Text(post.time)
                    }
                    Text("#\(post.seq)").monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(SwarmPalette.muted)
                .lineLimit(1)
                if !post.mentions.isEmpty {
                    Text(post.mentions.map { "@\($0)" }.joined(separator: " "))
                        .font(.caption).foregroundStyle(SwarmPalette.accent)
                }
                ChatMarkdown(source: post.text)
                if !row.citations.isEmpty {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) {
                            ForEach(row.citations, id: \.self) { citation in
                                Button("#\(citation)") { locate(citation) }
                                    .buttonStyle(.link)
                                    .help(swarmFormat("jump_to_post", Int(citation)))
                            }
                        }.font(.caption.monospacedDigit())
                    }
                    .scrollIndicators(.hidden)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(row.highlighted ? SwarmPalette.accentSurface : SwarmPalette.surface,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(row.highlighted ? SwarmPalette.focus : SwarmPalette.line, lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .accessibilityIdentifier("swarm-post-\(post.seq)")
    }

    private func author(_ name: String) -> some View {
        HStack(spacing: 5) {
            SwarmBeeFrame(name: name, state: .waiting, width: 22, time: nil)
            Text(name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(SwarmBeeArtwork.accent(name))
        }
    }

    private func locate(_ sequence: UInt32) {
        guard let message = snapshot.messages.first(where: { $0.seq == sequence }) else {
            missing = sequence
            return
        }
        if filter.apply(to: [message]).isEmpty { filter = SwarmMessageFilter() }
        missing = nil
        highlight = sequence
        scrollTo = sequence
    }
}
