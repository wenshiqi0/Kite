import Foundation
import Security
import CryptoKit

/// The immutable component owns Keychain access across app updates.
final class DeviceKeyStore: SecretStore, @unchecked Sendable {
    static var defaultHelperURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/io.github.wenshiqi0.kite.mac/native/KiteKeychainHelper-v1")
    }

    private static let allowedNames: Set<String> = ["ssh-ed25519", "sunshine-identity"]
    private static let secretLimit = 64 * 1024
    private static let stderrCaptureLimit = 16 * 1024

    private let helper: URL
    private let validate: @Sendable (URL) throws -> Void
    private let timeout: TimeInterval
    // Lock ordering: always acquire ioLock before cacheLock.
    private let ioLock = NSLock()
    private let cacheLock = NSLock()
    private var cache: [String: Data] = [:]

    init(
        helper: URL = DeviceKeyStore.defaultHelperURL,
        validate: @escaping @Sendable (URL) throws -> Void = { try DeviceKeyStore.validateSignedHelper($0) },
        timeout: TimeInterval = 12
    ) {
        self.helper = helper
        self.validate = validate
        self.timeout = timeout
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
            if operation == "read", result.terminationReason == .exit, result.terminationStatus == 44 {
                return nil
            }
            guard result.terminationReason == .exit, result.terminationStatus == 0, !result.stdoutExceeded else {
                let diagnostic = String(data: result.stderr.prefix(1024), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                throw Self.failure((diagnostic?.isEmpty == false ? diagnostic : nil) ?? "Keychain component unavailable")
            }
            return result.stdout
        }
    }

    func read(name: String) throws -> Data? {
        try autoreleasepool {
            guard Self.allowedNames.contains(name) else {
                throw Self.failure("Unsupported secret operation")
            }
            if let cached = cacheLock.withLock({ cache[name] }) {
                return cached
            }
            return try ioLock.withLock {
                if let cached = cacheLock.withLock({ cache[name] }) {
                    return cached
                }
                let loaded = try invoke("read", name: name)
                if let loaded {
                    cacheLock.withLock { cache[name] = loaded }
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
                do {
                    _ = try invoke("write", name: name, value: value)
                    cacheLock.withLock { cache[name] = value }
                } catch {
                    cacheLock.withLock { cache[name] = nil }
                    throw error
                }
            }
        }
    }
}
