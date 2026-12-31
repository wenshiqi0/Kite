import AppKit
import Foundation
import QuartzCore
import SwiftUI
import XCTest
@testable import Kite

/// Automated acceptance suite for `docs/spec/client-interaction.md` §5.7 (S1–S6):
/// strict single-grapheme active streaming reveal (`delta ∈ {0, 1}`), adaptive 24ms..P tempo curve,
/// dropped-frame resistance, Unicode extended grapheme cluster safety, lifecycle flush exceptions,
/// zero horizontal/vertical bubble overflow, and 6k-char incremental Markdown caching.
final class ChatStreamingRevealTests: XCTestCase {
    // MARK: - S1: Strict {0, 1} Delta Across 60 / 90 / 120 Hz, Bursts & Real Committed-Draw Gating

    @MainActor
    func testS1StrictSingleGraphemeDeltaAcross60_90_120HzAndBursts() async throws {
        // Verify exact §5.7 adaptive tempo curve T(B, P).
        for periodMs in [1_000.0 / 60.0, 1_000.0 / 90.0, 1_000.0 / 120.0] {
            XCTAssertEqual(ChatStreamingRevealPacer.intervalMs(backlog: 1, framePeriodMs: periodMs), 24.0, accuracy: 0.001)
            XCTAssertEqual(ChatStreamingRevealPacer.intervalMs(backlog: 8, framePeriodMs: periodMs), 24.0, accuracy: 0.001)
            let mid = ChatStreamingRevealPacer.intervalMs(backlog: 36, framePeriodMs: periodMs) // u = 0.5, w = 0.5
            XCTAssertEqual(mid, (24.0 + periodMs) / 2.0, accuracy: 0.001)
            XCTAssertEqual(ChatStreamingRevealPacer.intervalMs(backlog: 64, framePeriodMs: periodMs), periodMs, accuracy: 0.001)
            XCTAssertEqual(ChatStreamingRevealPacer.intervalMs(backlog: 500, framePeriodMs: periodMs), periodMs, accuracy: 0.001)
        }

        // Verify strict delta ∈ {0, 1} on every painted frame for 240, 500, and 1,000 grapheme bursts at 60/90/120 Hz.
        for hz in [60.0, 90.0, 120.0] {
            let periodMs = 1_000.0 / hz
            for burst in [240, 500, 1_000] {
                var pacer = ChatStreamingRevealPacer()
                var drawFrame: UInt64 = 1
                var previous = 0
                var frames = 0
                while pacer.revealedGraphemes < burst && frames < burst * 4 {
                    let delta = pacer.stepFrame(
                        safeTargetGraphemes: burst,
                        elapsedMs: periodMs,
                        framePeriodMs: periodMs,
                        drawFrame: drawFrame
                    )
                    XCTAssertTrue(delta == 0 || delta == 1, "Active reveal delta must be 0 or 1 (got \(delta) at \(hz)Hz burst=\(burst))")
                    XCTAssertEqual(pacer.revealedGraphemes - previous, delta)

                    // Calling a second time on the SAME drawFrame (no intervening committed draw) must yield 0!
                    if delta == 1 {
                        let duplicate = pacer.stepFrame(
                            safeTargetGraphemes: burst,
                            elapsedMs: periodMs,
                            framePeriodMs: periodMs,
                            drawFrame: drawFrame
                        )
                        XCTAssertEqual(duplicate, 0, "Consecutive visible advances require an intervening committed draw")
                    }
                    previous = pacer.revealedGraphemes
                    drawFrame += 1
                    frames += 1
                }
                XCTAssertEqual(pacer.revealedGraphemes, burst)
            }
        }

        // Verify REAL AppKit NSView.draw(_:) committed-draw gating on a mounted MessageRow + StreamingDrawCommitProbe
        // (no manual draw ack!):
        // 1. Multiple timer/display ticks BEFORE an actual AppKit paint MUST reveal 0 extra graphemes.
        // 2. Stale/mismatched (scope, messageID, cursor) acknowledgements MUST be ignored.
        // 3. One real `window.displayIfNeeded()` paint pass on the mounted MessageRow unlocks strictly 1 grapheme!
        let client = ClientModel()
        let ctrl = ChatStreamingRevealController()
        let scope = ChatTranscriptScope(host: "h1", conversation: "s1-real-draw-gate")
        let wrongScope = ChatTranscriptScope(host: "h1", conversation: "other-scope")
        let u = makeItem(id: "u1", role: .user, text: "Go")
        ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
        let burstItem = makeItem(id: "a1", role: .assistant, text: String(repeating: "a", count: 100) + ".")
        ctrl.ingest(scope: scope, entries: [.message(u), .message(burstItem)], streamingMessageID: "a1", reducedMotion: false)
        XCTAssertEqual(ctrl.revealedGraphemes, 0)

        let hosting = NSHostingController(
            rootView: MessageRow(model: client, message: burstItem, streaming: true, revealController: ctrl)
                .frame(width: 420, alignment: .leading)
        )
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 180),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting.view
        window.orderBack(nil)
        defer {
            ctrl.detach()
            window.close()
        }

        // First tick advances strictly 0 -> 1 (B >= 64 -> T = 16.67ms -> credit = 1.0).
        XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        XCTAssertEqual(ctrl.revealedGraphemes, 1)

        // Multiple ticks WITHOUT a real AppKit draw pass MUST reveal 0 extra graphemes.
        for _ in 0..<5 {
            XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 0,
                           "Multiple ticks without a committed paint must never expose >1 grapheme")
        }

        // Stale or mismatched (scope, messageID, cursor) acknowledgements MUST be ignored!
        ctrl.noteCommittedDraw(scope: wrongScope, messageID: "a1", cursor: 1)
        ctrl.noteCommittedDraw(scope: scope, messageID: "wrong-msg", cursor: 1)
        ctrl.noteCommittedDraw(scope: scope, messageID: "a1", cursor: 0)
        ctrl.noteCommittedDraw(scope: scope, messageID: "a1", cursor: 2)
        XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 0,
                       "Mismatched scope/messageID/cursor draw acks must not unlock pacing")
        XCTAssertEqual(ctrl.revealedGraphemes, 1)

        // Trigger a REAL AppKit layout & paint pass on the mounted MessageRow so StreamingDrawCommitProbe's
        // `DrawCommitProbeView.draw(_:)` fires and asynchronously acknowledges `(scope, "a1", 1)`.
        hosting.view.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        let probeView = try XCTUnwrap(nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view))
        XCTAssertEqual(probeView.drawnScope, scope)
        XCTAssertEqual(probeView.drawnMessageID, "a1")
        XCTAssertEqual(probeView.drawnCursor, 1)
        let drawFrameBeforePaint = ctrl.committedDrawFrame
        probeView.needsDisplay = true
        probeView.layer?.setNeedsDisplay()
        window.displayIfNeeded()
        CATransaction.flush()
        // Drain ONLY the queued DispatchQueue.main.async draw acknowledgement (without sleeping across a
        // full RunLoop frame that would let AppKit paint cursor == 2 as well).
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
        XCTAssertGreaterThan(
            ctrl.committedDrawFrame, drawFrameBeforePaint,
            "Real DrawCommitProbeView.draw(_:) must increment committedDrawFrame for matching (scope, messageID, cursor)"
        )
        if ctrl.revealedGraphemes == 1 {
            XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        }
        XCTAssertEqual(ctrl.revealedGraphemes, 2,
                       "One real NSView.draw(_:) paint pass must unlock strictly +1 grapheme (1 -> 2)")

        // Immediately blocked again synchronously until the next real paint pass commits cursor == 2!
        XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 0)
        XCTAssertEqual(ctrl.revealedGraphemes, 2)
    }

    // MARK: - S2: Sustained 150 g/s + Dropped Frames + Shared Multi-Block Message Budget

    @MainActor
    func testS2Sustained150GraphemesPerSecDroppedFramesAndSharedMultiBlockBudget() {
        var pacer = ChatStreamingRevealPacer()
        let periodMs = 1_000.0 / 60.0
        var safeTarget = 0
        var drawFrame: UInt64 = 1
        var accumulatedArrival: Double = 0

        for step in 0..<180 {
            // Simulate occasional severe dropped frames (50 ms, 100 ms, 250 ms hitches).
            let elapsedMs: Double
            switch step {
            case 25: elapsedMs = 50.0
            case 70: elapsedMs = 100.0
            case 120: elapsedMs = 250.0
            default: elapsedMs = periodMs
            }
            accumulatedArrival += (150.0 * elapsedMs) / 1_000.0
            let arrived = Int(accumulatedArrival)
            accumulatedArrival -= Double(arrived)
            safeTarget += arrived

            let before = pacer.revealedGraphemes
            let delta = pacer.stepFrame(
                safeTargetGraphemes: safeTarget,
                elapsedMs: elapsedMs,
                framePeriodMs: periodMs,
                drawFrame: drawFrame
            )
            XCTAssertTrue(delta == 0 || delta == 1, "Dropped frame \(elapsedMs)ms must NEVER trigger multi-grapheme burst (got \(delta))")
            XCTAssertEqual(pacer.revealedGraphemes - before, delta)
            drawFrame += 1
        }
        XCTAssertGreaterThan(pacer.revealedGraphemes, 100)

        // Multiple .text blocks inside ONE assistant message share ONE single-grapheme budget.
        let controller = ChatStreamingRevealController()
        let scope = ChatTranscriptScope(host: "h1", conversation: "multi-block")
        controller.ingest(scope: scope, entries: [.message(makeItem(id: "u1", role: .user, text: "Hi"))],
                          streamingMessageID: nil, reducedMotion: false)

        let multiItem = ItemInfo(
            id: "a1", role: .assistant,
            blocks: [.text(text: "ABC"), .text(text: "DEF.\n")],
            intermediate: false, origin: nil
        )
        controller.ingest(scope: scope, entries: [.message(makeItem(id: "u1", role: .user, text: "Hi")), .message(multiItem)],
                          streamingMessageID: "a1", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0)

        var previousText = ""
        for frame in 1...40 {
            let delta = controller.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: UInt64(frame))
            XCTAssertTrue(delta == 0 || delta == 1)
            let shown = controller.displayedMessage(for: multiItem, streaming: true)
            let combined = shown.blocks.compactMap { if case .text(let s) = $0 { return s } else { return nil } }.joined()
            XCTAssertEqual(combined.count - previousText.count, delta, "Combined multi-block reveal must advance by strictly delta")
            previousText = combined
            if combined == "ABCDEF.\n" { break }
        }
        XCTAssertEqual(previousText, "ABCDEF.\n")
    }

    // MARK: - S3: Unicode Extended Grapheme Cluster Integrity Across Split Arrivals

    @MainActor
    func testS3UnicodeGraphemeSafetyForCombiningZWJFlagsSkinTonesAndSurrogates() {
        let controller = ChatStreamingRevealController()
        let scope = ChatTranscriptScope(host: "h1", conversation: "unicode")
        let userEntry = ChatEntry.message(makeItem(id: "u1", role: .user, text: "Test unicode"))
        controller.ingest(scope: scope, entries: [userEntry], streamingMessageID: nil, reducedMotion: false)

        // Drip-feed split combining mark (e + U+0301), split ZWJ family (👨‍👩‍👧 + ZWJ + 👦),
        // split regional-indicator flag (🇨 + 🇳), split skin tone (👍 + U+1F3FD),
        // variation selector (❤ + U+FE0F), and surrogate-pair emoji (😀).
        let splitPieces: [String] = [
            "e", "\u{0301}", " ",
            "👨", "\u{200D}", "👩", "\u{200D}", "👧", "\u{200D}", "👦", " ",
            "\u{1F1E8}", "\u{1F1F3}", " ",
            "👍", "\u{1F3FD}", " ",
            "\u{2764}", "\u{FE0F}", " ",
            "😀", "."
        ]

        var fullText = ""
        var drawFrame: UInt64 = 1
        var revealedHistory: [String] = []

        for piece in splitPieces {
            fullText += piece
            let item = makeItem(id: "a-uni", role: .assistant, text: fullText)
            controller.ingest(scope: scope, entries: [userEntry, .message(item)], streamingMessageID: "a-uni", reducedMotion: false)

            for _ in 0..<4 {
                let delta = controller.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: drawFrame)
                drawFrame += 1
                XCTAssertTrue(delta == 0 || delta == 1)
                let shown = controller.displayedMessage(for: item, streaming: true).chatText
                revealedHistory.append(shown)

                // Must NEVER expose bare "e" before combining acute, dangling ZWJ, half flag, or bare 👍 before skin tone!
                XCTAssertFalse(shown == "e", "Must not expose uncombined 'e' before U+0301 arrives")
                XCTAssertFalse(shown.unicodeScalars.last == "\u{200D}", "Must never expose dangling ZWJ")
                let trailingRIs = shown.unicodeScalars.reversed().prefix { (0x1F1E6...0x1F1FF).contains($0.value) }.count
                XCTAssertEqual(trailingRIs % 2, 0, "Must never expose half regional-indicator flag: \(shown)")
            }
        }

        // Complete the stream and verify exact full text & cluster count.
        let finalItem = makeItem(id: "a-uni", role: .assistant, text: fullText)
        controller.ingest(scope: scope, entries: [userEntry, .message(finalItem)], streamingMessageID: nil, reducedMotion: false)
        XCTAssertEqual(controller.displayedMessage(for: finalItem, streaming: false).chatText, fullText)
        XCTAssertTrue(fullText.contains("e\u{0301}"))
        XCTAssertTrue(fullText.contains("👨‍👩‍👧‍👦"))
        XCTAssertTrue(fullText.contains("🇨🇳"))
        XCTAssertTrue(fullText.contains("👍🏽"))
        XCTAssertTrue(fullText.contains("😀"))
        XCTAssertEqual("😀".utf16.count, 2)
        XCTAssertEqual(ChatGraphemeBuffer("😀").totalGraphemes, 1)
        XCTAssertFalse(revealedHistory.isEmpty)

        // Opening an already-streaming snapshot ending in `AB👨` then appending `\u{200D}` must NOT
        // expose a dangling ZWJ and must NOT rewind already-committed `AB👨`!
        let snapCtrl = ChatStreamingRevealController()
        let snapScope = ChatTranscriptScope(host: "h1", conversation: "unicode-open-snap")
        let snapItem1 = makeItem(id: "s1", role: .assistant, text: "AB👨")
        snapCtrl.ingest(scope: snapScope, entries: [.message(snapItem1)], streamingMessageID: "s1", reducedMotion: false)
        XCTAssertEqual(snapCtrl.displayedMessage(for: snapItem1, streaming: true).chatText, "AB👨")
        let snapItem2 = makeItem(id: "s1", role: .assistant, text: "AB👨\u{200D}")
        snapCtrl.ingest(scope: snapScope, entries: [.message(snapItem2)], streamingMessageID: "s1", reducedMotion: false)
        let shownAfterZWJ = snapCtrl.displayedMessage(for: snapItem2, streaming: true).chatText
        XCTAssertEqual(shownAfterZWJ, "AB👨", "Appending ZWJ to an already-committed snapshot must neither expose dangling ZWJ nor rewind 'B'")
        let snapItem3 = makeItem(id: "s1", role: .assistant, text: "AB👨\u{200D}👩")
        snapCtrl.ingest(scope: snapScope, entries: [.message(snapItem3)], streamingMessageID: "s1", reducedMotion: false)
        XCTAssertEqual(snapCtrl.displayedMessage(for: snapItem3, streaming: true).chatText, "AB👨‍👩")

        // Opening an already-streaming snapshot ending in a lone regional indicator (`AB🇨`) displays `AB`
        // (2 visible graphemes) and MUST credit only 2 (NOT 3!), so appending `🇳` + 100 letters reveals
        // strictly `🇨🇳` on frame 1 (blocked until committed draw) and `a` on frame 2 without bursting 2 graphemes!
        let riCtrl = ChatStreamingRevealController()
        let riScope = ChatTranscriptScope(host: "h1", conversation: "unicode-open-ri")
        let riSnap1 = makeItem(id: "r1", role: .assistant, text: "AB\u{1F1E8}")
        riCtrl.ingest(scope: riScope, entries: [.message(riSnap1)], streamingMessageID: "r1", reducedMotion: false)
        XCTAssertEqual(riCtrl.revealedGraphemes, 2, "Opening AB🇨 must credit only the 2 actually displayed graphemes")
        XCTAssertEqual(riCtrl.displayedMessage(for: riSnap1, streaming: true).chatText, "AB",
                       "Open streaming snapshot must hold back lone trailing regional indicator")
        let riSnap2 = makeItem(id: "r1", role: .assistant, text: "AB\u{1F1E8}\u{1F1F3}" + String(repeating: "a", count: 100) + ".")
        riCtrl.ingest(scope: riScope, entries: [.message(riSnap2)], streamingMessageID: "r1", reducedMotion: false)
        XCTAssertEqual(riCtrl.displayedMessage(for: riSnap2, streaming: true).chatText, "AB",
                       "Appending 🇳 + 100 letters must not expose flag + extra letter before pacing")
        XCTAssertEqual(riCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        XCTAssertEqual(riCtrl.displayedMessage(for: riSnap2, streaming: true).chatText, "AB🇨🇳",
                       "Frame 1 must expose strictly the completed flag (+1 grapheme)")
        XCTAssertEqual(riCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 0,
                       "Must remain blocked until committed draw after revealing flag")
        riCtrl.noteCommittedDraw(scope: riScope, messageID: "r1", cursor: riCtrl.revealedGraphemes)
        XCTAssertEqual(riCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        XCTAssertEqual(riCtrl.displayedMessage(for: riSnap2, streaming: true).chatText, "AB🇨🇳a",
                       "Frame 2 after committed draw exposes strictly 1 next letter")

        // Non-append rewrite ending in 3 RIs (`🇨🇳🇨`) must keep `🇨🇳`, hold back the 3rd odd RI, and credit
        // only the displayed count (`Rewritten 🇨🇳` = 11 graphemes, not 12)!
        let riRewrite = makeItem(id: "r1", role: .assistant, text: "Rewritten \u{1F1E8}\u{1F1F3}\u{1F1E8}")
        riCtrl.ingest(scope: riScope, entries: [.message(riRewrite)], streamingMessageID: "r1", reducedMotion: false)
        XCTAssertEqual(riCtrl.displayedMessage(for: riRewrite, streaming: true).chatText, "Rewritten 🇨🇳",
                       "Streaming rewrite must hold back odd trailing regional indicator")
        XCTAssertEqual(riCtrl.revealedGraphemes, 11, "Rewrite credit must match actually displayed sanitized count")
        // Modal inspection (`beginInspection` / `endInspection`) on `AB🇨` must ALSO credit only the
        // displayed sanitized count (`2`), so dismissing inspection and appending `🇳` + 100 letters paces
        // strictly `🇨🇳` (+1) then `a` (+1) without bursting!
        let inspectRiCtrl = ChatStreamingRevealController()
        let inspectRiScope = ChatTranscriptScope(host: "h1", conversation: "unicode-inspect-ri")
        inspectRiCtrl.ingest(scope: inspectRiScope, entries: [.message(makeItem(id: "u0", role: .user, text: "Go"))],
                             streamingMessageID: nil, reducedMotion: false)
        let inspectSnap1 = makeItem(id: "ir1", role: .assistant, text: "AB\u{1F1E8}")
        inspectRiCtrl.ingest(scope: inspectRiScope, entries: [.message(inspectSnap1)], streamingMessageID: "ir1", reducedMotion: false)
        inspectRiCtrl.beginInspection(messageID: "ir1")
        XCTAssertEqual(inspectRiCtrl.revealedGraphemes, 2, "beginInspection on AB🇨 must credit only 2 displayed graphemes")
        XCTAssertEqual(inspectRiCtrl.displayedMessage(for: inspectSnap1, streaming: true).chatText, "AB")
        // Also verify an append arriving WHILE inspection is active ending in lone RI credits sanitized count (4 for `ABCD`).
        let inspectSnapWhile = makeItem(id: "ir1", role: .assistant, text: "ABCD\u{1F1E8}")
        inspectRiCtrl.ingest(scope: inspectRiScope, entries: [.message(inspectSnapWhile)], streamingMessageID: "ir1", reducedMotion: false)
        XCTAssertEqual(inspectRiCtrl.revealedGraphemes, 4, "Streaming update during inspection ending in lone RI must credit 4, not 5")
        inspectRiCtrl.endInspection(messageID: "ir1")
        let inspectSnapAfter = makeItem(id: "ir1", role: .assistant, text: "ABCD\u{1F1E8}\u{1F1F3}" + String(repeating: "x", count: 80) + ".")
        inspectRiCtrl.ingest(scope: inspectRiScope, entries: [.message(inspectSnapAfter)], streamingMessageID: "ir1", reducedMotion: false)
        XCTAssertEqual(inspectRiCtrl.displayedMessage(for: inspectSnapAfter, streaming: true).chatText, "ABCD")
        XCTAssertEqual(inspectRiCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        XCTAssertEqual(inspectRiCtrl.displayedMessage(for: inspectSnapAfter, streaming: true).chatText, "ABCD🇨🇳")
        XCTAssertEqual(inspectRiCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 0)
        inspectRiCtrl.noteCommittedDraw(scope: inspectRiScope, messageID: "ir1", cursor: inspectRiCtrl.revealedGraphemes)
        XCTAssertEqual(inspectRiCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67), 1)
        XCTAssertEqual(inspectRiCtrl.displayedMessage(for: inspectSnapAfter, streaming: true).chatText, "ABCD🇨🇳x")

        // Trailing whitespace-only block (`["AB🇨", "\n"]`) during modal inspection must still hold back
        // the lone RI and credit strictly `2` (not `4`)!
        let wsRiCtrl = ChatStreamingRevealController()
        let wsRiScope = ChatTranscriptScope(host: "h1", conversation: "unicode-inspect-ws-ri")
        let wsRiItem = ItemInfo(
            id: "ws-ri",
            role: .assistant,
            blocks: [.text(text: "AB\u{1F1E8}"), .text(text: "\n")],
            intermediate: false,
            origin: nil
        )
        wsRiCtrl.ingest(scope: wsRiScope, entries: [.message(wsRiItem)], streamingMessageID: "ws-ri", reducedMotion: false)
        XCTAssertEqual(wsRiCtrl.revealedGraphemes, 2, "Open snapshot [\"AB🇨\", \"\\n\"] must credit 2, not 4")
        wsRiCtrl.beginInspection(messageID: "ws-ri")
        XCTAssertEqual(wsRiCtrl.revealedGraphemes, 2, "Modal inspection on [\"AB🇨\", \"\\n\"] must credit 2, not 4")
        let wsRiVisibleTexts = wsRiCtrl.displayedMessage(for: wsRiItem, streaming: true).blocks.compactMap { block -> String? in
            if case .text(let s) = block, ChatStreamingRevealController.hasVisibleText(s) { return s }
            return nil
        }
        XCTAssertEqual(wsRiVisibleTexts, ["AB"], "Modal inspection on [\"AB🇨\", \"\\n\"] must not expose lone RI")

        // B-2: Hold back EVERY trailing grapheme cluster except hard line breaks (`\n`, `\r\n`) during
        // active streaming — segmented delivery with intervening painted frames for keycap `1` + `\u{FE0F}\u{20E3}!`
        // and CJK punctuation variation selector `。` + `\u{FE00}!` must NEVER split across frames!
        do {
            let keycapCtrl = ChatStreamingRevealController()
            let kcScope = ChatTranscriptScope(host: "h1", conversation: "b2-keycap")
            let u0 = ChatEntry.message(makeItem(id: "u0", role: .user, text: "Go"))
            keycapCtrl.ingest(scope: kcScope, entries: [u0], streamingMessageID: nil, reducedMotion: false)

            let k1 = makeItem(id: "kc1", role: .assistant, text: "1")
            keycapCtrl.ingest(scope: kcScope, entries: [u0, .message(k1)], streamingMessageID: "kc1", reducedMotion: false)
            // 2 intervening painted frames before `\u{FE0F}\u{20E3}!` arrives must hold back bare "1"!
            XCTAssertEqual(keycapCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: 1), 0)
            XCTAssertEqual(keycapCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: 2), 0)
            XCTAssertEqual(keycapCtrl.displayedMessage(for: k1, streaming: true).chatText, "",
                           "Trailing '1' must wait 1 lookahead cluster so keycap 1️⃣ never splits")

            let k2 = makeItem(id: "kc1", role: .assistant, text: "1\u{FE0F}\u{20E3}!")
            keycapCtrl.ingest(scope: kcScope, entries: [u0, .message(k2)], streamingMessageID: "kc1", reducedMotion: false)
            // Resuming from idle initializes dt = framePeriodMs (16.67ms < 24ms steady T), so frame 3 accumulates credit (0)
            // and frame 4 crosses credit >= 1.0 to reveal complete keycap 1️⃣ atomically as 1 grapheme!
            XCTAssertEqual(keycapCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 3), 0)
            XCTAssertEqual(keycapCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 4), 1)
            XCTAssertEqual(keycapCtrl.displayedMessage(for: k2, streaming: true).chatText, "1\u{FE0F}\u{20E3}",
                           "Complete keycap cluster 1️⃣ must reveal atomically as 1 grapheme")
        }

        do {
            let vsCtrl = ChatStreamingRevealController()
            let vsScope = ChatTranscriptScope(host: "h1", conversation: "b2-cjk-vs")
            let u0 = ChatEntry.message(makeItem(id: "u0", role: .user, text: "Go"))
            vsCtrl.ingest(scope: vsScope, entries: [u0], streamingMessageID: nil, reducedMotion: false)

            let v1 = makeItem(id: "vs1", role: .assistant, text: "。")
            vsCtrl.ingest(scope: vsScope, entries: [u0, .message(v1)], streamingMessageID: "vs1", reducedMotion: false)
            XCTAssertEqual(vsCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: 1), 0)
            XCTAssertEqual(vsCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: 2), 0)
            XCTAssertEqual(vsCtrl.displayedMessage(for: v1, streaming: true).chatText, "",
                           "Trailing CJK '。' must wait 1 lookahead cluster so variation selector U+FE00 never splits")

            let v2 = makeItem(id: "vs1", role: .assistant, text: "。\u{FE00}!")
            XCTAssertEqual(("。" + "\u{FE00}").count, 1)
            vsCtrl.ingest(scope: vsScope, entries: [u0, .message(v2)], streamingMessageID: "vs1", reducedMotion: false)
            XCTAssertEqual(vsCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 3), 0)
            XCTAssertEqual(vsCtrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 4), 1)
            XCTAssertEqual(vsCtrl.displayedMessage(for: v2, streaming: true).chatText, "。\u{FE00}",
                           "Complete variation-selector cluster 。\\uFE00 must reveal atomically as 1 grapheme")
        }

        // Verify hard line breaks `\n` and `\r\n` are the ONLY non-extensible trailing clusters.
        XCTAssertFalse(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("\n"[...]))
        XCTAssertFalse(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("\r\n"[...]))
        XCTAssertTrue(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("1"[...]))
        XCTAssertTrue(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("。"[...]))
        XCTAssertTrue(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("."[...]))
        XCTAssertTrue(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster(" "[...]))
        XCTAssertTrue(ChatGraphemeBuffer.isPotentiallyExtensibleTrailingCluster("\r"[...]))
    }

    // MARK: - S4: Lifecycle & Immediate Flush Exceptions

    @MainActor
    func testS4LifecycleExistingHistoryCompletionInspectionRewriteSwitchOffscreenAndReducedMotion() throws {
        let controller = ChatStreamingRevealController()
        let scopeA = ChatTranscriptScope(host: "h1", conversation: "s4-a")
        let scopeB = ChatTranscriptScope(host: "h1", conversation: "s4-b")

        // 1. Opening an already-streaming conversation shows current snapshot immediately (NO replay),
        //    and only paces newly appended text!
        let existing = makeItem(id: "a-open", role: .assistant, text: "Already streamed text.")
        controller.ingest(scope: scopeA, entries: [.message(existing)], streamingMessageID: "a-open", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, existing.chatText.count, "Opening already-streaming thread must not replay")
        XCTAssertEqual(controller.displayedMessage(for: existing, streaming: true).chatText, "Already streamed text.")

        let appended = makeItem(id: "a-open", role: .assistant, text: "Already streamed text. More!")
        controller.ingest(scope: scopeA, entries: [.message(appended)], streamingMessageID: "a-open", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, existing.chatText.count, "Newly appended tail starts pacing from prior cursor")
        // Starting from idle initializes dt = framePeriodMs (16.67ms < 24ms steady T), so frame 1 accumulates credit (0)
        // and frame 2 crosses credit >= 1.0 to reveal strictly 1 grapheme (§5.7).
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 1), 0)
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 2), 1)
        XCTAssertEqual(controller.revealedGraphemes, existing.chatText.count + 1)

        // 2. Newly arriving active assistant message in an open scope starts at 0 (no 1-frame chunk flash!).
        let fresh = makeItem(id: "a-new", role: .assistant, text: "Brand new streaming reply.")
        XCTAssertEqual(controller.displayedMessage(for: fresh, streaming: true).chatText, "")
        controller.ingest(scope: scopeA, entries: [.message(appended), .message(fresh)], streamingMessageID: "a-new", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0)

        // 2b. Empty initial `.text("")` block receiving its first non-empty chunk MUST pace from 0 (no rewrite flush!).
        let emptyStart = makeItem(id: "a-empty", role: .assistant, text: "")
        controller.ingest(scope: scopeA, entries: [.message(emptyStart)], streamingMessageID: "a-empty", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0)
        let firstChunk = makeItem(id: "a-empty", role: .assistant, text: "First real chunk of streaming text.")
        // Even BEFORE `.onChange` calls `ingest`, pre-ingest same-ID append must NOT flash the full chunk!
        XCTAssertEqual(controller.displayedMessage(for: firstChunk, streaming: true).chatText, "")
        controller.ingest(scope: scopeA, entries: [.message(firstChunk)], streamingMessageID: "a-empty", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0, "First chunk after empty .text(\"\") must not flush as rewrite")
        XCTAssertEqual(controller.displayedMessage(for: firstChunk, streaming: true).chatText, "")

        // 2c. Pre-ingest same-ID append after catching up to prior prefix must NOT flash the new suffix!
        let shortStart = makeItem(id: "a-catchup", role: .assistant, text: "Hi.\n")
        controller.ingest(scope: scopeA, entries: [.message(shortStart)], streamingMessageID: "a-catchup", reducedMotion: false)
        for f in 1...10 {
            _ = controller.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: UInt64(100 + f))
        }
        XCTAssertEqual(controller.revealedGraphemes, 4)
        let preIngestAppend = makeItem(id: "a-catchup", role: .assistant, text: "Hi.\nUn-ingested long suffix that must not flash!")
        XCTAssertEqual(
            controller.displayedMessage(for: preIngestAppend, streaming: true).chatText, "Hi.\n",
            "Pre-ingest same-ID append must stay clamped at prior revealed cursor until paced"
        )

        // 3. Inspection / text selection flushes 100% immediately and pauses while active, then resumes on dismissal!
        controller.ingest(scope: scopeA, entries: [.message(appended), .message(fresh)], streamingMessageID: "a-new", reducedMotion: false)
        controller.beginInspection(messageID: "a-new")
        XCTAssertEqual(controller.revealedGraphemes, fresh.chatText.count)
        let freshWhileOpen = makeItem(id: "a-new", role: .assistant, text: "Brand new streaming reply. WhileOpen.")
        controller.ingest(scope: scopeA, entries: [.message(appended), .message(freshWhileOpen)], streamingMessageID: "a-new", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, freshWhileOpen.chatText.count)
        controller.endInspection(messageID: "a-new")
        let freshAfterDismiss = makeItem(id: "a-new", role: .assistant, text: "Brand new streaming reply. WhileOpen. AfterDismiss!")
        controller.ingest(scope: scopeA, entries: [.message(appended), .message(freshAfterDismiss)], streamingMessageID: "a-new", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, freshWhileOpen.chatText.count,
                       "After inspection ends, subsequent appends must resume single-grapheme pacing")
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 200), 0)
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 201), 1)
        XCTAssertEqual(controller.revealedGraphemes, freshWhileOpen.chatText.count + 1)

        // 4. Non-append rewrite / shrink resets atomically.
        let rw1 = makeItem(id: "a-rw", role: .assistant, text: "Draft version one.")
        controller.ingest(scope: scopeA, entries: [.message(rw1)], streamingMessageID: "a-rw", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0)
        _ = controller.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: 2)
        let rw2 = makeItem(id: "a-rw", role: .assistant, text: "Revised!")
        controller.ingest(scope: scopeA, entries: [.message(rw2)], streamingMessageID: "a-rw", reducedMotion: false)
        XCTAssertEqual(controller.displayedMessage(for: rw2, streaming: true).chatText, "Revised!")

        // 4b. Earlier-block insertion (`["AB", "CD"] -> ["ABxxxx", "CD"]` with budget 4) MUST be classified as
        //     a non-append rewrite and flush atomically rather than retracting previously displayed `"CD"`!
        let multiCtrl = ChatStreamingRevealController()
        let multiScope = ChatTranscriptScope(host: "h1", conversation: "earlier-block-rewrite")
        let mb1 = ItemInfo(id: "mb1", role: .assistant, blocks: [.text(text: "AB"), .text(text: "CD")], intermediate: false, origin: nil)
        multiCtrl.ingest(scope: multiScope, entries: [.message(mb1)], streamingMessageID: "mb1", reducedMotion: false)
        XCTAssertEqual(multiCtrl.revealedGraphemes, 4)
        let mb2 = ItemInfo(id: "mb1", role: .assistant, blocks: [.text(text: "ABxxxx"), .text(text: "CD")], intermediate: false, origin: nil)
        // Even pre-ingest, earlier-block edit must NEVER retract `"CD"`!
        let preIngestBlocks = multiCtrl.displayedMessage(for: mb2, streaming: true).blocks.compactMap {
            if case .text(let s) = $0 { return s } else { return nil }
        }
        XCTAssertEqual(preIngestBlocks, ["ABxxxx", "CD"])
        multiCtrl.ingest(scope: multiScope, entries: [.message(mb2)], streamingMessageID: "mb1", reducedMotion: false)
        let postIngestBlocks = multiCtrl.displayedMessage(for: mb2, streaming: true).blocks.compactMap {
            if case .text(let s) = $0 { return s } else { return nil }
        }
        XCTAssertEqual(postIngestBlocks, ["ABxxxx", "CD"])
        XCTAssertEqual(multiCtrl.revealedGraphemes, 8)

        // 4c. One-shot `flushCurrentSnapshot` (used by inline attachment & expanded table viewers) flushes
        //     without leaving `isInspectionActive == true` so subsequent appends continue single-grapheme pacing!
        let flushCtrl = ChatStreamingRevealController()
        let flushScope = ChatTranscriptScope(host: "h1", conversation: "oneshot-flush")
        flushCtrl.ingest(scope: flushScope, entries: [.message(makeItem(id: "u1", role: .user, text: "Hi"))],
                         streamingMessageID: nil, reducedMotion: false)
        let f1 = makeItem(id: "af1", role: .assistant, text: "Initial reply.")
        flushCtrl.ingest(scope: flushScope, entries: [.message(f1)], streamingMessageID: "af1", reducedMotion: false)
        XCTAssertEqual(flushCtrl.revealedGraphemes, 0)
        flushCtrl.flushCurrentSnapshot(messageID: "af1")
        XCTAssertEqual(flushCtrl.revealedGraphemes, f1.chatText.count)
        XCTAssertFalse(flushCtrl.isInspectionActive, "One-shot flush must not leak modal inspection pause")
        let f2 = makeItem(id: "af1", role: .assistant, text: "Initial reply. Next!")
        flushCtrl.ingest(scope: flushScope, entries: [.message(f2)], streamingMessageID: "af1", reducedMotion: false)
        XCTAssertEqual(flushCtrl.revealedGraphemes, f1.chatText.count,
                       "Subsequent appends after one-shot flush must pace 1-by-1 instead of instantly flushing")

        // 4d. Multi-block code-copy resolves EACH run's own authoritative code block (not block 0 for all blocks!).
        let twoCodeMessage = ItemInfo(
            id: "two-code",
            role: .assistant,
            blocks: [
                .text(text: "```swift\nlet firstBlock = 1\n```"),
                .text(text: "```swift\nlet secondBlock = 2\n```")
            ],
            intermediate: false,
            origin: nil
        )
        let proseByRun = MessageRow.authoritativeProseByRunID(for: twoCodeMessage)
        XCTAssertEqual(proseByRun.count, 2)
        let run0Auth = proseByRun[0] ?? ""
        let run1Auth = proseByRun[1] ?? ""
        let partialBlock0 = ChatMarkdownDocument(source: "```swift\nlet fi", streaming: true).blocks.first
        let partialBlock1 = ChatMarkdownDocument(source: "```swift\nlet se", streaming: true).blocks.first
        XCTAssertEqual(
            partialBlock0.flatMap { ChatMarkdown.authoritativeCodeLiteral(for: $0, in: run0Auth) },
            "let firstBlock = 1"
        )
        XCTAssertEqual(
            partialBlock1.flatMap { ChatMarkdown.authoritativeCodeLiteral(for: $0, in: run1Auth) },
            "let secondBlock = 2"
        )

        // 4e. Earlier completed Markdown run before an active trailing run renders with `streaming: false`,
        //     closing its EOF code fence cleanly without showing literal backticks!
        let multiRunStreaming = ItemInfo(
            id: "multi-run",
            role: .assistant,
            blocks: [
                .text(text: "```swift\nlet done = 1\n```"),
                .text(text: "Still streaming...")
            ],
            intermediate: false,
            origin: nil
        )
        let multiRuns = chatItemRuns(multiRunStreaming.blocks)
        let multiAuth = MessageRow.authoritativeProseByRunID(for: multiRunStreaming)
        let lastRunID = multiRuns.last?.id
        XCTAssertFalse(
            MessageRow.isRunActivelyStreaming(
                runID: 0,
                presentedMarkdown: "```swift\nlet done = 1\n```",
                messageStreaming: true,
                authoritativeProseByRunID: multiAuth,
                lastAuthoritativeVisibleRunID: lastRunID
            ),
            "Completed earlier run must render with streaming: false so its EOF closing fence closes cleanly"
        )
        XCTAssertTrue(
            MessageRow.isRunActivelyStreaming(
                runID: 1,
                presentedMarkdown: "Still",
                messageStreaming: true,
                authoritativeProseByRunID: multiAuth,
                lastAuthoritativeVisibleRunID: lastRunID
            ),
            "Active trailing run must stay streaming: true"
        )
        let closedEarlierDoc = ChatMarkdownDocument(source: "```swift\nlet done = 1\n```", streaming: false)
        let closedEarlierCode = closedEarlierDoc.blocks.first.map { String($0.text.characters) } ?? ""
        XCTAssertFalse(closedEarlierCode.contains("```"), "Completed earlier run's closing fence must not show literal backticks")

        // 4e-ii. Trailing whitespace-only text block after a fenced code block: both ChatStreamingRevealController
        //        and MessageRow.isRunActivelyStreaming must agree that block 0 is STILL the trailing active run!
        let wsTrailingMsg = ItemInfo(
            id: "ws-trailing",
            role: .assistant,
            blocks: [
                .text(text: "```swift\nlet a = 1\n```"),
                .text(text: "   \n")
            ],
            intermediate: false,
            origin: nil
        )
        let wsRuns = chatItemRuns(wsTrailingMsg.blocks)
        let wsAuth = MessageRow.authoritativeProseByRunID(for: wsTrailingMsg)
        let wsLastVisibleID = wsRuns.last { run in
            if case .prose(let md, let files) = run.content {
                return !files.isEmpty || ChatStreamingRevealController.hasVisibleText(md)
            }
            return true
        }?.id
        XCTAssertEqual(wsLastVisibleID, 0)
        XCTAssertTrue(
            MessageRow.isRunActivelyStreaming(
                runID: 0,
                presentedMarkdown: "```swift\nlet a = 1\n```",
                messageStreaming: true,
                authoritativeProseByRunID: wsAuth,
                lastAuthoritativeVisibleRunID: wsLastVisibleID
            )
        )
        let wsCtrl = ChatStreamingRevealController()
        let wsScope = ChatTranscriptScope(host: "h1", conversation: "ws-trailing-fence")
        wsCtrl.ingest(scope: wsScope, entries: [.message(makeItem(id: "u0", role: .user, text: "Go"))],
                      streamingMessageID: nil, reducedMotion: false)
        wsCtrl.ingest(scope: wsScope, entries: [.message(wsTrailingMsg)], streamingMessageID: "ws-trailing", reducedMotion: false)
        // Hold-back on block 0's unterminated ``` must remain active despite whitespace-only block 1!
        let wsSafeBlock0 = ChatGraphemeBuffer("```swift\nlet a = 1\n```").safeRevealableCount(streaming: true)
        XCTAssertEqual(wsCtrl.safeRevealableGraphemes, wsSafeBlock0,
                       "Trailing whitespace-only block must not leak budget past preceding held-back fence")

        // 4f. Dynamic AuthoritativeCopyBox resolves updated authoritative text even when nested
        //     EquatableView MarkdownBlock's displayed prefix block is unchanged!
        let box = ChatMarkdown.AuthoritativeCopyBox()
        let unchangedDisplayedBlock = try XCTUnwrap(
            ChatMarkdownDocument(source: "```swift\nlet x = 1", streaming: true).blocks.first
        )
        box.source = "```swift\nlet x = 1\nlet y = 2\n```"
        XCTAssertEqual(box.resolveCodeLiteral(for: unchangedDisplayedBlock), "let x = 1\nlet y = 2")
        box.source = "```swift\nlet x = 1\nlet y = 2\nlet z = 3\n```"
        XCTAssertEqual(box.resolveCodeLiteral(for: unchangedDisplayedBlock), "let x = 1\nlet y = 2\nlet z = 3")

        // 5. Reduced Motion ON flushes immediately; OFF paces only subsequent appends.
        let rm1 = makeItem(id: "a-rm", role: .assistant, text: "Hello world.")
        controller.ingest(scope: scopeA, entries: [.message(rm1)], streamingMessageID: "a-rm", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, 0)
        controller.setReducedMotion(true)
        XCTAssertEqual(controller.revealedGraphemes, rm1.chatText.count)
        controller.setReducedMotion(false)
        let rm2 = makeItem(id: "a-rm", role: .assistant, text: "Hello world. Next!")
        controller.ingest(scope: scopeA, entries: [.message(rm2)], streamingMessageID: "a-rm", reducedMotion: false)
        XCTAssertEqual(controller.revealedGraphemes, rm1.chatText.count)
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 10), 0)
        XCTAssertEqual(controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 11), 1)

        // 6. Offscreen streaming accumulates silently with zero pending pacing frames.
        controller.setStreamingRowVisible(false)
        XCTAssertFalse(controller.hasPendingReveal)
        XCTAssertEqual(controller.revealedGraphemes, rm2.chatText.count)
        controller.setStreamingRowVisible(true)

        // 7. Completion (streamingMessageID == nil) flushes & clears active cursor; scope switch cancels old cursor.
        controller.ingest(scope: scopeA, entries: [.message(rm2)], streamingMessageID: nil, reducedMotion: false)
        XCTAssertNil(controller.activeMessageID)
        XCTAssertEqual(controller.displayedMessage(for: rm2, streaming: false).chatText, rm2.chatText)

        controller.ingest(scope: scopeB, entries: [], streamingMessageID: nil, reducedMotion: false)
        XCTAssertNil(controller.activeMessageID)
        XCTAssertEqual(controller.revealedGraphemes, 0)
    }

    // MARK: - S5: Zero Horizontal & Vertical Bubble Overflow on Painted Frames Inside Mounted Viewport

    @MainActor
    func testS5ZeroHorizontalOrVerticalBubbleOverflowOnEveryStreamingFrame() async throws {
        let model = ClientModel()
        let fullMarkdown = """
        链接：https://example.com/unbreakable/abcdefghijklmnopqrstuvwxyz0123456789/end 👨‍👩‍👧‍👦🇨🇳👍🏽

        ```swift
        let superLongUnwrappedCodeIdentifier = "https://example.com/aaaaaaaaaaaaaaaaaaaaaaaaaa"
        ```

        | 指标 | 说明 | 状态 |
        | --- | --- | --- |
        | 防溢出 | `ZeroOverflow` | ✅ |
        """

        let viewportWidth: CGFloat = 444 // Narrow 468pt island minus 24pt panel chrome; rail takes 44pt trailing + 16pt leading = 384pt lane!
        let laneWidth = ChatTranscriptHorizontalLayout.metrics(
            viewportWidth: viewportWidth,
            leadingInset: 16,
            trailingInset: 44,
            maxContentWidth: 820
        ).contentWidth
        XCTAssertEqual(laneWidth, 384)

        let revealController = ChatStreamingRevealController()
        // Drive each frame synchronously through production `stepFrame(drawFrame: nil)` while gating
        // strictly on real `DrawCommitProbeView.draw(_:)` commits (avoids macOS 15 RunLoop fallback-timer
        // races during `RunLoop.main.run` observation waits so EVERY frame 1..N is deterministically checked).
        revealController.autoDriveTimerEnabled = false
        let scope = ChatTranscriptScope(host: "h1", conversation: "s5-overflow")
        let fullItem = ItemInfo(id: "m1", role: .assistant, blocks: [.text(text: fullMarkdown)], intermediate: false, origin: nil)
        // Seed scope first so `m1` arrives as a newly streaming message starting at cursor 0.
        let seedUser = makeItem(id: "u0", role: .user, text: "Start")
        revealController.ingest(scope: scope, entries: [.message(seedUser)], streamingMessageID: nil, reducedMotion: false)
        revealController.ingest(scope: scope, entries: [.message(seedUser), .message(fullItem)], streamingMessageID: "m1", reducedMotion: false)
        XCTAssertEqual(revealController.revealedGraphemes, 0)

        let rowModel = OverflowStreamingRowModel(item: fullItem, streaming: true)
        let hosting = NSHostingController(
            rootView: OverflowViewportFixture(client: model, rowModel: rowModel, revealController: revealController)
        )
        hosting.sizingOptions = []
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: viewportWidth, height: 520),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = hosting.view
        window.orderBack(nil)
        defer {
            revealController.detach()
            window.close()
        }

        // Initial layout so the viewport table & streaming MessageRow (with DrawCommitProbeView) are mounted.
        for _ in 0..<50 {
            hosting.view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            if nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view) != nil {
                break
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.002))
        }
        window.displayIfNeeded()

        var sawCompactEarlyBubble = false

        func assertBubbleContainment(at label: String, expectCompactBubble: Bool = false) throws {
            let scroll = try XCTUnwrap(nativeView(NSScrollView.self, in: hosting.view))
            let table = try XCTUnwrap(scroll.documentView as? NSTableView)
            XCTAssertGreaterThanOrEqual(table.numberOfRows, 2)
            let cell = try XCTUnwrap(table.view(atColumn: 0, row: 0, makeIfNecessary: true))
            let hosted = try XCTUnwrap(cell.subviews.first)
            let cellBounds = cell.bounds
            let hostedFrame = hosted.frame

            // Measure the ACTUAL rounded bubble rect via `MessageRow.bubbleContainerIdentifier`,
            // NOT just the wider 384pt hosting lane/cell!
            let bubbleProbe = try XCTUnwrap(
                nativeView(NSView.self, in: hosted) { $0.identifier == MessageRow.bubbleContainerIdentifier },
                "Expected rounded bubble bounds probe at \(label)"
            )
            let bubbleRect = bubbleProbe.convert(bubbleProbe.bounds, to: cell)
            XCTAssertGreaterThan(bubbleRect.width, 0, "Bubble width must be positive at \(label)")
            XCTAssertGreaterThan(bubbleRect.height, 0, "Bubble height must be positive at \(label)")
            if expectCompactBubble && bubbleRect.width < laneWidth - 80 {
                sawCompactEarlyBubble = true
            }

            // 1. Rounded bubble bounds strictly inside the lane, right rail gutter, and cell.
            XCTAssertLessThanOrEqual(
                bubbleRect.width, laneWidth + 0.5,
                "Rounded bubble overflowed horizontal lane at \(label): bubble=\(bubbleRect) lane=\(laneWidth)"
            )
            XCTAssertGreaterThanOrEqual(
                bubbleRect.minX, hostedFrame.minX - 0.5,
                "Rounded bubble escaped left lane edge at \(label): bubble=\(bubbleRect) lane=\(hostedFrame)"
            )
            XCTAssertLessThanOrEqual(
                bubbleRect.maxX, hostedFrame.maxX + 0.5,
                "Rounded bubble escaped right lane edge at \(label): bubble=\(bubbleRect) lane=\(hostedFrame)"
            )
            XCTAssertLessThanOrEqual(
                bubbleRect.maxX, cellBounds.width - 44 + 0.5,
                "Rounded bubble intruded into right rail gutter at \(label): bubble=\(bubbleRect) cell=\(cellBounds)"
            )
            XCTAssertGreaterThanOrEqual(
                bubbleRect.minY, hostedFrame.minY - 0.5,
                "Rounded bubble escaped top of row at \(label): bubble=\(bubbleRect) hosted=\(hostedFrame)"
            )
            XCTAssertLessThanOrEqual(
                bubbleRect.maxY, cellBounds.height + 0.5,
                "Rounded bubble overflowed cell vertically at \(label): bubble=\(bubbleRect) cell=\(cellBounds)"
            )
            XCTAssertLessThanOrEqual(
                hosted.fittingSize.width, laneWidth + 1.0,
                "Mounted bubble fitting width overflowed at \(label): fit=\(hosted.fittingSize)"
            )
            XCTAssertLessThanOrEqual(
                hosted.fittingSize.height, hostedFrame.height + 1.5,
                "Mounted bubble fitting height clipped vertically at \(label): fit=\(hosted.fittingSize) frame=\(hostedFrame)"
            )

            // 2. Inspect EVERY actual drawn leaf subview / horizontal scroll container inside the row
            //    against the ACTUAL rounded `bubbleRect` (excluding outer row probe & bubble probe itself).
            let drawnRects = Self.collectClippedBubbleDescendantRects(
                in: hosted,
                relativeTo: cell,
                excluding: bubbleProbe
            )
            for rect in drawnRects where rect.width > 0 && rect.height > 0 {
                XCTAssertGreaterThanOrEqual(
                    rect.minX, bubbleRect.minX - 1.0,
                    "Drawn subview escaped left rounded bubble edge at \(label): rect=\(rect) bubble=\(bubbleRect)"
                )
                XCTAssertLessThanOrEqual(
                    rect.maxX, bubbleRect.maxX + 1.0,
                    "Drawn subview overflowed right rounded bubble edge at \(label): rect=\(rect) bubble=\(bubbleRect)"
                )
                XCTAssertGreaterThanOrEqual(
                    rect.minY, bubbleRect.minY - 1.0,
                    "Drawn subview escaped top rounded bubble edge at \(label): rect=\(rect) bubble=\(bubbleRect)"
                )
                XCTAssertLessThanOrEqual(
                    rect.maxY, bubbleRect.maxY + 1.0,
                    "Drawn subview overflowed bottom rounded bubble edge at \(label): rect=\(rect) bubble=\(bubbleRect)"
                )
            }
        }

        // Drive EVERY SINGLE revealed frame through the REAL ChatStreamingRevealController using REAL
        // `DrawCommitProbeView.draw(_:)` acknowledgements (ZERO synthesized drawFrame IDs, ZERO skipped frames!).
        var paintedFramesChecked = 0
        var lastPaintedCursor = 0
        var iterations = 0
        let maxIterations = fullMarkdown.count * 3 + 40

        while revealController.hasPendingReveal && iterations < maxIterations {
            iterations += 1
            if revealController.revealedGraphemes == lastPaintedCursor {
                // Step strictly through production committed-draw gating (drawFrame: nil)!
                let delta = revealController.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67)
                XCTAssertTrue(delta == 0 || delta == 1, "Reveal delta during S5 must be 0 or 1")
                if delta == 0 {
                    continue
                }
            }
            let current = revealController.revealedGraphemes
            XCTAssertGreaterThan(current, lastPaintedCursor)

            // Before AppKit paints this revealed frame, another stepFrame MUST return 0!
            XCTAssertEqual(
                revealController.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67), 0,
                "Must not advance again before DrawCommitProbeView.draw(_:) paints cursor=\(current)"
            )

            // Allow SwiftUI's nested NSHostingController to commit the @Observable update for `current`
            // (on macOS 15 Sequoia, Observation invalidation commits on the RunLoop turn; because
            // `committedDrawFrame` is locked until DrawCommitProbeView.draw(_:) paints `current`,
            // spinning the RunLoop cannot advance past `current` before `current` is drawn).
            let drawFrameBefore = revealController.committedDrawFrame
            for _ in 0..<60 {
                CATransaction.flush()
                hosting.view.layoutSubtreeIfNeeded()
                window.layoutIfNeeded()
                if let liveProbe = nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view),
                   liveProbe.drawnCursor >= current {
                    break
                }
                RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
                await Task.yield()
            }
            // Run one convergence layout pass after SwiftUI commits the bubble update so `scrollView.needsLayout`
            // flushes any row-height growth synchronously before painting and measuring `bubbleRect`.
            hosting.view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()

            let probe = try XCTUnwrap(nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view))
            let observedCursor = probe.drawnCursor
            XCTAssertEqual(probe.drawnScope, scope)
            XCTAssertEqual(probe.drawnMessageID, "m1")
            XCTAssertEqual(observedCursor, current)
            if revealController.committedDrawFrame == drawFrameBefore {
                probe.needsDisplay = true
                probe.layer?.setNeedsDisplay()
                window.displayIfNeeded()
                CATransaction.flush()
            }

            // Verify zero horizontal/vertical bubble overflow against actual rounded bubble bounds!
            try assertBubbleContainment(at: "cursor=\(observedCursor)", expectCompactBubble: observedCursor <= 3)
            paintedFramesChecked += 1
            lastPaintedCursor = observedCursor

            // Drain ONLY the queued DispatchQueue.main.async draw acknowledgement from DrawCommitProbeView.draw(_:).
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
            if revealController.revealedGraphemes == current {
                XCTAssertGreaterThan(
                    revealController.committedDrawFrame, drawFrameBefore,
                    "Real DrawCommitProbeView.draw(_:) must unlock next frame after painting cursor=\(current)"
                )
            }
        }

        XCTAssertFalse(revealController.hasPendingReveal, "S5 must drain the full streaming backlog via real draw commits")
        XCTAssertTrue(sawCompactEarlyBubble, "S5 must measure the tight rounded bubble bounds (smaller than the 384pt lane on early characters)")
        // Finalize streaming and wait for SwiftUI to commit `streaming == false` before checking finalized bounds.
        revealController.ingest(scope: scope, entries: [.message(seedUser), .message(fullItem)],
                                streamingMessageID: nil, reducedMotion: false)
        rowModel.streaming = false
        for _ in 0..<60 {
            CATransaction.flush()
            hosting.view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            if nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view) == nil {
                break
            }
            RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.001))
            await Task.yield()
        }
        hosting.view.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        window.displayIfNeeded()
        try assertBubbleContainment(at: "finalized")

        // Every single non-syntax-skip revealed grapheme frame was genuinely painted and checked (zero skips!).
        // (`fullMarkdown` has 9-char opening fence ` ```swift\n ` + 4-char closing fence ` ```\n ` skipped invisibly.)
        XCTAssertGreaterThanOrEqual(
            paintedFramesChecked, ChatGraphemeBuffer(fullMarkdown).totalGraphemes - 24,
            "S5 must paint and assert bubble containment on EVERY revealed frame (checked \(paintedFramesChecked))"
        )
    }

    @MainActor
    private static func collectClippedBubbleDescendantRects(
        in root: NSView,
        relativeTo coordinateView: NSView,
        excluding bubbleProbe: NSView
    ) -> [NSRect] {
        var rects: [NSRect] = []
        func walk(_ view: NSView) {
            if view.isHidden || view.alphaValue <= 0.001 { return }
            if view === bubbleProbe || view is StreamingDrawCommitProbe.DrawCommitProbeView {
                return
            }
            // Inner horizontal scroll containers (code blocks & tables) intentionally clip wider document content
            // inside their own NSClipView; assert the scroll container itself fits inside the rounded bubble.
            if view is NSScrollView {
                rects.append(view.convert(view.bounds, to: coordinateView))
                return
            }
            if view !== root && view.subviews.isEmpty {
                rects.append(view.convert(view.bounds, to: coordinateView))
                return
            }
            for child in view.subviews {
                walk(child)
            }
        }
        walk(root)
        return rects
    }

    // MARK: - S6: 6,000+ Char Streaming Markdown Zero Frozen-Prefix Reparse & Authoritative Boundary

    @MainActor
    func testS6Long6kStreamingRevealReusesFrozenMarkdownPrefixAndPreservesAuthoritativeText() {
        ChatMarkdownDocument.setParseMetricsEnabled(true)
        ChatMarkdownDocument.resetCachesForTesting()
        defer {
            ChatMarkdownDocument.setParseMetricsEnabled(false)
            ChatMarkdownDocument.resetCachesForTesting()
        }

        let sections = (1...12).map { i in
            """
            ## 第 \(i) 节：增量单字素流式渲染校验

            **结论：**第 \(i) 节验证长对话单字素推进时，已封口前缀块保持冻结复用且不触发全文重解析。

            ```swift
            func section\(i)(_ value: Int) -> Int { value + \(i) }
            ```

            | 项 | 值 |
            | --- | --- |
            | 节号 | `\(i)` |
            """
        }
        let fullText = sections.joined(separator: "\n\n")
        let expandedText = Array(repeating: fullText, count: 4).joined(separator: "\n\n")
        XCTAssertGreaterThanOrEqual(expandedText.count, 6_000)

        let controller = ChatStreamingRevealController()
        let scope = ChatTranscriptScope(host: "h1", conversation: "s6-6k")
        let userEntry = ChatEntry.message(makeItem(id: "u1", role: .user, text: "Run 6k test"))
        controller.ingest(scope: scope, entries: [userEntry], streamingMessageID: nil, reducedMotion: false)

        // Stream across the full 6,000+ chars, parsing incremental Markdown on EVERY step and proving
        // 0 frozen-prefix reparses once each top-level block seals!
        let chunkSize = 40
        var offset = expandedText.startIndex
        var drawFrame: UInt64 = 1
        var authoritativeItem = makeItem(id: "a-6k", role: .assistant, text: "")
        var seenFrozenBlockSources: Set<String> = []
        var totalFrozenPrefixReparses = 0

        while offset < expandedText.endIndex {
            let next = expandedText.index(offset, offsetBy: chunkSize, limitedBy: expandedText.endIndex) ?? expandedText.endIndex
            let authoritativePrefix = String(expandedText[..<next])
            authoritativeItem = makeItem(id: "a-6k", role: .assistant, text: authoritativePrefix)
            controller.ingest(scope: scope, entries: [userEntry, .message(authoritativeItem)],
                              streamingMessageID: "a-6k", reducedMotion: false)

            // Step through the chunk strictly 1 grapheme per frame and evaluate incremental Markdown on every step!
            for _ in 0..<chunkSize {
                let delta = controller.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: drawFrame)
                drawFrame += 1
                XCTAssertTrue(delta == 0 || delta == 1)
                guard delta == 1 else { continue }

                let displayed = controller.displayedMessage(for: authoritativeItem, streaming: true).chatText
                let raw = normalizeChatMarkdown(displayed)
                let effective = effectiveChatMarkdownSource(displayed, streaming: true, normalized: raw)
                let split = ChatMarkdownBlockSplitter.split(effective, streaming: true)
                let newlyFrozen = split.stableBlocks.filter { !seenFrozenBlockSources.contains($0.source) }.count
                let parsedBefore = ChatMarkdownDocument.parseMetrics.blocksParsed

                _ = ChatMarkdownDocument.cached(
                    effectiveSource: effective,
                    rawDisplaySource: raw,
                    allowsAttachmentLinks: false,
                    streaming: true
                )

                let parsedDelta = ChatMarkdownDocument.parseMetrics.blocksParsed - parsedBefore
                let expectedTailParses = split.openTail.isEmpty ? 0 : 1
                let maxAllowedParses = newlyFrozen + expectedTailParses
                if parsedDelta > maxAllowedParses {
                    totalFrozenPrefixReparses += (parsedDelta - maxAllowedParses)
                }
                for block in split.stableBlocks {
                    seenFrozenBlockSources.insert(block.source)
                }
            }
            // Authoritative item text is NEVER mutated by the presentation cursor!
            XCTAssertEqual(authoritativeItem.chatText, authoritativePrefix)
            offset = next
        }

        // Complete streaming: immediate 100% convergence with full authoritative text.
        controller.ingest(scope: scope, entries: [userEntry, .message(authoritativeItem)],
                          streamingMessageID: nil, reducedMotion: false)
        XCTAssertEqual(controller.displayedMessage(for: authoritativeItem, streaming: false).chatText, expandedText)

        let metrics = ChatMarkdownDocument.parseMetrics
        XCTAssertEqual(metrics.fullDocumentParses, 0, "6k streaming Markdown must never fall back to full document parse")
        XCTAssertEqual(totalFrozenPrefixReparses, 0, "Every frozen prefix block must hit cache with 0 reparses on every step")
        XCTAssertGreaterThan(seenFrozenBlockSources.count, 40)
    }

    // MARK: - M5: Liveness Over Pacing (M-C1, M-C2, M-C4, 100ms Idle Release, 500ms Watchdog)

    @MainActor
    func testM5RevealLivenessLeadingWhitespaceOneCharIDSwapCollapseAndWatchdog() async throws {
        // 1. M-C1: Leading whitespace ("\nHello", "  Ok") auto-skips leading whitespace and mounts a
        //    non-zero DrawCommitProbeView (>= 1x1 pt) so AppKit draw(_:) never deadlocks!
        for sample in ["\nHello", "  Ok"] {
            let client = ClientModel()
            let ctrl = ChatStreamingRevealController()
            ctrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "mc1-\(sample.count)")
            let u = makeItem(id: "u1", role: .user, text: "Go")
            ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let msg = makeItem(id: "a1", role: .assistant, text: sample)
            ctrl.ingest(scope: scope, entries: [.message(u), .message(msg)], streamingMessageID: "a1", reducedMotion: false)

            let hosting = NSHostingController(
                rootView: MessageRow(model: client, message: msg, streaming: true, revealController: ctrl)
                    .frame(width: 380, alignment: .leading)
            )
            hosting.sizingOptions = []
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 380, height: 140),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = hosting.view
            window.orderBack(nil)
            defer {
                ctrl.detach()
                window.close()
            }

            hosting.view.layoutSubtreeIfNeeded()
            window.layoutIfNeeded()
            let probe = try XCTUnwrap(nativeView(StreamingDrawCommitProbe.DrawCommitProbeView.self, in: hosting.view))
            XCTAssertGreaterThanOrEqual(probe.bounds.width, 1.0, "DrawCommitProbeView must have width >= 1pt (M-C1)")
            XCTAssertGreaterThanOrEqual(probe.bounds.height, 1.0, "DrawCommitProbeView must have height >= 1pt (M-C1)")

            // At 60Hz (16.67ms < 24ms), frame 1 accumulates credit without rendering a whitespace-only bubble;
            // frame 2 commits leading whitespace + first visible character ('H' or 'O') atomically!
            XCTAssertEqual(ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 1), 0)
            XCTAssertEqual(ctrl.displayedMessage(for: msg, streaming: true).chatText, "",
                           "Leading-whitespace sample '\(sample)' must NOT flash whitespace-only text before first visible char")
            let delta = ctrl.stepFrame(elapsedMs: 16.67, framePeriodMs: 16.67, drawFrame: 1)
            XCTAssertEqual(delta, 1)
            let firstShown = ctrl.displayedMessage(for: msg, streaming: true).chatText
            XCTAssertTrue(ChatStreamingRevealController.hasVisibleText(firstShown),
                          "Leading-whitespace sample '\(sample)' must show visible text on first revealed frame (got '\(firstShown)')")

            // Complete full streaming reveal through 100ms idle release for the final character.
            for f in 2...20 {
                _ = ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 24.0, drawFrame: UInt64(f))
            }
            XCTAssertEqual(ctrl.displayedMessage(for: msg, streaming: true).chatText, sample)
        }

        // 2. 100 ms idle release: single-grapheme replies ("好", "✅") become visible while still streaming,
        //    while truly incomplete trailing clusters (lone RI "🇨", trailing ZWJ, trailing "\r") stay held back!
        for singleChar in ["好", "✅"] {
            let ctrl = ChatStreamingRevealController()
            ctrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "idle-\(singleChar)")
            let u = makeItem(id: "u1", role: .user, text: "Ping")
            ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let reply = makeItem(id: "a1", role: .assistant, text: singleChar)
            ctrl.ingest(scope: scope, entries: [.message(u), .message(reply)], streamingMessageID: "a1", reducedMotion: false)

            // After 100 ms idle with no new bytes arriving, single-grapheme reply releases while streaming.
            var revealed = ""
            for f in 1...8 {
                _ = ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: UInt64(f))
                revealed = ctrl.displayedMessage(for: reply, streaming: true).chatText
                if revealed == singleChar { break }
            }
            XCTAssertEqual(revealed, singleChar, "1-grapheme reply '\(singleChar)' must become visible while streaming after 100ms idle")
        }

        do {
            let incompleteCtrl = ChatStreamingRevealController()
            incompleteCtrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "idle-incomplete")
            let u = makeItem(id: "u1", role: .user, text: "Go")
            incompleteCtrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let loneRI = makeItem(id: "a1", role: .assistant, text: "A\u{1F1E8}")
            incompleteCtrl.ingest(scope: scope, entries: [.message(u), .message(loneRI)], streamingMessageID: "a1", reducedMotion: false)
            for f in 1...10 {
                _ = incompleteCtrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: UInt64(f))
            }
            XCTAssertEqual(incompleteCtrl.displayedMessage(for: loneRI, streaming: true).chatText, "A",
                           "Odd regional indicator must remain held back even past 100ms idle")
        }

        // 3. M-C4: Live -> persisted ID swap sharing a displayed prefix carries revealed cursor monotonically (no replay!).
        do {
            let ctrl = ChatStreamingRevealController()
            ctrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "mc4-id-swap")
            let u = makeItem(id: "u1", role: .user, text: "Go")
            ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let liveItem = makeItem(id: "live-1", role: .assistant, text: "Hello world from Kite!")
            ctrl.ingest(scope: scope, entries: [.message(u), .message(liveItem)], streamingMessageID: "live-1", reducedMotion: false)
            for f in 1...6 {
                _ = ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 16.67, drawFrame: UInt64(f))
            }
            let revealedBeforeSwap = ctrl.revealedGraphemes
            XCTAssertGreaterThanOrEqual(revealedBeforeSwap, 5)

            // Persisted ID replaces live ID with matching prefix + more text.
            let persistedItem = makeItem(id: "disk-99", role: .assistant, text: "Hello world from Kite! More text.")
            // Even pre-ingest, displayedMessage must NOT flash blank!
            let preIngestShown = ctrl.displayedMessage(for: persistedItem, streaming: true).chatText
            XCTAssertEqual(preIngestShown.count, revealedBeforeSwap)

            ctrl.ingest(scope: scope, entries: [.message(u), .message(persistedItem)], streamingMessageID: "disk-99", reducedMotion: false)
            XCTAssertGreaterThanOrEqual(ctrl.revealedGraphemes, revealedBeforeSwap,
                                        "Live->persisted ID swap must never rewind or replay from 0 (M-C4)")
            XCTAssertEqual(ctrl.activeMessageID, "disk-99")
        }

        // 4. M-C2: Session Island collapse/expand (detach -> attach) & Inbox overlay opacity toggle
        //    (setContainerVisible false -> true) reveal accumulated text immediately and resume pacing for new input!
        do {
            let ctrl = ChatStreamingRevealController()
            ctrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "mc2-visibility")
            let u = makeItem(id: "u1", role: .user, text: "Go")
            ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let msg1 = makeItem(id: "a1", role: .assistant, text: "First part.")
            ctrl.ingest(scope: scope, entries: [.message(u), .message(msg1)], streamingMessageID: "a1", reducedMotion: false)
            _ = ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 24.0, drawFrame: 1)
            XCTAssertEqual(ctrl.revealedGraphemes, 1)

            // Hide behind Inbox overlay or collapse Session Island.
            ctrl.setContainerVisible(false)
            ctrl.detach()
            let msg2 = makeItem(id: "a1", role: .assistant, text: "First part. Accumulated offscreen.")
            ctrl.ingest(scope: scope, entries: [.message(u), .message(msg2)], streamingMessageID: "a1", reducedMotion: false)
            XCTAssertEqual(ctrl.revealedGraphemes, msg2.chatText.count, "Offscreen text accumulates silently to full")

            // Return from Inbox / re-expand Island: accumulated text is shown immediately (no replay),
            // draw probe refresh token increments, and NEW input after return paces 1-by-1!
            let tokenBefore = ctrl.drawProbeRefreshToken
            ctrl.setContainerVisible(true)
            let hostView = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
            ctrl.attach(to: hostView)
            XCTAssertGreaterThan(ctrl.drawProbeRefreshToken, tokenBefore)
            XCTAssertEqual(ctrl.displayedMessage(for: msg2, streaming: true).chatText, msg2.chatText)

            let msg3 = makeItem(id: "a1", role: .assistant, text: "First part. Accumulated offscreen. New tail!")
            ctrl.ingest(scope: scope, entries: [.message(u), .message(msg3)], streamingMessageID: "a1", reducedMotion: false)
            XCTAssertEqual(ctrl.revealedGraphemes, msg2.chatText.count, "New input after becoming visible resumes single-grapheme pacing")
            XCTAssertEqual(ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 24.0), 1)
            XCTAssertEqual(ctrl.revealedGraphemes, msg2.chatText.count + 1)
        }

        // 5. 500 ms watchdog flushes visible stalled backlog when committed draw stalls.
        do {
            let ctrl = ChatStreamingRevealController()
            ctrl.autoDriveTimerEnabled = false
            let scope = ChatTranscriptScope(host: "h1", conversation: "watchdog-500ms")
            let u = makeItem(id: "u1", role: .user, text: "Go")
            ctrl.ingest(scope: scope, entries: [.message(u)], streamingMessageID: nil, reducedMotion: false)
            let msg = makeItem(id: "a1", role: .assistant, text: "Watchdog must flush this stalled text!\n")
            ctrl.ingest(scope: scope, entries: [.message(u), .message(msg)], streamingMessageID: "a1", reducedMotion: false)
            // Advance 1 grapheme, locking committedDrawFrame (never calling noteCommittedDraw).
            XCTAssertEqual(ctrl.stepFrame(elapsedMs: 24.0, framePeriodMs: 24.0), 1)
            XCTAssertEqual(ctrl.revealedGraphemes, 1)
            // Simulate 500 ms of stalled ticks without draw ack -> watchdog flushes full safe text!
            for _ in 0..<22 {
                _ = ctrl.stepFrame(elapsedMs: 25.0, framePeriodMs: 16.67)
            }
            XCTAssertEqual(ctrl.revealedGraphemes, msg.chatText.count,
                           "500 ms watchdog must flush stalled visible backlog")
        }
    }

    // MARK: - Helpers

    private func makeItem(id: String, role: ItemRole, text: String) -> ItemInfo {
        ItemInfo(id: id, role: role, blocks: [.text(text: text)], intermediate: false, origin: nil)
    }
}

@MainActor @Observable
private final class OverflowStreamingRowModel {
    var item: ItemInfo
    var streaming: Bool
    init(item: ItemInfo, streaming: Bool = true) {
        self.item = item
        self.streaming = streaming
    }
}

private struct OverflowViewportFixture: View {
    let client: ClientModel
    let rowModel: OverflowStreamingRowModel
    let revealController: ChatStreamingRevealController

    private struct Row: Identifiable, Equatable {
        let id: String
        let streaming: Bool
    }

    var body: some View {
        ChatTranscriptViewport(
            scope: ChatTranscriptScope(host: "h1", conversation: "s5-overflow"),
            rows: [Row(id: rowModel.item.id, streaming: rowModel.streaming)],
            contentInset: 16,
            leadingInset: 16,
            trailingInset: 44,
            maxContentWidth: 820,
            reducedMotionOverride: true
        ) { row, _ in
            MessageRow(
                model: client,
                message: rowModel.item,
                streaming: row.streaming,
                revealController: row.streaming ? revealController : nil
            )
        }
    }
}
