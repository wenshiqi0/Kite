import Darwin
import Foundation
import XCTest
@testable import Kite

final class SubprocessRunnerTests: XCTestCase {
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
            .appendingPathComponent("kite-subprocessrunner-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func writeExecutableScript(_ body: String, in dir: URL, name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private static func warmScript(_ script: URL) throws {
        _ = try SubprocessRunner.run(
            executable: script,
            arguments: ["warmup"],
            input: nil,
            timeout: 5,
            stdoutLimit: 1024,
            stderrLimit: 1024
        )
    }

    private static func readRecordedPIDs(in pidFile: URL) -> [pid_t] {
        guard let text = try? String(contentsOf: pidFile, encoding: .utf8) else { return [] }
        return text
            .split(whereSeparator: \.isNewline)
            .compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
            .filter { $0 > 0 }
    }

    private static func waitForProcessExit(_ pid: pid_t, timeout: TimeInterval = 1.0) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if kill(pid, 0) == -1 && errno == ESRCH {
                return true
            }
            usleep(10_000)
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func killRecordedPIDs(in pidFile: URL) {
        let pids = readRecordedPIDs(in: pidFile)
        for pid in pids {
            _ = Darwin.kill(pid, SIGKILL)
        }
        for pid in pids {
            _ = waitForProcessExit(pid, timeout: 1.0)
        }
    }

    private static func isPOSIXError(_ error: Error, code: Int32) -> Bool {
        var current: NSError? = error as NSError
        while let nsError = current {
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(code) {
                return true
            }
            current = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return false
    }

    func testSilentGrandchildHoldingPipesTimesOutAcrossRunnerKeyStoreAndHost() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let directPidFile = dir.appendingPathComponent("direct.pids")
        let grandchildPidFile = dir.appendingPathComponent("grandchild.pids")
        defer { Self.killRecordedPIDs(in: grandchildPidFile) }
        defer { Self.killRecordedPIDs(in: directPidFile) }

        let helper = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(directPidFile.path)"
        /bin/sleep 600 &
        echo "$!" >> "\(grandchildPidFile.path)"
        printf 'partial-output'
        exit 0
        """, in: dir, name: "exiting-child-silent-grandchild.sh")
        try Self.warmScript(helper)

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
                    executable: helper,
                    arguments: ["read", "ssh-ed25519"],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: false
                )
                runnerElapsed = Date().timeIntervalSince(runnerStart)
            } catch {
                unexpectedFailure = "Unexpected SubprocessRunner error: \(error)"
                return
            }

            let storeStart = Date()
            do {
                let store = DeviceKeyStore(helper: helper, validate: { _ in }, timeout: 0.35)
                _ = try store.read(name: "ssh-ed25519")
                unexpectedFailure = "Expected DeviceKeyStore.read to time out on silent grandchild"
                return
            } catch let error as SecretStoreError {
                storeElapsed = Date().timeIntervalSince(storeStart)
                storeError = error
            } catch {
                unexpectedFailure = "Unexpected DeviceKeyStore error: \(error)"
                return
            }

            // Snapshot FD counts while the raw pthread is still alive.
            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0, "proc_pidinfo should report open FDs")
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs on live raw pthread: before=\(before.pipes) after=\(after.pipes)")

        let result = try XCTUnwrap(runnerResult)
        XCTAssertTrue(result.timedOut, "Expected timedOut == true when grandchild holds pipes open after direct child exits 0")
        XCTAssertEqual(result.terminationReason, .exit)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(result.stdout, Data("partial-output".utf8))
        XCTAssertLessThan(runnerElapsed, 3.0, "SubprocessRunner timed out too slowly: \(runnerElapsed)s")

        XCTAssertEqual(storeError, .Failure(details: "Keychain component timed out"))
        XCTAssertLessThan(storeElapsed, 3.0, "DeviceKeyStore timed out too slowly: \(storeElapsed)s")

        let beforeHost = Self.openFDCounts()
        let hostStart = Date()
        do {
            _ = try await LocalHostModel.invoke(["inspect"], executable: helper, timeout: 0.35)
            XCTFail("Expected LocalHostModel.invoke to time out on silent grandchild")
        } catch {
            let hostElapsed = Date().timeIntervalSince(hostStart)
            XCTAssertEqual(error.localizedDescription, "Host command timed out")
            XCTAssertLessThan(hostElapsed, 3.0, "LocalHostModel timed out too slowly: \(hostElapsed)s")
        }
        let afterHost = Self.openFDCounts()
        XCTAssertEqual(afterHost.pipes - beforeHost.pipes, 0, "Leaked PIPE FDs in LocalHostModel timeout: before=\(beforeHost.pipes) after=\(afterHost.pipes)")

        let directPids = Self.readRecordedPIDs(in: directPidFile)
        XCTAssertEqual(directPids.count, 3)
        for pid in directPids {
            XCTAssertTrue(Self.waitForProcessExit(pid), "Direct child pid \(pid) was not reaped")
        }

        let grandchildPids = Self.readRecordedPIDs(in: grandchildPidFile)
        XCTAssertEqual(grandchildPids.count, 3)
        for pid in grandchildPids {
            XCTAssertEqual(Darwin.kill(pid, 0), 0, "Expected grandchild pid \(pid) to still be alive before defer cleanup")
        }
    }

    func testHangingDirectChildAndGrandchildHoldingPipesTimesOutAndReapsDirectChild() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let termDirectPidFile = dir.appendingPathComponent("term-direct.pid")
        let killDirectPidFile = dir.appendingPathComponent("kill-direct.pid")
        let grandchildPidFile = dir.appendingPathComponent("grandchild.pids")
        defer { Self.killRecordedPIDs(in: grandchildPidFile) }
        defer { Self.killRecordedPIDs(in: termDirectPidFile) }
        defer { Self.killRecordedPIDs(in: killDirectPidFile) }

        let hangWithGrandchild = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" > "\(termDirectPidFile.path)"
        trap '' TERM
        /bin/sleep 600 &
        echo "$!" >> "\(grandchildPidFile.path)"
        trap - TERM
        exec /bin/sleep 600
        """, in: dir, name: "hang-with-grandchild.sh")

        let ignoreTermWithGrandchild = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        trap '' TERM
        echo "$$" > "\(killDirectPidFile.path)"
        /bin/sleep 600 &
        echo "$!" >> "\(grandchildPidFile.path)"
        exec /bin/sleep 600
        """, in: dir, name: "ignore-term-with-grandchild.sh")

        try Self.warmScript(hangWithGrandchild)
        try Self.warmScript(ignoreTermWithGrandchild)

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var termResult: SubprocessResult?
        var termElapsed: TimeInterval = 0
        var killResult: SubprocessResult?
        var killElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            let termStart = Date()
            do {
                termResult = try SubprocessRunner.run(
                    executable: hangWithGrandchild,
                    arguments: [],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                termElapsed = Date().timeIntervalSince(termStart)
            } catch {
                unexpectedFailure = "Unexpected error on hangWithGrandchild: \(error)"
                return
            }

            let killStart = Date()
            do {
                killResult = try SubprocessRunner.run(
                    executable: ignoreTermWithGrandchild,
                    arguments: [],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                killElapsed = Date().timeIntervalSince(killStart)
            } catch {
                unexpectedFailure = "Unexpected error on ignoreTermWithGrandchild: \(error)"
                return
            }

            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0)
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs: before=\(before.pipes) after=\(after.pipes)")

        let unwrappedTerm = try XCTUnwrap(termResult)
        XCTAssertTrue(unwrappedTerm.timedOut)
        XCTAssertEqual(unwrappedTerm.terminationReason, .uncaughtSignal)
        XCTAssertEqual(unwrappedTerm.terminationStatus, SIGTERM)
        XCTAssertLessThan(termElapsed, 3.0, "SIGTERM with grandchild took too long: \(termElapsed)s")

        let unwrappedKill = try XCTUnwrap(killResult)
        XCTAssertTrue(unwrappedKill.timedOut)
        XCTAssertEqual(unwrappedKill.terminationReason, .uncaughtSignal)
        XCTAssertEqual(unwrappedKill.terminationStatus, SIGKILL)
        XCTAssertLessThan(killElapsed, 3.0, "SIGKILL escalation with grandchild took too long: \(killElapsed)s")

        for (label, pidFile) in [("term-direct", termDirectPidFile), ("kill-direct", killDirectPidFile)] {
            let pids = Self.readRecordedPIDs(in: pidFile)
            XCTAssertEqual(pids.count, 1, "Expected \(label) to record its PID")
            for pid in pids {
                XCTAssertTrue(Self.waitForProcessExit(pid), "\(label) pid \(pid) was not reaped")
            }
        }

        let grandchildPids = Self.readRecordedPIDs(in: grandchildPidFile)
        XCTAssertEqual(grandchildPids.count, 2)
        for pid in grandchildPids {
            XCTAssertEqual(Darwin.kill(pid, 0), 0, "Expected grandchild pid \(pid) to remain alive until defer cleanup")
        }
    }

    func testChildClosingStdoutStderrEarlyThenHangingTimesOutAndReaps() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let termPidFile = dir.appendingPathComponent("early-close-term.pid")
        let killPidFile = dir.appendingPathComponent("early-close-kill.pid")
        defer { Self.killRecordedPIDs(in: termPidFile) }
        defer { Self.killRecordedPIDs(in: killPidFile) }

        let earlyCloseHang = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" > "\(termPidFile.path)"
        exec >/dev/null 2>&1
        exec /bin/sleep 600
        """, in: dir, name: "early-close-hang.sh")

        let earlyCloseIgnoreTerm = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        trap '' TERM
        echo "$$" > "\(killPidFile.path)"
        exec >/dev/null 2>&1
        exec /bin/sleep 600
        """, in: dir, name: "early-close-ignore-term.sh")

        try Self.warmScript(earlyCloseHang)
        try Self.warmScript(earlyCloseIgnoreTerm)

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var termResult: SubprocessResult?
        var termElapsed: TimeInterval = 0
        var killResult: SubprocessResult?
        var killElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            let termStart = Date()
            do {
                termResult = try SubprocessRunner.run(
                    executable: earlyCloseHang,
                    arguments: [],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                termElapsed = Date().timeIntervalSince(termStart)
            } catch {
                unexpectedFailure = "Unexpected error on earlyCloseHang: \(error)"
                return
            }

            let killStart = Date()
            do {
                killResult = try SubprocessRunner.run(
                    executable: earlyCloseIgnoreTerm,
                    arguments: [],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                killElapsed = Date().timeIntervalSince(killStart)
            } catch {
                unexpectedFailure = "Unexpected error on earlyCloseIgnoreTerm: \(error)"
                return
            }

            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0)
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs: before=\(before.pipes) after=\(after.pipes)")

        let unwrappedTerm = try XCTUnwrap(termResult)
        XCTAssertTrue(unwrappedTerm.timedOut)
        XCTAssertEqual(unwrappedTerm.terminationReason, .uncaughtSignal)
        XCTAssertEqual(unwrappedTerm.terminationStatus, SIGTERM)
        XCTAssertLessThan(termElapsed, 3.0, "Early-close SIGTERM took too long: \(termElapsed)s")

        let unwrappedKill = try XCTUnwrap(killResult)
        XCTAssertTrue(unwrappedKill.timedOut)
        XCTAssertEqual(unwrappedKill.terminationReason, .uncaughtSignal)
        XCTAssertEqual(unwrappedKill.terminationStatus, SIGKILL)
        XCTAssertLessThan(killElapsed, 3.0, "Early-close SIGKILL escalation took too long: \(killElapsed)s")

        for (label, pidFile) in [("early-close-term", termPidFile), ("early-close-kill", killPidFile)] {
            let pids = Self.readRecordedPIDs(in: pidFile)
            XCTAssertEqual(pids.count, 1, "Expected \(label) to record its PID")
            for pid in pids {
                XCTAssertTrue(Self.waitForProcessExit(pid), "\(label) pid \(pid) was not reaped")
            }
        }
    }

    func testLargeStdinBlockedByChildOrGrandchildTimesOutWithoutBlocking() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let directPidFile = dir.appendingPathComponent("stdin-direct.pids")
        let grandchildPidFile = dir.appendingPathComponent("stdin-grandchild.pids")
        defer { Self.killRecordedPIDs(in: grandchildPidFile) }
        defer { Self.killRecordedPIDs(in: directPidFile) }

        // Direct child never reads stdin and hangs.
        let directIgnoreStdin = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(directPidFile.path)"
        exec /bin/sleep 600
        """, in: dir, name: "direct-ignore-stdin.sh")

        // Direct child passes stdin pipe explicitly to a silent grandchild (POSIX '&' redirects
        // stdin to /dev/null unless redirected), closes stdout/stderr, and exits 0 immediately.
        let grandchildHoldsStdin = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(directPidFile.path)"
        exec 3<&0
        /bin/sleep 600 <&3 >/dev/null 2>&1 &
        echo "$!" >> "\(grandchildPidFile.path)"
        exec 3<&-
        exit 0
        """, in: dir, name: "grandchild-holds-stdin.sh")

        try Self.warmScript(directIgnoreStdin)
        try Self.warmScript(grandchildHoldsStdin)

        let largeInput = Data(repeating: 0x5A, count: 256 * 1024)
        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var directResult: SubprocessResult?
        var directElapsed: TimeInterval = 0
        var grandchildResult: SubprocessResult?
        var grandchildElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            let directStart = Date()
            do {
                directResult = try SubprocessRunner.run(
                    executable: directIgnoreStdin,
                    arguments: [],
                    input: largeInput,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                directElapsed = Date().timeIntervalSince(directStart)
            } catch {
                unexpectedFailure = "Unexpected error on directIgnoreStdin: \(error)"
                return
            }

            let grandchildStart = Date()
            do {
                grandchildResult = try SubprocessRunner.run(
                    executable: grandchildHoldsStdin,
                    arguments: [],
                    input: largeInput,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024
                )
                grandchildElapsed = Date().timeIntervalSince(grandchildStart)
            } catch {
                unexpectedFailure = "Unexpected error on grandchildHoldsStdin: \(error)"
                return
            }

            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0)
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs on blocked stdin timeout: before=\(before.pipes) after=\(after.pipes)")

        let unwrappedDirect = try XCTUnwrap(directResult)
        XCTAssertTrue(unwrappedDirect.timedOut)
        XCTAssertLessThan(directElapsed, 3.0, "Direct blocked stdin took too long: \(directElapsed)s")

        let unwrappedGrandchild = try XCTUnwrap(grandchildResult)
        XCTAssertTrue(unwrappedGrandchild.timedOut)
        XCTAssertEqual(unwrappedGrandchild.terminationReason, .exit)
        XCTAssertEqual(unwrappedGrandchild.terminationStatus, 0)
        XCTAssertLessThan(grandchildElapsed, 3.0, "Grandchild-held stdin took too long: \(grandchildElapsed)s")

        let directPids = Self.readRecordedPIDs(in: directPidFile)
        XCTAssertEqual(directPids.count, 2)
        for pid in directPids {
            XCTAssertTrue(Self.waitForProcessExit(pid), "Direct child pid \(pid) was not reaped")
        }

        let grandchildPids = Self.readRecordedPIDs(in: grandchildPidFile)
        XCTAssertEqual(grandchildPids.count, 1)
        for pid in grandchildPids {
            XCTAssertEqual(Darwin.kill(pid, 0), 0, "Expected stdin-holding grandchild pid \(pid) to remain alive until defer cleanup")
        }
    }

    func testFatalOverflowWithSilentGrandchildHoldingOtherPipeReturnsPromptly() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let directPidFile = dir.appendingPathComponent("overflow-direct.pids")
        let grandchildPidFile = dir.appendingPathComponent("overflow-grandchild.pids")
        defer { Self.killRecordedPIDs(in: grandchildPidFile) }
        defer { Self.killRecordedPIDs(in: directPidFile) }

        // Silent grandchild ignores SIGTERM (surviving Process.terminate() group signaling) and
        // holds stderr open while direct child overflows stdout (>64 KiB).
        let stdoutOverflowSilentStderrGrandchild = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(directPidFile.path)"
        trap '' TERM
        /bin/sleep 600 >/dev/null &
        echo "$!" >> "\(grandchildPidFile.path)"
        trap - TERM
        printf 'buffered-stderr-diag\\n' >&2
        dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'O'
        """, in: dir, name: "stdout-overflow-silent-stderr-grandchild.sh")

        // Silent grandchild ignores SIGTERM and holds stdout open while direct child overflows stderr (>16 KiB).
        let stderrOverflowSilentStdoutGrandchild = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(directPidFile.path)"
        trap '' TERM
        /bin/sleep 600 2>/dev/null &
        echo "$!" >> "\(grandchildPidFile.path)"
        trap - TERM
        dd if=/dev/zero bs=1024 count=256 2>/dev/null | tr '\\0' 'E' >&2
        """, in: dir, name: "stderr-overflow-silent-stdout-grandchild.sh")

        try Self.warmScript(stdoutOverflowSilentStderrGrandchild)
        try Self.warmScript(stderrOverflowSilentStdoutGrandchild)

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var stdoutOverflowResult: SubprocessResult?
        var stdoutOverflowElapsed: TimeInterval = 0
        var stderrOverflowResult: SubprocessResult?
        var stderrOverflowElapsed: TimeInterval = 0
        var storeError: SecretStoreError?
        var storeElapsed: TimeInterval = 0
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            let stdoutStart = Date()
            do {
                stdoutOverflowResult = try SubprocessRunner.run(
                    executable: stdoutOverflowSilentStderrGrandchild,
                    arguments: ["read", "ssh-ed25519"],
                    input: nil,
                    timeout: 10,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: false
                )
                stdoutOverflowElapsed = Date().timeIntervalSince(stdoutStart)
            } catch {
                unexpectedFailure = "Unexpected error on stdout overflow: \(error)"
                return
            }

            let storeStart = Date()
            do {
                let store = DeviceKeyStore(helper: stdoutOverflowSilentStderrGrandchild, validate: { _ in }, timeout: 10)
                _ = try store.read(name: "ssh-ed25519")
                unexpectedFailure = "Expected DeviceKeyStore.read to fail on stdout overflow"
                return
            } catch let error as SecretStoreError {
                storeElapsed = Date().timeIntervalSince(storeStart)
                storeError = error
            } catch {
                unexpectedFailure = "Unexpected DeviceKeyStore error on stdout overflow: \(error)"
                return
            }

            let stderrStart = Date()
            do {
                stderrOverflowResult = try SubprocessRunner.run(
                    executable: stderrOverflowSilentStdoutGrandchild,
                    arguments: ["inspect"],
                    input: nil,
                    timeout: 10,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: true
                )
                stderrOverflowElapsed = Date().timeIntervalSince(stderrStart)
            } catch {
                unexpectedFailure = "Unexpected error on stderr overflow: \(error)"
                return
            }

            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0)
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs on fatal overflow: before=\(before.pipes) after=\(after.pipes)")

        let unwrappedStdout = try XCTUnwrap(stdoutOverflowResult)
        XCTAssertTrue(unwrappedStdout.stdoutExceeded)
        XCTAssertFalse(unwrappedStdout.timedOut)
        XCTAssertEqual(unwrappedStdout.stdout.count, 64 * 1024)
        XCTAssertEqual(
            String(decoding: unwrappedStdout.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines),
            "buffered-stderr-diag"
        )
        XCTAssertLessThan(stdoutOverflowElapsed, 3.0, "Stdout overflow blocked on silent stderr grandchild: \(stdoutOverflowElapsed)s")

        XCTAssertNotNil(storeError)
        XCTAssertNotEqual(storeError, .Failure(details: "Keychain component timed out"))
        XCTAssertLessThan(storeElapsed, 3.0, "DeviceKeyStore stdout overflow blocked on silent stderr grandchild: \(storeElapsed)s")

        let unwrappedStderr = try XCTUnwrap(stderrOverflowResult)
        XCTAssertTrue(unwrappedStderr.stderrExceeded)
        XCTAssertFalse(unwrappedStderr.timedOut)
        XCTAssertEqual(unwrappedStderr.stderr.count, 16 * 1024)
        XCTAssertLessThan(stderrOverflowElapsed, 3.0, "Stderr overflow blocked on silent stdout grandchild: \(stderrOverflowElapsed)s")

        let beforeHost = Self.openFDCounts()
        let hostStart = Date()
        do {
            _ = try await LocalHostModel.invoke(["inspect"], executable: stderrOverflowSilentStdoutGrandchild, timeout: 10)
            XCTFail("Expected LocalHostModel.invoke to fail on fatal stderr overflow")
        } catch {
            let hostElapsed = Date().timeIntervalSince(hostStart)
            XCTAssertEqual(error.localizedDescription, "Host response exceeded its size limit")
            XCTAssertLessThan(hostElapsed, 3.0, "LocalHostModel stderr overflow blocked on silent stdout grandchild: \(hostElapsed)s")
        }
        let afterHost = Self.openFDCounts()
        XCTAssertEqual(afterHost.pipes - beforeHost.pipes, 0, "Leaked PIPE FDs in LocalHostModel overflow: before=\(beforeHost.pipes) after=\(afterHost.pipes)")

        let directPids = Self.readRecordedPIDs(in: directPidFile)
        XCTAssertEqual(directPids.count, 4)
        for pid in directPids {
            XCTAssertTrue(Self.waitForProcessExit(pid), "Direct overflowing child pid \(pid) was not reaped")
        }

        let grandchildPids = Self.readRecordedPIDs(in: grandchildPidFile)
        XCTAssertEqual(grandchildPids.count, 4)
        for pid in grandchildPids {
            XCTAssertEqual(Darwin.kill(pid, 0), 0, "Expected silent grandchild pid \(pid) to remain alive until defer cleanup")
        }
    }

    func testTimeoutBoundsContinuousStderrFloodAndEarlyStdinCloseExitZero() throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let pidFile = dir.appendingPathComponent("bounds.pids")
        defer { Self.killRecordedPIDs(in: pidFile) }

        let fastHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        printf 'fast-ok'
        """, in: dir, name: "fast.sh")

        let sleepHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(pidFile.path)"
        exec /bin/sleep 600
        """, in: dir, name: "sleep-bounds.sh")

        let stderrFloodHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        if [ "${1:-}" = "warmup" ]; then
            exit 0
        fi
        echo "$$" >> "\(pidFile.path)"
        exec /usr/bin/yes >&2
        """, in: dir, name: "stderr-flood.sh")

        let closeStdinExitZeroHelper = try Self.writeExecutableScript("""
        #!/bin/sh
        exec <&-
        exit 0
        """, in: dir, name: "close-stdin-exit-zero.sh")

        try Self.warmScript(sleepHelper)
        try Self.warmScript(stderrFloodHelper)

        var before = FDCounts(total: 0, pipes: 0)
        var after = FDCounts(total: 0, pipes: 0)
        var zeroResults: [SubprocessResult] = []
        var largeResults: [SubprocessResult] = []
        var floodResult: SubprocessResult?
        var floodElapsed: TimeInterval = 0
        var earlyCloseError: Error?
        var unexpectedFailure: String?

        try Self.runOnRawPthread {
            before = Self.openFDCounts()

            // 1. timeout <= 0 and NaN must time out immediately and reap child cleanly.
            for nonPositiveTimeout in [0.0, -1.0, Double.nan] {
                do {
                    let result = try SubprocessRunner.run(
                        executable: sleepHelper,
                        arguments: [],
                        input: nil,
                        timeout: nonPositiveTimeout,
                        stdoutLimit: 1024,
                        stderrLimit: 1024
                    )
                    zeroResults.append(result)
                } catch {
                    unexpectedFailure = "Unexpected error on timeout \(nonPositiveTimeout): \(error)"
                    return
                }
            }

            // 2. Very large / infinite timeouts must not overflow Int32 poll timeout or DispatchTime.
            for hugeTimeout in [TimeInterval(Int32.max), TimeInterval.greatestFiniteMagnitude, TimeInterval.infinity] {
                do {
                    let result = try SubprocessRunner.run(
                        executable: fastHelper,
                        arguments: [],
                        input: Data(),
                        timeout: hugeTimeout,
                        stdoutLimit: 1024,
                        stderrLimit: 1024
                    )
                    largeResults.append(result)
                } catch {
                    unexpectedFailure = "Unexpected error on huge timeout \(hugeTimeout): \(error)"
                    return
                }
            }

            // 3. Continuous stderr flood with terminateOnStderrOverflow == false must still honor timeout.
            let floodStart = Date()
            do {
                floodResult = try SubprocessRunner.run(
                    executable: stderrFloodHelper,
                    arguments: [],
                    input: nil,
                    timeout: 0.35,
                    stdoutLimit: 64 * 1024,
                    stderrLimit: 16 * 1024,
                    terminateOnStderrOverflow: false
                )
                floodElapsed = Date().timeIntervalSince(floodStart)
            } catch {
                unexpectedFailure = "Unexpected error on stderr flood: \(error)"
                return
            }

            // 4. Child closing stdin early and exiting 0 must surface EPIPE instead of silently succeeding.
            do {
                _ = try SubprocessRunner.run(
                    executable: closeStdinExitZeroHelper,
                    arguments: [],
                    input: Data(repeating: 0x41, count: 256 * 1024),
                    timeout: 5,
                    stdoutLimit: 1024,
                    stderrLimit: 1024
                )
                unexpectedFailure = "Expected EPIPE error when child closes stdin early and exits 0"
                return
            } catch {
                earlyCloseError = error
            }

            after = Self.openFDCounts()
        }

        XCTAssertNil(unexpectedFailure)
        XCTAssertGreaterThan(before.total, 0)
        XCTAssertEqual(after.pipes - before.pipes, 0, "Leaked PIPE FDs in bounds/flood test: before=\(before.pipes) after=\(after.pipes)")

        XCTAssertEqual(zeroResults.count, 3)
        for result in zeroResults {
            XCTAssertTrue(result.timedOut)
        }

        XCTAssertEqual(largeResults.count, 3)
        for result in largeResults {
            XCTAssertFalse(result.timedOut)
            XCTAssertEqual(result.terminationReason, .exit)
            XCTAssertEqual(result.terminationStatus, 0)
            XCTAssertEqual(result.stdout, Data("fast-ok".utf8))
        }

        let unwrappedFlood = try XCTUnwrap(floodResult)
        XCTAssertTrue(unwrappedFlood.timedOut)
        XCTAssertTrue(unwrappedFlood.stderrExceeded)
        XCTAssertEqual(unwrappedFlood.stderr.count, 16 * 1024)
        XCTAssertLessThan(floodElapsed, 3.0, "Continuous stderr flood starved timeout: \(floodElapsed)s")

        let unwrappedEarlyCloseError = try XCTUnwrap(earlyCloseError)
        XCTAssertTrue(Self.isPOSIXError(unwrappedEarlyCloseError, code: EPIPE), "Expected EPIPE, got \(unwrappedEarlyCloseError)")

        for pid in Self.readRecordedPIDs(in: pidFile) {
            XCTAssertTrue(Self.waitForProcessExit(pid), "Child pid \(pid) was not reaped")
        }
    }
}
