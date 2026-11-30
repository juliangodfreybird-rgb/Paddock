import Darwin
import Foundation

final class InstallationLock: Sendable {
    private let descriptor: Int32

    init(for destination: URL) throws {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let lockFile = parent.appendingPathComponent(".\(destination.lastPathComponent).lock")
        descriptor = open(lockFile.path, O_WRONLY | O_CREAT | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    deinit { close(descriptor) }

    func acquire() async throws {
        try Task.checkCancellation()
        while try !tryAcquire() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    func tryAcquire() throws -> Bool {
        if flock(descriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        let error = POSIXErrorCode(rawValue: errno) ?? .EIO
        if error == .EWOULDBLOCK || error == .EINTR { return false }
        throw POSIXError(error)
    }

    func release() { flock(descriptor, LOCK_UN) }
}

enum NativeUtility {
    static func run(_ executable: String, _ arguments: [String]) async throws {
        try Task.checkCancellation()
        let status: Int32 = try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else {
            throw PaddockError.processFailed(
                command: ([executable] + arguments).joined(separator: " "), exitCode: status, logFile: nil
            )
        }
        try Task.checkCancellation()
    }
}

enum InstallFiles {
    static func isDirectory(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && directory.boolValue
    }

    static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    static func removeIfPresent(_ url: URL) throws {
        do {
            try FileManager.default.removeItem(at: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // A missing staging directory needs no cleanup.
        }
    }

    static func replaceCopy(from source: URL, to destination: URL) throws {
        let files = FileManager.default
        try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try removeIfPresent(destination)
        try files.copyItem(at: source, to: destination)
    }

    // Both paths are siblings. After a swap, the old directory is left at staging for cleanup.
    static func publishDirectory(_ staging: URL, to destination: URL) throws {
        if renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 { return }
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        guard code == .ENOENT else { throw POSIXError(code) }
        try FileManager.default.moveItem(at: staging, to: destination)
    }

    static func extract(_ archive: URL, into directory: URL) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await NativeUtility.run("/usr/bin/tar", ["-xf", archive.path, "-C", directory.path])
    }
}

enum InstallerDownload {
    static func download(
        _ url: URL, to destination: URL, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        let directory = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let incoming = directory.appendingPathComponent(".\(UUID().uuidString).download")
        defer { try? InstallFiles.removeIfPresent(incoming) }

        let (result, continuation) = AsyncThrowingStream<Void, Error>.makeStream()
        let delegate = DownloadDelegate(destination: incoming, continuation: continuation, progress: progress)
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.downloadTask(with: url)
        progress(InstallProgress(phase: "Downloading"))
        // Wait for the delegate to finish moving the file even if the caller cancels.
        let completion = Task.detached {
            for try await _ in result {}
        }
        do {
            try await withTaskCancellationHandler {
                task.resume()
                try await completion.value
            } onCancel: {
                task.cancel()
            }
        } catch {
            try Task.checkCancellation()
            throw error
        }
        try Task.checkCancellation()

        guard rename(incoming.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        progress(InstallProgress(phase: "Downloading", fractionCompleted: 1))
    }
}

private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, Sendable {
    let destination: URL
    let continuation: AsyncThrowingStream<Void, Error>.Continuation
    let progress: @Sendable (InstallProgress) -> Void

    init(
        destination: URL, continuation: AsyncThrowingStream<Void, Error>.Continuation,
        progress: @escaping @Sendable (InstallProgress) -> Void
    ) {
        self.destination = destination
        self.continuation = continuation
        self.progress = progress
    }

    func urlSession(
        _ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64
    ) {
        let fraction = totalBytesExpectedToWrite > 0
            ? min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) : nil
        progress(InstallProgress(phase: "Downloading", fractionCompleted: fraction))
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(response.statusCode) {
            continuation.finish(throwing: PaddockError.downloadFailed("HTTP \(response.statusCode) for \(downloadTask.originalRequest?.url?.absoluteString ?? "the requested URL")"))
            return
        }
        do {
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            continuation.finish(throwing: PaddockError.downloadFailed(error.localizedDescription))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        if let error {
            continuation.finish(throwing: PaddockError.downloadFailed(error.localizedDescription))
        } else {
            continuation.finish()
        }
    }
}
