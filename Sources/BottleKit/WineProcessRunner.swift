import Darwin
import Foundation

struct WineInvocation: Sendable {
    let executable: URL
    let arguments: [String]
    let environment: [String: String]
    let currentDirectory: URL?
    let logFile: URL
}

protocol WineProcessRunner: Sendable {
    func start(_ invocation: WineInvocation) throws -> any RunningProgram
    func startDetached(_ invocation: WineInvocation) throws -> URL
    func startTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<any RunningProgram>
    func startDetachedTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<URL>
}

struct WineStartup<Result: Sendable>: Sendable {
    let result: Result
    var isRunning: @Sendable () -> Bool = { false }
    var terminate: @Sendable () -> Void = {}

    func wait(forPrefix prefix: URL, activity: @Sendable (URL) -> Bool) async throws -> Result {
        // Keep the engine and bottle locks until Wine has acquired its own prefix lock.
        do {
            while isRunning() && !activity(prefix) {
                try await Task.sleep(for: .milliseconds(20))
            }
            return result
        } catch {
            terminate()
            throw error
        }
    }
}

extension WineProcessRunner {
    func startTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<any RunningProgram> {
        try WineStartup(result: start(invocation))
    }

    func startDetachedTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<URL> {
        try WineStartup(result: startDetached(invocation))
    }
}

extension RunningProgram {
    func collectCommandOutput() async throws -> (code: Int32, lines: [LogLine]) {
        try await withThrowingTaskGroup(of: [LogLine]?.self) { tasks in
            tasks.addTask {
                var lines: [LogLine] = []
                for await line in self.output { lines.append(line) }
                return lines
            }
            let code = try await waitForCommandExit()
            // Wine's background processes can inherit the command's output pipes.
            tasks.addTask {
                try await Task.sleep(for: .milliseconds(250))
                return nil
            }
            defer { tasks.cancelAll() }
            if let result = try await tasks.next(), let lines = result { return (code, lines) }
            // If the timer won, cancellation releases the reader with the lines it collected.
            tasks.cancelAll()
            let remaining = try await tasks.next() ?? nil
            try Task.checkCancellation()
            return (code, remaining ?? [])
        }
    }

    func waitForCommandExit() async throws -> Int32 {
        try await withTaskCancellationHandler {
            // A cancelled command must return even if its process is slow to respond to termination.
            let (statuses, continuation) = AsyncStream.makeStream(of: Int32.self)
            let waiter = Task {
                continuation.yield(await waitUntilExit())
                continuation.finish()
            }
            defer { waiter.cancel() }
            for await code in statuses {
                try Task.checkCancellation()
                return code
            }
            throw CancellationError()
        } onCancel: {
            terminate()
        }
    }
}

struct FoundationWineProcessRunner: WineProcessRunner {
    func start(_ invocation: WineInvocation) throws -> any RunningProgram {
        try startTrackingStartup(invocation).result
    }

    func startTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<any RunningProgram> {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        let program = try LoggedProgram(process: process, logFile: invocation.logFile)
        let outputQueue = DispatchQueue(label: "Paddock.WineOutput", qos: .utility)
        try OutputReader.makeNonblocking(stdout.fileHandleForReading)
        try OutputReader.makeNonblocking(stderr.fileHandleForReading)
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.currentDirectoryURL = invocation.currentDirectory
        process.standardOutput = stdout
        process.standardError = stderr

        process.terminationHandler = { [weak program] process in
            program?.recordExit(process.terminationStatus)
        }
        try process.run()

        let readers = [
            OutputReader(stdout.fileHandleForReading, stream: .stdout, queue: outputQueue),
            OutputReader(stderr.fileHandleForReading, stream: .stderr, queue: outputQueue),
        ]
        let outputFinished = DispatchGroup()
        for _ in readers { outputFinished.enter() }
        for reader in readers {
            reader.start(write: program.write, emit: program.emit, finished: outputFinished.leave)
        }
        outputFinished.notify(queue: outputQueue) {
            withExtendedLifetime(readers) { program.finishOutput() }
        }
        return WineStartup(result: program, isRunning: { process.isRunning }, terminate: program.terminate)
    }

    func startDetached(_ invocation: WineInvocation) throws -> URL {
        try startDetachedTrackingStartup(invocation).result
    }

    func startDetachedTrackingStartup(_ invocation: WineInvocation) throws -> WineStartup<URL> {
        let (logFile, reservation) = try openLog(at: invocation.logFile)
        try reservation.close()
        let log = try FileHandle(forWritingTo: logFile)
        defer { try? log.close() }

        let process = Process()
        process.executableURL = invocation.executable
        process.arguments = invocation.arguments
        process.environment = invocation.environment
        process.currentDirectoryURL = invocation.currentDirectory
        process.standardOutput = log
        process.standardError = log
        try process.run()
        return WineStartup(result: logFile, isRunning: { process.isRunning }, terminate: {
            if process.isRunning { process.terminate() }
        })
    }
}

private final class LoggedProgram: RunningProgram, @unchecked Sendable {
    let logFile: URL
    let output: AsyncStream<LogLine>

    private let process: Process
    private let log: FileHandle
    private let continuation: AsyncStream<LogLine>.Continuation
    // Output is handled on its own serial queue; this lock only protects exit waiters.
    private let lock = NSLock()
    private var exitCode: Int32?
    private var waiters: [CheckedContinuation<Int32, Never>] = []

    init(process: Process, logFile: URL) throws {
        self.process = process
        (self.logFile, log) = try openLog(at: logFile)
        (output, continuation) = AsyncStream.makeStream(of: LogLine.self, bufferingPolicy: .bufferingNewest(10_000))
    }

    func terminate() {
        lock.withLock {
            if process.isRunning { process.terminate() }
        }
    }

    func waitUntilExit() async -> Int32 {
        await withCheckedContinuation { waiter in
            let code: Int32? = lock.withLock {
                if let exitCode { return exitCode }
                waiters.append(waiter)
                return nil
            }
            if let code { waiter.resume(returning: code) }
        }
    }

    func recordExit(_ exitCode: Int32) {
        let waiters = lock.withLock {
            self.exitCode = exitCode
            let pending = self.waiters
            self.waiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume(returning: exitCode) }
    }

    func finishOutput() {
        try? log.close()
        continuation.finish()
    }

    func write(_ data: Data) {
        try? log.write(contentsOf: data)
    }

    func emit(_ line: LogLine) {
        continuation.yield(line)
    }
}

private func openLog(at proposedURL: URL) throws -> (URL, FileHandle) {
    let directory = proposedURL.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let stem = proposedURL.deletingPathExtension().lastPathComponent
    var url = proposedURL
    var suffix = 2
    while true {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        if fd >= 0 { return (url, FileHandle(fileDescriptor: fd, closeOnDealloc: true)) }
        guard errno == EEXIST else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        url = directory.appendingPathComponent("\(stem)-\(suffix).log")
        suffix += 1
    }
}

// Both readers drain on the same serial queue.
private final class OutputReader: @unchecked Sendable {
    private static let maximumLineBytes = 64 * 1024
    private let source: any DispatchSourceRead
    private let stream: LogLine.Stream
    private let descriptor: Int32
    private var pending = [UInt8]()
    private var splitLine = false

    static func makeNonblocking(_ handle: FileHandle) throws {
        let descriptor = handle.fileDescriptor
        let flags = fcntl(descriptor, F_GETFL)
        guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    init(_ handle: FileHandle, stream: LogLine.Stream, queue: DispatchQueue) {
        descriptor = handle.fileDescriptor
        self.stream = stream
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setCancelHandler { try? handle.close() }
    }

    func start(
        write: @escaping @Sendable (Data) -> Void,
        emit: @escaping @Sendable (LogLine) -> Void,
        finished: @escaping @Sendable () -> Void
    ) {
        source.setEventHandler { [weak self] in
            self?.drain(write: write, emit: emit, finished: finished)
        }
        source.activate()
    }

    private func drain(write: (Data) -> Void, emit: (LogLine) -> Void, finished: () -> Void) {
        guard !source.isCancelled else { return }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        // Limit each turn so a busy stream cannot starve the other stream.
        for _ in 0..<16 {
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 {
                write(Data(buffer.prefix(count)))
                var lineStart = 0
                for newline in 0..<count where buffer[newline] == 0x0a {
                    append(buffer[lineStart..<newline], emit: emit)
                    if !splitLine || !pending.isEmpty { flush(stripCarriageReturn: true, emit: emit) }
                    splitLine = false
                    lineStart = newline + 1
                }
                append(buffer[lineStart..<count], emit: emit)
                continue
            }
            if count < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { return }
            }
            if !pending.isEmpty { flush(stripCarriageReturn: true, emit: emit) }
            source.cancel()
            finished()
            return
        }
    }

    private func append(_ bytes: ArraySlice<UInt8>, emit: (LogLine) -> Void) {
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = min(bytes.endIndex, start + Self.maximumLineBytes - pending.count)
            pending.append(contentsOf: bytes[start..<end])
            if pending.count == Self.maximumLineBytes {
                flush(stripCarriageReturn: false, emit: emit)
                splitLine = true
            }
            start = end
        }
    }

    private func flush(stripCarriageReturn: Bool, emit: (LogLine) -> Void) {
        if stripCarriageReturn, pending.last == 0x0d { pending.removeLast() }
        emit(LogLine(stream: stream, text: String(decoding: pending, as: UTF8.self)))
        pending.removeAll(keepingCapacity: true)
    }
}
