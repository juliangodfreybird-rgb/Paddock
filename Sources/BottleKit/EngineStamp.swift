import CryptoKit
import Foundation

struct PreparedWineEngine {
    let root: URL
    private let stamp: Data

    init(root: URL, directory: URL) throws {
        self.root = root
        let manifest = directory.appendingPathComponent("manifest.json")
        let contents: Data
        do {
            contents = try Data(contentsOf: manifest)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            // Base Wine distributions have no Paddock manifest. Fingerprint their Wine loader metadata.
            let loader = root.appendingPathComponent("bin/wine").resolvingSymlinksInPath()
            let attributes = try FileManager.default.attributesOfItem(atPath: loader.path)
            let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            contents = Data("\(loader.path)\n\(size)\n\(inode)\n\(modified)\n".utf8)
        }
        let fingerprint = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        stamp = Data("\(root.standardizedFileURL.path)\n\(fingerprint)\n".utf8)
    }

    func matchesStamp(at url: URL) -> Bool {
        (try? Data(contentsOf: url)) == stamp
    }

    static func stampedRoot(at url: URL) -> URL? {
        guard let stamp = try? String(contentsOf: url, encoding: .utf8),
              let path = stamp.split(separator: "\n").first, path.hasPrefix("/") else { return nil }
        return URL(fileURLWithPath: String(path), isDirectory: true).resolvingSymlinksInPath()
    }

    func writeStamp(to url: URL) throws {
        try stamp.write(to: url, options: .atomic)
    }
}

extension DefaultPaddockService {
    // Call with the bottle and engine locks held through startup.
    func launchWineRoot(
        for bottle: Bottle, allowActiveSession: Bool = false, cleanSteamAutostart: Bool = false
    ) async throws -> URL {
        let directory = paths.bottle(bottle.id)
        let stamp = directory.appendingPathComponent(".engine-stamp")
        let sessionRoot = PreparedWineEngine.stampedRoot(at: stamp)
        if isPrefixActive(bottle) {
            guard let installedRoot = try? selectedWineRoot(for: bottle),
                  installedRoot.resolvingSymlinksInPath().path == sessionRoot?.path else {
                throw PaddockError.prefixBusy(bottle.name)
            }
        }
        let engine = try await prepareGraphicsEngine(for: bottle)
        let needsUpdate = !engine.matchesStamp(at: stamp)
        if isPrefixActive(bottle) {
            guard engine.root.resolvingSymlinksInPath().path == sessionRoot?.path,
                  allowActiveSession || (!needsUpdate && !cleanSteamAutostart) else {
                throw PaddockError.prefixBusy(bottle.name)
            }
            return engine.root
        }
        if cleanSteamAutostart || (needsUpdate && isSteamInstalled(in: bottle)) {
            try await disableSteamAutostart(in: bottle, wineRoot: engine.root)
            if needsUpdate { try await waitForPrefixToIdle(bottle) }
        }
        guard needsUpdate else { return engine.root }
        guard !isPrefixActive(bottle) else { throw PaddockError.prefixBusy(bottle.name) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A failed wineboot can leave the prefix partially changed, including when settings roll back.
        try InstallFiles.removeIfPresent(stamp)
        let boot = try startWine(
            binary: "wine", arguments: ["wineboot", "-u"], logName: "wineboot", wineRoot: engine.root, in: bottle
        )
        let code = try await boot.waitForCommandExit()
        guard code == 0 else {
            throw PaddockError.processFailed(command: "wineboot -u", exitCode: code, logFile: boot.logFile)
        }
        // wineboot -u waits for the prefix update. Autostart apps can keep wineserver alive indefinitely.
        try engine.writeStamp(to: stamp)
        try Task.checkCancellation()
        return engine.root
    }
}
