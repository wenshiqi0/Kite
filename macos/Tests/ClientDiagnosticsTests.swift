import SwiftUI
import XCTest
@testable import Kite

private final class DiagnosticsSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Diagnostic fixtures must not create identities")
    }
}

private final class DiagnosticsObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

final class ClientDiagnosticsTests: XCTestCase {
    @MainActor
    func testRepeatedFailureKeepsDesktopLayoutAndStaysDismissed() async throws {
        let core = try KiteCore(secretStore: DiagnosticsSecrets(), observer: DiagnosticsObserver())
        let model = ClientModel(core: core)
        var state = try core.snapshot()
        state.initialized = true
        state.selectedHost = "diagnostics-fixture"
        state.connection = .connected
        state.desktop.status = .streaming
        state.desktop.width = 1920
        state.desktop.height = 1080
        model.accept(state)

        let size = NSSize(width: 780, height: 520)
        let content = NSHostingView(rootView: DesktopWindow(model: model))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        window.orderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(100))
        content.layoutSubtreeIfNeeded()
        let canvas = try XCTUnwrap(model.media.presenter.view)
        let originalFrame = canvas.convert(canvas.bounds, to: content)
        XCTAssertGreaterThan(originalFrame.height, 0)
        XCTAssertNil(model.diagnostic)

        let failure = FailureInfo(kind: .invalidConfiguration, details: "missing field `terminal_id`",
                                  username: "", trustedFingerprint: "", presentedFingerprint: "")
        state.failure = failure
        for _ in 0..<2 {
            state.revision += 1
            model.accept(state)
            try await Task.sleep(for: .milliseconds(100))
            content.layoutSubtreeIfNeeded()
            XCTAssertEqual(canvas.convert(canvas.bounds, to: content), originalFrame)
        }

        let diagnostic = try XCTUnwrap(model.diagnostic)
        XCTAssertEqual(diagnostic.details, failure.details)
        model.dismissDiagnostic(diagnostic)
        state.revision += 1
        model.accept(state)
        XCTAssertNil(model.diagnostic)
        XCTAssertEqual(model.snapshot?.failure, failure)

        state.revision += 1
        state.failure = nil
        model.accept(state)
        state.revision += 1
        state.failure = failure
        model.accept(state)
        XCTAssertEqual(model.diagnostic?.details, failure.details)
    }

    @MainActor
    func testDismissalFromOtherHostKeepsCurrentFailureAndRetry() throws {
        let core = try KiteCore(secretStore: DiagnosticsSecrets(), observer: DiagnosticsObserver())
        let model = ClientModel(core: core)
        var state = try core.snapshot()
        state.selectedHost = "first"
        state.failure = FailureInfo(kind: .agentStart, details: "agent start failed", username: "",
                                    trustedFingerprint: "", presentedFingerprint: "")
        model.accept(state)
        let first = try XCTUnwrap(model.diagnostic)

        state.revision += 1
        state.selectedHost = "second"
        model.accept(state)
        model.dismissDiagnostic(first)
        let second = try XCTUnwrap(model.diagnostic)
        XCTAssertNotEqual(first, second)
        model.dismissDiagnostic(second)
        XCTAssertNil(model.diagnostic)
        XCTAssertEqual(model.snapshot?.failure?.kind, .agentStart)
    }
}
