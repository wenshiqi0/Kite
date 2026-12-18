import XCTest
@testable import Kite

@MainActor
private final class PasteFixture {
    enum Call: Equatable {
        case read
        case write(String, String)
        case key(Int16, Bool, UInt8)
        case release
    }

    enum Failure: Error { case write }

    let clipboard = DesktopClipboardPaste()
    var hostId = "first-host"
    var streamGeneration: UInt64 = 1
    var focused = true
    var text: String? = "fixture"
    var rejectedKeyUp: Int16?
    let writeStarted = XCTestExpectation(description: "Clipboard write started")
    private(set) var calls: [Call] = []
    private var writer: CheckedContinuation<ClipboardPlatformInfo, Error>?
    lazy var input = RemoteInput(
        sendKey: { [unowned self] _, key, down, modifiers in
            calls.append(.key(key, down, modifiers))
            return down || rejectedKeyUp != key
        },
        releaseInput: { [unowned self] _ in calls.append(.release) }
    )

    init() {
        input.handle = 23
        input.enabled = true
    }

    private var currentTarget: DesktopClipboardPaste.Target? {
        guard focused, input.enabled else { return nil }
        return DesktopClipboardPaste.Target(
            hostId: hostId, mediaHandle: input.handle, streamGeneration: streamGeneration,
            inputGeneration: input.generation
        )
    }

    func request() -> Bool {
        clipboard.request(
            currentTarget: { [unowned self] in currentTarget },
            readText: { calls.append(.read); return text },
            write: { [unowned self] host, text in
                calls.append(.write(host, text))
                return try await withCheckedThrowingContinuation { continuation in
                    writer = continuation
                    writeStarted.fulfill()
                }
            },
            send: { [unowned self] _, platform in input.paste(platform) }
        )
    }

    func finishWrite(_ result: Result<ClipboardPlatformInfo, Error>) async {
        let task = clipboard.pending
        writer?.resume(with: result)
        writer = nil
        await task?.value
    }
}

final class DesktopParityTests: XCTestCase {
    @MainActor
    func testNetworkReportsAvailabilityAndEachRouteOnce() {
        var reports: [Bool] = []
        let monitor = ConnectionNetworkMonitor<String> { reports.append($0) }
        monitor.update(availableRoute: nil)
        monitor.update(availableRoute: nil)
        monitor.update(availableRoute: "wifi")
        monitor.update(availableRoute: "wifi")
        monitor.update(availableRoute: "ethernet")
        monitor.update(availableRoute: "ethernet")
        monitor.update(availableRoute: nil)
        monitor.update(availableRoute: "ethernet")
        monitor.stop()
        monitor.update(availableRoute: nil)
        XCTAssertEqual(reports, [false, true, true, false, true])
    }

    @MainActor
    func testExplicitPasteWaitsForClipboardWriteAndCoalescesPendingRequests() async {
        let fixture = PasteFixture()
        XCTAssertTrue(fixture.request())
        await fulfillment(of: [fixture.writeStarted], timeout: 1)
        XCTAssertTrue(fixture.request())
        XCTAssertEqual(fixture.calls, [.read, .write("first-host", "fixture")])
        await fixture.finishWrite(.success(.macos))
        XCTAssertEqual(fixture.calls, [
            .read, .write("first-host", "fixture"),
            .key(0x5B, true, 0), .key(0x56, true, 8),
            .key(0x56, false, 8), .key(0x5B, false, 0)
        ])
        XCTAssertNil(fixture.clipboard.pending)
    }

    @MainActor
    func testLateWriteCannotPasteAfterHostStreamFocusOrPreferenceChanges() async {
        let changes: [(PasteFixture) -> Void] = [
            { $0.hostId = "other-host" },
            { $0.streamGeneration += 1 },
            { $0.focused = false },
            {
                $0.input.enabled = false
                $0.input.enabled = true
            },
            { $0.clipboard.invalidate() }
        ]
        for change in changes {
            let fixture = PasteFixture()
            XCTAssertTrue(fixture.request())
            await fulfillment(of: [fixture.writeStarted], timeout: 1)
            change(fixture)
            let beforeWriteFinished = fixture.calls
            await fixture.finishWrite(.success(.linux))
            XCTAssertEqual(fixture.calls, beforeWriteFinished)
        }
    }

    @MainActor
    func testUnavailableAndOversizedTextAndWriteFailureSendNoShortcut() async {
        let fixture = PasteFixture()
        fixture.focused = false
        XCTAssertFalse(fixture.request())
        XCTAssertTrue(fixture.calls.isEmpty)

        fixture.focused = true
        fixture.text = nil
        XCTAssertFalse(fixture.request())
        fixture.text = String(repeating: "汉", count: 256 * 1024 / 3 + 1)
        XCTAssertFalse(fixture.request())
        XCTAssertEqual(fixture.calls, [.read, .read])

        fixture.text = ""
        XCTAssertTrue(fixture.request())
        await fulfillment(of: [fixture.writeStarted], timeout: 1)
        await fixture.finishWrite(.failure(PasteFixture.Failure.write))
        XCTAssertEqual(fixture.calls, [.read, .read, .read, .write("first-host", "")])
        XCTAssertNil(fixture.clipboard.pending)
    }

    @MainActor
    func testExplicitPasteWaitsForEarlierMirrorAndDefersOtherMirrors() async {
        let fixture = PasteFixture()
        let syncStarted = XCTestExpectation(description: "Clipboard mirror started")
        let (gate, finishSync) = AsyncStream<Void>.makeStream()
        let synchronization = Task {
            await fixture.clipboard.synchronize {
                syncStarted.fulfill()
                for await _ in gate {}
            }
        }
        await fulfillment(of: [syncStarted], timeout: 1)
        XCTAssertTrue(fixture.request())
        await fixture.clipboard.synchronize { XCTFail("A mirror ran during explicit paste") }
        XCTAssertEqual(fixture.calls, [.read])
        finishSync.finish()
        await synchronization.value
        await fulfillment(of: [fixture.writeStarted], timeout: 1)
        await fixture.finishWrite(.success(.linux))
        XCTAssertEqual(fixture.calls, [
            .read, .write("first-host", "fixture"),
            .key(0xA2, true, 0), .key(0x56, true, 2),
            .key(0x56, false, 2), .key(0xA2, false, 0)
        ])
    }

    @MainActor
    func testLinuxPasteSuspendsHeldCommandAndRestoresIt() {
        let fixture = PasteFixture()
        fixture.input.modifier(0x5B, down: true, mask: 8, modifiers: 8)
        fixture.input.paste(.linux)
        fixture.input.modifier(0x5B, down: false, mask: 8, modifiers: 0)
        XCTAssertEqual(fixture.calls, [
            .key(0x5B, true, 8), .key(0x5B, false, 0),
            .key(0xA2, true, 0), .key(0x56, true, 2),
            .key(0x56, false, 2), .key(0xA2, false, 0),
            .key(0x5B, true, 8), .key(0x5B, false, 0)
        ])
    }

    @MainActor
    func testPasteReleasesKeysWhenTransportRejectsPartOfChord() {
        let fixture = PasteFixture()
        fixture.rejectedKeyUp = 0x56
        fixture.input.paste(.linux)
        XCTAssertEqual(fixture.calls, [.key(0xA2, true, 0), .key(0x56, true, 2), .key(0x56, false, 2), .release])
    }
}
