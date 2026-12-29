import Foundation

struct ProcessOutput: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
    let timedOut: Bool
}

private final class PipeBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func set(_ d: Data) { lock.lock(); data = d; lock.unlock() }
    var value: Data { lock.lock(); defer { lock.unlock() }; return data }
}

/// Runs a child process, draining stdout and stderr while it runs. Waiting for exit
/// before reading deadlocks as soon as the child writes more than the pipe holds (64 KB).
/// With a `timeout`, a child that overruns is killed and reported as `timedOut`.
func runProcessDraining(_ executable: String, _ args: [String],
                        timeout: TimeInterval? = nil) throws -> ProcessOutput {
    try autoreleasepool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = args
        let outPipe = Pipe(), errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError  = errPipe

        let exited = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in exited.signal() }
        try proc.run()

        let readers = DispatchGroup()
        let out = PipeBuffer(), err = PipeBuffer()
        for (pipe, buffer) in [(outPipe, out), (errPipe, err)] {
            let handle = pipe.fileHandleForReading
            DispatchQueue.global(qos: .userInitiated).async(group: readers) {
                buffer.set((try? handle.readToEnd()) ?? Data())
                try? handle.close()
            }
        }

        var timedOut = false
        if let timeout {
            if exited.wait(timeout: .now() + timeout) == .timedOut {
                timedOut = true
                proc.terminate()
                if exited.wait(timeout: .now() + 2) == .timedOut {
                    kill(proc.processIdentifier, SIGKILL)
                    exited.wait()
                }
            }
        } else {
            exited.wait()
        }
        // Bounded: a grandchild that inherited the pipe could otherwise hold it open.
        _ = readers.wait(timeout: .now() + 5)

        return ProcessOutput(status: proc.terminationStatus,
                             stdout: out.value, stderr: err.value, timedOut: timedOut)
    }
}
