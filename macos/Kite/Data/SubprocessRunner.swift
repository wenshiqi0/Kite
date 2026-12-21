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
    private static let maxBytesPerTurn = 64 * 1024
    private static let postOverflowDrainLimit = 64 * 1024

    private struct ManagedPipeHandle {
        let handle: FileHandle
        private(set) var fd: Int32
        private(set) var isOpen = true

        init(_ handle: FileHandle) {
            self.handle = handle
            self.fd = handle.fileDescriptor
        }

        mutating func close() {
            guard isOpen else { return }
            isOpen = false
            fd = -1
            try? handle.close()
        }
    }

    private struct StreamBuffer {
        let limit: Int
        var data = Data()
        var totalBytes = 0
        var exceeded = false

        init(limit: Int) {
            self.limit = max(limit, 0)
        }

        mutating func append(scratch: [UInt8], count: Int) {
            guard count > 0 else { return }
            if totalBytes <= limit {
                let (nextTotal, overflow) = totalBytes.addingReportingOverflow(count)
                totalBytes = overflow ? Int.max : nextTotal
            }
            if data.count < limit {
                let remaining = limit - data.count
                let toCopy = min(count, remaining)
                if toCopy > 0 {
                    scratch.withUnsafeBytes { rawBuffer in
                        if let base = rawBuffer.baseAddress {
                            data.append(base.assumingMemoryBound(to: UInt8.self), count: toCopy)
                        }
                    }
                }
            }
            if totalBytes > limit {
                exceeded = true
            }
        }
    }

    private enum ReadTurnResult {
        case active
        case eof
        case fatalOverflow
        case error(NSError)
    }

    private enum WriteTurnResult {
        case active
        case finished
        case brokenPipe(NSError)
        case error(NSError)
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

        /// Fired by the monotonic deadline timer to bound waitUntilExit() when pipes hit EOF early.
        func terminateForTimeout() {
            lock.withLock {
                guard !finished, !terminated, let process, process.isRunning else { return }
                timedOut = true
                startTerminationLocked(process: process)
            }
        }

        /// Called by the runner thread when the poll() loop expires at the monotonic deadline.
        /// Marks timedOut even if the direct child already exited while a grandchild held pipes open.
        func markTimedOutAndTerminate() {
            lock.withLock {
                guard !finished else { return }
                timedOut = true
                guard !terminated, let process else { return }
                if process.isRunning {
                    startTerminationLocked(process: process)
                } else {
                    terminated = true
                }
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
            timer.schedule(deadline: .now() + Self.killGraceInterval, leeway: .milliseconds(5))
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
            var inputWrite = inputPipe.map { ManagedPipeHandle($0.fileHandleForWriting) }
            var stdoutRead = ManagedPipeHandle(outputPipe.fileHandleForReading)
            var stderrRead = ManagedPipeHandle(errorPipe.fileHandleForReading)

            // Runs last: guarantees every pipe handle is closed via FileHandle.close() on all paths.
            defer {
                inputWrite?.close()
                stdoutRead.close()
                stderrRead.close()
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

            let startNs = monotonicNanoseconds()
            let deadlineNs = deadlineNanoseconds(now: startNs, timeout: timeout)
            let dispatchDeadline: DispatchTime = deadlineNs == UInt64.max
                ? .distantFuture
                : DispatchTime(uptimeNanoseconds: deadlineNs)

            let control = ProcessControl(process: process)
            let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
            timer.schedule(deadline: dispatchDeadline, leeway: .milliseconds(5))
            timer.setEventHandler {
                control.terminateForTimeout()
            }
            timer.resume()

            var reaped = false
            // Runs before outer FD cleanup: on thrown errors, closes parent pipes, terminates & reaps child,
            // and disarms timers before leaving the autoreleasepool.
            defer {
                if !reaped {
                    inputWrite?.close()
                    stdoutRead.close()
                    stderrRead.close()
                    control.terminateIfRunning()
                    process.waitUntilExit()
                    reaped = true
                }
                _ = control.markFinished()
                timer.cancel()
                timer.setEventHandler(handler: nil)
            }

            if let input {
                if input.isEmpty {
                    inputWrite?.close()
                } else if let writeFd = inputWrite?.fd {
                    _ = fcntl(writeFd, F_SETNOSIGPIPE, 1)
                    try setNonBlocking(writeFd)
                }
            }
            try setNonBlocking(stdoutRead.fd)
            try setNonBlocking(stderrRead.fd)

            var stdoutStream = StreamBuffer(limit: stdoutLimit)
            var stderrStream = StreamBuffer(limit: stderrLimit)
            var inputOffset = 0
            var inputWriteError: Error?
            var stderrError: Error?
            var ioTimedOut = false
            var fatalOverflow = false
            var scratch = [UInt8](repeating: 0, count: readChunkSize)
            var pollFds: [pollfd] = []
            pollFds.reserveCapacity(3)

            while (inputWrite?.isOpen == true) || stdoutRead.isOpen || stderrRead.isOpen {
                let nowNs = monotonicNanoseconds()
                if nowNs >= deadlineNs {
                    ioTimedOut = true
                    break
                }

                pollFds.removeAll(keepingCapacity: true)
                var stdoutIndex: Int?
                var stderrIndex: Int?
                var stdinIndex: Int?

                if stdoutRead.isOpen {
                    stdoutIndex = pollFds.count
                    pollFds.append(pollfd(fd: stdoutRead.fd, events: Int16(POLLIN), revents: 0))
                }
                if stderrRead.isOpen {
                    stderrIndex = pollFds.count
                    pollFds.append(pollfd(fd: stderrRead.fd, events: Int16(POLLIN), revents: 0))
                }
                if let currentInput = inputWrite, currentInput.isOpen {
                    stdinIndex = pollFds.count
                    pollFds.append(pollfd(fd: currentInput.fd, events: Int16(POLLOUT), revents: 0))
                }

                let timeoutMs = pollTimeoutMilliseconds(remainingNanoseconds: deadlineNs - nowNs)
                let ready = pollFds.withUnsafeMutableBufferPointer { buffer in
                    Darwin.poll(buffer.baseAddress, nfds_t(buffer.count), timeoutMs)
                }
                if ready < 0 {
                    let err = errno
                    if err == EINTR {
                        continue
                    }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
                }
                if ready == 0 {
                    continue
                }

                if let stdoutIndex, stdoutRead.isOpen {
                    let revents = pollFds[stdoutIndex].revents
                    if (revents & Int16(POLLNVAL)) != 0 {
                        stdoutRead.close()
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF))
                    }
                    if (revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        switch readAvailable(
                            from: &stdoutRead,
                            into: &stdoutStream,
                            terminateOnOverflow: true,
                            scratch: &scratch
                        ) {
                        case .active, .eof:
                            break
                        case .fatalOverflow:
                            fatalOverflow = true
                            stdoutRead.close()
                            inputWrite?.close()
                            control.terminateIfRunning()
                            if stderrRead.isOpen {
                                drainAfterFatalOverflow(
                                    from: &stderrRead,
                                    into: &stderrStream,
                                    scratch: &scratch
                                )
                                stderrRead.close()
                            }
                        case .error(let err):
                            throw err
                        }
                    }
                }
                if fatalOverflow {
                    break
                }

                if let stderrIndex, stderrRead.isOpen {
                    let revents = pollFds[stderrIndex].revents
                    if (revents & Int16(POLLNVAL)) != 0 {
                        stderrRead.close()
                        if stderrError == nil {
                            stderrError = NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF))
                        }
                    } else if (revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        switch readAvailable(
                            from: &stderrRead,
                            into: &stderrStream,
                            terminateOnOverflow: terminateOnStderrOverflow,
                            scratch: &scratch
                        ) {
                        case .active, .eof:
                            break
                        case .fatalOverflow:
                            fatalOverflow = true
                            stderrRead.close()
                            inputWrite?.close()
                            control.terminateIfRunning()
                            if stdoutRead.isOpen {
                                drainAfterFatalOverflow(
                                    from: &stdoutRead,
                                    into: &stdoutStream,
                                    scratch: &scratch
                                )
                                stdoutRead.close()
                            }
                        case .error(let err):
                            if stderrError == nil {
                                stderrError = err
                            }
                        }
                    }
                }
                if fatalOverflow {
                    break
                }

                if let stdinIndex, let input, var currentInput = inputWrite, currentInput.isOpen {
                    let revents = pollFds[stdinIndex].revents
                    if (revents & Int16(POLLNVAL)) != 0 {
                        currentInput.close()
                        inputWrite = currentInput
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EBADF))
                    }
                    if (revents & Int16(POLLOUT | POLLHUP | POLLERR)) != 0 {
                        let result = writeAvailable(
                            to: &currentInput,
                            from: input,
                            offset: &inputOffset,
                            sawHangup: (revents & Int16(POLLHUP)) != 0
                        )
                        inputWrite = currentInput
                        switch result {
                        case .active, .finished:
                            break
                        case .brokenPipe(let err):
                            inputWriteError = err
                        case .error(let err):
                            throw err
                        }
                    }
                }
            }

            if ioTimedOut {
                control.markTimedOutAndTerminate()
            }

            inputWrite?.close()
            stdoutRead.close()
            stderrRead.close()

            process.waitUntilExit()
            reaped = true
            let timedOut = control.markFinished()

            if !timedOut, !fatalOverflow, process.terminationReason == .exit, process.terminationStatus == 0 {
                if let inputWriteError {
                    throw inputWriteError
                }
                if let stderrError {
                    throw stderrError
                }
            }

            return SubprocessResult(
                stdout: stdoutStream.data,
                stderr: stderrStream.data,
                stdoutExceeded: stdoutStream.exceeded,
                stderrExceeded: stderrStream.exceeded,
                terminationStatus: process.terminationStatus,
                terminationReason: process.terminationReason,
                timedOut: timedOut
            )
        }
    }

    private static func monotonicNanoseconds() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }

    private static func deadlineNanoseconds(now: UInt64, timeout: TimeInterval) -> UInt64 {
        guard !timeout.isNaN, timeout > 0 else {
            return now
        }
        guard timeout.isFinite else {
            return UInt64.max
        }
        let maxDeltaNs = UInt64(Int64.max)
        let maxTimeoutSeconds = Double(maxDeltaNs / 1_000_000_000)
        if timeout >= maxTimeoutSeconds {
            return UInt64.max
        }
        let scaled = (timeout * 1_000_000_000).rounded(.up)
        guard scaled < Double(maxDeltaNs) else {
            return UInt64.max
        }
        let (sum, overflow) = now.addingReportingOverflow(UInt64(scaled))
        return overflow ? UInt64.max : sum
    }

    private static func pollTimeoutMilliseconds(remainingNanoseconds: UInt64) -> Int32 {
        guard remainingNanoseconds > 0 else {
            return 0
        }
        let wholeMs = remainingNanoseconds / 1_000_000
        let remNs = remainingNanoseconds % 1_000_000
        let ceilMs = remNs == 0 ? wholeMs : wholeMs + 1
        return ceilMs > UInt64(Int32.max) ? Int32.max : Int32(ceilMs)
    }

    private static func setNonBlocking(_ fd: Int32) throws {
        let flags = fcntl(fd, F_GETFL, 0)
        guard flags != -1 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        guard fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
    }

    private static func readAvailable(
        from handle: inout ManagedPipeHandle,
        into stream: inout StreamBuffer,
        terminateOnOverflow: Bool,
        scratch: inout [UInt8]
    ) -> ReadTurnResult {
        var readThisTurn = 0
        while readThisTurn < maxBytesPerTurn {
            let maxToRead = min(scratch.count, maxBytesPerTurn - readThisTurn)
            let bytesRead: Int = scratch.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(handle.fd, rawBuffer.baseAddress, maxToRead)
            }
            if bytesRead > 0 {
                readThisTurn += bytesRead
                stream.append(scratch: scratch, count: bytesRead)
                if stream.exceeded && terminateOnOverflow {
                    return .fatalOverflow
                }
            } else if bytesRead == 0 {
                handle.close()
                return .eof
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return .active
                }
                handle.close()
                return .error(NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
            }
        }
        return .active
    }

    private static func drainAfterFatalOverflow(
        from handle: inout ManagedPipeHandle,
        into stream: inout StreamBuffer,
        scratch: inout [UInt8]
    ) {
        var drained = 0
        while handle.isOpen, !stream.exceeded, drained < postOverflowDrainLimit {
            let maxToRead = min(scratch.count, postOverflowDrainLimit - drained)
            let bytesRead: Int = scratch.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(handle.fd, rawBuffer.baseAddress, maxToRead)
            }
            if bytesRead > 0 {
                drained += bytesRead
                stream.append(scratch: scratch, count: bytesRead)
            } else if bytesRead == 0 {
                handle.close()
                break
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                break
            }
        }
    }

    private static func writeAvailable(
        to handle: inout ManagedPipeHandle,
        from input: Data,
        offset: inout Int,
        sawHangup: Bool
    ) -> WriteTurnResult {
        var writtenThisTurn = 0
        while offset < input.count, writtenThisTurn < maxBytesPerTurn {
            let remaining = input.count - offset
            let maxToWrite = min(remaining, maxBytesPerTurn - writtenThisTurn)
            let bytesWritten: Int = input.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return 0 }
                return Darwin.write(handle.fd, base.advanced(by: offset), maxToWrite)
            }
            if bytesWritten > 0 {
                offset += bytesWritten
                writtenThisTurn += bytesWritten
                if offset >= input.count {
                    handle.close()
                    return .finished
                }
            } else if bytesWritten == 0 {
                return .active
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EPIPE {
                    handle.close()
                    return .brokenPipe(NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE)))
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    if sawHangup && writtenThisTurn == 0 {
                        handle.close()
                        return .brokenPipe(NSError(domain: NSPOSIXErrorDomain, code: Int(EPIPE)))
                    }
                    return .active
                }
                handle.close()
                return .error(NSError(domain: NSPOSIXErrorDomain, code: Int(err)))
            }
        }
        if offset >= input.count {
            handle.close()
            return .finished
        }
        return .active
    }
}
