import Darwin
import Foundation

struct NavigationCommandInvocation {
    let executable: URL
    let arguments: [String]
    let timeout: TimeInterval
}

struct NavigationCommandOutput {
    var exitCode: Int32 = 0
    var stdout = Data()
    var stderr = Data()
    var timedOut = false
    var outputLimitExceeded = false
    var launchFailed = false
    var captureFailed = false
}

enum BoundedNavigationCommandRunner {
    // Run on a background queue. Only this invocation's child process is terminated.
    static func run(_ invocation: NavigationCommandInvocation) -> NavigationCommandOutput {
        guard invocation.timeout.isFinite, invocation.timeout > 0 else {
            return NavigationCommandOutput(launchFailed: true)
        }
        let process = Process()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        var environment = ProcessInfo.processInfo.environment
        environment.removeValue(forKey: "NODE_OPTIONS")
        environment.removeValue(forKey: "NODE_PATH")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe(), stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        do { try process.run() } catch {
            return NavigationCommandOutput(launchFailed: true)
        }
        stdout.fileHandleForWriting.closeFile()
        stderr.fileHandleForWriting.closeFile()
        defer {
            try? stdout.fileHandleForReading.close()
            try? stderr.fileHandleForReading.close()
        }
        let outFD = stdout.fileHandleForReading.fileDescriptor
        let errFD = stderr.fileHandleForReading.fileDescriptor
        var result = NavigationCommandOutput()
        var ioFailed = false
        for fd in [outFD, errFD] {
            let flags = fcntl(fd, F_GETFL)
            if flags < 0 || fcntl(fd, F_SETFL, flags | O_NONBLOCK) < 0 { ioFailed = true }
        }
        // Nonblocking reads avoid stranded readers if a child exits without closing
        // a pipe inherited by another process. That process is never terminated here.
        func drain(_ fd: Int32, into output: inout Data, otherCount: Int) -> (eof: Bool, overflow: Bool) {
            var buffer = [UInt8](repeating: 0, count: 8192)
            while true {
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
                if count == 0 { return (true, false) }
                if count < 0 {
                    if errno == EINTR { continue }
                    if errno != EAGAIN && errno != EWOULDBLOCK { ioFailed = true }
                    return (false, false)
                }
                let remaining = max(0, 65_536 - output.count - otherCount)
                output.append(contentsOf: buffer.prefix(min(count, remaining)))
                if count > remaining {
                    return (false, true)
                }
            }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + invocation.timeout
        var outEOF = false, errEOF = false
        var stopAt: TimeInterval?
        var sentKill = false
        while true {
            if !ioFailed && !result.outputLimitExceeded {
                if !outEOF {
                    let observed = drain(outFD, into: &result.stdout, otherCount: result.stderr.count)
                    outEOF = observed.eof
                    result.outputLimitExceeded = observed.overflow
                }
                if !errEOF && !result.outputLimitExceeded {
                    let observed = drain(errFD, into: &result.stderr, otherCount: result.stdout.count)
                    errEOF = observed.eof
                    result.outputLimitExceeded = observed.overflow
                }
            }
            if !process.isRunning && outEOF && errEOF { break }
            let now = ProcessInfo.processInfo.systemUptime
            if now >= deadline { result.timedOut = true }
            if result.timedOut || result.outputLimitExceeded || ioFailed {
                if stopAt == nil {
                    stopAt = now
                    if process.isRunning { process.terminate() }
                }
                if now - stopAt! >= 0.25 && !sentKill {
                    if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
                    sentKill = true
                }
                if !process.isRunning || now - stopAt! >= 1.25 { break }
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        result.exitCode = process.isRunning ? -1 : process.terminationStatus
        result.captureFailed = ioFailed
        return result
    }
}
