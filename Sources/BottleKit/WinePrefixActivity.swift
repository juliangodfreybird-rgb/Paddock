import Darwin
import Foundation

enum WinePrefixActivity {
    static func serverDirectory(for prefix: URL, uid: uid_t = getuid()) -> URL? {
        var info = stat()
        guard stat(prefix.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { return nil }
        let device = UInt64(bitPattern: Int64(info.st_dev))
        let name = String(format: "server-%llx-%llx", device, UInt64(info.st_ino))
        return URL(fileURLWithPath: "/tmp/.wine-\(uid)", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    static func isActive(_ prefix: URL) -> Bool {
        guard let server = serverDirectory(for: prefix),
              FileManager.default.fileExists(atPath: server.appendingPathComponent("socket").path) else { return false }
        let fd = open(server.appendingPathComponent("lock").path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return errno != ENOENT }
        defer { close(fd) }

        var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        let result = withUnsafeMutablePointer(to: &lock) { fcntl(fd, F_GETLK, $0) }
        // If the lock cannot be inspected, avoid mutating a potentially live prefix.
        return result == -1 || lock.l_type != Int16(F_UNLCK)
    }
}

extension DefaultPaddockService {
    func isPrefixActive(_ bottle: Bottle) -> Bool {
        prefixActivity(prefixURL(for: bottle))
    }

    func waitForPrefixToIdle(_ bottle: Bottle) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while isPrefixActive(bottle) {
            guard clock.now < deadline else { throw PaddockError.prefixBusy(bottle.name) }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
    }
}
