import Foundation
import Security
import CryptoKit

/// The immutable component owns Keychain access across app updates.
///
/// Secrets are cached in memory per `DeviceKeyStore` instance with a finite monotonic TTL
/// (default 5 minutes) to avoid spawning the helper on every 30-second reconnect retry while
/// bounding staleness after external Keychain deletions or rotations. Call `invalidate(name:)`
/// or `invalidateAll()` for immediate invalidation. Note that `KiteCore` snapshots the displayed
/// `DeviceKey` (`public_key` / `fingerprint`) once during `initialize()`, so full UI and SSH
/// identity rotation still requires restarting `Kite.app`.
final class DeviceKeyStore: SecretStore, @unchecked Sendable {
    static var defaultHelperURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.wenshiqi0.kite.mac/native/KiteKeychainHelper-v1")
    }

    static let defaultCacheTTL: TimeInterval = 300

    private static let allowedNames: Set<String> = ["ssh-ed25519", "sunshine-identity"]
    private static let secretLimit = 64 * 1024
    private static let stderrCaptureLimit = 16 * 1024

    private struct CacheEntry: Sendable {
        let data: Data
        let expiresAt: TimeInterval
    }

    private let helper: URL
    private let validate: @Sendable (URL) throws -> Void
    private let timeout: TimeInterval
    private let cacheTTL: TimeInterval
    private let now: @Sendable () -> TimeInterval
    // Lock ordering: always acquire ioLock before cacheLock, and never call invoke(...) while holding cacheLock.
    private let ioLock = NSLock()
    private let cacheLock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    private var keyGenerations: [String: UInt64] = [:]

    init(
        helper: URL = DeviceKeyStore.defaultHelperURL,
        validate: @escaping @Sendable (URL) throws -> Void = { try DeviceKeyStore.validateSignedHelper($0) },
        timeout: TimeInterval = 12,
        cacheTTL: TimeInterval = DeviceKeyStore.defaultCacheTTL,
        now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.helper = helper
        self.validate = validate
        self.timeout = timeout
        self.cacheTTL = cacheTTL
        self.now = now
    }

    private static func failure(_ text: String) -> SecretStoreError { .Failure(details: text) }

    static func validateSignedHelper(_ helper: URL) throws {
        try autoreleasepool {
            var me: SecCode?, own: SecStaticCode?, info: CFDictionary?
            guard SecCodeCopySelf([], &me) == 0, let me, SecCodeCopyStaticCode(me, [], &own) == 0, let own,
                  SecCodeCopySigningInformation(own, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == 0,
                  let values = info as? [String: Any],
                  let certificates = values[kSecCodeInfoCertificates as String] as? [SecCertificate],
                  let leaf = certificates.first else { throw failure("A persistent certificate signature is required") }
            let hash = Insecure.SHA1.hash(data: SecCertificateCopyData(leaf) as Data).map { String(format: "%02x", $0) }.joined()
            let text = "identifier \"io.github.wenshiqi0.kite.mac.keychain-helper\" and certificate leaf = H\"\(hash)\""
            var requirement: SecRequirement?, code: SecStaticCode?
            guard SecRequirementCreateWithString(text as CFString, [], &requirement) == 0, let requirement,
                  SecStaticCodeCreateWithPath(helper as CFURL, [], &code) == 0, let code,
                  SecStaticCodeCheckValidity(code, [], requirement) == 0 else {
                throw failure("Run macos/scripts/install-keychain-helper.sh once for this signing identity")
            }
        }
    }

    private func invoke(_ operation: String, name: String, value: Data? = nil) throws -> Data? {
        try autoreleasepool {
            try validate(helper)
            let result: SubprocessResult
            do {
                result = try SubprocessRunner.run(
                    executable: helper,
                    arguments: [operation, name],
                    input: value,
                    timeout: timeout,
                    stdoutLimit: Self.secretLimit,
                    stderrLimit: Self.stderrCaptureLimit,
                    terminateOnStderrOverflow: false
                )
            } catch let error as SecretStoreError {
                throw error
            } catch {
                throw Self.failure(error.localizedDescription)
            }
            if result.timedOut {
                throw Self.failure("Keychain component timed out")
            }
            if operation == "read", !result.stdoutExceeded, result.terminationReason == .exit, result.terminationStatus == 44 {
                return nil
            }
            guard result.terminationReason == .exit, result.terminationStatus == 0, !result.stdoutExceeded else {
                let diagnostic = String(
                    String(decoding: result.stderr, as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .prefix(1024)
                )
                throw Self.failure(diagnostic.isEmpty ? "Keychain component unavailable" : diagnostic)
            }
            return result.stdout
        }
    }

    func invalidate(name: String) {
        cacheLock.withLock {
            cache[name] = nil
            if Self.allowedNames.contains(name) {
                keyGenerations[name, default: 0] &+= 1
            }
        }
    }

    func invalidateAll() {
        cacheLock.withLock {
            cache.removeAll()
            for name in Self.allowedNames {
                keyGenerations[name, default: 0] &+= 1
            }
        }
    }

    private func validCachedValueLocked(for name: String) -> Data? {
        guard cacheTTL > 0, let entry = cache[name] else {
            return nil
        }
        if now() < entry.expiresAt {
            return entry.data
        }
        cache[name] = nil
        return nil
    }

    private func storeOrEvictLocked(name: String, data: Data, expectedGeneration: UInt64) {
        if cacheTTL > 0, keyGenerations[name, default: 0] == expectedGeneration {
            cache[name] = CacheEntry(data: data, expiresAt: now() + cacheTTL)
        } else {
            cache[name] = nil
        }
    }

    func read(name: String) throws -> Data? {
        try autoreleasepool {
            guard Self.allowedNames.contains(name) else {
                throw Self.failure("Unsupported secret operation")
            }
            if cacheTTL > 0, let cached = cacheLock.withLock({ validCachedValueLocked(for: name) }) {
                return cached
            }
            return try ioLock.withLock {
                let (cached, startGeneration): (Data?, UInt64) = cacheLock.withLock {
                    if let cached = validCachedValueLocked(for: name) {
                        return (cached, 0)
                    }
                    return (nil, keyGenerations[name, default: 0])
                }
                if let cached {
                    return cached
                }
                let loaded: Data?
                do {
                    loaded = try invoke("read", name: name)
                } catch {
                    cacheLock.withLock { cache[name] = nil }
                    throw error
                }
                guard let loaded else {
                    cacheLock.withLock { cache[name] = nil }
                    return nil
                }
                cacheLock.withLock {
                    storeOrEvictLocked(name: name, data: loaded, expectedGeneration: startGeneration)
                }
                return loaded
            }
        }
    }

    func write(name: String, value: Data) throws {
        try autoreleasepool {
            guard Self.allowedNames.contains(name), value.count <= Self.secretLimit else {
                throw Self.failure("Unsupported secret operation")
            }
            try ioLock.withLock {
                let startGeneration = cacheLock.withLock { keyGenerations[name, default: 0] }
                do {
                    _ = try invoke("write", name: name, value: value)
                    cacheLock.withLock {
                        storeOrEvictLocked(name: name, data: value, expectedGeneration: startGeneration)
                    }
                } catch {
                    cacheLock.withLock { cache[name] = nil }
                    throw error
                }
            }
        }
    }
}
