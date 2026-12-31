import AppKit
import SwiftUI
import XCTest
@testable import Kite

final class WorkspaceLayoutMotionTests: XCTestCase {
    // MARK: - Tests 1 & 2: Session Options Auto-Fit + Permissions Expansion + Effort Sub-page + Fit Snapshots

    @MainActor
    func testSessionOptionsAutoFitsExpandsPermissionsAndRendersFitSnapshots() async throws {
        let state = try optionsFixture()
        let model = ClientModel(core: LayoutMotionFixtureCore(state))
        model.accept(state)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        controls.motionEnabled = false

        let initialSize = NSSize(width: 444, height: 630)
        let (window, view) = mount(
            WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls),
            size: initialSize
        )
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation composer") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && self.composer(in: view) != nil
        }

        // Open Session Options by clicking the slider button right below the ComposerScrollView
        // (left-to-right: ComposerAddMenu 34pt + 4pt spacing + chat-session-options 34pt).
        let editor = try XCTUnwrap(composer(in: view))
        let composerScroll = try XCTUnwrap(editor.enclosingScrollView)
        let scrollRectInView = view.convert(composerScroll.bounds, from: composerScroll)
        let optionsClick = NSPoint(
            x: scrollRectInView.minX + IconControl.hitSize + 4 + IconControl.hitSize / 2,
            y: scrollRectInView.maxY + 6 + IconControl.hitSize / 2
        )
        try click(optionsClick, in: view, window: window)

        try await wait(for: "session options fit height") {
            view.layoutSubtreeIfNeeded()
            guard self.pageBack(in: view) != nil,
                  let h = controls.preferredContentSize.height else { return false }
            return h < 480
        }

        let collapsedHeight = try XCTUnwrap(controls.preferredContentSize.height)
        XCTAssertGreaterThanOrEqual(collapsedHeight, 260, "Fitted session options should be >= 260pt")
        XCTAssertLessThanOrEqual(collapsedHeight, 380, "Fitted session options should stay compact (<= 380pt, eliminating U3 blank void)")
        XCTAssertLessThan(collapsedHeight, 480)

        // Resize window to the exact fitted height and verify layout geometry + header accessory.
        window.setContentSize(NSSize(width: initialSize.width, height: collapsedHeight))
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()

        let backButton = try XCTUnwrap(pageBack(in: view))
        let backRect = view.convert(backButton.bounds, from: backButton)

        // Verify header trailing accessory (refresh) sits left of pin & collapse on the header row.
        let headerRightIcons = findSubviews(in: view) { sub in
            let r = view.convert(sub.bounds, from: sub)
            return r.minX > view.bounds.midX
                && r.width >= 8 && r.width <= 36
                && r.height >= 6 && r.height <= 36
                && abs(r.midY - backRect.midY) < 8
        }
        let distinctXCenters = Set(headerRightIcons.map { Int((view.convert($0.bounds, from: $0).midX / 16).rounded()) })
        XCTAssertGreaterThanOrEqual(
            distinctXCenters.count, 3,
            "Header right area must render 3 distinct controls (refresh accessory left of pin & collapse); centers=\(distinctXCenters)"
        )

        // Locate the active detail page's fit ScrollView (below header divider).
        let detailScroll = try XCTUnwrap(
            findSubviews(in: view) { sub in
                guard let scroll = sub as? NSScrollView, !(scroll is ComposerScrollView) else { return false }
                let r = view.convert(scroll.bounds, from: scroll)
                return r.minY >= backRect.maxY && r.height > 120 && r.width >= view.bounds.width - 2
            }.last as? NSScrollView,
            "Expected WorkspaceDetailPage fit ScrollView below header"
        )
        let scrollRect = view.convert(detailScroll.bounds, from: detailScroll)
        let docView = try XCTUnwrap(detailScroll.documentView)
        let docHeight = docView.bounds.height

        // Top dead band check: first visible content subview inside docView starts near 12pt (<= 16pt), NOT 62pt!
        let contentLeaves = findSubviews(in: docView) { sub in
            let r = docView.convert(sub.bounds, from: sub)
            return r.width > 10 && r.height > 8 && r.width < docView.bounds.width - 10
        }
        let firstContentMinY = try XCTUnwrap(contentLeaves.map { docView.convert($0.bounds, from: $0).minY }.min())
        let lastContentMaxY = try XCTUnwrap(contentLeaves.map { docView.convert($0.bounds, from: $0).maxY }.max())
        XCTAssertLessThanOrEqual(
            firstContentMinY, 24,
            "Top empty band above Model card must be eliminated (first content minY=\(firstContentMinY)pt)"
        )
        XCTAssertLessThanOrEqual(
            scrollRect.height - lastContentMaxY, 28,
            "Bottom dead void below Permissions card must be compact (remaining=\(scrollRect.height - lastContentMaxY)pt)"
        )
        XCTAssertLessThanOrEqual(
            abs(scrollRect.height - docHeight), 4,
            "Fit ScrollView height (\(scrollRect.height)) should closely match content height (\(docHeight))"
        )

        try attachSnapshot(view, name: "session-island-options-fit")

        // Test 2: Expand "> 权限" disclosure (bottom card inside docView) and verify fit height grows cleanly within <= 560.
        let permissionsClick = NSPoint(
            x: scrollRect.minX + 80,
            y: scrollRect.minY + docHeight - 16 - 18
        )
        try click(permissionsClick, in: view, window: window)
        try await wait(for: "permissions expanded height") {
            view.layoutSubtreeIfNeeded()
            guard let h = controls.preferredContentSize.height else { return false }
            return h > collapsedHeight + 40
        }
        let expandedHeight = try XCTUnwrap(controls.preferredContentSize.height)
        XCTAssertGreaterThan(expandedHeight, collapsedHeight)
        XCTAssertLessThanOrEqual(expandedHeight, 560)

        window.setContentSize(NSSize(width: initialSize.width, height: expandedHeight))
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
        try attachSnapshot(view, name: "session-island-options-permissions-fit")

        // Drill into Reasoning Effort sub-page (second 36pt row in Card A: y ≈ 12 + 36 + 1 + 18 = 67pt inside scroll)
        // and capture fitted sub-page snapshot.
        let effortClick = NSPoint(
            x: scrollRect.minX + 120,
            y: scrollRect.minY + 12 + 36 + 1 + 18
        )
        try click(effortClick, in: view, window: window)
        try await wait(for: "effort sub-page fit height") {
            view.layoutSubtreeIfNeeded()
            guard let h = controls.preferredContentSize.height else { return false }
            return h < expandedHeight - 20
        }
        let effortHeight = try XCTUnwrap(controls.preferredContentSize.height)
        XCTAssertGreaterThanOrEqual(effortHeight, 220)
        XCTAssertLessThanOrEqual(effortHeight, 340)

        window.setContentSize(NSSize(width: initialSize.width, height: effortHeight))
        try await Task.sleep(for: .milliseconds(80))
        view.layoutSubtreeIfNeeded()
        try attachSnapshot(view, name: "session-island-options-effort-fit")
    }

    // MARK: - Test 3: Delete Page Fit Height & Pinned Footer Visibility

    @MainActor
    func testDeletePageFitsCompactlyWithConfirmButtonVisible() async throws {
        let state = try optionsFixture()
        let model = ClientModel(core: LayoutMotionFixtureCore(state))
        model.accept(state)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        controls.motionEnabled = false

        let size = NSSize(width: 444, height: 630)
        let (window, view) = mount(
            WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls),
            size: size
        )
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation actions menu") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && self.popup("chat-session-actions", in: view) != nil
        }

        let menu = try XCTUnwrap(popup("chat-session-actions", in: view)?.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        try invokeMenuItem(tr("delete_session_ellipsis"), in: menu)

        try await wait(for: "delete page fit height") {
            view.layoutSubtreeIfNeeded()
            guard self.pageBack(in: view) != nil,
                  let h = controls.preferredContentSize.height else { return false }
            return h <= 360
        }

        let fitHeight = try XCTUnwrap(controls.preferredContentSize.height)
        XCTAssertGreaterThanOrEqual(fitHeight, 200)
        XCTAssertLessThanOrEqual(fitHeight, 360)

        window.setContentSize(NSSize(width: size.width, height: fitHeight))
        try await Task.sleep(for: .milliseconds(60))
        view.layoutSubtreeIfNeeded()

        // Verify the pinned footer sits completely inside view bounds and the coral destructive CTA is painted visibly
        // across any display color profile (sRGB / Display P3) and backing scale factor (1x / 2x).
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let scale = max(1, Int((CGFloat(bitmap.pixelsWide) / max(1, view.bounds.width)).rounded()))
        let footerYStart = Int(Double(bitmap.pixelsHigh) * 0.72)
        let footerXStart = Int(Double(bitmap.pixelsWide) * 0.65)
        var destructivePixels = 0
        for y in footerYStart..<bitmap.pixelsHigh {
            for x in footerXStart..<bitmap.pixelsWide {
                if let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                   color.redComponent > 0.80,
                   color.redComponent - color.greenComponent > 0.20,
                   color.redComponent - color.blueComponent > 0.20 {
                    destructivePixels += 1
                }
            }
        }
        XCTAssertGreaterThan(
            destructivePixels, 300 * scale * scale,
            "Destructive delete CTA button must be fully rendered inside the pinned bottom-right footer of the \(fitHeight)pt fitted page"
        )
    }

    // MARK: - Test 4: Window Resize Top-Anchored Smooth Animation vs Immediate Mode

    @MainActor
    func testAnimatedWindowResizeStaysTopAnchoredAndMonotonic() async throws {
        let state = try optionsFixture()

        // Part A: animateTransitions: true
        do {
            let model = ClientModel(core: LayoutMotionFixtureCore(state))
            model.accept(state)
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            let controller = SessionIslandController(
                content: WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}),
                animateTransitions: true
            )
            controller.controls.togglePin()
            controller.showWorkspace()
            let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
                !existing.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
            })
            defer {
                panel.identifier = nil
                panel.close()
                withExtendedLifetime(controller) {}
            }

            let screen = try XCTUnwrap(panel.screen ?? NSScreen.main)
            let placement = SessionIslandPlacement(screen: screen)
            let startTarget = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 300))
            let endTarget = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 520))

            controller.controls.setPreferredContentSize(width: nil, height: 300)
            try await wait(for: "initial 300pt frame", timeoutMs: 1_000) {
                abs(panel.frame.height - startTarget.height) < 0.5
            }
            let originalMaxY = panel.frame.maxY

            controller.controls.setPreferredContentSize(width: nil, height: 520)
            var samples: [NSRect] = []
            for _ in 0..<26 {
                samples.append(panel.frame)
                try await Task.sleep(for: .milliseconds(16))
            }
            samples.append(panel.frame)

            for sample in samples {
                XCTAssertEqual(sample.maxY, originalMaxY, accuracy: 0.5, "Window resize must remain top-anchored")
            }
            for pair in zip(samples, samples.dropFirst()) {
                XCTAssertGreaterThanOrEqual(
                    pair.1.height, pair.0.height - 0.5,
                    "Window height expansion must be monotonic (\(pair.0.height) -> \(pair.1.height))"
                )
            }
            XCTAssertEqual(panel.frame.origin.x, endTarget.origin.x, accuracy: 0.5)
            XCTAssertEqual(panel.frame.origin.y, endTarget.origin.y, accuracy: 0.5)
            XCTAssertEqual(panel.frame.width, endTarget.width, accuracy: 0.5)
            XCTAssertEqual(panel.frame.height, endTarget.height, accuracy: 0.5)
        }

        // Part B: animateTransitions: false settles immediately (< 60ms)
        do {
            let model = ClientModel(core: LayoutMotionFixtureCore(state))
            model.accept(state)
            let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
            let controller = SessionIslandController(
                content: WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}),
                animateTransitions: false
            )
            controller.controls.togglePin()
            controller.showWorkspace()
            let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
                !existing.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
            })
            defer {
                panel.identifier = nil
                panel.close()
                withExtendedLifetime(controller) {}
            }

            let screen = try XCTUnwrap(panel.screen ?? NSScreen.main)
            let placement = SessionIslandPlacement(screen: screen)
            let startTarget = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 300))
            let endTarget = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 520))

            controller.controls.setPreferredContentSize(width: nil, height: 300)
            try await wait(for: "immediate 300pt frame", timeoutMs: 200) {
                panel.frame == startTarget
            }
            controller.controls.setPreferredContentSize(width: nil, height: 520)
            try await Task.sleep(for: .milliseconds(55))
            XCTAssertEqual(panel.frame, endTarget)
        }
    }

    // MARK: - Test 5: Mid-Flight Resize Retargeting Without Overshoot

    @MainActor
    func testAnimatedWindowResizeRetargetsMidFlightWithoutOvershoot() async throws {
        let state = try optionsFixture()
        let model = ClientModel(core: LayoutMotionFixtureCore(state))
        model.accept(state)

        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let controller = SessionIslandController(
            content: WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}),
            animateTransitions: true
        )
        controller.controls.togglePin()
        controller.showWorkspace()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
            !existing.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
        })
        defer {
            panel.identifier = nil
            panel.close()
            withExtendedLifetime(controller) {}
        }

        let screen = try XCTUnwrap(panel.screen ?? NSScreen.main)
        let placement = SessionIslandPlacement(screen: screen)
        let target300 = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 300))
        let target520 = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 520))
        let target360 = placement.expandedFrame(preferredContentSize: WorkspacePanelSize(height: 360))

        controller.controls.setPreferredContentSize(width: nil, height: 300)
        try await wait(for: "retarget baseline 300pt", timeoutMs: 1_000) {
            abs(panel.frame.height - target300.height) < 0.5
        }
        let originalMaxY = panel.frame.maxY

        // Start growing 300 -> 520, then retarget mid-flight (~80ms) to 360.
        controller.controls.setPreferredContentSize(width: nil, height: 520)
        var maxObservedHeight: CGFloat = panel.frame.height
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(16))
            maxObservedHeight = max(maxObservedHeight, panel.frame.height)
            XCTAssertEqual(panel.frame.maxY, originalMaxY, accuracy: 0.5)
        }

        controller.controls.setPreferredContentSize(width: nil, height: 360)
        for _ in 0..<28 {
            try await Task.sleep(for: .milliseconds(16))
            maxObservedHeight = max(maxObservedHeight, panel.frame.height)
            XCTAssertEqual(panel.frame.maxY, originalMaxY, accuracy: 0.5)
        }

        XCTAssertLessThanOrEqual(maxObservedHeight, target520.height + 0.5, "Mid-flight retarget must not overshoot 520pt")
        XCTAssertEqual(panel.frame.origin.x, target360.origin.x, accuracy: 0.5)
        XCTAssertEqual(panel.frame.origin.y, target360.origin.y, accuracy: 0.5)
        XCTAssertEqual(panel.frame.width, target360.width, accuracy: 0.5)
        XCTAssertEqual(panel.frame.height, target360.height, accuracy: 0.5)
    }

    // MARK: - Test 6: Popping Page With Motion Immediately Disables & Releases Responder

    @MainActor
    func testPoppingPageWithMotionImmediatelyDisablesBackButtonAndUnmountsQuickly() async throws {
        let state = try optionsFixture()
        let model = ClientModel(core: LayoutMotionFixtureCore(state))
        model.accept(state)

        let controls = SessionIslandControls()
        controls.presentation = .interactive
        controls.motionEnabled = true

        let size = NSSize(width: 444, height: 630)
        let (window, view) = mount(
            WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}, island: controls),
            size: size
        )
        defer { window.close() }

        model.requestShowActiveConversation()
        try await wait(for: "conversation actions menu") {
            view.layoutSubtreeIfNeeded()
            return model.isViewingConversation && self.popup("chat-session-actions", in: view) != nil
        }

        let menu = try XCTUnwrap(popup("chat-session-actions", in: view)?.menu)
        menu.delegate?.menuNeedsUpdate?(menu)
        try invokeMenuItem(tr("delete_session_ellipsis"), in: menu)

        try await wait(for: "delete page back button") {
            view.layoutSubtreeIfNeeded()
            return self.pageBack(in: view) != nil
        }
        // Let push transition settle so the back button is active & enabled.
        try await Task.sleep(for: .milliseconds(240))
        view.layoutSubtreeIfNeeded()

        let back = try XCTUnwrap(pageBack(in: view))
        XCTAssertTrue(back.isEnabled)
        _ = window.makeFirstResponder(back)
        XCTAssertTrue(window.firstResponder === back)

        let clock = ContinuousClock()
        let popStart = clock.now
        back.performClick(nil)

        // Frame 0 / <= 1 frame: back button must immediately disable and release first responder.
        await Task.yield()
        try await Task.sleep(for: .milliseconds(20))
        view.layoutSubtreeIfNeeded()
        XCTAssertFalse(back.isEnabled, "Outgoing page back button must disable immediately on frame 0")
        XCTAssertFalse(window.firstResponder === back, "Outgoing page back button must release first responder immediately")

        // Outgoing page must fully unmount within <= 0.30s.
        while back.window != nil && clock.now - popStart < .milliseconds(300) {
            try await Task.sleep(for: .milliseconds(10))
            view.layoutSubtreeIfNeeded()
        }
        let elapsed = clock.now - popStart
        XCTAssertNil(back.window, "Outgoing page must unmount completely within 0.30s (elapsed: \(elapsed))")
        XCTAssertLessThanOrEqual(elapsed, .milliseconds(300))
    }

    // MARK: - Test 7: Swarm Split Opening With Animation Never Flickers Composer Out

    @MainActor
    func testOpeningSwarmWithAnimationKeepsComposerVisibleWithoutFlicker() async throws {
        var state = try optionsFixture()
        state.sessions[0].subagents = [
            SubagentInfo(id: "reviewer-thread", parentId: "shared", name: "审核员", task: "审核变更",
                         status: "working", updatedMs: 1, role: "reviewer"),
            SubagentInfo(id: "tester-thread", parentId: "shared", name: "测试员", task: "检查交互",
                         status: "done", updatedMs: 2)
        ]
        state.hostConnections[0].sessions = state.sessions
        let model = ClientModel(core: LayoutMotionFixtureCore(state))
        model.accept(state)

        let existing = Set(NSApp.windows.map(ObjectIdentifier.init))
        let controller = SessionIslandController(
            content: WorkspaceView(model: model, openDesktop: {}, openLocalHost: {}, openSettings: {}),
            animateTransitions: true
        )
        controller.controls.togglePin()
        controller.showWorkspace()
        let panel = try XCTUnwrap(NSApp.windows.compactMap { $0 as? SessionIslandPanel }.first {
            !existing.contains(ObjectIdentifier($0)) && $0.identifier == SessionIslandController.windowID
        })
        defer {
            panel.identifier = nil
            panel.close()
            withExtendedLifetime(controller) {}
        }

        let contentView = try XCTUnwrap(panel.contentView)
        model.requestShowActiveConversation()
        try await wait(for: "chat conversation with actions menu", timeoutMs: 1_500) {
            contentView.layoutSubtreeIfNeeded()
            return model.isViewingConversation
                && self.composer(in: contentView) != nil
                && self.popup("chat-session-actions", in: contentView) != nil
        }
        // Let conversation open transition finish cleanly before opening Swarm.
        try await Task.sleep(for: .milliseconds(250))
        contentView.layoutSubtreeIfNeeded()

        let initialComposer = try XCTUnwrap(composer(in: contentView))
        // Click Swarm button located 2 slots left of chat-session-actions ([swarm] [desktop] [more], §3.2).
        let actions = try XCTUnwrap(popup("chat-session-actions", in: contentView))
        let offset = 2 * (IconControl.hitSize + 2)
        let position = actions.convert(NSPoint(x: actions.bounds.midX - offset, y: actions.bounds.midY), to: nil)
        try clickWindowPoint(position, in: panel)

        // Sample every 16ms across the entire 468 -> 960 animated expansion:
        // composer must NEVER disappear or flicker invisible, and isViewingConversation stays true.
        for sampleIndex in 0..<24 {
            contentView.layoutSubtreeIfNeeded()
            let currentComposer = composer(in: contentView)
            XCTAssertTrue(currentComposer === initialComposer, "Composer identity must be preserved at sample \(sampleIndex)")
            XCTAssertTrue(currentComposer?.window === panel, "Composer must remain mounted in panel at sample \(sampleIndex)")
            XCTAssertGreaterThan(effectiveAlpha(of: initialComposer), 0, "Composer must stay visible (alpha > 0) at sample \(sampleIndex)")
            XCTAssertTrue(model.isViewingConversation, "model.isViewingConversation must remain true at sample \(sampleIndex)")
            try await Task.sleep(for: .milliseconds(16))
        }

        XCTAssertEqual(controller.controls.preferredContentSize.width, 960)
    }

    @MainActor
    func testMeasuredScrollableHeightClampsAtIslandMaxWithoutPreferenceChurn() async throws {
        var shortHeight: CGFloat = 0
        let (shortWindow, shortView) = mount(
            Color.clear
                .frame(width: 444, height: 220)
                .measuredForSessionIsland(.listRows)
                .onPreferenceChange(SessionIslandHeightPreference.self) { dict in
                    if let h = dict[.listRows] { shortHeight = h }
                },
            size: NSSize(width: 444, height: 400)
        )
        defer { shortWindow.close() }
        try await Task.sleep(for: .milliseconds(40))
        shortView.layoutSubtreeIfNeeded()
        XCTAssertEqual(shortHeight, 220, accuracy: 0.5, "Short list height below island cap must remain unclamped")

        var reportedHeight: CGFloat = -1
        var updatesDuringScroll = 0
        var measuringScroll = false
        let tallLazyList = ScrollView {
            LazyVStack(spacing: 6) {
                ForEach(0..<120, id: \.self) { idx in
                    Text("Inbox notice #\(idx) — \(idx.isMultiple(of: 3) ? "Multi-line summary text that alters LazyVStack estimates on scroll" : "Short")")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
            }
            .measuredForSessionIsland(.inboxRows)
        }
        .onPreferenceChange(SessionIslandHeightPreference.self) { dict in
            guard let h = dict[.inboxRows] else { return }
            if measuringScroll, abs(h - reportedHeight) >= 0.5 {
                updatesDuringScroll += 1
            }
            reportedHeight = h
        }

        let (window, view) = mount(tallLazyList, size: NSSize(width: 444, height: 520))
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        view.layoutSubtreeIfNeeded()

        XCTAssertEqual(
            reportedHeight, SessionIslandPlacement.expandedSize.height, accuracy: 0.5,
            "Tall scrollable LazyVStack must clamp reported SessionIslandHeightPreference at island max height"
        )

        let scroll = try XCTUnwrap(findSubviews(in: view) { $0 is NSScrollView }.first as? NSScrollView)
        let doc = try XCTUnwrap(scroll.documentView)
        measuringScroll = true
        for step in 0..<16 {
            let maxY = max(0, doc.bounds.height - scroll.contentView.bounds.height)
            let targetY = maxY * CGFloat(step) / 15.0
            scroll.contentView.scroll(to: NSPoint(x: 0, y: targetY))
            scroll.reflectScrolledClipView(scroll.contentView)
            try await Task.sleep(for: .milliseconds(16))
            view.layoutSubtreeIfNeeded()
        }

        XCTAssertEqual(
            updatesDuringScroll, 0,
            "Scrolling a tall LazyVStack above island cap must emit zero SessionIslandHeightPreference churn"
        )
    }

    // MARK: - Helpers & Fixtures

    private func optionsFixture() throws -> CoreSnapshot {
        let core = try KiteCore(secretStore: LayoutMotionSecrets(), observer: LayoutMotionObserver())
        var state = try core.snapshot()
        state.initialized = true
        state.revision += 1

        let host = HostRecord(id: "studio", host: "wen-h255", port: 22, username: "fixture",
                              terminalPath: nil, streamHost: nil, sunshinePort: 47989)
        let session = SessionInfo(
            id: "shared", provider: "codex", title: "[开发] 会话选项布局与转场验收",
            preview: "正在核对动态高度与动画", cwd: "/Users/wenshiqi/Documents/workspace/kite",
            archived: false, updatedMs: Int64(Date.now.timeIntervalSince1970 * 1000),
            agentId: "fixture-agent", status: "idle", recorded: true,
            subagents: [], subagentsError: false
        )
        let codex = ProviderInfo(id: "codex", managedChat: true, models: true, attachments: true,
                                 skills: true, usage: true, pause: true, terminal: true, release: true)
        let gib: UInt64 = 1_073_741_824
        let resources = HostResourcesInfo(
            available: true, problem: nil, sampledAtMs: 1, cpuPercent: 24, cpuCores: 8, cpuThreads: 16,
            loadOne: 1.5, loadFive: 1.2, loadFifteen: 1.0, memoryTotalBytes: 32 * gib,
            memoryAvailableBytes: 16 * gib, swapTotalBytes: 4 * gib, swapUsedBytes: 0,
            memoryPressureSome: 0, memoryPressureFull: 0, agentMemoryUsedBytes: 4 * gib,
            agentReclaimableBytes: gib, agentMemoryLimitBytes: 16 * gib, agentMigrationReservedBytes: 0,
            agentStartupReservedBytes: gib, agentKernelLimitBytes: 16 * gib, agentCpuPercent: 12,
            agentProcessCount: 2, agentOomKills: 0, budgetSupported: true, limitEnforced: true, memoryPressure: .normal,
            reason: .none, canStartAgents: true, processes: [], powerProfile: nil, cpuFreqMhz: 3200,
            cpuTempC: 48, gpu: nil, storageTempC: 36, wifiTempC: nil, packagePowerWatts: 18,
            sensors: [], history: []
        )

        state.hosts = [host]
        state.hostConnections = [
            HostConnectionInfo(hostId: host.id, connection: .connected, terminalBackend: .herdrCore,
                               resources: resources, sessions: [session], selectedSession: session.id,
                               providers: [codex], sessionSort: .recentActivity)
        ]
        state.selectedHost = host.id
        state.selectedSession = session.id
        state.selectedAgent = "fixture-agent"
        state.connection = .connected
        state.conversationContext = "studio/shared"
        state.conversationAvailable = true
        state.conversationRevision = 1
        state.sessions = [session]
        state.providers = [codex]
        state.agents = [
            AgentInfo(id: "fixture-agent", name: nil, agent: "codex", title: nil, status: "idle",
                      paneId: "fixture-pane", cwd: session.cwd, canPause: true,
                      launchPending: false, managedReady: true)
        ]
        state.composer.ready = true
        state.composer.loading = false
        state.composer.model = "gpt-5.4"
        state.composer.effort = "high"
        state.composer.models = [
            ChatModelInfo(model: "gpt-5.4", name: "gpt-5.4", description: "",
                          efforts: ["low", "medium", "high", "xhigh"], defaultEffort: "high", modalities: ["text"]),
            ChatModelInfo(model: "gpt-5.4-mini", name: "gpt-5.4-mini", description: "",
                          efforts: ["low", "medium", "high"], defaultEffort: "medium", modalities: ["text"])
        ]
        state.composer.settings = [
            SessionSettingInfo(id: "service_tier", name: "Mode", currentValue: "default", options: [
                SettingChoiceInfo(value: "default", name: "Default"),
                SettingChoiceInfo(value: "fast", name: "Fast")
            ]),
            SessionSettingInfo(id: "approval_policy", name: "Approval", currentValue: "never", options: [
                SettingChoiceInfo(value: "never", name: "Never"),
                SettingChoiceInfo(value: "on-request", name: "On request")
            ]),
            SessionSettingInfo(id: "sandbox_mode", name: "File access", currentValue: "danger-full-access", options: [
                SettingChoiceInfo(value: "workspace-write", name: "Workspace"),
                SettingChoiceInfo(value: "danger-full-access", name: "Full access")
            ])
        ]
        state.composer.usage = AccountUsageInfo(
            status: .ready, unavailable: .none, loading: false, stale: false, plan: "pro",
            buckets: [
                UsageBucketInfo(
                    id: "codex", name: "Codex",
                    primary: UsageWindowInfo(remainingPercent: 82, durationMins: 300, resetsAt: nil),
                    secondary: UsageWindowInfo(remainingPercent: 64, durationMins: 10_080, resetsAt: nil),
                    credits: nil, limitReached: false, spendControlReached: false
                )
            ],
            ordinaryUsageAllowed: true, resetCredits: nil, updatedMs: nil
        )
        return state
    }

    @MainActor
    private func mount<Content: View>(_ content: Content, size: NSSize) -> (NSWindow, NSView) {
        let view = NSHostingView(rootView: content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .preferredColorScheme(.dark))
        let window = NSWindow(
            contentRect: NSRect(x: 200, y: 200, width: size.width, height: size.height),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = view
        window.orderBack(nil)
        return (window, view)
    }

    @MainActor
    private func click(_ pointInView: NSPoint, in view: NSView, window: NSWindow) throws {
        let windowPoint = view.convert(pointInView, to: nil)
        try clickWindowPoint(windowPoint, in: window)
    }

    @MainActor
    private func clickWindowPoint(_ windowPoint: NSPoint, in window: NSWindow) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type, location: windowPoint, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 0
            ))
            window.sendEvent(event)
        }
    }

    @MainActor
    private func findSubviews(in root: NSView, matching predicate: (NSView) -> Bool) -> [NSView] {
        var result: [NSView] = []
        if predicate(root) { result.append(root) }
        for subview in root.subviews {
            result.append(contentsOf: findSubviews(in: subview, matching: predicate))
        }
        return result
    }

    @MainActor
    private func effectiveAlpha(of view: NSView) -> CGFloat {
        var alpha: CGFloat = 1
        var cursor: NSView? = view
        while let current = cursor {
            alpha *= current.alphaValue
            if let layer = current.layer {
                alpha *= CGFloat(layer.opacity)
            }
            if current.isHidden { return 0 }
            cursor = current.superview
        }
        return alpha
    }

    @MainActor
    private func popup(_ identifier: String, in view: NSView) -> NSPopUpButton? {
        if let popup = view as? NSPopUpButton, popup.accessibilityIdentifier() == identifier { return popup }
        return view.subviews.lazy.compactMap { self.popup(identifier, in: $0) }.first
    }

    @MainActor
    private func composer(in view: NSView) -> ComposerTextView? {
        if let editor = view as? ComposerTextView { return editor }
        return view.subviews.lazy.compactMap { self.composer(in: $0) }.first
    }

    @MainActor
    private func pageBack(in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.accessibilityIdentifier() == "workspace-page-back" {
            return button.isEnabled ? button : nil
        }
        return view.subviews.lazy.compactMap { self.pageBack(in: $0) }.first
    }

    @MainActor
    private func invokeMenuItem(_ title: String, in menu: NSMenu) throws {
        let item = try XCTUnwrap(menu.item(withTitle: title))
        let action = try XCTUnwrap(item.action)
        XCTAssertTrue(item.isEnabled)
        XCTAssertTrue(NSApp.sendAction(action, to: item.target, from: item))
    }

    @MainActor
    private func wait(
        for expected: String,
        timeoutMs: Int = 1_500,
        until ready: () -> Bool
    ) async throws {
        let attempts = max(1, timeoutMs / 25)
        for _ in 0..<attempts {
            if ready() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTFail("Timed out waiting for \(expected)")
    }

    @MainActor
    private func attachSnapshot(_ view: NSView, name: String) throws {
        view.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        let folder = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("build/presentation")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("\(name).png"), options: .atomic)
        let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class LayoutMotionFixtureCore: KiteCore, @unchecked Sendable {
    private let lock = NSLock()
    private var state: CoreSnapshot

    init(_ state: CoreSnapshot) {
        self.state = state
        super.init(noHandle: .init())
    }

    required init(unsafeFromHandle handle: UInt64) { fatalError("LayoutMotionFixtureCore has no Rust handle") }
    override func snapshot() throws -> CoreSnapshot { lock.withLock { state } }
    override func notifications() -> [AgentNoticeInfo] { [] }
    override func setViewing(hostId: String, sessionId: String, visible: Bool) async throws {}
    override func conversationSince(context: String, revision: UInt64) -> ConversationDeltaInfo {
        ConversationDeltaInfo(context: context, revision: max(1, revision), reset: false, edits: [])
    }
    override func subscribeSwarm(hostId: String, sessionId: String, expanded: Bool) throws -> SwarmFeed? {
        nil
    }

    override func antigravitySwarm(hostId: String, sessionId: String, etag: String?, before: UInt32?) async throws -> SwarmSnapshotInfo {
        SwarmSnapshotInfo(status: .empty, etag: "", swarmId: "", title: "", conversationId: sessionId,
                          currentMember: "", headSeq: 0, finished: false, updatedMs: 0,
                          goal: nil, headline: "", phase: nil,
                          counts: SwarmCountsInfo(active: 0, waiting: 0, killed: 0, doneTasks: 0, totalTasks: 0),
                          channels: [], members: [], threads: [], alerts: [], messages: [],
                          messagesOffset: 0, totalMessages: 0, unreadAfterSeq: 0, edges: [])
    }
}

private final class LayoutMotionSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Layout motion fixtures must not create identities")
    }
}

private final class LayoutMotionObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}
