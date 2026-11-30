import CryptoKit
import Darwin
import Foundation

private let previousSteamArguments = ["-cef-disable-gpu-compositing", "-cef-in-process-gpu", "-cef-disable-sandbox"]

extension DefaultPaddockService {
    func isSteamExecutable(_ executable: String, in bottle: Bottle) -> Bool {
        let steam = hostURL(for: KnownApps.steamWindowsPath, in: bottle).resolvingSymlinksInPath()
        let candidate = (hostExecutableURL(executable) ?? hostURL(for: executable, in: bottle))
            .resolvingSymlinksInPath()
        return candidate.path.caseInsensitiveCompare(steam.path) == .orderedSame
    }

    func steamLaunchArguments(_ arguments: [String]) -> [String] {
        let defaults = KnownApps.steamDefaultArguments
        if arguments == previousSteamArguments { return defaults }
        return defaults.filter { !arguments.contains($0) } + arguments
    }

    func updateSteamSettings(in bottle: Bottle, pinSteam: Bool = false) async throws -> Bottle {
        try await updateBottle(id: bottle.id) { latest in
            latest.settings.dllOverrides = WineEnvironment.addingMissingOverrides(
                KnownApps.steamDllOverrides, to: latest.settings.dllOverrides
            )

            let pins = latest.programs.indices.filter { self.isSteamExecutable(latest.programs[$0].windowsPath, in: latest) }
            for index in pins where latest.programs[index].arguments == previousSteamArguments {
                latest.programs[index].arguments = KnownApps.steamDefaultArguments
            }
            if pinSteam && pins.isEmpty {
                latest.programs.append(Program(
                    name: "Steam", windowsPath: KnownApps.steamWindowsPath, arguments: KnownApps.steamDefaultArguments
                ))
            }
        }
    }

    // Call with the bottle lock held so two Paddock launches cannot wrap the same file.
    func ensureSteamWebHelperShim(in bottle: Bottle) throws {
        let cef = hostURL(for: KnownApps.steamWindowsPath, in: bottle).deletingLastPathComponent()
            .appendingPathComponent("bin/cef", isDirectory: true)
        let files = FileManager.default
        let directories: [URL]
        do {
            directories = try files.contentsOfDirectory(at: cef, includingPropertiesForKeys: [.isDirectoryKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return
        }

        for directory in directories where directory.lastPathComponent.hasPrefix("cef.win") {
            guard try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            let helper = directory.appendingPathComponent(KnownApps.steamWebHelperName)
            let real = directory.appendingPathComponent(KnownApps.steamWebHelperRealName)
            let shim = try steamShim.get()
            let helperKind = try SteamHelperKind(at: helper, bundledShim: shim)
            switch helperKind {
            case .valve:
                // The original helper stays in place until both the backup and the new shim are ready.
                try publishSteamHelper(at: real) { temp in
                    try files.copyItem(at: helper, to: temp)
                    guard try SteamHelperKind(at: temp, bundledShim: shim) == .valve else {
                        throw InvalidSteamHelper(directory: directory)
                    }
                }
            case .shim, .missing:
                let realKind = try SteamHelperKind(at: real, bundledShim: shim)
                if helperKind == .missing && realKind == .missing { continue }
                guard realKind == .valve else { throw InvalidSteamHelper(directory: directory) }
                if helperKind == .shim { continue }
            case .unrecognized:
                throw InvalidSteamHelper(directory: directory)
            }

            try publishSteamHelper(at: helper) { temp in
                try shim.write(to: temp)
            }
        }
    }

    private func publishSteamHelper(at destination: URL, stage: (URL) throws -> Void) throws {
        let temp = destination.appendingPathExtension("tmp")
        try InstallFiles.removeIfPresent(temp)
        defer { try? InstallFiles.removeIfPresent(temp) }
        try stage(temp)
        let file = try FileHandle(forWritingTo: temp)
        defer { try? file.close() }
        try file.synchronize()
        guard rename(temp.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

private enum SteamHelperKind {
    case missing, shim, valve, unrecognized

    private static let marker = Data("PADDOCK-STEAMWEBHELPER-SHIM".utf8)
    private static let minimumValveSize = 1_000_000
    // Keep recognizing bundled builds that shipped before the marker was added.
    private static let knownShimHashes: Set<String> = [
        "082645ed9b0f94d517785c28bdcee921c8d302cf2daa2a4420c92adc290972a3",
    ]

    init(at url: URL, bundledShim: Data) throws {
        let attributes: URLResourceValues
        do {
            attributes = try url.resourceValues(forKeys: [.isRegularFileKey])
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            self = .missing
            return
        }
        guard attributes.isRegularFile == true else {
            self = .unrecognized
            return
        }
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if data == bundledShim || data.range(of: Self.marker) != nil {
            self = .shim
        } else if data.count >= Self.minimumValveSize {
            self = .valve
        } else {
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            self = Self.knownShimHashes.contains(digest) ? .shim : .unrecognized
        }
    }
}

private struct InvalidSteamHelper: LocalizedError {
    let directory: URL
    var errorDescription: String? {
        "A usable Valve steamwebhelper executable could not be found in \(directory.path). Verify Steam files to restore it."
    }
}

private let steamShim = Result {
    guard let url = Bundle.module.url(forResource: "paddock-steamwebhelper-shim", withExtension: "exe") else {
        throw CocoaError(.fileReadNoSuchFile)
    }
    return try Data(contentsOf: url)
}
