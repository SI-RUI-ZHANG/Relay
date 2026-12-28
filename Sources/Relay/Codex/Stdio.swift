import Darwin
import Dispatch
import Foundation

final class Stdio {
    private let process = Process()
    private let queue = DispatchQueue(label: "relay.rpc.stdio")
    private let input: DispatchIO
    private let output: DispatchIO
    private var closed = false
    private let exited = DispatchSemaphore(value: 0)
    let chunks: AsyncStream<Data>
    private let sink: AsyncStream<Data>.Continuation

    init(_ spec: AppServer) throws {
        let stdin = Pipe(), stdout = Pipe()
        let writer = stdin.fileHandleForWriting
        let reader = stdout.fileHandleForReading
        // A child can exit just as we write. Never change SIGPIPE for the entire app.
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw Issue.unavailable
        }

        process.executableURL = spec.executable
        process.arguments = spec.arguments
        process.environment = AppServer.environment(home: spec.home)
        process.currentDirectoryURL = spec.home
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { [exited] _ in exited.signal() }
        do { try process.run() } catch { throw Issue.unavailable }

        input = DispatchIO(type: .stream, fileDescriptor: writer.fileDescriptor, queue: queue) { _ in
            try? writer.close()
        }
        output = DispatchIO(type: .stream, fileDescriptor: reader.fileDescriptor, queue: queue) { _ in
            try? reader.close()
        }
        (chunks, sink) = AsyncStream.makeStream()
        // Deliver even a short line immediately, not just a full buffer or EOF.
        output.setLimit(lowWater: 1)
        output.read(offset: 0, length: Int.max, queue: queue) { [sink] done, bytes, error in
            if let bytes, !bytes.isEmpty { sink.yield(Data(bytes)) }
            if done || error != 0 { sink.finish() }
        }
    }

    func send(_ message: JSON) throws {
        var data = try JSONEncoder().encode(message)
        data.append(0x0a)
        let bytes = data.withUnsafeBytes { DispatchData(bytes: $0) }
        input.write(offset: 0, data: bytes, queue: queue) { [sink] _, _, error in
            if error != 0 { sink.finish() }
        }
    }

    @discardableResult func close() -> Bool {
        guard !closed else { return !process.isRunning }
        closed = true
        sink.finish()
        input.close(flags: .stop)
        output.close(flags: .stop)
        // Only the private, short-lived RPC child. Never signal Desktop or its engine.
        if exited.wait(timeout: .now() + .milliseconds(250)) == .success { return true }
        let pid = process.processIdentifier
        guard pid > 0, process.isRunning else { return true }
        Darwin.kill(pid, SIGTERM)
        if exited.wait(timeout: .now() + .seconds(1)) == .success { return true }
        if process.isRunning { Darwin.kill(pid, SIGKILL) }
        return exited.wait(timeout: .now() + .seconds(1)) == .success || !process.isRunning
    }

    deinit { close() }
}
