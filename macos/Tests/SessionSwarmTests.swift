import AppKit
import CryptoKit
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Kite

final class SessionSwarmTests: XCTestCase {
    func testAndroidBeeArtworkMatchesAllPalettesAndWingFrames() {
        let names = [SwarmBeeArtwork.coordinator] + "abcdefghijkl".map(String.init) + ["执行者🐝"]
        let poses: [(SwarmBeeState, Int)] = [(.working, 0), (.working, 1), (.waiting, 0), (.parked, 0), (.retired, 0)]
        let rows = names.flatMap { name in
            poses.map { state, frame in
                let pixels = SwarmBeeArtwork.pixels(name: name, state: state, frame: frame)
                XCTAssertEqual(pixels.count, 22 * 18)
                return pixels.map { String($0, radix: 16) }.joined(separator: ",")
            }
        }
        // Exported from SwarmBee.kt's original ARGB bitmaps using Compose on the JVM.
        let data = Data((rows.joined(separator: "\n") + "\n").utf8)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(digest, "df3eee1a466a4219beb063d20af101894101807574d9c1571970e30b9900d393")
        XCTAssertEqual(SwarmBeePose.sample(state: .working, time: 0.06).frame, 0)
        XCTAssertEqual(SwarmBeePose.sample(state: .working, time: 0.21).frame, 1)
        XCTAssertNotEqual(SwarmBeePose.sample(state: .working, time: 0.06).y, SwarmBeePose.sample(state: .working, time: 0.21).y)
        XCTAssertEqual(SwarmBeePose.sample(state: .parked, time: 0.21), .init(frame: 0, y: 0))
    }

    func testDeviceSizedBeeRepeatsSourcePixelsWithoutResampling() throws {
        let name = SwarmBeeArtwork.coordinator
        let one = try XCTUnwrap(SwarmBeeArtwork.image(name: name, state: .working, frame: 0, pixelScale: 1))
        let three = try XCTUnwrap(SwarmBeeArtwork.image(name: name, state: .working, frame: 0, pixelScale: 3))
        let source = try XCTUnwrap(one.dataProvider?.data) as Data
        let scaled = try XCTUnwrap(three.dataProvider?.data) as Data
        XCTAssertEqual(three.width, 66)
        XCTAssertEqual(three.height, 54)
        XCTAssertFalse(three.shouldInterpolate)
        for y in 0..<three.height {
            for x in 0..<three.width {
                let nativeOffset = (y / 3) * one.bytesPerRow + 4 * (x / 3)
                let scaledOffset = y * three.bytesPerRow + 4 * x
                XCTAssertEqual(scaled[scaledOffset..<(scaledOffset + 4)], source[nativeOffset..<(nativeOffset + 4)])
            }
        }
    }

    func testAndroidAxialHiveAndRealBoardRoutes() {
        XCTAssertEqual(SwarmHiveAxial.slots(count: 0), [])
        XCTAssertEqual(SwarmHiveAxial.slots(count: 4), [.init(-1, 0), .init(1, -1), .init(-1, 1), .init(1, 0)])
        let ring = SwarmHiveAxial.slots(count: 7)
        XCTAssertEqual(ring, [.init(0, -1), .init(1, -1), .init(1, 0), .init(0, 1), .init(-1, 1), .init(-1, 0), .init(0, -2)])
        XCTAssertEqual(Set(SwarmHiveAxial.slots(count: 40)).count, 40)

        let source = SwarmFixture.presentationBoard()
        let board = SwarmHiveBoard(antigravity: source)
        XCTAssertEqual(board.bees["writer"], .working)
        XCTAssertEqual(board.bees["scribe"], .parked)
        XCTAssertEqual(board.bees["archiver"], .retired)
        XCTAssertEqual(board.links, [
            SwarmHiveLink(source: "reviewer", target: "coordinator", kind: .waiting),
            SwarmHiveLink(source: "writer", target: "scribe", kind: .post)
        ])
        let geometry = SwarmHiveGeometry(viewport: 406, count: board.entries.count, zoom: 1)
        let zoomed = SwarmHiveGeometry(viewport: 406, count: board.entries.count, zoom: 1.8)
        let points = geometry.spots(in: board)
        XCTAssertEqual(geometry.centers.count, board.entries.count + 1)
        XCTAssertEqual(Set(points.map(\.name)).count, points.count)
        XCTAssertEqual(points.first?.name, SwarmBeeArtwork.coordinator)
        XCTAssertGreaterThan(zoomed.size.width, geometry.size.width)
        for point in points {
            XCTAssertTrue(CGRect(origin: .zero, size: geometry.size).contains(point.point))
        }
        let beam = SwarmHiveRoute(kind: .post, from: CGPoint(x: 0, y: 0), to: CGPoint(x: 90, y: 0))
        XCTAssertEqual(beam?.point(at: 0), CGPoint(x: 14, y: 0))
        XCTAssertEqual(beam?.point(at: 0.5), CGPoint(x: 45, y: 6))
        XCTAssertEqual(beam?.point(at: 1), CGPoint(x: 76, y: 0))
    }

    func testCodexIncludesNativeThreadsOnceAndDowngradesStaleLiveStatus() {
        let running = SwarmFixture.native("a", task: "检查目录", status: "working")
        let done = SwarmFixture.native("b", task: "补充测试", status: "done")
        let question = SwarmFixture.native("c", task: "确认范围", status: "question")
        var delegated = running
        delegated.id = "delegated"
        delegated.sessionId = "other-session"
        var routed = done
        routed.id = "routed"
        routed.hostId = "other-host"
        let blank = SwarmFixture.native(" \t", task: "空 ID", status: "working")
        let tasks = [running, delegated, done, running, routed, question, blank]

        let live = CodexSwarmPresentation(tasks: tasks, failed: false, connected: true)
        XCTAssertEqual(live.members.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(live.members.filter(\.active).map(\.id), ["a"])
        XCTAssertEqual(live.members.filter(\.attention).map(\.id), ["c"])
        XCTAssertEqual(live.members.filter(\.completed).map(\.id), ["b"])
        XCTAssertEqual(live.members.map(\.beeState), [.working, .parked, .waiting])

        let unreliable = CodexSwarmPresentation(tasks: tasks, failed: true, connected: true)
        XCTAssertEqual(unreliable.members.map(\.status), ["unknown", "done", "unknown"])
        let disconnected = CodexSwarmPresentation(tasks: tasks, failed: false, connected: false)
        XCTAssertEqual(disconnected.members.map(\.status), ["unknown", "unknown", "unknown"])
    }

    func testPaginationPreservesLatestMetadataAndDoesNotJoinAcrossGapsOrBoards() {
        var board = SwarmBoardState()
        let latest = SwarmFixture.board(etag: "one", offset: 4, messages: [15, 18, 20], total: 7)
        board.applyLatest(latest)
        let earlier = SwarmFixture.board(etag: "page", offset: 2, messages: [9, 11, 15], total: 7)
        board.applyEarlier(earlier)
        XCTAssertEqual(board.snapshot?.messages.map(\.seq), [9, 11, 15, 18, 20])
        XCTAssertEqual(board.earlierOffset, 2)
        XCTAssertEqual(board.etag, "one")

        var updated = SwarmFixture.board(etag: "two", offset: 5, messages: [18, 20, 28], total: 8)
        updated.headline = "更新的目标"
        board.applyLatest(updated)
        XCTAssertEqual(board.snapshot?.messages.map(\.seq), [9, 11, 15, 18, 20, 28])
        XCTAssertEqual(board.snapshot?.headline, "更新的目标")
        XCTAssertEqual(board.snapshot?.totalMessages, 8)

        board.applyEarlier(SwarmFixture.board(offset: 0, messages: [1], total: 8))
        XCTAssertTrue(board.pageFailed)
        XCTAssertEqual(board.earlierOffset, 2)
        board.applyEarlier(SwarmFixture.board(id: "other", offset: 0, messages: [1, 2], total: 8))
        XCTAssertTrue(board.pageFailed)
        board.applyEarlier(SwarmFixture.board(offset: 0, messages: [1, 2, 3], total: 8))
        XCTAssertTrue(board.pageFailed, "A mismatched overlap must not replace a loaded page")

        board.applyEarlier(SwarmFixture.board(offset: 0, messages: [1, 2, 9], total: 8))
        XCTAssertFalse(board.pageFailed)
        XCTAssertNil(board.earlierOffset)
        XCTAssertEqual(board.snapshot?.messages.map(\.seq), [1, 2, 9, 11, 15, 18, 20, 28])

        board.applyLatest(SwarmFixture.board(etag: "burst", offset: 11, messages: [39, 40], total: 13))
        XCTAssertEqual(board.snapshot?.messages.map(\.seq), [39, 40])
        XCTAssertEqual(board.earlierOffset, 11)
        board.applyLatest(SwarmFixture.board(id: "other", etag: "restart", offset: 3, messages: [7, 8], total: 5))
        XCTAssertEqual(board.snapshot?.swarmId, "other")
        XCTAssertEqual(board.snapshot?.messages.map(\.seq), [7, 8])
    }

    func testUnchangedRetainsMessagesAndFailuresHaveRetryableState() {
        var board = SwarmBoardState()
        let first = SwarmFixture.board(etag: "first", offset: 0, messages: [4, 6], total: 2)
        var unchanged = SwarmFixture.board(status: .unchanged, etag: "updated")
        board.applyLatest(unchanged)
        XCTAssertTrue(board.refreshFailed)
        XCTAssertNil(board.snapshot)

        board.applyLatest(first)
        board.fail(earlier: false)
        XCTAssertEqual(board.snapshot, first)
        XCTAssertTrue(board.refreshFailed)
        board.applyLatest(unchanged)
        XCTAssertEqual(board.snapshot, first)
        XCTAssertEqual(board.etag, "updated")
        XCTAssertFalse(board.refreshFailed)
        unchanged.etag = ""
        board.applyLatest(unchanged)
        XCTAssertEqual(board.etag, "updated")

        board.applyLatest(SwarmFixture.board(status: .unavailable))
        XCTAssertTrue(board.refreshFailed)
        XCTAssertEqual(board.snapshot, first)
        XCTAssertNil(board.etag)
        board.applyLatest(SwarmFixture.board(status: .empty))
        XCTAssertEqual(board.snapshot?.status, .empty)
        XCTAssertFalse(board.refreshFailed)
    }

    func testSearchFiltersIncludeMentionsAndBroadcastsAndMatchCitations() {
        let posts = [
            SwarmFixture.post(7, agent: "reviewer", text: "Fix PARSER"),
            SwarmFixture.post(8, agent: "writer", text: "Check parser", mentions: ["reviewer"]),
            SwarmFixture.post(9, agent: "writer", text: "parser status", broadcast: true),
            SwarmFixture.post(10, agent: "coordinator", text: "parser note", channel: "private", broadcast: true),
            SwarmFixture.post(11, agent: "writer", text: "parser cleanup"),
            SwarmFixture.post(12, agent: "reviewer", text: "Done")
        ]
        let filter = SwarmMessageFilter(query: "  PaRsEr ", member: "reviewer", channel: "main")
        XCTAssertEqual(filter.apply(to: posts).map(\.seq), [7, 8, 9])
        XCTAssertEqual(SwarmMessageFilter(query: "#12").apply(to: posts).map(\.seq), [12])
        XCTAssertEqual(SwarmMessageFilter.citations(in: "参见：#7 和 (#9)，#7。忽略 #0 #18 x#6", through: 12), [7, 9])
    }

    @MainActor
    func testClosingOrChangingHostRejectsInFlightResultsForIdenticalSessionIDs() async throws {
        let old = WorkspaceSessionKey(hostId: "studio", sessionId: "same-id")
        let new = WorkspaceSessionKey(hostId: "mini", sessionId: "same-id")
        let loader = AntigravitySwarmLoader(interval: .seconds(30))
        let started = expectation(description: "Old request entered backend")
        var finish: CheckedContinuation<SwarmSnapshotInfo, Never>?
        loader.start(old, canRead: { true }) { key, _, _ in
            XCTAssertEqual(key, old)
            return await withCheckedContinuation { continuation in
                finish = continuation
                started.fulfill()
            }
        }
        defer {
            loader.stop()
            finish?.resume(returning: SwarmFixture.board())
        }
        await fulfillment(of: [started], timeout: 1)
        loader.start(new, canRead: { true }) { key, tag, before in
            XCTAssertEqual(key, new)
            XCTAssertNil(tag)
            XCTAssertNil(before)
            return SwarmFixture.board(id: "new-host", etag: "new")
        }
        try await until { loader.board.snapshot?.swarmId == "new-host" }
        finish?.resume(returning: SwarmFixture.board(id: "stale-old-host", etag: "wrong"))
        finish = nil
        try await Task.sleep(for: .milliseconds(35))
        XCTAssertEqual(loader.board.snapshot?.swarmId, "new-host")
        XCTAssertEqual(loader.board.etag, "new")
        loader.stop()
        loader.refresh()
        XCTAssertNil(loader.loading)
    }

    @MainActor
    func testLoaderRetriesExceptionsAndUsesIncrementalAndEarlierRequests() async throws {
        let session = WorkspaceSessionKey(hostId: "fixture", sessionId: "antigravity")
        let loader = AntigravitySwarmLoader(interval: .milliseconds(15))
        var active = true
        var sawIncremental = false
        var pageOffsets: [UInt32] = []
        var full = 0
        loader.start(session, canRead: { active }) { key, etag, before in
            XCTAssertEqual(key, session)
            if let before {
                XCTAssertNil(etag)
                pageOffsets.append(before)
                return SwarmFixture.board(etag: "unused-page-tag", offset: 0, messages: [1, 3], total: 4)
            }
            if let etag {
                XCTAssertEqual(etag, "board-etag")
                sawIncremental = true
                return SwarmFixture.board(status: .unchanged)
            }
            full += 1
            if full == 1 { throw CocoaError(.fileReadUnknown) }
            return SwarmFixture.board(etag: "board-etag", offset: 2, messages: [5, 8], total: 4)
        }
        defer { loader.stop() }
        try await until { loader.board.refreshFailed }
        loader.refresh()
        try await until { sawIncremental && loader.loading == nil }
        loader.loadEarlier()
        try await until { loader.board.snapshot?.messages.count == 4 }
        XCTAssertEqual(pageOffsets, [2])
        XCTAssertEqual(loader.board.etag, "board-etag")
        active = false
        loader.loadEarlier()
        XCTAssertNil(loader.loading)
        XCTAssertEqual(full, 2)
    }

    @MainActor
    func testIsolatedSessionPanelsRender() async throws {
        _ = try await capture(provider: .codex, size: NSSize(width: 690, height: 610),
                              name: "swarm-codex-overview", time: 0.035)
        let frameA = try await capture(provider: .antigravity, size: NSSize(width: 448, height: 630),
                                       name: "swarm-antigravity-overview", time: 0.035)
        let frameB = try await capture(provider: .antigravity, size: NSSize(width: 448, height: 630),
                                       name: "swarm-antigravity-overview-frame-b", time: 0.235)
        XCTAssertNotEqual(frameA, frameB)
        _ = try await capture(provider: .codex, size: NSSize(width: 448, height: 630),
                              name: "swarm-codex-compact", time: 0.235)
    }

    @MainActor
    func testMemberClickLoadsHistoryAndBackPreservesMembersTab() async throws {
        let core = try SwarmFixtureCore(provider: .codex)
        let suite = "Kite.SwarmMember.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "notificationsEnabled")
        let model = ClientModel(defaults: defaults, core: core)
        model.accept(try core.snapshot())
        let size = NSSize(width: 448, height: 630)
        var detailChanges: [Bool] = []
        var chatReturns = 0
        let panel = SessionSwarmView(model: model, session: SwarmFixtureCore.key, loader: AntigravitySwarmLoader(),
                                     onDetailVisibilityChanged: { detailChanges.append($0) }, onBack: { chatReturns += 1 })
            .frame(width: size.width, height: size.height)
        let view = NSHostingView(rootView: panel)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(60))
        view.layoutSubtreeIfNeeded()

        let membersTab = CGPoint(x: size.width * 0.75, y: 74)
        let secondMember = CGPoint(x: 36, y: 174)
        let back = CGPoint(x: 27, y: 28)
        try click(membersTab, in: view, window: window)
        try await Task.sleep(for: .milliseconds(60))
        try click(secondMember, in: view, window: window)
        try await until { detailChanges == [true] && core.inspectedChildren == ["nova"] }

        try click(back, in: view, window: window)
        try await until { detailChanges == [true, false] }
        try await Task.sleep(for: .milliseconds(60))
        try click(secondMember, in: view, window: window)
        try await until { detailChanges == [true, false, true] && core.inspectedChildren == ["nova", "nova"] }
        try click(back, in: view, window: window)
        try await until { detailChanges == [true, false, true, false] }
        XCTAssertEqual(chatReturns, 0)
    }

    @MainActor
    private func click(_ pointFromTop: CGPoint, in view: NSView, window: NSWindow) throws {
        let y = view.isFlipped ? pointFromTop.y : view.bounds.height - pointFromTop.y
        let location = view.convert(CGPoint(x: pointFromTop.x, y: y), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            window.sendEvent(event)
        }
    }

    @MainActor
    func testHiveAnimationPreview() async throws {
        let board = SwarmHiveBoard(antigravity: SwarmFixture.presentationBoard())
        let width: CGFloat = 448
        let geometry = SwarmHiveGeometry(viewport: width - 34, count: board.entries.count, zoom: 1)
        let size = CGSize(width: width, height: ceil(geometry.size.height) + 69)
        let frameCount = 15
        let frameDelay: TimeInterval = 0.12
        func frame(_ index: Int) -> some View {
            SwarmHiveMap(board: board, selected: nil, select: { _ in }, inspect: { _ in }, coordinatorAction: {})
                .padding(8)
                .frame(width: size.width, height: size.height)
                .background(SwarmPalette.surface)
                .foregroundStyle(SwarmPalette.text)
                .environment(\.colorScheme, .dark)
                .environment(\.swarmAnimationTime, Double(index) * frameDelay)
        }
        let hosting = NSHostingView(rootView: frame(0))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.orderBack(nil)
        defer { window.close() }
        let url = try presentationFolder().appendingPathComponent("swarm-antigravity-hive.gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString,
                                                                       frameCount, nil))
        let gifKey = kCGImagePropertyGIFDictionary as String
        let loopProperties = [gifKey: [kCGImagePropertyGIFLoopCount as String: 0]] as CFDictionary
        CGImageDestinationSetProperties(destination, loopProperties)
        let frameProperties = [gifKey: [kCGImagePropertyGIFDelayTime as String: frameDelay]] as CFDictionary
        var distinctFrames = Set<Data>()
        for index in 0..<frameCount {
            hosting.rootView = frame(index)
            try await Task.sleep(for: .milliseconds(18))
            hosting.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
            hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
            let image = try XCTUnwrap(bitmap.cgImage)
            distinctFrames.insert(Data(SHA256.hash(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])))))
            CGImageDestinationAddImage(destination, image, frameProperties)
        }
        XCTAssertGreaterThan(distinctFrames.count, 8)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        let preview = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(preview), frameCount)
    }

    @MainActor
    func testAntigravityUsesOneMonitorAcrossCollapsedAndExpandedWorkspace() async throws {
        let key = WorkspaceSessionKey(hostId: "fixture", sessionId: "monitored")
        let loader = AntigravitySwarmLoader(interval: .milliseconds(110), collapsedInterval: .seconds(40))
        var requests: [String?] = []
        let fetch: AntigravitySwarmLoader.Fetch = { _, etag, _ in
            requests.append(etag)
            return etag == nil ? SwarmFixture.board(etag: "same-board") : SwarmFixture.board(status: .unchanged)
        }
        defer { loader.stop() }
        loader.start(key, expanded: false, canRead: { true }, fetch: fetch)
        try await until { loader.loading == nil && requests.count == 1 }
        loader.start(key, expanded: true, canRead: { true }, fetch: fetch)
        try await until { loader.loading == nil && requests.count == 2 }
        loader.start(key, expanded: false, canRead: { true }, fetch: fetch)
        try await Task.sleep(for: .milliseconds(180))
        XCTAssertEqual(requests, [nil, "same-board"])
        XCTAssertEqual(loader.board(for: key).snapshot?.swarmId, "swarm-fixture")
        XCTAssertNil(loader.board(for: WorkspaceSessionKey(hostId: "other", sessionId: key.sessionId)).snapshot)
        loader.stop()
        loader.refresh()
        XCTAssertEqual(requests.count, 2)
    }

    @MainActor
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<150 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(6))
        }
        XCTFail("The Swarm fixture did not reach the expected state")
    }

    @MainActor
    private func capture(provider: SwarmProvider, size: NSSize, name: String, time: TimeInterval) async throws -> Data {
        let core = try SwarmFixtureCore(provider: provider)
        let suite = "Kite.SwarmFixture.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "notificationsEnabled")
        let model = ClientModel(defaults: defaults, core: core)
        model.accept(try core.snapshot())
        let key = SwarmFixtureCore.key
        let loader = AntigravitySwarmLoader()

        let view = NSHostingView(rootView: SessionSwarmView(model: model, session: key, loader: loader, onBack: {})
            .swarmSessionMonitoring(model: model, session: key, loader: loader, active: true, expanded: true)
            .environment(\.swarmAnimationTime, time).frame(width: size.width, height: size.height).preferredColorScheme(.dark))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        defer { window.close() }
        view.layoutSubtreeIfNeeded()
        if provider == .antigravity {
            try await until { loader.board(for: key).snapshot?.threads.count == 5 }
            XCTAssertEqual(core.requests, 1)
        }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.bounds.size, size)
        if provider == .codex { XCTAssertEqual(core.requests, 0) }

        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let output = try presentationFolder()
        try png.write(to: output.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        return png
    }

    private func presentationFolder() throws -> URL {
        let output = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("build/presentation", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        return output
    }
}

private enum SwarmFixture {
    static func native(_ id: String, task: String, status: String) -> SubagentInfo {
        SubagentInfo(id: id, parentId: "parent", name: id, task: task, status: status, updatedMs: 10)
    }

    static func post(_ seq: UInt32, agent: String = "reviewer", text: String = "整理公开接口。",
                     channel: String = "main", mentions: [String] = [], broadcast: Bool = false) -> SwarmMessageInfo {
        SwarmMessageInfo(seq: seq, agent: agent, text: text, time: "", timeMs: Int64(1_700_000_000_000) + Int64(seq) * 5_000,
                         channel: channel, mentions: mentions, isBroadcast: broadcast, isDone: false, isControl: false)
    }

    static func board(id: String = "swarm-fixture", status: SwarmStatusInfo = .ready, etag: String = "",
                      offset: UInt32 = 0, messages: [UInt32] = [], total: UInt32 = 0) -> SwarmSnapshotInfo {
        SwarmSnapshotInfo(status: status, etag: etag, swarmId: id, title: "整理工作区", conversationId: "parent",
                          currentMember: "coordinator", headSeq: messages.last ?? 0, finished: false, updatedMs: 0,
                          goal: nil, headline: "", phase: nil,
                          counts: SwarmCountsInfo(active: 0, waiting: 0, killed: 0, doneTasks: 0, totalTasks: 0),
                          channels: [], members: [], threads: [], alerts: [], messages: messages.map { post($0) },
                          messagesOffset: offset, totalMessages: total, unreadAfterSeq: 0, edges: [])
    }

    static func presentationBoard() -> SwarmSnapshotInfo {
        var snapshot = board(etag: "fixture", offset: 1, messages: [7, 8, 9], total: 4)
        snapshot.goal = SwarmGoalInfo(title: "整理工作区会话", line: "核对状态显示和历史记录。")
        snapshot.phase = SwarmPhaseInfo(label: "验收", index: 2, total: 3)
        snapshot.counts = SwarmCountsInfo(active: 1, waiting: 3, killed: 1, doneTasks: 1, totalTasks: 5)
        snapshot.members = [member("coordinator", status: "waiting", role: "coordinator"),
                            member("reviewer", status: "waiting_on", role: "worker", waitingOn: "coordinator"),
                            member("writer", status: "working", role: "worker"),
                            member("scribe", status: "waiting", role: "narrator", parked: true),
                            member("archiver", status: "killed", role: "worker", killed: true)]
        snapshot.messages = [post(7), post(8), post(9, agent: "writer", mentions: ["scribe"])]
        snapshot.alerts = [SwarmAlertInfo(id: "scope", kind: "needs_you", severity: "warning", title: "确认归档范围",
                                          detail: "需要协调者确认要保留的会话。", member: "reviewer", seq: 8)]
        snapshot.threads = [
            thread("routing", "核对会话路由", state: "running", owner: "writer"),
            thread("history", "检查历史记录", state: "done", owner: "scribe"),
            thread("scope", "确认归档范围", state: "blocked"),
            thread("report", "整理验收反馈", state: "queued", owner: "archiver"),
            thread("docs", "补充操作说明", state: "queued", owner: "writer")
        ]
        return snapshot
    }

    private static func thread(_ id: String, _ title: String, state: String, owner: String = "reviewer") -> SwarmThreadInfo {
        let task = SwarmTaskInfo(id: id, title: title, owner: owner, state: state, note: "", liveActivity: nil)
        return SwarmThreadInfo(id: id, title: title, goal: "", state: state, doneCount: state == "done" ? 1 : 0,
                               totalCount: 1, members: owner.isEmpty ? [] : [owner], tasks: [task])
    }

    private static func member(_ name: String, status: String, role: String, waitingOn: String? = nil,
                               parked: Bool = false, killed: Bool = false) -> SwarmMemberInfo {
        SwarmMemberInfo(name: name, conversationId: "fixture/\(name)", role: role, status: status, waitingOn: waitingOn,
                        parked: parked, wakeMode: "", model: "", workspaceMode: "inherit", killed: killed,
                        systemRole: role == "coordinator", taskTitle: "", steps: 4, posts: 1, unread: 0,
                        lastReadSeq: 0, lastPostSeq: 0, lastPostTime: "", activity: "", activityKind: "", issueKind: nil,
                        issueDetail: nil, updatedMs: 0)
    }
}

private final class SwarmFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws { throw CocoaError(.fileWriteNoPermission) }
}

private final class SwarmFixtureObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

private final class SwarmFixtureCore: KiteCore, @unchecked Sendable {
    static let key = WorkspaceSessionKey(hostId: "offline-fixture", sessionId: "fixture-parent")
    private let state: CoreSnapshot
    private let lock = NSLock()
    private var boardRequests = 0
    private var inspections: [String] = []
    var requests: Int { lock.withLock { boardRequests } }
    var inspectedChildren: [String] { lock.withLock { inspections } }

    init(provider: SwarmProvider) throws {
        let template = try KiteCore(secretStore: SwarmFixtureSecrets(), observer: SwarmFixtureObserver())
        var state = try template.snapshot()
        let parent = SessionInfo(id: Self.key.sessionId, provider: provider.rawValue, title: "整理工作区",
                                 preview: "", cwd: nil, archived: false, updatedMs: 0, agentId: nil, status: "working",
                                 recorded: true, subagents: [
                                    SwarmFixture.native("atlas", task: "核对会话路由", status: "working"),
                                    SwarmFixture.native("nova", task: "检查历史记录", status: "done"),
                                    SwarmFixture.native("sage", task: "确认归档范围", status: "question"),
                                    SwarmFixture.native("maple", task: "整理验收反馈", status: "idle")
                                 ], subagentsError: false)
        state.hostConnections = [HostConnectionInfo(hostId: Self.key.hostId, connection: .connected, terminalBackend: .none,
            resources: nil, sessions: [parent], selectedSession: parent.id, providers: [], sessionSort: .recentActivity)]
        state.selectedHost = Self.key.hostId
        state.selectedSession = parent.id
        state.sessions = [parent]
        state.connection = .connected
        state.conversationContext = "fixture/\(parent.id)"
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("Swarm fixtures use a handle-less Core") }

    override func snapshot() throws -> CoreSnapshot { state }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}

    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: revision, reset: false, edits: [])
    }

    override func subscribeSwarm(hostId: String, sessionId: String, expanded: Bool) throws -> SwarmFeed? {
        nil
    }

    override func antigravitySwarm(hostId: String, sessionId: String, etag: String?, before: UInt32?) async throws -> SwarmSnapshotInfo {
        XCTAssertEqual(WorkspaceSessionKey(hostId: hostId, sessionId: sessionId), Self.key)
        XCTAssertNil(before)
        lock.withLock { boardRequests += 1 }
        return SwarmFixture.presentationBoard()
    }

    override func inspectSubagent(hostId: String, parentId: String, childId: String) async throws -> SubagentInspectionInfo {
        XCTAssertEqual(WorkspaceSessionKey(hostId: hostId, sessionId: parentId), Self.key)
        lock.withLock { inspections.append(childId) }
        let item = ItemInfo(id: "swarm-fixture-child", role: .assistant, blocks: [.text(text: "工作记录已载入。")],
                            intermediate: false, origin: nil)
        return SubagentInspectionInfo(items: [item], hasOlder: false)
    }
}
