import Darwin
import Foundation
import XCTest
@testable import Kite

private final class ObserverFixtureSecrets: SecretStore, @unchecked Sendable {
    func read(name: String) throws -> Data? { nil }
    func write(name: String, value: Data) throws {
        throw SecretStoreError.Failure(details: "Observer fixture must not write secrets")
    }
}

private final class NoOpObserver: CoreObserver, @unchecked Sendable {
    func stateChanged(snapshot: CoreSnapshot) {}
}

final class DeviceKeyStoreTests: XCTestCase {
    private struct FDCounts {
        let total: Int
        let pipes: Int
    }

    private final class RawThreadBox {
        let body: () -> Void
        init(_ body: @escaping () -> Void) {
            self.body = body
        }
    }

    private static func openFDCounts() -> FDCounts {
        let pid = getpid()
        let requiredBytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        if requiredBytes <= 0 {
            return FDCounts(total: 0, pipes: 0)
        }
        let stride = MemoryLayout<proc_fdinfo>.stride
        let capacity = Int(requiredBytes) / stride + 32
        var buffer = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let actualBytes = buffer.withUnsafeMutableBytes { raw in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, raw.baseAddress, Int32(raw.count))
        }
        guard actualBytes > 0 else {
            return FDCounts(total: 0, pipes: 0)
        }
        let count = Int(actualBytes) / stride
        var pipes = 0
        for index in 0..<count where buffer[index].proc_fdtype == PROX_FDTYPE_PIPE {
            pipes += 1
        }
        return FDCounts(total: count, pipes: pipes)
    }

    private static func runOnRawPthread(_ body: @escaping () -> Void) throws {
        let box = RawThreadBox(body)
        let raw = Unmanaged.passRetained(box).toOpaque()
        var thread: pthread_t?
        let rc = pthread_create(&thread, nil, { context in
            // Intentionally no outer autoreleasepool: mirrors permanent Rust kite-core worker threads.
            let unmanaged = Unmanaged<RawThreadBox>.fromOpaque(context)
            unmanaged.takeUnretainedValue().body()
            unmanaged.release()
            return nil
        }, raw)
        if rc != 0 {
            Unmanaged<RawThreadBox>.fromOpaque(raw).release()
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(rc))
        }
        guard let thread else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
        }
        let joinRC = pthread_join(thread, nil)
        XCTAssertEqual(joinRC, 0)
    }

    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kite-devicekeystore-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func writeExecutableScript(_ body: String, in dir: URL, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private static func waitForProcessExit(_ pid: pid_t, timeout: TimeInterval = 0.5) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) == -1 && errno == ESRCH {
                return true
            }
            usleep(10_000)
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    func testRawPthreadDeviceKeyStoreDoesNotLeakPipes() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let helper = try Self.writeExecutableScript("""
        #!/bin/sh
        set -eu
        STORE_DIR="\(dir.path)/store"
        mkdir -p "$STORE_DIR"
        OP="$1"
        NAME="$2"
        FILE="$STORE_DIR/$NAME"
        if [ "$OP" = "read" ]; then
            if [ ! -f "$FILE" ]; then
                exit 44
            fi
            cat "$FILE"
        elif [ "$OP" = "write" ]; then
            cat > "$FILE"
        else
            echo "unknown op" >&2
            exit 2
        fi
        """, in: dir, name: "helper.sh")

        var before = FDCounts(total: 0, pipes: 0)
        var afterWarmup = FDCounts(total: 0, pipes: 0)
        var afterLoop = FDCounts(total: 0, pipes: 0)
        var failureMessage: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            do {
                let warmup = DeviceKeyStore(helper: helper, validate: { _ in })
                try warmup.write(name: "ssh-ed25519", value: Data("warmup".utf8))
                guard try warmup.read(name: "ssh-ed25519") == Data("warmup".utf8) else {
                    failureMessage = "Warmup read mismatch"
                    return
                }
                afterWarmup = Self.openFDCounts()

                // 25 iterations * 3 uncached helper spawns (write + present read + exit-44 nil read) = 75 calls
                // on one live raw pthread without an outer autoreleasepool.
                for i in 0..<25 {
                    let payload = Data("secret-iteration-\(i)".utf8)
                    let writer = DeviceKeyStore(helper: helper, validate: { _ in })
                    try writer.write(name: "ssh-ed25519", value: payload)

                    let reader = DeviceKeyStore(helper: helper, validate: { _ in })
                    let loaded = try reader.read(name: "ssh-ed25519")
                    if loaded != payload {
                        failureMessage = "Read mismatch at iteration \(i)"
                        return
                    }

                    let missing = try reader.read(name: "sunshine-identity")
                    if missing != nil {
                        failureMessage = "Expected nil for exit 44 at iteration \(i)"
                        return
                    }
                }
            } catch {
                failureMessage = "Unexpected error: \(error)"
            }

            // Snapshot FD counts while the raw pthread is still alive (before TLS key 43 destruction on exit).
            afterLoop = Self.openFDCounts()
        }

        XCTAssertNil(failureMessage)
        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")
        XCTAssertEqual(afterLoop.pipes - before.pipes, 0, "Leaked PIPE FDs on live raw pthread: before=\(before.pipes) after=\(afterLoop.pipes)")
        XCTAssertLessThanOrEqual(afterLoop.total - afterWarmup.total, 2, "Total FD count grew across 75 calls: afterWarmup=\(afterWarmup.total) afterLoop=\(afterLoop.total)")
    }

    func testRawPthreadErrorFailedLaunchSigpipeAndTimeoutCleanup() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let missingHelper = dir.appendingPathComponent("does-not-exist")
        let failHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        printf 'Keychain read OSStatus -25300\\n' >&2
        exit 1
        """, in: dir, name: "fail.sh")

        let authFailPidFile = dir.appendingPathComponent("auth-fail.pid")
        let earlyExitHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        echo "$$" > "\(authFailPidFile.path)"
        exec <&-
        printf 'Keychain component caller is not authorized\\n' >&2
        exit 77
        """, in: dir, name: "early-exit.sh")

        let sleepPidFile = dir.appendingPathComponent("sleep.pid")
        let sleepHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" > "\(sleepPidFile.path)"
        exec /bin/sleep 10
        """, in: dir, name: "sleep.sh")
        // Warm macOS first-exec scan on the temp script so the short timeout always hits /bin/sleep.
        _ = try SubprocessRunner.run(
            executable: sleepHelper,
            arguments: ["warmup"],
            input: nil,
            timeout: 5,
            stdoutLimit: 1024,
            stderrLimit: 1024
        )

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var missingLaunchFailures = 0
        var exit1Error: SecretStoreError?
        var earlyExitKeyStoreError: SecretStoreError?
        var earlyExitRunnerStatus: Int32?
        var earlyExitRunnerStderr = ""
        var timeoutError: SecretStoreError?
        var timeoutElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            // 1. Failed Process.run() (!launched path must close all 4/6 pipe handles).
            for _ in 0..<12 {
                let store = DeviceKeyStore(helper: missingHelper, validate: { _ in })
                do {
                    _ = try store.read(name: "ssh-ed25519")
                    unexpectedFailure = "Expected missing helper read to throw"
                    return
                } catch is SecretStoreError {
                    missingLaunchFailures += 1
                } catch {
                    unexpectedFailure = "Unexpected error type on missing read: \(error)"
                    return
                }
                do {
                    try store.write(name: "ssh-ed25519", value: Data("abc".utf8))
                    unexpectedFailure = "Expected missing helper write to throw"
                    return
                } catch is SecretStoreError {
                    missingLaunchFailures += 1
                } catch {
                    unexpectedFailure = "Unexpected error type on missing write: \(error)"
                    return
                }
            }

            // 2. exit 1 stderr propagation.
            do {
                let store = DeviceKeyStore(helper: failHelper, validate: { _ in })
                _ = try store.read(name: "ssh-ed25519")
                unexpectedFailure = "Expected exit 1 helper to throw"
                return
            } catch let error as SecretStoreError {
                exit1Error = error
            } catch {
                unexpectedFailure = "Unexpected exit 1 error: \(error)"
                return
            }

            // 3. Early exit 77 during write: must not crash with SIGPIPE, must preserve stderr, must reap child.
            do {
                let runnerResult = try SubprocessRunner.run(
                    executable: earlyExitHelper,
                    arguments: ["write", "ssh-ed25519"],
                    input: Data(repeating: 0x41, count: 128 * 1024),
                    timeout: 5,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: false
                )
                earlyExitRunnerStatus = runnerResult.terminationStatus
                earlyExitRunnerStderr = String(data: runnerResult.stderr, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            } catch {
                unexpectedFailure = "SubprocessRunner should surface exit 77 instead of throwing on EPIPE: \(error)"
                return
            }

            do {
                let store = DeviceKeyStore(helper: earlyExitHelper, validate: { _ in })
                try store.write(name: "ssh-ed25519", value: Data(repeating: 0x42, count: 64 * 1024))
                unexpectedFailure = "Expected early exit 77 write to throw"
                return
            } catch let error as SecretStoreError {
                earlyExitKeyStoreError = error
            } catch {
                unexpectedFailure = "Unexpected early exit error: \(error)"
                return
            }

            // 4. Short timeout terminates sleeping helper promptly and cleans up all pipes.
            let start = Date()
            do {
                let store = DeviceKeyStore(helper: sleepHelper, validate: { _ in }, timeout: 0.35)
                _ = try store.read(name: "ssh-ed25519")
                unexpectedFailure = "Expected sleeping helper to time out"
                return
            } catch let error as SecretStoreError {
                timeoutElapsed = Date().timeIntervalSince(start)
                timeoutError = error
            } catch {
                unexpectedFailure = "Unexpected timeout error: \(error)"
                return
            }

            // Snapshot FD counts while the raw pthread is still alive.
            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertEqual(missingLaunchFailures, 24)
        XCTAssertEqual(exit1Error, .Failure(details: "Keychain read OSStatus -25300"))
        XCTAssertEqual(earlyExitRunnerStatus, 77)
        XCTAssertEqual(earlyExitRunnerStderr, "Keychain component caller is not authorized")
        XCTAssertEqual(earlyExitKeyStoreError, .Failure(details: "Keychain component caller is not authorized"))
        XCTAssertEqual(timeoutError, .Failure(details: "Keychain component timed out"))
        XCTAssertLessThan(timeoutElapsed, 3.0, "Timeout took too long: \(timeoutElapsed)s")

        if let pidText = try? String(contentsOf: authFailPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let childPid = pid_t(pidText) {
            XCTAssertTrue(Self.waitForProcessExit(childPid), "Early-exit helper pid \(childPid) was not reaped")
        } else {
            XCTFail("Expected early-exit helper to record its pid")
        }

        if let pidText = try? String(contentsOf: sleepPidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
           let sleepPid = pid_t(pidText) {
            XCTAssertTrue(Self.waitForProcessExit(sleepPid), "Timed-out helper pid \(sleepPid) was not terminated/reaped")
        } else {
            XCTFail("Expected timed-out helper to record its pid")
        }

        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs on error/timeout paths: before=\(before.pipes) after=\(after.pipes)")
    }

    func testRawPthreadSigtermIgnoringHelperEscalatesToSigkill() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let runnerPidFile = dir.appendingPathComponent("sigkill-runner.pid")
        let storePidFile = dir.appendingPathComponent("sigkill-store.pid")
        let ignoreTermHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        trap '' TERM
        if [ "${1:-}" = "runner" ]; then
            echo "$$" > "\(runnerPidFile.path)"
        else
            echo "$$" > "\(storePidFile.path)"
        fi
        exec /bin/sleep 10
        """, in: dir, name: "ignore-term.sh")
        // Warm macOS first-exec scan so trap '' TERM and exec /bin/sleep 10 are active well before timeout.
        _ = try SubprocessRunner.run(
            executable: ignoreTermHelper,
            arguments: ["warmup"],
            input: nil,
            timeout: 5,
            stdoutLimit: 1024,
            stderrLimit: 1024
        )

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var runnerResult: SubprocessResult?
        var runnerElapsed: TimeInterval = 0
        var storeError: SecretStoreError?
        var storeElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            let runnerStart = Date()
            do {
                runnerResult = try SubprocessRunner.run(
                    executable: ignoreTermHelper,
                    arguments: ["runner"],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: false
                )
                runnerElapsed = Date().timeIntervalSince(runnerStart)
            } catch {
                unexpectedFailure = "Unexpected SubprocessRunner error on SIGTERM-ignoring helper: \(error)"
                return
            }

            let storeStart = Date()
            do {
                let store = DeviceKeyStore(helper: ignoreTermHelper, validate: { _ in }, timeout: 0.35)
                _ = try store.read(name: "ssh-ed25519")
                unexpectedFailure = "Expected SIGTERM-ignoring DeviceKeyStore helper to time out"
                return
            } catch let error as SecretStoreError {
                storeElapsed = Date().timeIntervalSince(storeStart)
                storeError = error
            } catch {
                unexpectedFailure = "Unexpected DeviceKeyStore error on SIGTERM-ignoring helper: \(error)"
                return
            }

            // Snapshot FD counts while the raw pthread is still alive.
            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")

        let result = try XCTUnwrap(runnerResult)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.terminationReason, .uncaughtSignal)
        XCTAssertEqual(result.terminationStatus, SIGKILL)
        XCTAssertLessThan(runnerElapsed, 3.0, "SIGKILL escalation took too long: \(runnerElapsed)s")

        XCTAssertEqual(storeError, .Failure(details: "Keychain component timed out"))
        XCTAssertLessThan(storeElapsed, 3.0, "DeviceKeyStore SIGKILL escalation took too long: \(storeElapsed)s")

        for (label, pidFile) in [("runner", runnerPidFile), ("store", storePidFile)] {
            if let pidText = try? String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
               let pid = pid_t(pidText) {
                XCTAssertTrue(Self.waitForProcessExit(pid), "SIGTERM-ignoring \(label) pid \(pid) was not killed/reaped")
            } else {
                XCTFail("Expected SIGTERM-ignoring \(label) helper to record its pid")
            }
        }

        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs on SIGKILL escalation: before=\(before.pipes) after=\(after.pipes)")
    }

    func testConcurrentStdoutAndLargeStderrDoesNotDeadlock() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let largeStderrHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        dd if=/dev/zero bs=1024 count=128 2>/dev/null | tr '\\0' 'E' >&2
        printf 'intact-stdout-payload'
        """, in: dir, name: "large-stderr.sh")

        let moderateStderrHostHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        dd if=/dev/zero bs=1024 count=8 2>/dev/null | tr '\\0' 'W' >&2
        printf '{"ok":true}'
        """, in: dir, name: "moderate-stderr.sh")

        let before = Self.openFDCounts()

        // DeviceKeyStore must drain >64 KiB stderr concurrently without deadlocking and return intact stdout.
        let storeStart = Date()
        let store = DeviceKeyStore(helper: largeStderrHelper, validate: { _ in }, timeout: 5)
        let secret = try store.read(name: "ssh-ed25519")
        let storeElapsed = Date().timeIntervalSince(storeStart)
        XCTAssertEqual(secret, Data("intact-stdout-payload".utf8))
        XCTAssertLessThan(storeElapsed, 3.0, "DeviceKeyStore stalled on large stderr: \(storeElapsed)s")

        // LocalHostModel within stderr limit returns intact stdout.
        let hostData = try await LocalHostModel.invoke(["inspect"], executable: moderateStderrHostHelper, timeout: 5)
        XCTAssertEqual(hostData, Data("{\"ok\":true}".utf8))

        // LocalHostModel with >16 KiB stderr fails fast with size-limit error instead of deadlocking until timeout.
        let hostStart = Date()
        do {
            _ = try await LocalHostModel.invoke(["inspect"], executable: largeStderrHelper, timeout: 5)
            XCTFail("Expected LocalHostModel.invoke to reject >16 KiB stderr")
        } catch {
            let hostElapsed = Date().timeIntervalSince(hostStart)
            XCTAssertEqual(error.localizedDescription, "Host response exceeded its size limit")
            XCTAssertLessThan(hostElapsed, 3.0, "LocalHostModel stalled on large stderr: \(hostElapsed)s")
        }

        let after = Self.openFDCounts()
        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs in concurrent stderr test: before=\(before.pipes) after=\(after.pipes)")
    }

    func testGrandchildOverflowClosesPipesWithoutDeadlock() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // Non-exec child/grandchild pipeline holding stdout open while overflowing stderr (>64 KiB pipe buffer).
        let grandchildStderrOverflow = try Self.writeExecutableScript("""
        #!/bin/sh
        /bin/sh -c "dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'E' >&2"
        printf '{"ok":true}'
        """, in: dir, name: "grandchild-stderr-overflow.sh")

        // Mirror case: grandchild holding stderr open while overflowing stdout (>64 KiB DeviceKeyStore limit).
        let grandchildStdoutOverflow = try Self.writeExecutableScript("""
        #!/bin/sh
        /bin/sh -c "dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'O'"
        """, in: dir, name: "grandchild-stdout-overflow.sh")

        let before = Self.openFDCounts()
        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")

        let stderrStart = Date()
        do {
            _ = try await LocalHostModel.invoke(["inspect"], executable: grandchildStderrOverflow, timeout: 10)
            XCTFail("Expected LocalHostModel.invoke to fail on grandchild stderr overflow")
        } catch {
            let elapsed = Date().timeIntervalSince(stderrStart)
            XCTAssertEqual(error.localizedDescription, "Host response exceeded its size limit")
            XCTAssertLessThan(elapsed, 3.0, "Grandchild stderr overflow deadlocked instead of breaking promptly: \(elapsed)s")
        }

        let stdoutStart = Date()
        do {
            let store = DeviceKeyStore(helper: grandchildStdoutOverflow, validate: { _ in }, timeout: 10)
            _ = try store.read(name: "ssh-ed25519")
            XCTFail("Expected DeviceKeyStore.read to fail on grandchild stdout overflow")
        } catch let error as SecretStoreError {
            let elapsed = Date().timeIntervalSince(stdoutStart)
            XCTAssertEqual(error, .Failure(details: "Keychain component unavailable"))
            XCTAssertLessThan(elapsed, 3.0, "Grandchild stdout overflow deadlocked instead of breaking promptly: \(elapsed)s")
        }

        let after = Self.openFDCounts()
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs in grandchild overflow test: before=\(before.pipes) after=\(after.pipes)")
    }

    func testInstanceScopedCacheSemantics() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let countFile = dir.appendingPathComponent("invocations.log")
        let modeFile = dir.appendingPathComponent("mode.txt")
        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        try Data("v1-key".utf8).write(to: storeDir.appendingPathComponent("ssh-ed25519"))
        try Data("normal".utf8).write(to: modeFile)

        let helper = try Self.writeExecutableScript("""
        #!/bin/sh
        set -eu
        echo "$1 $2" >> "\(countFile.path)"
        MODE=$(cat "\(modeFile.path)")
        if [ "$MODE" = "fail-write" ] && [ "$1" = "write" ]; then
            echo "simulated write failure" >&2
            exit 1
        fi
        if [ "$MODE" = "fail-read" ] && [ "$1" = "read" ]; then
            echo "simulated read failure" >&2
            exit 1
        fi
        FILE="\(storeDir.path)/$2"
        if [ "$1" = "read" ]; then
            if [ ! -f "$FILE" ]; then
                exit 44
            fi
            cat "$FILE"
        elif [ "$1" = "write" ]; then
            cat > "$FILE"
        fi
        """, in: dir, name: "counting-helper.sh")

        func invocationCount() -> Int {
            guard let text = try? String(contentsOf: countFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }

        let storeA = DeviceKeyStore(helper: helper, validate: { _ in })
        let storeB = DeviceKeyStore(helper: helper, validate: { _ in })

        // 1. Same-instance read spawns helper once.
        XCTAssertEqual(try storeA.read(name: "ssh-ed25519"), Data("v1-key".utf8))
        XCTAssertEqual(invocationCount(), 1)
        XCTAssertEqual(try storeA.read(name: "ssh-ed25519"), Data("v1-key".utf8))
        XCTAssertEqual(invocationCount(), 1)

        // 2. Write invokes helper and updates cache; next read does not spawn helper.
        try storeA.write(name: "ssh-ed25519", value: Data("v2-key".utf8))
        XCTAssertEqual(invocationCount(), 2)
        XCTAssertEqual(try storeA.read(name: "ssh-ed25519"), Data("v2-key".utf8))
        XCTAssertEqual(invocationCount(), 2)

        // 3. Failed write invalidates cached entry so next read re-queries helper.
        try Data("fail-write".utf8).write(to: modeFile)
        XCTAssertThrowsError(try storeA.write(name: "ssh-ed25519", value: Data("v3-key".utf8))) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "simulated write failure"))
        }
        XCTAssertEqual(invocationCount(), 3)

        try Data("normal".utf8).write(to: modeFile)
        XCTAssertEqual(try storeA.read(name: "ssh-ed25519"), Data("v2-key".utf8))
        XCTAssertEqual(invocationCount(), 4)

        // 4. nil (exit 44) is never cached.
        XCTAssertNil(try storeA.read(name: "sunshine-identity"))
        XCTAssertEqual(invocationCount(), 5)
        XCTAssertNil(try storeA.read(name: "sunshine-identity"))
        XCTAssertEqual(invocationCount(), 6)

        // 5. Errors are never cached.
        try Data("fail-read".utf8).write(to: modeFile)
        XCTAssertThrowsError(try storeA.read(name: "sunshine-identity")) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "simulated read failure"))
        }
        XCTAssertEqual(invocationCount(), 7)
        XCTAssertThrowsError(try storeA.read(name: "sunshine-identity"))
        XCTAssertEqual(invocationCount(), 8)

        // 6. Second instance has an independent cache.
        try Data("normal".utf8).write(to: modeFile)
        XCTAssertEqual(try storeB.read(name: "ssh-ed25519"), Data("v2-key".utf8))
        XCTAssertEqual(invocationCount(), 9)
        XCTAssertEqual(try storeB.read(name: "ssh-ed25519"), Data("v2-key".utf8))
        XCTAssertEqual(invocationCount(), 9)
    }

    @MainActor
    func testStateObserverCoalescesFromRawPthread() async throws {
        let core = try KiteCore(secretStore: ObserverFixtureSecrets(), observer: NoOpObserver())
        let template = try core.snapshot()

        var delivered: [UInt64] = []
        let firstWave = expectation(description: "coalesced first wave delivered on MainActor")
        let secondWave = expectation(description: "second wave delivered on MainActor")
        let observer = StateObserver { snapshot in
            delivered.append(snapshot.revision)
            if snapshot.revision == 50 {
                firstWave.fulfill()
            } else if snapshot.revision == 51 {
                secondWave.fulfill()
            }
        }

        // Running synchronously on a raw pthread while MainActor waits on pthread_join
        // guarantees all 50 updates coalesce into one MainActor delivery of revision 50.
        try Self.runOnRawPthread {
            for revision in UInt64(1)...UInt64(50) {
                var next = template
                next.revision = revision
                observer.stateChanged(snapshot: next)
            }
            // Out-of-order stale revision must be ignored.
            var stale = template
            stale.revision = 10
            observer.stateChanged(snapshot: stale)
        }

        await fulfillment(of: [firstWave], timeout: 5)
        XCTAssertEqual(delivered, [50])

        try Self.runOnRawPthread {
            var next = template
            next.revision = 51
            observer.stateChanged(snapshot: next)
        }

        await fulfillment(of: [secondWave], timeout: 5)
        XCTAssertEqual(delivered, [50, 51])
    }

    private final class FakeClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: TimeInterval

        init(_ initial: TimeInterval = 1_000) {
            self.current = initial
        }

        func now() -> TimeInterval {
            lock.withLock { current }
        }

        func advance(by delta: TimeInterval) {
            lock.withLock { current += delta }
        }

        func set(_ value: TimeInterval) {
            lock.withLock { current = value }
        }
    }

    private final class InFlightInvalidationHook: @unchecked Sendable {
        private let lock = NSLock()
        private weak var store: DeviceKeyStore?
        private var targetName: String?

        func arm(store: DeviceKeyStore, name: String) {
            lock.withLock {
                self.store = store
                self.targetName = name
            }
        }

        func triggerOnceIfArmed() {
            let (armedStore, armedName): (DeviceKeyStore?, String?) = lock.withLock {
                let pair = (store, targetName)
                targetName = nil
                return pair
            }
            if let armedStore, let armedName {
                armedStore.invalidate(name: armedName)
            }
        }
    }

    private struct CountingHelperHarness {
        let helper: URL
        let countFile: URL
        let modeFile: URL
        let storeDir: URL

        func invocationCount() -> Int {
            guard let text = try? String(contentsOf: countFile, encoding: .utf8) else { return 0 }
            return text.split(separator: "\n").count
        }

        func setMode(_ mode: String) throws {
            try Data(mode.utf8).write(to: modeFile)
        }

        func writeBackingSecret(name: String, value: String) throws {
            try Data(value.utf8).write(to: storeDir.appendingPathComponent(name))
        }

        func removeBackingSecret(name: String) throws {
            try FileManager.default.removeItem(at: storeDir.appendingPathComponent(name))
        }
    }

    private static func makeCountingHelper(
        in dir: URL,
        initialSecrets: [String: String]
    ) throws -> CountingHelperHarness {
        let countFile = dir.appendingPathComponent("invocations.log")
        let modeFile = dir.appendingPathComponent("mode.txt")
        let storeDir = dir.appendingPathComponent("store", isDirectory: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        for (name, value) in initialSecrets {
            try Data(value.utf8).write(to: storeDir.appendingPathComponent(name))
        }
        try Data("normal".utf8).write(to: modeFile)

        let helper = try writeExecutableScript("""
        #!/bin/sh
        set -eu
        echo "$1 $2" >> "\(countFile.path)"
        MODE=$(cat "\(modeFile.path)")
        if [ "$MODE" = "fail-write" ] && [ "$1" = "write" ]; then
            echo "simulated write failure" >&2
            exit 1
        fi
        if [ "$MODE" = "fail-read" ] && [ "$1" = "read" ]; then
            echo "simulated read failure" >&2
            exit 1
        fi
        FILE="\(storeDir.path)/$2"
        if [ "$1" = "read" ]; then
            if [ ! -f "$FILE" ]; then
                exit 44
            fi
            cat "$FILE"
        elif [ "$1" = "write" ]; then
            cat > "$FILE"
        fi
        """, in: dir, name: "counting-helper.sh")

        return CountingHelperHarness(
            helper: helper,
            countFile: countFile,
            modeFile: modeFile,
            storeDir: storeDir
        )
    }

    func testCacheTTLExpiryRotationDeletionAndFailClosed() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        XCTAssertEqual(DeviceKeyStore.defaultCacheTTL, 300)

        let harness = try Self.makeCountingHelper(in: dir, initialSecrets: ["ssh-ed25519": "v1"])
        let clock = FakeClock(1_000)
        let store = DeviceKeyStore(
            helper: harness.helper,
            validate: { _ in },
            cacheTTL: 300,
            now: { clock.now() }
        )

        // 1. Initial read caches v1 with expiresAt = 1300; read before expiresAt hits cache.
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 1)

        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v2")
        clock.set(1_299.999)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 1)

        // 2. At exact expiry boundary (now == expiresAt), re-query helper, pick up v2, and refresh TTL to 1600.
        clock.set(1_300)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)

        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v3")
        clock.set(1_599)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)

        // 3. External Keychain deletion after expiry (exit 44 -> nil) evicts stale cache and returns nil.
        try harness.removeBackingSecret(name: "ssh-ed25519")
        clock.set(1_600)
        XCTAssertNil(try store.read(name: "ssh-ed25519"))
        XCTAssertEqual(harness.invocationCount(), 3)

        // Subsequent read after deletion still hits helper (nil not cached) and observes restored secret.
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v3")
        clock.set(1_601)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v3".utf8))
        XCTAssertEqual(harness.invocationCount(), 4)

        // 4. Fail-closed on expiry: helper failure throws and evicts expired cache (never serves stale v3).
        try harness.setMode("fail-read")
        clock.set(1_905)
        XCTAssertThrowsError(try store.read(name: "ssh-ed25519")) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "simulated read failure"))
        }
        XCTAssertEqual(harness.invocationCount(), 5)

        try harness.setMode("normal")
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v4")
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v4".utf8))
        XCTAssertEqual(harness.invocationCount(), 6)

        // 5. Expiry timestamp is computed after invoke() returns so slow helper latency does not eat TTL.
        let latencyClock = FakeClock(2_000)
        let slowStore = DeviceKeyStore(
            helper: harness.helper,
            validate: { _ in latencyClock.advance(by: 15) },
            cacheTTL: 60,
            now: { latencyClock.now() }
        )
        XCTAssertEqual(try slowStore.read(name: "ssh-ed25519"), Data("v4".utf8))
        XCTAssertEqual(harness.invocationCount(), 7)
        // Call started at 2000, helper finished at 2015 -> expiresAt = 2075 (not 2060).
        latencyClock.set(2_070)
        XCTAssertEqual(try slowStore.read(name: "ssh-ed25519"), Data("v4".utf8))
        XCTAssertEqual(harness.invocationCount(), 7)

        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v5")
        latencyClock.set(2_075)
        XCTAssertEqual(try slowStore.read(name: "ssh-ed25519"), Data("v5".utf8))
        XCTAssertEqual(harness.invocationCount(), 8)
    }

    func testWriteTTLRefreshFailureInvalidationAndDisabledCacheTTL() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try Self.makeCountingHelper(in: dir, initialSecrets: ["ssh-ed25519": "v1"])
        let clock = FakeClock(1_000)
        let store = DeviceKeyStore(
            helper: harness.helper,
            validate: { _ in },
            cacheTTL: 100,
            now: { clock.now() }
        )

        // 1. Read populates cache until 1100; write at 1080 refreshes TTL to 1180.
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 1)

        clock.set(1_080)
        try store.write(name: "ssh-ed25519", value: Data("v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)

        // Past original 1100 expiry, still within refreshed 1180 expiry.
        clock.set(1_150)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)

        // At refreshed 1180 boundary, external rotation is observed and TTL resets to 1280.
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v3")
        clock.set(1_180)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v3".utf8))
        XCTAssertEqual(harness.invocationCount(), 3)

        // 2. Failed write before TTL expiry invalidates cached entry immediately.
        clock.set(1_190)
        try harness.setMode("fail-write")
        XCTAssertThrowsError(try store.write(name: "ssh-ed25519", value: Data("v4".utf8))) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "simulated write failure"))
        }
        XCTAssertEqual(harness.invocationCount(), 4)

        try harness.setMode("normal")
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "v5")
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("v5".utf8))
        XCTAssertEqual(harness.invocationCount(), 5)

        // 3. cacheTTL <= 0 disables caching completely (both 0 and negative values).
        for disabledTTL in [0.0, -10.0] {
            let disabledClock = FakeClock(2_000)
            let disabledStore = DeviceKeyStore(
                helper: harness.helper,
                validate: { _ in },
                cacheTTL: disabledTTL,
                now: { disabledClock.now() }
            )
            let startCount = harness.invocationCount()

            XCTAssertEqual(try disabledStore.read(name: "ssh-ed25519"), Data("v5".utf8))
            XCTAssertEqual(harness.invocationCount(), startCount + 1)
            XCTAssertEqual(try disabledStore.read(name: "ssh-ed25519"), Data("v5".utf8))
            XCTAssertEqual(harness.invocationCount(), startCount + 2)

            try disabledStore.write(name: "ssh-ed25519", value: Data("v6-\(Int(disabledTTL))".utf8))
            XCTAssertEqual(harness.invocationCount(), startCount + 3)
            XCTAssertEqual(try disabledStore.read(name: "ssh-ed25519"), Data("v6-\(Int(disabledTTL))".utf8))
            XCTAssertEqual(harness.invocationCount(), startCount + 4)

            try harness.writeBackingSecret(name: "ssh-ed25519", value: "v5")
        }
    }

    func testExplicitCacheInvalidation() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let harness = try Self.makeCountingHelper(
            in: dir,
            initialSecrets: [
                "ssh-ed25519": "ssh-v1",
                "sunshine-identity": "sun-v1"
            ]
        )
        let clock = FakeClock(1_000)
        let store = DeviceKeyStore(
            helper: harness.helper,
            validate: { _ in },
            cacheTTL: 300,
            now: { clock.now() }
        )

        // Populate both keys.
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v1".utf8))
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v1".utf8))
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)

        // Rotate both backing secrets, then invalidate only ssh-ed25519.
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "ssh-v2")
        try harness.writeBackingSecret(name: "sunshine-identity", value: "sun-v2")
        store.invalidate(name: "ssh-ed25519")

        // sunshine-identity remains cached; ssh-ed25519 re-queries helper and caches ssh-v2.
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 2)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 3)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 3)

        // Unknown key invalidation is a safe no-op.
        store.invalidate(name: "unknown-key")
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v2".utf8))
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v1".utf8))
        XCTAssertEqual(harness.invocationCount(), 3)

        // invalidateAll() clears both keys.
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "ssh-v3")
        store.invalidateAll()
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v3".utf8))
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 5)
        XCTAssertEqual(try store.read(name: "ssh-ed25519"), Data("ssh-v3".utf8))
        XCTAssertEqual(try store.read(name: "sunshine-identity"), Data("sun-v2".utf8))
        XCTAssertEqual(harness.invocationCount(), 5)

        // Invalidation during an in-flight read does not deadlock and prevents caching pre-invalidation data.
        let hook = InFlightInvalidationHook()
        let racingStore = DeviceKeyStore(
            helper: harness.helper,
            validate: { _ in hook.triggerOnceIfArmed() },
            cacheTTL: 300,
            now: { clock.now() }
        )
        hook.arm(store: racingStore, name: "ssh-ed25519")
        XCTAssertEqual(try racingStore.read(name: "ssh-ed25519"), Data("ssh-v3".utf8))
        XCTAssertEqual(harness.invocationCount(), 6)

        try harness.writeBackingSecret(name: "ssh-ed25519", value: "ssh-v4")
        XCTAssertEqual(try racingStore.read(name: "ssh-ed25519"), Data("ssh-v4".utf8))
        XCTAssertEqual(harness.invocationCount(), 7)
        // Now that no invalidation interrupted the read, ssh-v4 is cached.
        XCTAssertEqual(try racingStore.read(name: "ssh-ed25519"), Data("ssh-v4".utf8))
        XCTAssertEqual(harness.invocationCount(), 7)

        // Invalidation during an in-flight write also prevents repopulating stale cached data.
        hook.arm(store: racingStore, name: "ssh-ed25519")
        try racingStore.write(name: "ssh-ed25519", value: Data("ssh-v5".utf8))
        XCTAssertEqual(harness.invocationCount(), 8)
        try harness.writeBackingSecret(name: "ssh-ed25519", value: "ssh-v6")
        XCTAssertEqual(try racingStore.read(name: "ssh-ed25519"), Data("ssh-v6".utf8))
        XCTAssertEqual(harness.invocationCount(), 9)
    }

    func testReadSizeBoundaryExit44OverflowAndUTF8Diagnostics() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let exactPayloadFile = dir.appendingPathComponent("exact-64k.bin")
        let overflowPayloadFile = dir.appendingPathComponent("overflow-64k1.bin")
        let exactPayload = Data(repeating: 0x61, count: 64 * 1024)
        let overflowPayload = Data(repeating: 0x62, count: 64 * 1024 + 1)
        try exactPayload.write(to: exactPayloadFile)
        try overflowPayload.write(to: overflowPayloadFile)

        let utf8DiagFile = dir.appendingPathComponent("utf8-diag.bin")
        // 1100 three-byte CJK characters (3300 bytes) crosses raw byte 1024 mid-codepoint and >1024 chars.
        let cjkMessage = String(repeating: "钥", count: 1_100)
        try Data((cjkMessage + "\n").utf8).write(to: utf8DiagFile)

        let invalidUtf8DiagFile = dir.appendingPathComponent("invalid-utf8-diag.bin")
        var invalidDiagBytes = Data("Keychain error: ".utf8)
        invalidDiagBytes.append(contentsOf: [0xFF, 0xFE])
        invalidDiagBytes.append(contentsOf: " detail\n".utf8)
        try invalidDiagBytes.write(to: invalidUtf8DiagFile)

        let exactHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        cat "\(exactPayloadFile.path)"
        """, in: dir, name: "exact-64k.sh")

        let overflowExit0Helper = try Self.writeExecutableScript("""
        #!/bin/sh
        cat "\(overflowPayloadFile.path)"
        exit 0
        """, in: dir, name: "overflow-exit0.sh")

        let overflowExit44Helper = try Self.writeExecutableScript("""
        #!/bin/sh
        cat "\(overflowPayloadFile.path)"
        exit 44
        """, in: dir, name: "overflow-exit44.sh")

        let utf8DiagHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        cat "\(utf8DiagFile.path)" >&2
        exit 1
        """, in: dir, name: "utf8-diag.sh")

        let invalidUtf8DiagHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        cat "\(invalidUtf8DiagFile.path)" >&2
        exit 1
        """, in: dir, name: "invalid-utf8-diag.sh")

        // 1. Exact 64 KiB read succeeds intact.
        let exactStore = DeviceKeyStore(helper: exactHelper, validate: { _ in }, timeout: 5)
        XCTAssertEqual(try exactStore.read(name: "ssh-ed25519"), exactPayload)

        // 2. 64 KiB + 1 read with exit 0 fails.
        let overflow0Store = DeviceKeyStore(helper: overflowExit0Helper, validate: { _ in }, timeout: 5)
        XCTAssertThrowsError(try overflow0Store.read(name: "ssh-ed25519")) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "Keychain component unavailable"))
        }

        // 3. 64 KiB + 1 read with exit 44 must fail (never return nil and trigger identity regeneration).
        let overflow44Store = DeviceKeyStore(helper: overflowExit44Helper, validate: { _ in }, timeout: 5)
        XCTAssertThrowsError(try overflow44Store.read(name: "ssh-ed25519")) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: "Keychain component unavailable"))
        }

        // 4. Multi-byte UTF-8 stderr crossing byte 1024 preserves decoded diagnostic (truncated to 1024 chars).
        let utf8Store = DeviceKeyStore(helper: utf8DiagHelper, validate: { _ in }, timeout: 5)
        XCTAssertThrowsError(try utf8Store.read(name: "ssh-ed25519")) { error in
            XCTAssertEqual(error as? SecretStoreError, .Failure(details: String(repeating: "钥", count: 1_024)))
        }

        // 5. Invalid UTF-8 bytes in stderr still preserve surrounding diagnostic instead of discarding stderr.
        let invalidUtf8Store = DeviceKeyStore(helper: invalidUtf8DiagHelper, validate: { _ in }, timeout: 5)
        XCTAssertThrowsError(try invalidUtf8Store.read(name: "ssh-ed25519")) { error in
            guard case .Failure(let details) = error as? SecretStoreError else {
                XCTFail("Expected SecretStoreError.Failure, got \(error)")
                return
            }
            XCTAssertTrue(details.hasPrefix("Keychain error: "), "Unexpected details: \(details)")
            XCTAssertTrue(details.hasSuffix(" detail"), "Unexpected details: \(details)")
            XCTAssertNotEqual(details, "Keychain component unavailable")
        }
    }
}
