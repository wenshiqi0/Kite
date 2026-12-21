import Foundation
import Darwin

struct SubprocessResult: Sendable {
    let stdout: Data
    let stderr: Data
    let stdoutExceeded: Bool
    let stderrExceeded: Bool
    let terminationStatus: Int32
    let terminationReason: Process.TerminationReason
    let timedOut: Bool
}

enum SubprocessRunner {
    private static let readChunkSize = 8192

    private struct StreamReadOutcome: Sendable {
        let data: Data
        let exceeded: Bool
    }

    private final class StreamReadBox: @unchecked Sendable {
        private let lock = NSLock()
        private var outcome = StreamReadOutcome(data: Data(), exceeded: false)
        private var error: Error?

        func setResult(_ outcome: StreamReadOutcome) {
            lock.withLock { self.outcome = outcome }
        }

        func setError(_ error: Error) {
            lock.withLock { self.error = error }
        }

        func take() -> (StreamReadOutcome, Error?) {
            lock.withLock { (outcome, error) }
        }
    }

    private final class ProcessControl: @unchecked Sendable {
        private static let killGraceInterval: TimeInterval = 0.5

        private let lock = NSLock()
        private var process: Process?
        private var finished = false
        private var timedOut = false
        private var terminated = false
        private var killTimer: DispatchSourceTimer?

        init(process: Process) {
            self.process = process
        }

        deinit {
            if let killTimer {
                killTimer.cancel()
                killTimer.setEventHandler(handler: nil)
            }
        }

        func terminateForTimeout() {
            lock.withLock {
                guard !finished, !terminated, let process, process.isRunning else { return }
                timedOut = true
                startTerminationLocked(process: process)
            }
        }

        func terminateIfRunning() {
            lock.withLock {
                guard !finished, !terminated, let process else { return }
                if process.isRunning {
                    startTerminationLocked(process: process)
                } else {
                    terminated = true
                }
            }
        }

        private func startTerminationLocked(process: Process) {
            terminated = true
            process.terminate()
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + Self.killGraceInterval)
            timer.setEventHandler { [weak self] in
                self?.forceKillIfRunning()
            }
            killTimer = timer
            timer.resume()
        }

        private func forceKillIfRunning() {
            lock.withLock {
                guard !finished, let process, process.isRunning else { return }
                let pid = process.processIdentifier
                if pid > 0 {
                    _ = Darwin.kill(pid, SIGKILL)
                }
            }
        }

        func markFinished() -> Bool {
            let (wasTimedOut, pendingKillTimer): (Bool, DispatchSourceTimer?) = lock.withLock {
                finished = true
                process = nil
                let timer = killTimer
                killTimer = nil
                return (timedOut, timer)
            }
            if let pendingKillTimer {
                pendingKillTimer.cancel()
                pendingKillTimer.setEventHandler(handler: nil)
            }
            return wasTimedOut
        }
    }

    static func run(
        executable: URL,
        arguments: [String],
        input: Data? = nil,
        timeout: TimeInterval,
        stdoutLimit: Int,
        stderrLimit: Int,
        terminateOnStderrOverflow: Bool = false
    ) throws -> SubprocessResult {
        try autoreleasepool {
            let process = Process()
            let inputPipe: Pipe? = input != nil ? Pipe() : nil
            let outputPipe = Pipe()
            let errorPipe = Pipe()
            process.executableURL = executable
            process.arguments = arguments
            process.standardInput = inputPipe ?? FileHandle.nullDevice
            process.standardOutput = outputPipe
            process.standardError = errorPipe

            var launched = false
            var inputWriteClosed = false
            var outputReadClosed = false
            var stderrReaderStarted = false
            // Runs last: after child reaping and concurrent stderr reader completion.
            defer {
                if let inputPipe, !inputWriteClosed {
                    try? inputPipe.fileHandleForWriting.close()
                }
                if !outputReadClosed {
                    try? outputPipe.fileHandleForReading.close()
                }
                if !stderrReaderStarted {
                    try? errorPipe.fileHandleForReading.close()
                }
                if !launched {
                    if let inputPipe {
                        try? inputPipe.fileHandleForReading.close()
                    }
                    try? outputPipe.fileHandleForWriting.close()
                    try? errorPipe.fileHandleForWriting.close()
                }
            }

            try process.run()
            launched = true

            let control = ProcessControl(process: process)
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: .now() + max(timeout, 0))
            timer.setEventHandler {
                control.terminateForTimeout()
            }
            timer.resume()

            let ioGroup = DispatchGroup()
            let stderrState = StreamReadBox()
            let errorReadHandle = errorPipe.fileHandleForReading
            stderrReaderStarted = true
            ioGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    // Close parent stderr read end immediately upon exit/overflow so grandchildren
                    // cannot block on a full stderr pipe while holding stdout open.
                    try? errorReadHandle.close()
                    ioGroup.leave()
                }
                do {
                    let outcome = try readStream(
                        from: errorReadHandle,
                        captureLimit: stderrLimit,
                        terminateOnOverflow: terminateOnStderrOverflow,
                        onOverflow: { control.terminateIfRunning() }
                    )
                    stderrState.setResult(outcome)
                } catch {
                    stderrState.setError(error)
                }
            }

            var reaped = false
            // Runs before FD closure so readers and timer never race with close() or PID reuse.
            defer {
                if !reaped {
                    if let inputPipe, !inputWriteClosed {
                        inputWriteClosed = true
                        try? inputPipe.fileHandleForWriting.close()
                    }
                    if !outputReadClosed {
                        outputReadClosed = true
                        try? outputPipe.fileHandleForReading.close()
                    }
                    control.terminateIfRunning()
                    ioGroup.wait()
                    process.waitUntilExit()
                    reaped = true
                }
                _ = control.markFinished()
                timer.cancel()
                timer.setEventHandler(handler: nil)
            }

            var inputWriteError: Error?
            if let input, let inputPipe {
                let writeHandle = inputPipe.fileHandleForWriting
                _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
                if !input.isEmpty {
                    do {
                        try autoreleasepool {
                            try writeHandle.write(contentsOf: input)
                        }
                    } catch {
                        if isPOSIXError(error, code: EPIPE) {
                            inputWriteError = error
                        } else {
                            throw error
                        }
                    }
                }
                inputWriteClosed = true
                try? writeHandle.close()
            }

            let stdoutOutcome = try readStream(
                from: outputPipe.fileHandleForReading,
                captureLimit: stdoutLimit,
                terminateOnOverflow: true,
                onOverflow: { control.terminateIfRunning() }
            )
            // Close parent stdout read end before waiting on stderr/child so grandchildren
            // cannot block on a full stdout pipe while holding stderr open.
            outputReadClosed = true
            try? outputPipe.fileHandleForReading.close()

            ioGroup.wait()
            process.waitUntilExit()
            reaped = true
            let timedOut = control.markFinished()

            let (stderrOutcome, stderrError) = stderrState.take()
            if !timedOut, process.terminationReason == .exit, process.terminationStatus == 0 {
                if let inputWriteError {
                    throw inputWriteError
                }
                if let stderrError {
                    throw stderrError
                }
            }

            return SubprocessResult(
                stdout: stdoutOutcome.data,
                stderr: stderrOutcome.data,
                stdoutExceeded: stdoutOutcome.exceeded,
                stderrExceeded: stderrOutcome.exceeded,
                terminationStatus: process.terminationStatus,
                terminationReason: process.terminationReason,
                timedOut: timedOut
            )
        }
    }

    private static func readStream(
        from handle: FileHandle,
        captureLimit: Int,
        terminateOnOverflow: Bool,
        onOverflow: () -> Void
    ) throws -> StreamReadOutcome {
        let limit = max(captureLimit, 0)
        var buffer = Data()
        var totalBytes = 0
        var exceeded = false

        while true {
            let chunk: Data?
            do {
                chunk = try autoreleasepool {
                    try handle.read(upToCount: readChunkSize)
                }
            } catch {
                if isPOSIXError(error, code: EINTR) {
                    continue
                }
                throw error
            }
            guard let chunk, !chunk.isEmpty else {
                break
            }
            totalBytes += chunk.count
            if buffer.count < limit {
                let remaining = limit - buffer.count
                if chunk.count <= remaining {
                    buffer.append(chunk)
                } else {
                    buffer.append(chunk.prefix(remaining))
                }
            }
            if totalBytes > limit {
                exceeded = true
                if terminateOnOverflow {
                    onOverflow()
                    break
                }
            }
        }

        return StreamReadOutcome(data: buffer, exceeded: exceeded)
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
}
