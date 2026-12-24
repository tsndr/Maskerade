import Darwin
import Foundation
import os

struct ProcessOutput: Sendable, Equatable {
    let terminationStatus: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool

    var stderrString: String {
        String(data: stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var stdoutString: String {
        String(data: stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

enum ProcessRunnerError: Error, Equatable {
    case launchFailed(String)
    case timedOut(String)
}

enum ProcessRunner {
    private static let drainQueue = DispatchQueue(
        label: "dev.tsndr.maskerade.process-runner",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func runSync(
        executablePath: String,
        arguments: [String],
        captureStdout: Bool = false,
        captureStderr: Bool = true,
        timeout: TimeInterval = 30
    ) throws -> ProcessOutput {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice

        let stdoutPipe = captureStdout ? Pipe() : nil
        let stderrPipe = captureStderr ? Pipe() : nil
        process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
        process.standardError = stderrPipe ?? FileHandle.nullDevice

        let terminated = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in
            terminated.signal()
        }

        do {
            try process.run()
        } catch {
            process.terminationHandler = nil
            throw ProcessRunnerError.launchFailed(error.localizedDescription)
        }
        try? stdoutPipe?.fileHandleForWriting.close()
        try? stderrPipe?.fileHandleForWriting.close()

        let ioGroup = DispatchGroup()
        let outBox = OSAllocatedUnfairLock(initialState: Data())
        let errBox = OSAllocatedUnfairLock(initialState: Data())

        if let stdoutPipe {
            ioGroup.enter()
            let handle = stdoutPipe.fileHandleForReading
            drainQueue.async {
                let data = handle.readDataToEndOfFile()
                outBox.withLock { $0 = data }
                ioGroup.leave()
            }
        }
        if let stderrPipe {
            ioGroup.enter()
            let handle = stderrPipe.fileHandleForReading
            drainQueue.async {
                let data = handle.readDataToEndOfFile()
                errBox.withLock { $0 = data }
                ioGroup.leave()
            }
        }

        let waitResult = terminated.wait(timeout: .now() + max(0.1, timeout))
        var timedOut = false
        if waitResult == .timedOut {
            timedOut = true
            terminateProcess(process)
            _ = terminated.wait(timeout: .now() + 2.0)
        }

        _ = ioGroup.wait(timeout: .now() + 2.0)

        let stdoutData = outBox.withLock { $0 }
        let stderrData = errBox.withLock { $0 }

        if timedOut {
            throw ProcessRunnerError.timedOut(executablePath)
        }

        return ProcessOutput(
            terminationStatus: process.terminationStatus,
            stdout: stdoutData,
            stderr: stderrData,
            timedOut: false
        )
    }

    static func run(
        executablePath: String,
        arguments: [String],
        captureStdout: Bool = false,
        captureStderr: Bool = true,
        timeout: TimeInterval = 30
    ) async throws -> ProcessOutput {
        final class RunState: @unchecked Sendable {
            var process: Process?
            var timeoutWork: DispatchWorkItem?
            var cancelled = false
            var timedOut = false
            var resumed = false
            var continuation: CheckedContinuation<ProcessOutput, Error>?
        }

        let state = OSAllocatedUnfairLock(uncheckedState: RunState())

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let process = Process()
                process.executableURL = URL(fileURLWithPath: executablePath)
                process.arguments = arguments
                process.standardInput = FileHandle.nullDevice

                let stdoutPipe = captureStdout ? Pipe() : nil
                let stderrPipe = captureStderr ? Pipe() : nil
                process.standardOutput = stdoutPipe ?? FileHandle.nullDevice
                process.standardError = stderrPipe ?? FileHandle.nullDevice

                let alreadyCancelled = state.withLockUnchecked { s -> Bool in
                    if s.cancelled {
                        s.resumed = true
                        return true
                    }
                    s.process = process
                    s.continuation = continuation
                    return false
                }
                if alreadyCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let ioGroup = DispatchGroup()
                let outBox = OSAllocatedUnfairLock(initialState: Data())
                let errBox = OSAllocatedUnfairLock(initialState: Data())
                if stdoutPipe != nil { ioGroup.enter() }
                if stderrPipe != nil { ioGroup.enter() }

                let timeoutWork = DispatchWorkItem {
                    let procToKill = state.withLockUnchecked { s -> Process? in
                        guard !s.resumed else { return nil }
                        s.timedOut = true
                        s.timeoutWork = nil
                        return s.process
                    }
                    if let procToKill {
                        terminateProcess(procToKill)
                    }
                }
                state.withLockUnchecked { s in
                    s.timeoutWork = timeoutWork
                }

                process.terminationHandler = { finished in
                    let workToCancel = state.withLockUnchecked { s -> DispatchWorkItem? in
                        let w = s.timeoutWork
                        s.timeoutWork = nil
                        return w
                    }
                    workToCancel?.cancel()
                    drainQueue.async {
                        _ = ioGroup.wait(timeout: .now() + 2.0)
                        let outcome = state.withLockUnchecked {
                            s -> (CheckedContinuation<ProcessOutput, Error>?, Bool, Bool) in
                            guard !s.resumed else { return (nil, false, false) }
                            s.resumed = true
                            let cont = s.continuation
                            s.continuation = nil
                            s.process = nil
                            return (cont, s.cancelled, s.timedOut)
                        }
                        guard let cont = outcome.0 else { return }
                        if outcome.1 {
                            cont.resume(throwing: CancellationError())
                        } else if outcome.2 {
                            cont.resume(throwing: ProcessRunnerError.timedOut(executablePath))
                        } else {
                            let stdoutData = outBox.withLock { $0 }
                            let stderrData = errBox.withLock { $0 }
                            cont.resume(returning: ProcessOutput(
                                terminationStatus: finished.terminationStatus,
                                stdout: stdoutData,
                                stderr: stderrData,
                                timedOut: false
                            ))
                        }
                    }
                }

                do {
                    try process.run()
                } catch {
                    process.terminationHandler = nil
                    if stdoutPipe != nil { ioGroup.leave() }
                    if stderrPipe != nil { ioGroup.leave() }
                    let cont = state.withLockUnchecked { s -> CheckedContinuation<ProcessOutput, Error>? in
                        guard !s.resumed else { return nil }
                        s.resumed = true
                        let c = s.continuation
                        s.continuation = nil
                        s.process = nil
                        s.timeoutWork = nil
                        return c
                    }
                    cont?.resume(throwing: ProcessRunnerError.launchFailed(error.localizedDescription))
                    return
                }
                try? stdoutPipe?.fileHandleForWriting.close()
                try? stderrPipe?.fileHandleForWriting.close()

                if let stdoutPipe {
                    let handle = stdoutPipe.fileHandleForReading
                    drainQueue.async {
                        let data = handle.readDataToEndOfFile()
                        outBox.withLock { $0 = data }
                        ioGroup.leave()
                    }
                }
                if let stderrPipe {
                    let handle = stderrPipe.fileHandleForReading
                    drainQueue.async {
                        let data = handle.readDataToEndOfFile()
                        errBox.withLock { $0 = data }
                        ioGroup.leave()
                    }
                }

                drainQueue.asyncAfter(deadline: .now() + max(0.1, timeout), execute: timeoutWork)
            }
        } onCancel: {
            let procToKill = state.withLockUnchecked { s -> Process? in
                s.cancelled = true
                return s.process
            }
            if let procToKill {
                terminateProcess(procToKill)
            }
        }
    }

    private static func terminateProcess(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        process.terminate()
        drainQueue.asyncAfter(deadline: .now() + 0.5) {
            if process.isRunning && pid > 0 {
                _ = Darwin.kill(pid, SIGKILL)
            }
        }
    }
}
