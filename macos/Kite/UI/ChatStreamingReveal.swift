import AppKit
import Foundation
import Observation
import QuartzCore
import SwiftUI

/// Extended grapheme cluster segmentation with O(delta) incremental append caching, 1-cluster
/// lookahead safety for extensible Unicode sequences, and provisional partial closing-fence
/// lookahead for active streaming (`docs/spec/client-interaction.md` §5.7).
struct ChatGraphemeBuffer: Equatable, Sendable {
    private(set) var text: String = ""
    /// UTF-8 byte offset of each extended grapheme cluster boundary in `text`, plus `text.utf8.count` as sentinel.
    /// Contiguous UTF-8 `String.UTF8View.index(_:offsetBy:)` is O(1), so appends are strictly O(delta).
    private var byteOffsets: [Int] = []

    var totalGraphemes: Int { max(0, byteOffsets.count - 1) }

    init(_ initial: String = "") {
        update(to: initial)
    }

    /// Updates the buffer to `next`. Appends reuse all prior grapheme byte offsets in O(delta)
    /// while re-scanning from the previous last cluster so combining marks / ZWJ / flags that
    /// extend the old trailing cluster merge cleanly.
    /// Returns `true` if `next` was a pure append (including appending into an initially empty block),
    /// `false` on non-append rewrite or shrink.
    @discardableResult
    mutating func update(to next: String) -> Bool {
        if next == text { return true }
        let oldText = text
        // Appending into an empty `.text("")` block is a legitimate first-chunk append, not a rewrite!
        if oldText.isEmpty {
            text = next
            byteOffsets.removeAll(keepingCapacity: true)
            let utf8 = next.utf8
            byteOffsets.reserveCapacity(next.count + 1)
            var cursor = next.startIndex
            byteOffsets.append(0)
            while cursor < next.endIndex {
                cursor = next.index(after: cursor)
                byteOffsets.append(utf8.distance(from: utf8.startIndex, to: cursor))
            }
            return true
        }
        // Compare raw UTF-8 bytes (not grapheme-level `String.hasPrefix`) so scalars extending the
        // previous trailing cluster (`e` + U+0301, `👨` + ZWJ, `🇨` + `🇳`, `👍` + skin tone) are
        // recognized as pure appends rather than rewrites.
        if next.utf8.starts(with: oldText.utf8) {
            let keepCount = max(0, byteOffsets.count - 2)
            byteOffsets.removeSubrange((keepCount + 1)..<byteOffsets.count)
            text = next
            let utf8 = next.utf8
            let startOffset = byteOffsets[keepCount]
            var cursor = utf8.index(utf8.startIndex, offsetBy: startOffset)
            while cursor < next.endIndex {
                cursor = next.index(after: cursor)
                byteOffsets.append(utf8.distance(from: utf8.startIndex, to: cursor))
            }
            return true
        }

        text = next
        byteOffsets.removeAll(keepingCapacity: true)
        guard !next.isEmpty else { return false }
        let utf8 = next.utf8
        byteOffsets.reserveCapacity(next.count + 1)
        var cursor = next.startIndex
        byteOffsets.append(0)
        while cursor < next.endIndex {
            cursor = next.index(after: cursor)
            byteOffsets.append(utf8.distance(from: utf8.startIndex, to: cursor))
        }
        return false
    }

    /// Number of grapheme clusters safe to reveal right now.
    /// While actively streaming:
    /// 1. Holds back an unconfirmed trailing partial closing code fence (`\n   `` `) until either
    ///    the closing fence completes (zero visible chars) or ordinary code confirms (paced 1-by-1).
    /// 2. Retains 1 lookahead cluster when the trailing cluster may still be extended by a combining
    ///    mark, variation selector, skin-tone modifier, ZWJ sequence, or unpaired regional indicator.
    func safeRevealableCount(streaming: Bool) -> Int {
        let total = totalGraphemes
        guard streaming, total > 0 else { return total }

        // 1. Provisional partial closing code fence lookahead (O(1) fast path when last char != ` or ~).
        if let partialFenceOffset = trailingPartialClosingFenceStartByteOffset() {
            return graphemeIndex(atByteOffset: partialFenceOffset)
        }

        // 2. 1-cluster lookahead for potentially extensible trailing Unicode clusters.
        let utf8 = text.utf8
        let lastStart = utf8.index(utf8.startIndex, offsetBy: byteOffsets[total - 1])
        let lastEnd = utf8.index(utf8.startIndex, offsetBy: byteOffsets[total])
        let lastCluster = text[lastStart..<lastEnd]
        if Self.isPotentiallyExtensibleTrailingCluster(lastCluster) {
            return total - 1
        }
        return total
    }

    /// If `graphemeCursor` sits at the exact start of a *confirmed* closing code fence line in `text`,
    /// returns the grapheme index right after that invisible closing-fence delimiter so the pacer does
    /// not emit phantom `` ` `` / `` `` `` lines while crossing a confirmed closing fence.
    /// Ordinary code lines starting with backticks (e.g. `` ``x ``) return `nil` and pace strictly 1-by-1.
    /// For completed earlier blocks (`isTrailingBlock == false`), an EOF closing fence without `\n`
    /// is already confirmed closed because subsequent blocks follow it.
    func confirmedClosingFenceEndGrapheme(startingAt graphemeCursor: Int, isTrailingBlock: Bool = true) -> Int? {
        guard graphemeCursor >= 0, graphemeCursor < totalGraphemes else { return nil }
        let startByte = byteOffsets[graphemeCursor]
        let utf8 = text.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: startByte)
        let firstByte = utf8[startIdx]
        // Fast path: closing fences can only start with `, ~, space, or blockquote `>`.
        guard firstByte == 0x60 || firstByte == 0x7E || firstByte == 0x20 || firstByte == 0x3E else {
            return nil
        }
        let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
        var scanner = MarkdownContainerScanner()
        for idx in lines.indices {
            let line = lines[idx]
            let lineStartByte = utf8.distance(from: utf8.startIndex, to: line.start)
            if lineStartByte > startByte { return nil }
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            let result = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
            if lineStartByte == startByte {
                // On the active trailing block, require a terminating newline so an unterminated
                // ```` ``` ```` at EOF can still become ordinary code (e.g. ```` ```x ````).
                // On earlier completed blocks, an EOF closing fence is already confirmed closed.
                guard result.kind == .fenceCloser, (!isTrailingBlock || line.hasNewline) else { return nil }
                let endByte = utf8.distance(from: utf8.startIndex, to: line.end)
                return graphemeIndex(atByteOffset: endByte)
            }
        }
        return nil
    }

    func prefix(graphemes count: Int, sanitizeTrailingCluster: Bool = false) -> String {
        let total = totalGraphemes
        if count <= 0 || total == 0 { return "" }
        let raw: String
        if count >= total {
            raw = text
        } else {
            let utf8 = text.utf8
            let end = utf8.index(utf8.startIndex, offsetBy: byteOffsets[count])
            raw = String(text[..<end])
        }
        // Only trim an incomplete trailing cluster when exposing the unclosed EOF of the buffer
        // (`count >= total`); any interior grapheme boundary (`count < total`) is already confirmed
        // by the following grapheme in `text`.
        guard sanitizeTrailingCluster, count >= total else { return raw }
        return Self.trimmingIncompleteTrailingCluster(raw)
    }

    /// Strips any trailing incomplete Unicode sequence during active streaming:
    /// - unpaired trailing ZWJ (`U+200D`) or ZWNJ (`U+200C`)
    /// - odd trailing Regional Indicator (`U+1F1E6...U+1F1FF`), e.g. `AB🇨` or `🇨🇳🇨`, while keeping
    ///   complete flag pairs (`🇨🇳`) intact.
    /// (Swift `String` enforces valid Unicode scalar sequences and cannot hold lone UTF-16 surrogates.)
    static func trimmingIncompleteTrailingCluster(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        var scalars = value.unicodeScalars
        var changed = false
        while let last = scalars.last {
            if last.value == 0x200D || last.value == 0x200C {
                scalars.removeLast()
                changed = true
                continue
            }
            if (0x1F1E6...0x1F1FF).contains(last.value) {
                var riCount = 0
                var idx = scalars.endIndex
                while idx > scalars.startIndex {
                    idx = scalars.index(before: idx)
                    if (0x1F1E6...0x1F1FF).contains(scalars[idx].value) {
                        riCount += 1
                    } else {
                        break
                    }
                }
                if (riCount & 1) == 1 {
                    scalars.removeLast()
                    changed = true
                    continue
                }
            }
            break
        }
        return changed ? String(scalars) : value
    }

    static func hasIncompleteTrailingCluster(_ value: String) -> Bool {
        guard let last = value.unicodeScalars.last else { return false }
        if last.value == 0x200D || last.value == 0x200C { return true }
        if (0x1F1E6...0x1F1FF).contains(last.value) {
            let scalars = value.unicodeScalars
            var riCount = 0
            var idx = scalars.endIndex
            while idx > scalars.startIndex {
                idx = scalars.index(before: idx)
                if (0x1F1E6...0x1F1FF).contains(scalars[idx].value) {
                    riCount += 1
                } else {
                    break
                }
            }
            return (riCount & 1) == 1
        }
        return false
    }

    private func graphemeIndex(atByteOffset targetByte: Int) -> Int {
        var lo = 0
        var hi = totalGraphemes
        while lo < hi {
            let mid = (lo + hi) / 2
            if byteOffsets[mid] < targetByte {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo
    }

    private func trailingPartialClosingFenceStartByteOffset() -> Int? {
        guard let lastChar = text.last, lastChar == "`" || lastChar == "~" || lastChar == " " || lastChar == "\t" else {
            return nil
        }
        let utf8 = text.utf8
        let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
        guard lines.count >= 2, let lastLine = lines.last, !lastLine.hasNewline else { return nil }

        var scanner = MarkdownContainerScanner()
        var openFenceBeforeLast: MarkdownContainerScanner.OpenFence?
        var lastResult: MarkdownContainerScanner.LineResult?
        for idx in lines.indices {
            if idx == lines.count - 1 {
                openFenceBeforeLast = scanner.openFence
            }
            let line = lines[idx]
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            lastResult = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
        }
        guard let fence = openFenceBeforeLast,
              let result = lastResult,
              result.innerIndent <= 3 else {
            return nil
        }
        // Hold back any unterminated provisional closing fence line (`\n   ` / `` / ``` / ```  `)
        // until either `\n` confirms `.fenceCloser` or another character confirms ordinary code (paced 1-by-1).
        if result.kind == .fenceCloser {
            return utf8.distance(from: utf8.startIndex, to: lastLine.start)
        }
        guard result.kind == .fenceBody else { return nil }
        let content = utf8[result.innerStart..<lastLine.contentEnd]
        var cursor = content.startIndex
        var markerCount = 0
        while cursor < content.endIndex, content[cursor] == fence.marker {
            markerCount += 1
            cursor = content.index(after: cursor)
        }
        guard markerCount > 0 else { return nil }
        while cursor < content.endIndex {
            let b = content[cursor]
            guard b == 0x20 || b == 0x09 else { return nil }
            cursor = content.index(after: cursor)
        }
        return utf8.distance(from: utf8.startIndex, to: lastLine.start)
    }

    static func isPotentiallyExtensibleTrailingCluster(_ cluster: Substring) -> Bool {
        guard let first = cluster.unicodeScalars.first,
              let last = cluster.unicodeScalars.last else {
            return false
        }
        if last.value == 0x200D || last.value == 0x200C { return true }
        if cluster.unicodeScalars.count == 1 {
            switch first.value {
            case 0x09, 0x0A, 0x0D, 0x20,
                 0x21, 0x22, 0x29, 0x2C, 0x2E, 0x3A, 0x3B, 0x3F, 0x5D, 0x7D,
                 0x3001, 0x3002, 0xFF01, 0xFF0C, 0xFF1A, 0xFF1B, 0xFF1F,
                 0xFF09, 0x300B, 0x3011, 0x300D, 0x300F:
                return false
            default:
                break
            }
        }
        let riCount = cluster.unicodeScalars.count { (0x1F1E6...0x1F1FF).contains($0.value) }
        if riCount == 1 { return true }
        if riCount >= 2 && cluster.unicodeScalars.count == 2 { return false }
        return true
    }
}

/// Pure, deterministic §5.7 single-grapheme progressive streaming reveal state machine.
/// Enforces:
/// - Active streaming delta strictly in `{0, 1}` grapheme cluster per committed display frame.
/// - Unified adaptive tempo curve: `24 ms` steady for `B <= 8`, smoothstep ramp to frame period `P` at `B >= 64`.
/// - Fractional frame credit capped at `min(1, elapsedMs / T)` so dropped frames never burst multiple graphemes.
/// - Intervening committed draw required between consecutive visible advances (`drawFrame > lastAdvanceDrawFrame`).
struct ChatStreamingRevealPacer: Equatable, Sendable {
    static let steadyStateIntervalMs: Double = 24.0
    static let rampStartBacklog: Double = 8.0
    static let rampSpanBacklog: Double = 56.0 // B = 8 -> 64

    private(set) var revealedGraphemes: Int = 0
    private(set) var credit: Double = 0.0
    private(set) var isActive: Bool = false
    private(set) var lastAdvanceDrawFrame: UInt64 = 0

    /// Exact §5.7 adaptive tempo curve `T(B, P)` in milliseconds.
    static func intervalMs(backlog: Int, framePeriodMs: Double) -> Double {
        let p = max(1.0, framePeriodMs)
        let base = max(steadyStateIntervalMs, p)
        let u = min(1.0, max(0.0, (Double(backlog) - rampStartBacklog) / rampSpanBacklog))
        let w = u * u * (3.0 - 2.0 * u)
        return base * (1.0 - w) + p * w
    }

    mutating func reset(to count: Int) {
        revealedGraphemes = max(0, count)
        credit = 0
        isActive = false
        lastAdvanceDrawFrame = 0
    }

    /// Immediately flushes to `count` (used ONLY for §5.7 flush exceptions:
    /// completion/cancel/failure, selection/inspection, Reduced Motion, non-append rewrite, offscreen catch-up).
    mutating func flush(to count: Int) {
        revealedGraphemes = max(0, count)
        credit = 0
        isActive = false
    }

    /// Advances over non-visible closing code-fence delimiter characters (0 visible characters added)
    /// while preserving fractional credit and committed-draw gating.
    mutating func skipInvisibleSyntax(to count: Int) {
        guard count > revealedGraphemes else { return }
        revealedGraphemes = count
    }

    /// Advance by strictly 0 or 1 grapheme on a qualified display frame.
    /// `drawFrame` must strictly increase between visible advances (ensuring a committed draw between steps).
    @discardableResult
    mutating func stepFrame(
        safeTargetGraphemes: Int,
        elapsedMs: Double,
        framePeriodMs: Double,
        drawFrame: UInt64
    ) -> Int {
        let safeTarget = max(revealedGraphemes, safeTargetGraphemes)
        let backlog = safeTarget - revealedGraphemes
        guard backlog > 0 else {
            credit = 0
            isActive = false
            return 0
        }
        // Spec §5.7: consecutive visible advances require an intervening committed draw.
        if lastAdvanceDrawFrame > 0 && drawFrame <= lastAdvanceDrawFrame {
            return 0
        }

        let dt: Double
        if !isActive {
            // Spec §5.7: initialize elapsed time to 1 display frame period when resuming from idle.
            isActive = true
            dt = max(1.0, framePeriodMs)
        } else {
            dt = max(0.0, elapsedMs)
        }

        let interval = Self.intervalMs(backlog: backlog, framePeriodMs: framePeriodMs)
        credit += min(1.0, dt / interval)
        if credit >= 1.0 {
            revealedGraphemes += 1
            credit -= 1.0
            lastAdvanceDrawFrame = drawFrame
            if revealedGraphemes >= safeTarget {
                credit = 0
                isActive = false
            }
            return 1
        }
        return 0
    }
}

/// Message-scoped single-grapheme streaming reveal controller shared between `ChatPane` and
/// the single active trailing assistant `MessageRow`.
///
/// Key properties:
/// - `ChatPane` calls `ingest(...)` without reading `revealedGraphemes`, so per-frame
///   single-grapheme ticks only invalidate the single active streaming `MessageRow`.
/// - Real committed-draw gating: display-link / timer ticks NEVER auto-increment `committedDrawFrame`;
///   a subsequent visible advance is only unlocked after an actual SwiftUI/AppKit draw pass calls `noteCommittedDraw()`.
@MainActor @Observable
final class ChatStreamingRevealController {
    /// Observable tick state read ONLY by the active streaming `MessageRow`.
    private(set) var activeMessageID: String?
    private(set) var revealedGraphemes: Int = 0

    @ObservationIgnored private var scope: ChatTranscriptScope?
    @ObservationIgnored private var seededCurrentScope = false
    @ObservationIgnored private var knownMessageIDs: Set<String> = []
    @ObservationIgnored private var textBuffers: [ChatGraphemeBuffer] = []
    @ObservationIgnored private var hasTrailingVisibleNonTextBlock = false
    @ObservationIgnored private var pacer = ChatStreamingRevealPacer()
    @ObservationIgnored private var activeInspectionMessageID: String?
    @ObservationIgnored private var activeInspectionDepth: Int = 0
    @ObservationIgnored private var isReducedMotion = false
    @ObservationIgnored private var isStreamingRowVisible = true
    /// Starts at 1 so the first step is eligible; incremented ONLY by `noteCommittedDraw()` from actual paint passes.
    @ObservationIgnored private(set) var committedDrawFrame: UInt64 = 1

    // Display-linked frame driver (uses native macOS 14+ CADisplayLink when hosted in an unoccluded
    // screen window, with a 40 ms liveness watchdog + 60 Hz RunLoop Timer fallback for occluded/headless windows).
    @ObservationIgnored private weak var hostView: NSView?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var displayLinkWatchdog: Task<Void, Never>?
    @ObservationIgnored private var fallbackTimer: Timer?
    @ObservationIgnored private var lastTickTimestamp: CFTimeInterval?

    deinit {
        displayLink?.invalidate()
        displayLinkWatchdog?.cancel()
        fallbackTimer?.invalidate()
    }

    var currentScope: ChatTranscriptScope? { scope }

    var isInspectionActive: Bool {
        activeInspectionDepth > 0 && activeInspectionMessageID == activeMessageID
    }

    var totalAuthoritativeGraphemes: Int {
        textBuffers.reduce(0) { $0 + $1.totalGraphemes }
    }

    /// Number of grapheme clusters actually displayed when a full streaming snapshot is shown after
    /// holding back any incomplete trailing cluster (e.g., `AB🇨` displays `AB` -> 2, not 3, so a
    /// subsequent `🇳` + letters paces `🇨🇳` on frame 1 and the next letter on frame 2 without bursting).
    private var sanitizedDisplayedGraphemes: Int {
        let trailingIdx = trailingVisibleTextBufferIndex
        guard trailingIdx >= 0 else { return 0 }
        var total = 0
        for i in textBuffers.indices {
            if i == trailingIdx {
                let raw = textBuffers[i].text
                if ChatGraphemeBuffer.hasIncompleteTrailingCluster(raw) {
                    let trimmed = ChatGraphemeBuffer.trimmingIncompleteTrailingCluster(raw)
                    total += ChatGraphemeBuffer(trimmed).totalGraphemes
                    // Do not credit trailing whitespace-only blocks past a held-back incomplete cluster.
                    break
                } else {
                    total += textBuffers[i].totalGraphemes
                }
            } else {
                total += textBuffers[i].totalGraphemes
            }
        }
        return total
    }

    /// Index of the trailing text block with visible (non-whitespace) content, matching
    /// `MessageRow.isVisibleRun` so a whitespace-only trailing text block cannot cause
    /// `ChatStreamingRevealController` and `MessageRow` to disagree on whether the preceding
    /// fenced code block is still streaming.
    private var trailingVisibleTextBufferIndex: Int {
        textBuffers.lastIndex(where: { Self.hasVisibleText($0.text) })
            ?? textBuffers.lastIndex(where: { !$0.text.isEmpty })
            ?? -1
    }

    var safeRevealableGraphemes: Int {
        guard !textBuffers.isEmpty else { return 0 }
        let trailingIdx = trailingVisibleTextBufferIndex
        guard trailingIdx >= 0 else { return 0 }
        var total = 0
        for i in textBuffers.indices {
            if i == trailingIdx && !hasTrailingVisibleNonTextBlock {
                total += textBuffers[i].safeRevealableCount(streaming: true)
                // Do not let trailing whitespace-only blocks after the active visible block leak
                // extra budget past a held-back partial closing fence or extensible cluster.
                break
            } else {
                total += textBuffers[i].totalGraphemes
            }
        }
        return total
    }

    var hasPendingReveal: Bool {
        guard activeMessageID != nil,
              !isReducedMotion,
              isStreamingRowVisible,
              !isInspectionActive else {
            return false
        }
        return pacer.revealedGraphemes < safeRevealableGraphemes
    }

    func attach(to view: NSView?) {
        guard hostView !== view else { return }
        hostView = view
        if isDriverRunning {
            stopDriver()
            startDriverIfNeeded()
        }
    }

    func detach() {
        hostView = nil
        stopDriver()
    }

    /// Called strictly when the active streaming `MessageRow`'s actual AppKit `draw(_:)` pass
    /// commits the currently rendered `(scope, messageID, cursor)` frame, unlocking at most
    /// one next grapheme advance on the following display tick (§5.7).
    /// Stale callbacks from a different scope, message, or superseded cursor are ignored.
    func noteCommittedDraw(scope drawScope: ChatTranscriptScope?, messageID: String, cursor: Int) {
        guard drawScope == self.scope,
              messageID == self.activeMessageID,
              cursor == self.pacer.revealedGraphemes else {
            return
        }
        if committedDrawFrame <= pacer.lastAdvanceDrawFrame {
            committedDrawFrame = pacer.lastAdvanceDrawFrame + 1
        }
    }

    func setStreamingRowVisible(_ visible: Bool) {
        guard isStreamingRowVisible != visible else { return }
        isStreamingRowVisible = visible
        if !visible {
            // Spec §5.7: completely offscreen content accumulates silently with zero frame animation.
            stopDriver()
            if activeMessageID != nil {
                let target = sanitizedDisplayedGraphemes
                pacer.flush(to: target)
                if revealedGraphemes != target {
                    revealedGraphemes = target
                }
            }
        } else {
            startDriverIfNeeded()
        }
    }

    func setReducedMotion(_ reduced: Bool) {
        guard isReducedMotion != reduced else { return }
        isReducedMotion = reduced
        if reduced {
            stopDriver()
            if activeMessageID != nil {
                let target = sanitizedDisplayedGraphemes
                pacer.flush(to: target)
                if revealedGraphemes != target {
                    revealedGraphemes = target
                }
            }
        } else {
            // Re-disabling Reduced Motion applies only to newly appended content after this point.
            startDriverIfNeeded()
        }
    }

    /// Begins modal text selection / inspection on `messageID`: immediately flushes the displayed
    /// sanitized snapshot and pauses pacing until `endInspection(messageID:)` is called on dismissal (§5.7).
    /// Using `sanitizedDisplayedGraphemes` ensures dismissing inspection on `AB🇨` leaves cursor at `2`
    /// (not `3`), so subsequent `🇳` + letters pace strictly 1-by-1 without bursting.
    func beginInspection(messageID: String) {
        if activeInspectionMessageID != messageID {
            activeInspectionMessageID = messageID
            activeInspectionDepth = 1
        } else {
            activeInspectionDepth += 1
        }
        guard activeMessageID == messageID else { return }
        stopDriver()
        let target = sanitizedDisplayedGraphemes
        pacer.flush(to: target)
        if revealedGraphemes != target {
            revealedGraphemes = target
        }
    }

    /// Ends modal text selection / inspection on `messageID`, resuming normal single-grapheme pacing
    /// for subsequent newly appended content.
    func endInspection(messageID: String) {
        guard activeInspectionMessageID == messageID, activeInspectionDepth > 0 else { return }
        activeInspectionDepth -= 1
        if activeInspectionDepth == 0 {
            activeInspectionMessageID = nil
            startDriverIfNeeded()
        }
    }

    /// One-shot inspection flush (e.g., expanding an inline card or opening an attachment) without
    /// permanently pinning subsequent future appends to instant flush.
    func flushCurrentSnapshot(messageID: String) {
        guard activeMessageID == messageID else { return }
        stopDriver()
        let target = sanitizedDisplayedGraphemes
        pacer.flush(to: target)
        if revealedGraphemes != target {
            revealedGraphemes = target
        }
    }

    /// Ingests the latest authoritative timeline snapshot without forcing caller view invalidation.
    func ingest(
        scope nextScope: ChatTranscriptScope,
        entries: [ChatEntry],
        streamingMessageID: String?,
        reducedMotion: Bool
    ) {
        isReducedMotion = reducedMotion

        // Scope switch cancels old cursor & discards pending callbacks (§5.7).
        if scope != nextScope {
            stopDriver()
            scope = nextScope
            seededCurrentScope = false
            knownMessageIDs.removeAll(keepingCapacity: true)
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers.removeAll(keepingCapacity: true)
            hasTrailingVisibleNonTextBlock = false
            pacer.reset(to: 0)
            committedDrawFrame = 1
            if activeMessageID != nil { activeMessageID = nil }
            if revealedGraphemes != 0 { revealedGraphemes = 0 }
        }

        let isInitialLoadOfScope = !seededCurrentScope
        if !entries.isEmpty {
            seededCurrentScope = true
        }

        var currentMessageIDs: Set<String> = []
        currentMessageIDs.reserveCapacity(entries.count)
        var streamingItem: ItemInfo?
        for entry in entries {
            if case .message(let item) = entry {
                currentMessageIDs.insert(item.id)
                if item.id == streamingMessageID {
                    streamingItem = item
                }
            }
        }

        guard let streamingID = streamingMessageID, let item = streamingItem else {
            // Completion, cancellation, failure, or non-trailing assistant: flush immediately & stop driver.
            stopDriver()
            knownMessageIDs.formUnion(currentMessageIDs)
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers.removeAll(keepingCapacity: true)
            hasTrailingVisibleNonTextBlock = false
            pacer.reset(to: 0)
            committedDrawFrame = 1
            if activeMessageID != nil { activeMessageID = nil }
            if revealedGraphemes != 0 { revealedGraphemes = 0 }
            return
        }

        let textBlocks = Self.extractTextBlocks(from: item)
        let trailingNonTextVisible = Self.hasVisibleNonTextBlockAfterLastVisibleText(in: item)
        let isSameActiveMessage = (activeMessageID == streamingID)
        let wasAlreadyKnownInScope = knownMessageIDs.contains(streamingID)
        knownMessageIDs.formUnion(currentMessageIDs)

        if !isSameActiveMessage {
            stopDriver()
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers = textBlocks.map { ChatGraphemeBuffer($0) }
            hasTrailingVisibleNonTextBlock = trailingNonTextVisible

            // Spec §5.7:
            // - Existing history / opening an already-streaming thread -> show snapshot immediately (no replay),
            //   crediting only the actually displayed sanitized count so held-back lone RIs never burst next.
            // - Newly arrived active assistant message in an open conversation -> start cursor at 0!
            // - Reduced motion or completely offscreen -> show sanitized snapshot immediately.
            let shouldStartAtFull = isInitialLoadOfScope
                || wasAlreadyKnownInScope
                || isReducedMotion
                || !isStreamingRowVisible
            let initialCount = shouldStartAtFull ? sanitizedDisplayedGraphemes : 0
            pacer.reset(to: initialCount)
            committedDrawFrame = 1
            activeMessageID = streamingID
            if revealedGraphemes != initialCount {
                revealedGraphemes = initialCount
            }
            startDriverIfNeeded()
            return
        }

        // Same active streaming message: check append vs non-append rewrite/shrink.
        hasTrailingVisibleNonTextBlock = trailingNonTextVisible
        let isPureAppend = updateBuffers(with: textBlocks)
        if !isPureAppend
            || isReducedMotion
            || !isStreamingRowVisible
            || isInspectionActive {
            stopDriver()
            let target = sanitizedDisplayedGraphemes
            pacer.flush(to: target)
            if revealedGraphemes != target {
                revealedGraphemes = target
            }
            return
        }

        // If cursor is currently parked right at the start of a newly confirmed closing code fence
        // delimiter (zero visible rendered chars), close the fence cleanly without flashing partial backticks.
        skipConfirmedClosingFenceIfAtBoundary()

        startDriverIfNeeded()
    }

    /// Non-observing projection for layout height estimation (`ChatPane.estimateRowHeight`) so
    /// unrevealed text never inflates estimated row heights and does not register SwiftUI observation.
    func currentDisplayedMessageSnapshot(for message: ItemInfo, streaming: Bool) -> ItemInfo {
        guard streaming else { return message }
        return projectMessage(message, budget: pacer.revealedGraphemes, currentActive: activeMessageID)
    }

    /// Projects `message` to its currently revealed single-grapheme prefix across all `.text` blocks
    /// (sharing one budget for the whole message; unrevealed trailing text renders as empty string
    /// so zero placeholder height is allocated).
    func displayedMessage(for message: ItemInfo, streaming: Bool) -> ItemInfo {
        guard streaming else { return message }
        let currentActive = activeMessageID
        let budget = revealedGraphemes // Observed ONLY by the single streaming MessageRow!
        return projectMessage(message, budget: budget, currentActive: currentActive)
    }

    private func projectMessage(_ message: ItemInfo, budget: Int, currentActive: String?) -> ItemInfo {
        if isInspectionActive || isReducedMotion || !isStreamingRowVisible {
            return Self.sanitizingStreamingTail(of: message)
        }
        if currentActive != message.id {
            // Suppress chunk 1 flash for brand-new streaming messages arriving before `.onChange` ingests them.
            if seededCurrentScope && !knownMessageIDs.contains(message.id) {
                return Self.sliceMessage(message, toGraphemes: 0, buffers: [])
            }
            return Self.sanitizingStreamingTail(of: message)
        }
        // Handle pre-ingest same-ID appends cleanly: NEVER return the un-ingested full message just because
        // `budget >= stale textBuffers total`! Check actual incoming blocks against `textBuffers` first.
        let incomingTexts = Self.extractTextBlocks(from: message)
        let matchesBuffers = incomingTexts.count == textBuffers.count
            && zip(incomingTexts, textBuffers).allSatisfy { $0 == $1.text }
        if matchesBuffers {
            if budget >= totalAuthoritativeGraphemes {
                return Self.sanitizingStreamingTail(of: message)
            }
            return Self.sliceMessage(message, toGraphemes: budget, buffers: textBuffers, streaming: true)
        }
        // Pre-ingest update: if incoming blocks are a pure append over `textBuffers`, clamp strictly to `budget`
        // so the newly arrived chunk never flashes before `.onChange` runs `ingest(...)`.
        if Self.isPureAppend(incomingTexts, over: textBuffers) {
            return Self.sliceMessage(message, toGraphemes: budget, buffers: textBuffers, streaming: true)
        }
        // Non-append rewrite: render atomically while still holding back any incomplete trailing cluster.
        return Self.sanitizingStreamingTail(of: message)
    }

    private static func sanitizingStreamingTail(of message: ItemInfo) -> ItemInfo {
        let lastTextIdx = message.blocks.lastIndex(where: { block in
            if case .text(let s) = block { return hasVisibleText(s) }
            return false
        }) ?? message.blocks.lastIndex(where: { block in
            if case .text(let s) = block { return !s.isEmpty }
            return false
        })
        guard let lastTextIdx,
              case .text(let tailText) = message.blocks[lastTextIdx],
              ChatGraphemeBuffer.hasIncompleteTrailingCluster(tailText) else {
            return message
        }
        var updatedBlocks = message.blocks
        updatedBlocks[lastTextIdx] = .text(text: ChatGraphemeBuffer.trimmingIncompleteTrailingCluster(tailText))
        return ItemInfo(
            id: message.id,
            role: message.role,
            blocks: updatedBlocks,
            intermediate: message.intermediate,
            origin: message.origin
        )
    }

    private static func isPureAppend(_ incoming: [String], over existing: [ChatGraphemeBuffer]) -> Bool {
        guard incoming.count >= existing.count else { return false }
        guard let lastNonEmpty = existing.lastIndex(where: { !$0.text.isEmpty }) else {
            return true
        }
        // Earlier blocks before the active trailing non-empty block MUST stay strictly identical;
        // inserting into an earlier block (`["AB", "CD"] -> ["ABxxxx", "CD"]`) is a non-append rewrite
        // and must replace atomically rather than retracting previously displayed trailing content.
        for idx in 0..<lastNonEmpty {
            if incoming[idx] != existing[idx].text {
                return false
            }
        }
        return incoming[lastNonEmpty].utf8.starts(with: existing[lastNonEmpty].text.utf8)
    }

    private static func sliceMessage(
        _ message: ItemInfo,
        toGraphemes budget: Int,
        buffers: [ChatGraphemeBuffer],
        streaming: Bool = true
    ) -> ItemInfo {
        var remaining = max(0, budget)
        var textIndex = 0
        let slicedBlocks: [BlockInfo] = message.blocks.map { block in
            guard case .text(let fullText) = block else { return block }
            defer { textIndex += 1 }
            if remaining <= 0 {
                return .text(text: "")
            }
            if textIndex < buffers.count && buffers[textIndex].text == fullText {
                let buf = buffers[textIndex]
                let take = min(remaining, buf.totalGraphemes)
                remaining -= take
                return .text(text: buf.prefix(graphemes: take, sanitizeTrailingCluster: streaming))
            }
            let buf = ChatGraphemeBuffer(fullText)
            let take = min(remaining, buf.totalGraphemes)
            remaining -= take
            return .text(text: buf.prefix(graphemes: take, sanitizeTrailingCluster: streaming))
        }
        return ItemInfo(
            id: message.id,
            role: message.role,
            blocks: slicedBlocks,
            intermediate: message.intermediate,
            origin: message.origin
        )
    }

    /// Single-frame reveal step. When `drawFrame` is nil (real display-link / timer ticks), gates on
    /// `committedDrawFrame` (incremented strictly by `noteCommittedDraw()` from an actual paint pass).
    /// Returns the number of visible graphemes revealed on this frame (strictly `0` or `1`).
    @discardableResult
    func stepFrame(elapsedMs: Double, framePeriodMs: Double, drawFrame: UInt64? = nil) -> Int {
        guard activeMessageID != nil,
              !isReducedMotion,
              isStreamingRowVisible,
              !isInspectionActive else {
            stopDriver()
            return 0
        }
        // Skip over any confirmed invisible closing code-fence delimiter right at the cursor boundary
        // before spending our 1-visible-grapheme budget (0 visible chars revealed, 0 phantom line!).
        skipConfirmedClosingFenceIfAtBoundary()

        let frameID = drawFrame ?? committedDrawFrame
        let delta = pacer.stepFrame(
            safeTargetGraphemes: safeRevealableGraphemes,
            elapsedMs: elapsedMs,
            framePeriodMs: framePeriodMs,
            drawFrame: frameID
        )
        if delta > 0 {
            skipConfirmedClosingFenceIfAtBoundary()
            revealedGraphemes = pacer.revealedGraphemes
        }
        if !hasPendingReveal {
            stopDriver()
        }
        return delta
    }

    /// If the current cursor sits at the exact start of a confirmed closing code-fence line within
    /// its text block (e.g., ```` ```\n ````), advances past that non-visible closing-fence syntax
    /// without flashing intermediate partial backticks or bursting visible code characters.
    private func skipConfirmedClosingFenceIfAtBoundary() {
        let trailingVisibleIdx = trailingVisibleTextBufferIndex
        var offset = 0
        for (bufIdx, buf) in textBuffers.enumerated() {
            let localCursor = pacer.revealedGraphemes - offset
            if localCursor >= 0 && localCursor < buf.totalGraphemes {
                let isTrailing = !hasTrailingVisibleNonTextBlock && bufIdx >= trailingVisibleIdx
                if let endLocal = buf.confirmedClosingFenceEndGrapheme(startingAt: localCursor, isTrailingBlock: isTrailing) {
                    let targetGlobal = min(safeRevealableGraphemes, offset + endLocal)
                    if targetGlobal > pacer.revealedGraphemes {
                        pacer.skipInvisibleSyntax(to: targetGlobal)
                        if revealedGraphemes != pacer.revealedGraphemes {
                            revealedGraphemes = pacer.revealedGraphemes
                        }
                    }
                }
                return
            }
            offset += buf.totalGraphemes
        }
    }

    // MARK: - Buffer Updates

    static func hasVisibleText(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func hasVisibleNonTextBlockAfterLastVisibleText(in item: ItemInfo) -> Bool {
        let lastVisibleTextBlockIdx = item.blocks.lastIndex(where: { block in
            if case .text(let s) = block { return hasVisibleText(s) }
            return false
        })
        let searchStart = lastVisibleTextBlockIdx.map { $0 + 1 } ?? 0
        guard searchStart < item.blocks.count else { return false }
        return item.blocks[searchStart...].contains { block in
            switch block {
            case .text: return false
            default: return true
            }
        }
    }

    private static func extractTextBlocks(from item: ItemInfo) -> [String] {
        item.blocks.compactMap { block in
            if case .text(let text) = block { return text }
            return nil
        }
    }

    private func updateBuffers(with nextBlocks: [String]) -> Bool {
        let pureAppend = Self.isPureAppend(nextBlocks, over: textBuffers)
        if !pureAppend {
            textBuffers = nextBlocks.map { ChatGraphemeBuffer($0) }
            return false
        }
        for idx in textBuffers.indices {
            textBuffers[idx].update(to: nextBlocks[idx])
        }
        if nextBlocks.count > textBuffers.count {
            for idx in textBuffers.count..<nextBlocks.count {
                textBuffers.append(ChatGraphemeBuffer(nextBlocks[idx]))
            }
        }
        return true
    }

    // MARK: - Display-Linked Frame Driver

    private var isDriverRunning: Bool {
        displayLink != nil || fallbackTimer != nil
    }

    private func startDriverIfNeeded() {
        guard hasPendingReveal, !isDriverRunning else { return }
        lastTickTimestamp = nil
        if let view = hostView,
           let window = view.window,
           window.screen != nil,
           window.occlusionState.contains(.visible) {
            let link = view.displayLink(target: self, selector: #selector(handleDisplayLink(_:)))
            link.add(to: .main, forMode: .common)
            displayLink = link
            displayLinkWatchdog?.cancel()
            displayLinkWatchdog = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(40))
                guard !Task.isCancelled, let self, self.displayLink != nil, self.lastTickTimestamp == nil else { return }
                self.displayLink?.invalidate()
                self.displayLink = nil
                self.displayLinkWatchdog = nil
                self.startFallbackTimer()
            }
        } else {
            startFallbackTimer()
        }
    }

    private func startFallbackTimer() {
        guard hasPendingReveal, fallbackTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.handleFallbackTick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        fallbackTimer = timer
    }

    private func stopDriver() {
        displayLinkWatchdog?.cancel()
        displayLinkWatchdog = nil
        displayLink?.invalidate()
        displayLink = nil
        fallbackTimer?.invalidate()
        fallbackTimer = nil
        lastTickTimestamp = nil
    }

    @objc private func handleDisplayLink(_ link: CADisplayLink) {
        displayLinkWatchdog?.cancel()
        displayLinkWatchdog = nil
        let now = link.timestamp
        if let last = lastTickTimestamp, now <= last {
            return
        }
        let periodMs = max(1.0, (link.targetTimestamp - link.timestamp) * 1_000.0)
        let elapsedMs: Double
        if let last = lastTickTimestamp {
            elapsedMs = max(0.0, (now - last) * 1_000.0)
        } else {
            elapsedMs = periodMs
        }
        lastTickTimestamp = now
        stepFrame(elapsedMs: elapsedMs, framePeriodMs: periodMs)
    }

    private func handleFallbackTick() {
        let now = CACurrentMediaTime()
        let periodMs = 1_000.0 / 60.0
        let elapsedMs: Double
        if let last = lastTickTimestamp {
            elapsedMs = max(0.0, (now - last) * 1_000.0)
        } else {
            elapsedMs = periodMs
        }
        lastTickTimestamp = now
        stepFrame(elapsedMs: elapsedMs, framePeriodMs: periodMs)
    }
}

/// Lightweight AppKit paint-commit probe attached only to the active streaming `MessageRow`.
/// Calls `onCommittedDraw(scope, messageID, cursor)` strictly after an actual AppKit `draw(_:)`
/// pass paints the updated revealed prefix, guaranteeing at most 1 grapheme advances per painted frame (§5.7).
struct StreamingDrawCommitProbe: NSViewRepresentable {
    let scope: ChatTranscriptScope?
    let messageID: String
    let cursor: Int
    let onCommittedDraw: (_ scope: ChatTranscriptScope?, _ messageID: String, _ cursor: Int) -> Void

    func makeNSView(context: Context) -> DrawCommitProbeView {
        let view = DrawCommitProbeView()
        view.onDraw = onCommittedDraw
        view.drawnScope = scope
        view.drawnMessageID = messageID
        view.drawnCursor = cursor
        return view
    }

    func updateNSView(_ nsView: DrawCommitProbeView, context: Context) {
        nsView.onDraw = onCommittedDraw
        if nsView.drawnScope != scope || nsView.drawnMessageID != messageID || nsView.drawnCursor != cursor {
            nsView.drawnScope = scope
            nsView.drawnMessageID = messageID
            nsView.drawnCursor = cursor
            nsView.needsDisplay = true
            nsView.layer?.setNeedsDisplay()
        }
    }

    final class DrawCommitProbeView: NSView {
        var onDraw: ((_ scope: ChatTranscriptScope?, _ messageID: String, _ cursor: Int) -> Void)?
        var drawnScope: ChatTranscriptScope?
        var drawnMessageID: String = ""
        var drawnCursor: Int = -1

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        override var isOpaque: Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            let notify = onDraw
            let capturedScope = drawnScope
            let capturedMessageID = drawnMessageID
            let capturedCursor = drawnCursor
            DispatchQueue.main.async {
                notify?(capturedScope, capturedMessageID, capturedCursor)
            }
        }
    }
}
