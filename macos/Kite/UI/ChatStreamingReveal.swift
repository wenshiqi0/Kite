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
    /// 1. When `releaseOrdinaryTrailing == false` (bytes still arriving within the 100 ms settle window),
    ///    holds back an unconfirmed trailing provisional block-syntax line and 1 lookahead cluster for
    ///    potentially extensible trailing clusters so split combining/keycap/VS sequences never tear.
    /// 2. When `releaseOrdinaryTrailing == true` (100 ms idle with no new bytes), releases ordinary
    ///    trailing clusters (including 1-grapheme replies like `"好"`, `"✅"`) and holds back ONLY
    ///    truly incomplete clusters (trailing ZWJ/ZWNJ, odd Regional Indicator, lone `\r`) (§5.7).
    func safeRevealableCount(streaming: Bool, releaseOrdinaryTrailing: Bool = false) -> Int {
        let total = totalGraphemes
        guard streaming, total > 0 else { return total }

        if releaseOrdinaryTrailing {
            if Self.hasIncompleteTrailingCluster(text) {
                let trimmed = Self.trimmingIncompleteTrailingCluster(text)
                return ChatGraphemeBuffer(trimmed).totalGraphemes
            }
            return total
        }

        // 1. Provisional unterminated block-syntax lookahead.
        if let provisionalSyntaxOffset = trailingProvisionalSyntaxStartByteOffset() {
            return graphemeIndex(atByteOffset: provisionalSyntaxOffset)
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

    /// Returns whether every grapheme in `0..<min(count, totalGraphemes)` is whitespace or newline.
    func isAllWhitespace(upToGrapheme count: Int) -> Bool {
        let clamped = min(max(0, count), totalGraphemes)
        guard clamped > 0 else { return true }
        let utf8 = text.utf8
        let end = utf8.index(utf8.startIndex, offsetBy: byteOffsets[clamped])
        return text[..<end].allSatisfy { $0.isWhitespace || $0.isNewline }
    }

    /// Returns the grapheme index of the first non-whitespace grapheme at or after `start`,
    /// clamped to `limit`.
    func leadingWhitespaceEndGrapheme(startingAt start: Int, limit: Int) -> Int {
        let clampedStart = min(max(0, start), totalGraphemes)
        let clampedLimit = min(max(clampedStart, limit), totalGraphemes)
        guard clampedStart < clampedLimit else { return clampedStart }
        let utf8 = text.utf8
        var cursor = clampedStart
        while cursor < clampedLimit {
            let s = utf8.index(utf8.startIndex, offsetBy: byteOffsets[cursor])
            let e = utf8.index(utf8.startIndex, offsetBy: byteOffsets[cursor + 1])
            if text[s..<e].allSatisfy({ $0.isWhitespace || $0.isNewline }) {
                cursor += 1
            } else {
                break
            }
        }
        return cursor
    }

    /// If `graphemeCursor` sits at the exact start of a *confirmed* zero-visible-text line-level
    /// Markdown delimiter (closing code fence, opening code fence, thematic break, or setext underline),
    /// returns the grapheme index immediately after that delimiter line so the pacer does not flash
    /// intermediate literal syntax characters or produce phantom lines.
    /// Ordinary code lines starting with backticks (e.g. `` ``x ``) or literal paragraphs (`------xyz`)
    /// return `nil` and pace strictly 1 visible character per frame.
    func confirmedInvisibleSyntaxLineEndGrapheme(startingAt graphemeCursor: Int, isTrailingBlock: Bool = true) -> Int? {
        guard graphemeCursor >= 0, graphemeCursor < totalGraphemes else { return nil }
        let startByte = byteOffsets[graphemeCursor]
        let utf8 = text.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: startByte)
        let firstByte = utf8[startIdx]
        // Fast path: only lines starting with fence/break/setext/indent/container characters can match.
        guard firstByte == 0x60 || firstByte == 0x7E || firstByte == 0x20 || firstByte == 0x3E
            || firstByte == 0x2D || firstByte == 0x2A || firstByte == 0x5F || firstByte == 0x3D else {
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
                let confirmedByNewline = !isTrailingBlock || line.hasNewline
                guard confirmedByNewline else { return nil }
                switch result.kind {
                case .fenceCloser, .fenceOpener, .thematicBreak:
                    let endByte = utf8.distance(from: utf8.startIndex, to: line.end)
                    return graphemeIndex(atByteOffset: endByte)
                case .heading:
                    let b = utf8[result.innerStart]
                    // Setext heading underline (`---` / `===` terminated by `\n`).
                    guard b == 0x2D || b == 0x3D else { return nil }
                    let endByte = utf8.distance(from: utf8.startIndex, to: line.end)
                    return graphemeIndex(atByteOffset: endByte)
                default:
                    return nil
                }
            }
        }
        return nil
    }

    /// If `graphemeCursor` sits at the exact start of a confirmed inline block prefix (`### Title`,
    /// `- Item`, `1. Item`) that has visible content following it on the same line, returns the
    /// grapheme index of the first visible content character so advancing 1 visible grapheme steps
    /// atomically from `""` to `"### T"` / `"- I"` without flashing literal `"###"` or `"-"`.
    func confirmedInlineSyntaxPrefixEndGrapheme(startingAt graphemeCursor: Int) -> Int? {
        guard graphemeCursor >= 0, graphemeCursor < totalGraphemes else { return nil }
        let startByte = byteOffsets[graphemeCursor]
        let utf8 = text.utf8
        let startIdx = utf8.index(utf8.startIndex, offsetBy: startByte)
        let firstByte = utf8[startIdx]
        guard firstByte == 0x23 || firstByte == 0x2D || firstByte == 0x2A || firstByte == 0x2B
            || (firstByte >= 0x30 && firstByte <= 0x39) || firstByte == 0x20 || firstByte == 0x3E else {
            return nil
        }
        let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
        var scanner = MarkdownContainerScanner()
        for idx in lines.indices {
            let line = lines[idx]
            let lineStartByte = utf8.distance(from: utf8.startIndex, to: line.start)
            if lineStartByte > startByte { return nil }
            let prevContainerCount = scanner.containers.count
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            let result = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
            if lineStartByte == startByte {
                if result.kind == .heading, utf8[result.innerStart] == 0x23 {
                    var cursor = result.innerStart
                    while cursor < line.contentEnd, utf8[cursor] == 0x23 {
                        cursor = utf8.index(after: cursor)
                    }
                    while cursor < line.contentEnd, utf8[cursor] == 0x20 || utf8[cursor] == 0x09 {
                        cursor = utf8.index(after: cursor)
                    }
                    guard cursor < line.contentEnd else { return nil }
                    let targetByte = utf8.distance(from: utf8.startIndex, to: cursor)
                    let targetGrapheme = graphemeIndex(atByteOffset: targetByte)
                    return targetGrapheme > graphemeCursor ? targetGrapheme : nil
                }
                if scanner.containers.count > prevContainerCount,
                   case .listItem = scanner.containers.last,
                   result.kind != .blank,
                   result.innerStart < line.contentEnd {
                    let targetByte = utf8.distance(from: utf8.startIndex, to: result.innerStart)
                    let targetGrapheme = graphemeIndex(atByteOffset: targetByte)
                    return targetGrapheme > graphemeCursor ? targetGrapheme : nil
                }
                return nil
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
    /// - lone trailing `\r` (`U+000D`, which merges with an arriving `\n` into 1 `\r\n` grapheme)
    /// - odd trailing Regional Indicator (`U+1F1E6...U+1F1FF`), e.g. `AB🇨` or `🇨🇳🇨`, while keeping
    ///   complete flag pairs (`🇨🇳`) intact.
    /// (Swift `String` enforces valid Unicode scalar sequences and cannot hold lone UTF-16 surrogates.)
    static func trimmingIncompleteTrailingCluster(_ value: String) -> String {
        guard !value.isEmpty else { return value }
        var scalars = value.unicodeScalars
        var changed = false
        while let last = scalars.last {
            if last.value == 0x200D || last.value == 0x200C || last.value == 0x0D {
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
        if last.value == 0x200D || last.value == 0x200C || last.value == 0x0D { return true }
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

    private func trailingProvisionalSyntaxStartByteOffset() -> Int? {
        guard !text.isEmpty, let lastChar = text.last, !lastChar.isNewline else {
            return nil
        }
        let utf8 = text.utf8
        // O(last line) fast reject when the trailing line contains no block-syntax marker byte.
        var scan = utf8.endIndex
        var hasCandidateByte = false
        while scan > utf8.startIndex {
            let prev = utf8.index(before: scan)
            let b = utf8[prev]
            if b == 0x0A || b == 0x0D { break }
            if b == 0x60 || b == 0x7E || b == 0x2D || b == 0x2A || b == 0x5F
                || b == 0x3D || b == 0x23 || b == 0x2B || b == 0x2E || b == 0x29 {
                hasCandidateByte = true
            }
            scan = prev
        }
        guard hasCandidateByte else { return nil }

        let lines = ChatMarkdownBlockSplitter.scanLines(utf8)
        guard let lastLine = lines.last, !lastLine.hasNewline else { return nil }

        var scanner = MarkdownContainerScanner()
        var openFenceBeforeLast: MarkdownContainerScanner.OpenFence?
        var prevContainerCount = 0
        var lastResult: MarkdownContainerScanner.LineResult?
        for idx in lines.indices {
            if idx == lines.count - 1 {
                openFenceBeforeLast = scanner.openFence
                prevContainerCount = scanner.containers.count
            }
            let line = lines[idx]
            let nextRange = (idx + 1 < lines.count) ? lines[idx + 1].contentRange : nil
            lastResult = scanner.advanceLine(in: utf8, range: line.contentRange, nextLineRange: nextRange)
        }
        guard let result = lastResult else { return nil }
        let lastLineStartOffset = utf8.distance(from: utf8.startIndex, to: lastLine.start)

        // 1. Inside an open fenced code block: hold back unterminated provisional closing fence
        //    (`\n   ` / `` / ``` / ```  `) until `\n` confirms `.fenceCloser` or another char confirms code.
        if let fence = openFenceBeforeLast {
            guard result.innerIndent <= 3 else { return nil }
            if result.kind == .fenceCloser {
                return lastLineStartOffset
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
            return lastLineStartOffset
        }

        // 2. Outside an open fence: hold back unterminated provisional block-syntax lines
        //    (` ``` `, ` ```swift `, `---`, `***`, `___`, setext `===`/`---`, empty `#`, empty `-`/`1.`)
        //    until either `\n`/content confirms real syntax or a non-syntax character confirms plain text.
        switch result.kind {
        case .fenceOpener, .thematicBreak:
            return lastLineStartOffset
        case .heading:
            let firstByte = utf8[result.innerStart]
            if firstByte == 0x2D || firstByte == 0x3D {
                return lastLineStartOffset
            }
            if firstByte == 0x23 {
                var cursor = result.innerStart
                while cursor < lastLine.contentEnd, utf8[cursor] == 0x23 {
                    cursor = utf8.index(after: cursor)
                }
                while cursor < lastLine.contentEnd {
                    let b = utf8[cursor]
                    if b != 0x20 && b != 0x09 { return nil }
                    cursor = utf8.index(after: cursor)
                }
                return lastLineStartOffset
            }
            return nil
        case .blank:
            if scanner.containers.count > prevContainerCount,
               case .listItem = scanner.containers.last {
                return lastLineStartOffset
            }
            return nil
        default:
            return nil
        }
    }

    static func isPotentiallyExtensibleTrailingCluster(_ cluster: Substring) -> Bool {
        guard !cluster.isEmpty else { return false }
        // Match UAX #29 GB4 (`LF ÷ Any`) and Windows `StreamingTextReveal`: only hard line breaks
        // (`\n`, `\r\n`) are unconditionally non-extensible; every other trailing cluster (including
        // digits/keycap bases like `1` + U+FE0F + U+20E3, CJK punctuation like `。` + U+FE00,
        // combining bases, emoji, skin tones, ZWJ, unpaired RI, and lone `\r`) waits 1 lookahead cluster.
        if cluster == "\n" || cluster == "\r\n" {
            return false
        }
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
    static let ordinaryTrailingIdleReleaseMs: Double = 100.0
    static let stalledWatchdogTimeoutMs: Double = 500.0

    /// Observable tick state read ONLY by the active streaming `MessageRow`.
    private(set) var activeMessageID: String?
    private(set) var revealedGraphemes: Int = 0
    private(set) var drawProbeRefreshToken: UInt64 = 0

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
    @ObservationIgnored private var isContainerVisible = true
    @ObservationIgnored private var ordinaryTrailingReleased = false
    @ObservationIgnored private var idleSinceLastTextMutationMs: Double = 0
    @ObservationIgnored private var stalledWithBacklogMs: Double = 0
    /// Starts at 1 so the first step is eligible; incremented ONLY by `noteCommittedDraw()` from actual paint passes.
    @ObservationIgnored private(set) var committedDrawFrame: UInt64 = 1
    /// Enabled in production so CADisplayLink / fallback Timer drives frames automatically;
    /// deterministic frame-by-frame tests may set `false` to step synchronously while still gating
    /// strictly on real `StreamingDrawCommitProbe.DrawCommitProbeView.draw(_:)` commits.
    @ObservationIgnored var autoDriveTimerEnabled: Bool = true

    // Display-linked frame driver (uses native macOS 14+ CADisplayLink when hosted in an unoccluded
    // screen window, with a 40 ms liveness watchdog + 60 Hz RunLoop Timer fallback for occluded/headless windows).
    @ObservationIgnored private weak var hostView: NSView?
    @ObservationIgnored private var displayLink: CADisplayLink?
    @ObservationIgnored private var displayLinkWatchdog: Task<Void, Never>?
    @ObservationIgnored private var fallbackTimer: Timer?
    @ObservationIgnored private var idleReleaseTask: Task<Void, Never>?
    @ObservationIgnored private var stalledWatchdogTask: Task<Void, Never>?
    @ObservationIgnored private var lastTickTimestamp: CFTimeInterval?

    deinit {
        displayLink?.invalidate()
        displayLinkWatchdog?.cancel()
        fallbackTimer?.invalidate()
        idleReleaseTask?.cancel()
        stalledWatchdogTask?.cancel()
    }

    private var effectiveRowVisible: Bool {
        isStreamingRowVisible && isContainerVisible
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
        safeRevealableGraphemes(releaseOrdinaryTrailing: ordinaryTrailingReleased)
    }

    private func safeRevealableGraphemes(releaseOrdinaryTrailing: Bool) -> Int {
        guard !textBuffers.isEmpty else { return 0 }
        let trailingIdx = trailingVisibleTextBufferIndex
        guard trailingIdx >= 0 else { return 0 }
        var total = 0
        for i in textBuffers.indices {
            if i == trailingIdx && !hasTrailingVisibleNonTextBlock {
                total += textBuffers[i].safeRevealableCount(
                    streaming: true,
                    releaseOrdinaryTrailing: releaseOrdinaryTrailing
                )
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
              effectiveRowVisible,
              !isInspectionActive else {
            return false
        }
        let safe = safeRevealableGraphemes
        guard pacer.revealedGraphemes < safe else { return false }
        return leadingWhitespaceEndIfNoVisibleContentYet(safeTarget: safe) < safe
    }

    func attach(to view: NSView?) {
        guard let view else {
            hostView = nil
            stopDriver()
            return
        }
        let wasDetached = (hostView == nil)
        let viewChanged = hostView !== view
        hostView = view
        if wasDetached {
            // Re-attaching after Session Island collapse/expand must re-arm draw commit and restart driver (M-C2).
            if committedDrawFrame <= pacer.lastAdvanceDrawFrame {
                committedDrawFrame = pacer.lastAdvanceDrawFrame + 1
            }
            drawProbeRefreshToken &+= 1
        }
        if viewChanged && isDriverRunning {
            stopDriver()
        }
        startDriverIfNeeded()
        scheduleIdleReleaseIfNeeded()
    }

    func detach() {
        hostView = nil
        stopDriver()
        cancelLivenessTimers()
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
        let wasEffective = effectiveRowVisible
        guard isStreamingRowVisible != visible else { return }
        isStreamingRowVisible = visible
        handleEffectiveVisibilityChanged(wasVisible: wasEffective, isVisible: effectiveRowVisible)
    }

    /// Tracks container visibility (Session Island collapse/expand, Inbox overlay opacity, window visibility) (M-C2).
    func setContainerVisible(_ visible: Bool) {
        let wasEffective = effectiveRowVisible
        guard isContainerVisible != visible else { return }
        isContainerVisible = visible
        handleEffectiveVisibilityChanged(wasVisible: wasEffective, isVisible: effectiveRowVisible)
    }

    private func handleEffectiveVisibilityChanged(wasVisible: Bool, isVisible: Bool) {
        guard wasVisible != isVisible else { return }
        stalledWithBacklogMs = 0
        if !isVisible {
            // Spec §5.7: completely offscreen content accumulates silently with zero frame animation.
            stopDriver()
            cancelLivenessTimers()
            if activeMessageID != nil {
                let target = sanitizedDisplayedGraphemes
                pacer.flush(to: target)
                if revealedGraphemes != target {
                    revealedGraphemes = target
                }
            }
        } else {
            // Spec §5.7: offscreen -> onscreen reveals accumulated text immediately (no replay),
            // re-arms the draw probe (e.g. Inbox opacity 0 -> 1), and resumes single-grapheme pacing for new input.
            if activeMessageID != nil {
                let target = sanitizedDisplayedGraphemes
                if pacer.revealedGraphemes < target {
                    pacer.flush(to: target)
                    if revealedGraphemes != target {
                        revealedGraphemes = target
                    }
                }
                if committedDrawFrame <= pacer.lastAdvanceDrawFrame {
                    committedDrawFrame = pacer.lastAdvanceDrawFrame + 1
                }
                drawProbeRefreshToken &+= 1
            }
            startDriverIfNeeded()
            scheduleIdleReleaseIfNeeded()
        }
    }

    func setReducedMotion(_ reduced: Bool) {
        guard isReducedMotion != reduced else { return }
        isReducedMotion = reduced
        if reduced {
            stopDriver()
            cancelLivenessTimers()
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
            scheduleIdleReleaseIfNeeded()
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
        cancelLivenessTimers()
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
            scheduleIdleReleaseIfNeeded()
        }
    }

    /// One-shot inspection flush (e.g., expanding an inline card or opening an attachment) without
    /// permanently pinning subsequent future appends to instant flush.
    func flushCurrentSnapshot(messageID: String) {
        guard activeMessageID == messageID else { return }
        stopDriver()
        cancelLivenessTimers()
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
            cancelLivenessTimers()
            scope = nextScope
            seededCurrentScope = false
            knownMessageIDs.removeAll(keepingCapacity: true)
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers.removeAll(keepingCapacity: true)
            hasTrailingVisibleNonTextBlock = false
            ordinaryTrailingReleased = false
            idleSinceLastTextMutationMs = 0
            stalledWithBacklogMs = 0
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
            cancelLivenessTimers()
            knownMessageIDs.formUnion(currentMessageIDs)
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers.removeAll(keepingCapacity: true)
            hasTrailingVisibleNonTextBlock = false
            ordinaryTrailingReleased = false
            idleSinceLastTextMutationMs = 0
            stalledWithBacklogMs = 0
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
            // M-C4: Preserve reveal cursor across live -> persisted ID swap sharing a displayed prefix.
            let carriedPrefix: String?
            if activeMessageID != nil, pacer.revealedGraphemes > 0 {
                let displayed = Self.combinedPrefixText(buffers: textBuffers, budget: pacer.revealedGraphemes)
                let nextCombined = textBlocks.joined()
                if !displayed.isEmpty, nextCombined.utf8.starts(with: displayed.utf8) {
                    carriedPrefix = displayed
                } else {
                    carriedPrefix = nil
                }
            } else {
                carriedPrefix = nil
            }

            stopDriver()
            cancelLivenessTimers()
            activeInspectionMessageID = nil
            activeInspectionDepth = 0
            textBuffers = textBlocks.map { ChatGraphemeBuffer($0) }
            hasTrailingVisibleNonTextBlock = trailingNonTextVisible
            ordinaryTrailingReleased = false
            idleSinceLastTextMutationMs = 0
            stalledWithBacklogMs = 0

            // Spec §5.7:
            // - Existing history / opening an already-streaming thread -> show snapshot immediately (no replay),
            //   crediting only the actually displayed sanitized count so held-back lone RIs never burst next.
            // - Live -> persisted ID swap sharing a displayed prefix -> carry over revealed cursor (M-C4).
            // - Newly arrived active assistant message in an open conversation -> start cursor at 0!
            // - Reduced motion or completely offscreen -> show sanitized snapshot immediately.
            let shouldStartAtFull = isInitialLoadOfScope
                || wasAlreadyKnownInScope
                || isReducedMotion
                || !effectiveRowVisible
            let initialCount: Int
            if shouldStartAtFull {
                initialCount = sanitizedDisplayedGraphemes
            } else if let carriedPrefix {
                initialCount = min(sanitizedDisplayedGraphemes, ChatGraphemeBuffer(carriedPrefix).totalGraphemes)
            } else {
                initialCount = 0
            }
            pacer.reset(to: initialCount)
            committedDrawFrame = 1
            activeMessageID = streamingID
            if revealedGraphemes != initialCount {
                revealedGraphemes = initialCount
            }
            startDriverIfNeeded()
            scheduleIdleReleaseIfNeeded()
            return
        }

        // Same active streaming message: check append vs non-append rewrite/shrink.
        let textChanged = textBlocks.count != textBuffers.count
            || zip(textBlocks, textBuffers).contains { $0 != $1.text }
        hasTrailingVisibleNonTextBlock = trailingNonTextVisible
        let isPureAppend = updateBuffers(with: textBlocks)
        if textChanged {
            ordinaryTrailingReleased = false
            idleSinceLastTextMutationMs = 0
        }
        if !isPureAppend
            || isReducedMotion
            || !effectiveRowVisible
            || isInspectionActive {
            stopDriver()
            cancelLivenessTimers()
            stalledWithBacklogMs = 0
            let target = sanitizedDisplayedGraphemes
            pacer.flush(to: target)
            if revealedGraphemes != target {
                revealedGraphemes = target
            }
            return
        }

        // If cursor is currently parked right at the start of a newly confirmed invisible line-level
        // syntax delimiter (closing/opening code fence, thematic break, setext underline), advance
        // cleanly without flashing literal delimiters.
        skipConfirmedInvisibleSyntaxIfAtBoundary()

        startDriverIfNeeded()
        scheduleIdleReleaseIfNeeded()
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
        if isInspectionActive || isReducedMotion || !effectiveRowVisible {
            return Self.sanitizingStreamingTail(of: message)
        }
        if currentActive != message.id {
            // M-C4: Live -> persisted ID swap pre-ingest must preserve displayed prefix without flashing blank!
            if currentActive != nil, budget > 0 {
                let oldPrefix = Self.combinedPrefixText(buffers: textBuffers, budget: budget)
                let incomingCombined = Self.extractTextBlocks(from: message).joined()
                if !oldPrefix.isEmpty, incomingCombined.utf8.starts(with: oldPrefix.utf8) {
                    return Self.sliceMessage(message, toGraphemes: budget, buffers: [], streaming: true)
                }
            }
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
    /// Returns the number of visible graphemes revealed on this frame (strictly `0` or `1`, or `> 0`
    /// only when the 500 ms liveness watchdog flushes a stalled backlog).
    @discardableResult
    func stepFrame(elapsedMs: Double, framePeriodMs: Double, drawFrame: UInt64? = nil) -> Int {
        guard activeMessageID != nil,
              !isReducedMotion,
              effectiveRowVisible,
              !isInspectionActive else {
            stopDriver()
            cancelLivenessTimers()
            return 0
        }

        // Spec §5.7: ordinary trailing clusters release after 100 ms idle with no new bytes arriving.
        if !ordinaryTrailingReleased {
            idleSinceLastTextMutationMs += max(0.0, elapsedMs)
            if idleSinceLastTextMutationMs >= Self.ordinaryTrailingIdleReleaseMs {
                ordinaryTrailingReleased = true
            }
        }

        let safeTarget = safeRevealableGraphemes
        // M-C1: Leading whitespace before any visible text must not spend the first draw gate
        // or render a whitespace-only bubble before the first visible grapheme reaches credit >= 1.
        let leadingWsEnd = leadingWhitespaceEndIfNoVisibleContentYet(safeTarget: safeTarget)
        let leadingWsSkip = max(0, leadingWsEnd - pacer.revealedGraphemes)
        if leadingWsSkip > 0 && leadingWsEnd >= safeTarget {
            // Only whitespace exists so far; wait for the first visible grapheme without spending the draw gate.
            stalledWithBacklogMs = 0
            stopDriver()
            scheduleIdleReleaseIfNeeded()
            return 0
        }
        // Skip over any confirmed zero-visible-text line-level syntax delimiter (opening/closing code
        // fence, thematic break, or setext underline) right at the cursor boundary before spending
        // our 1-visible-grapheme budget.
        if leadingWsSkip == 0 {
            skipConfirmedInvisibleSyntaxIfAtBoundary()
        }

        let frameID = drawFrame ?? committedDrawFrame
        let effectiveSafeTarget = max(pacer.revealedGraphemes, safeTarget - leadingWsSkip)
        let delta = pacer.stepFrame(
            safeTargetGraphemes: effectiveSafeTarget,
            elapsedMs: elapsedMs,
            framePeriodMs: framePeriodMs,
            drawFrame: frameID
        )
        if delta > 0 {
            stalledWithBacklogMs = 0
            let firstVisibleCursor: Int
            if leadingWsSkip > 0 {
                // Atomically include the skipped leading whitespace plus the first visible grapheme.
                pacer.skipInvisibleSyntax(to: min(safeTarget, leadingWsEnd + 1))
                firstVisibleCursor = leadingWsEnd
            } else {
                firstVisibleCursor = pacer.revealedGraphemes - 1
            }
            // If that 1-grapheme step just landed on the first byte of a confirmed inline block prefix
            // (`### Title`, `- Item`, `1. Item`), step atomically past the invisible prefix to include
            // the first visible character (`### T`, `- I`) so literal `#`/`-` never flash!
            advancePastConfirmedInlineSyntaxPrefixIfNeeded(previousCursor: firstVisibleCursor)
            skipConfirmedInvisibleSyntaxIfAtBoundary()
            revealedGraphemes = pacer.revealedGraphemes
            rescheduleStalledWatchdogIfNeeded()
        } else if pacer.revealedGraphemes < effectiveSafeTarget {
            // Spec §5.7 liveness watchdog: flush backlog if stalled for >= 500 ms while visible.
            stalledWithBacklogMs += max(0.0, elapsedMs)
            if stalledWithBacklogMs >= Self.stalledWatchdogTimeoutMs {
                flushStalledWatchdog()
            }
        } else {
            stalledWithBacklogMs = 0
        }
        if !hasPendingReveal {
            stopDriver()
            stalledWatchdogTask?.cancel()
            stalledWatchdogTask = nil
            scheduleIdleReleaseIfNeeded()
        }
        return delta
    }

    private func hasRevealedAnyVisibleText() -> Bool {
        var remaining = pacer.revealedGraphemes
        guard remaining > 0 else { return false }
        for buf in textBuffers {
            let take = min(remaining, buf.totalGraphemes)
            if !buf.isAllWhitespace(upToGrapheme: take) {
                return true
            }
            remaining -= take
            if remaining <= 0 { break }
        }
        return false
    }

    private func leadingWhitespaceEndIfNoVisibleContentYet(safeTarget: Int) -> Int {
        guard !hasRevealedAnyVisibleText(), pacer.revealedGraphemes < safeTarget else {
            return pacer.revealedGraphemes
        }
        var target = pacer.revealedGraphemes
        var offset = 0
        for buf in textBuffers {
            let bufEnd = offset + buf.totalGraphemes
            if target < bufEnd {
                let localStart = max(0, target - offset)
                let localLimit = min(buf.totalGraphemes, safeTarget - offset)
                let wsEnd = buf.leadingWhitespaceEndGrapheme(startingAt: localStart, limit: localLimit)
                target = offset + wsEnd
                if wsEnd < buf.totalGraphemes || target >= safeTarget {
                    break
                }
            }
            offset = bufEnd
        }
        return target
    }

    private static func combinedPrefixText(buffers: [ChatGraphemeBuffer], budget: Int) -> String {
        guard budget > 0, !buffers.isEmpty else { return "" }
        var remaining = budget
        var result = ""
        for buf in buffers {
            guard remaining > 0 else { break }
            let take = min(remaining, buf.totalGraphemes)
            result += buf.prefix(graphemes: take, sanitizeTrailingCluster: true)
            remaining -= take
        }
        return result
    }

    private func flushStalledWatchdog() {
        stalledWithBacklogMs = 0
        stalledWatchdogTask?.cancel()
        stalledWatchdogTask = nil
        let target = safeRevealableGraphemes
        if target > pacer.revealedGraphemes {
            pacer.flush(to: target)
            if committedDrawFrame <= pacer.lastAdvanceDrawFrame {
                committedDrawFrame = pacer.lastAdvanceDrawFrame + 1
            }
            if revealedGraphemes != target {
                revealedGraphemes = target
            }
        }
        stopDriver()
    }

    private func cancelLivenessTimers() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        stalledWatchdogTask?.cancel()
        stalledWatchdogTask = nil
    }

    private func scheduleIdleReleaseIfNeeded() {
        idleReleaseTask?.cancel()
        idleReleaseTask = nil
        guard autoDriveTimerEnabled,
              activeMessageID != nil,
              !ordinaryTrailingReleased,
              effectiveRowVisible,
              !isReducedMotion,
              !isInspectionActive else { return }
        let strictSafe = safeRevealableGraphemes(releaseOrdinaryTrailing: false)
        let relaxedSafe = safeRevealableGraphemes(releaseOrdinaryTrailing: true)
        guard relaxedSafe > strictSafe else { return }
        let expectedID = activeMessageID
        let expectedTotal = totalAuthoritativeGraphemes
        idleReleaseTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int64(Self.ordinaryTrailingIdleReleaseMs))) } catch { return }
            guard !Task.isCancelled, let self,
                  self.activeMessageID == expectedID,
                  self.totalAuthoritativeGraphemes == expectedTotal,
                  self.effectiveRowVisible,
                  !self.isReducedMotion,
                  !self.isInspectionActive else { return }
            self.idleReleaseTask = nil
            self.ordinaryTrailingReleased = true
            self.startDriverIfNeeded()
        }
    }

    private func rescheduleStalledWatchdogIfNeeded() {
        stalledWatchdogTask?.cancel()
        stalledWatchdogTask = nil
        guard autoDriveTimerEnabled, hasPendingReveal else { return }
        let expectedID = activeMessageID
        let expectedRevealed = revealedGraphemes
        stalledWatchdogTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int64(Self.stalledWatchdogTimeoutMs))) } catch { return }
            guard !Task.isCancelled, let self,
                  self.activeMessageID == expectedID,
                  self.revealedGraphemes == expectedRevealed,
                  self.hasPendingReveal else { return }
            self.flushStalledWatchdog()
        }
    }

    private func advancePastConfirmedInlineSyntaxPrefixIfNeeded(previousCursor: Int) {
        var offset = 0
        for buf in textBuffers {
            let localPrev = previousCursor - offset
            if localPrev >= 0 && localPrev < buf.totalGraphemes {
                if let prefixEndLocal = buf.confirmedInlineSyntaxPrefixEndGrapheme(startingAt: localPrev) {
                    // Advance to `prefixEndLocal + 1` (the first visible content char after the prefix)
                    // clamped within `safeRevealableGraphemes`.
                    let targetGlobal = min(safeRevealableGraphemes, offset + prefixEndLocal + 1)
                    if targetGlobal > pacer.revealedGraphemes {
                        pacer.skipInvisibleSyntax(to: targetGlobal)
                    }
                }
                return
            }
            offset += buf.totalGraphemes
        }
    }

    /// If the current cursor sits at the exact start of a confirmed zero-visible-text line-level
    /// syntax delimiter (opening/closing fence, thematic break, or setext underline), advances past
    /// that syntax without flashing literal delimiters or bursting visible characters.
    private func skipConfirmedInvisibleSyntaxIfAtBoundary() {
        let trailingVisibleIdx = trailingVisibleTextBufferIndex
        var safetyPasses = 0
        while safetyPasses < 8 {
            safetyPasses += 1
            var advanced = false
            var offset = 0
            for (bufIdx, buf) in textBuffers.enumerated() {
                let localCursor = pacer.revealedGraphemes - offset
                if localCursor >= 0 && localCursor < buf.totalGraphemes {
                    let isTrailing = !hasTrailingVisibleNonTextBlock && bufIdx >= trailingVisibleIdx
                    if let endLocal = buf.confirmedInvisibleSyntaxLineEndGrapheme(
                        startingAt: localCursor,
                        isTrailingBlock: isTrailing
                    ) {
                        let targetGlobal = min(safeRevealableGraphemes, offset + endLocal)
                        if targetGlobal > pacer.revealedGraphemes {
                            pacer.skipInvisibleSyntax(to: targetGlobal)
                            if revealedGraphemes != pacer.revealedGraphemes {
                                revealedGraphemes = pacer.revealedGraphemes
                            }
                            advanced = true
                        }
                    }
                    break
                }
                offset += buf.totalGraphemes
            }
            if !advanced { break }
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
        guard autoDriveTimerEnabled, hasPendingReveal else { return }
        if stalledWatchdogTask == nil {
            rescheduleStalledWatchdogIfNeeded()
        }
        guard !isDriverRunning else { return }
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
    var refreshToken: UInt64 = 0
    let onCommittedDraw: (_ scope: ChatTranscriptScope?, _ messageID: String, _ cursor: Int) -> Void

    func makeNSView(context: Context) -> DrawCommitProbeView {
        let view = DrawCommitProbeView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        view.onDraw = onCommittedDraw
        view.drawnScope = scope
        view.drawnMessageID = messageID
        view.drawnCursor = cursor
        view.drawnRefreshToken = refreshToken
        return view
    }

    func updateNSView(_ nsView: DrawCommitProbeView, context: Context) {
        nsView.onDraw = onCommittedDraw
        if nsView.drawnScope != scope
            || nsView.drawnMessageID != messageID
            || nsView.drawnCursor != cursor
            || nsView.drawnRefreshToken != refreshToken {
            nsView.drawnScope = scope
            nsView.drawnMessageID = messageID
            nsView.drawnCursor = cursor
            nsView.drawnRefreshToken = refreshToken
            nsView.needsDisplay = true
            nsView.layer?.setNeedsDisplay()
        }
    }

    final class DrawCommitProbeView: NSView {
        var onDraw: ((_ scope: ChatTranscriptScope?, _ messageID: String, _ cursor: Int) -> Void)?
        var drawnScope: ChatTranscriptScope?
        var drawnMessageID: String = ""
        var drawnCursor: Int = -1
        var drawnRefreshToken: UInt64 = 0

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        required init?(coder: NSCoder) {
            super.init(coder: coder)
            layerContentsRedrawPolicy = .onSetNeedsDisplay
        }

        override var intrinsicContentSize: NSSize { NSSize(width: 1, height: 1) }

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
