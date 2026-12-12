import XCTest
@testable import Kite

private final class AliasTestSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: Data] = [:]

    func read(name: String) -> Data? { lock.withLock { values[name] } }
    func write(name: String, value: Data) { lock.withLock { values[name] = value } }
}

private final class AliasTestObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

final class HostAliasTests: XCTestCase {
    @MainActor
    func testAliasUsesSavedHostIDAndKeepsAddressSearchable() async throws {
        let suite = "KiteTests.HostAliases.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let core = try KiteCore(secretStore: AliasTestSecrets(), observer: AliasTestObserver())
        try await core.initialize(dataDirectory: directory.path, deviceName: "Kite alias test",
                                  legacy: LegacyData(source: "alias-test", host: nil, trustedKeys: []))
        let initialized = try core.snapshot()
        XCTAssertTrue(initialized.initialized)
        XCTAssertFalse(initialized.deviceId.isEmpty)
        let deviceKey = try XCTUnwrap(initialized.deviceKey)
        XCTAssertTrue(deviceKey.publicKeyOpenssh.hasPrefix("ssh-ed25519 "))
        XCTAssertTrue(deviceKey.fingerprint.hasPrefix("SHA256:"))
        let model = ClientModel(defaults: defaults, core: core)
        let draft = HostRecord(id: "", host: "192.0.2.45", port: 2222, username: "fixture",
                               terminalPath: "/opt/fixture/herdr", streamHost: "198.51.100.4", sunshinePort: 48200)

        let added = await model.save(draft, alias: "  Studio Mac \n")
        XCTAssertTrue(added)
        let initial = try core.snapshot()
        let host = try XCTUnwrap(initial.hosts.first)
        XCTAssertFalse(host.id.isEmpty)
        var expectedHost = draft
        expectedHost.id = host.id
        XCTAssertEqual(host, expectedHost)
        XCTAssertNil(model.hostAlias(for: draft.id))
        XCTAssertEqual(model.displayName(for: host), "Studio Mac")
        XCTAssertTrue(model.hostMatches(host, query: "STUDIO"))
        XCTAssertTrue(model.hostMatches(host, query: "192.0.2"))

        let reloadedDefaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let reloaded = ClientModel(defaults: reloadedDefaults, core: core)
        let editor = HostDraft(host, alias: reloaded.hostAlias(for: host.id))
        XCTAssertEqual(editor.alias, "Studio Mac")
        XCTAssertEqual(editor.address, draft.host)
        var other = host
        other.id = "distinct-fixture-host-id"
        XCTAssertEqual(reloaded.displayName(for: other), host.host)
        XCTAssertFalse(reloaded.hostMatches(other, query: "STUDIO"))

        var invalid = host
        invalid.port = 0
        let rejected = await reloaded.save(invalid, alias: "Rejected alias")
        XCTAssertFalse(rejected)
        XCTAssertEqual(reloaded.displayName(for: host), "Studio Mac")
        XCTAssertEqual(ClientModel(defaults: defaults, core: core).displayName(for: host), "Studio Mac")

        let cleared = await reloaded.save(host, alias: " \t\n")
        XCTAssertTrue(cleared)
        XCTAssertNil(reloaded.hostAlias(for: host.id))
        let after = ClientModel(defaults: defaults, core: core)
        XCTAssertNil(after.hostAlias(for: host.id))
        XCTAssertEqual(after.displayName(for: host), draft.host)
        XCTAssertFalse(after.hostMatches(host, query: "STUDIO"))
        XCTAssertTrue(after.hostMatches(host, query: "192.0.2"))
        let final = try core.snapshot()
        XCTAssertEqual(final.hosts, initial.hosts)
        XCTAssertEqual(final.selectedHost, initial.selectedHost)
        XCTAssertEqual(final.hostConnections, initial.hostConnections)
        XCTAssertEqual(final.conversationContext, initial.conversationContext)
    }
}
