import Darwin
import Foundation

/// The graphics API a game renders with.
public enum GameGraphicsAPI: String, Codable, Sendable, Hashable, CaseIterable {
    case d3d9, d3d10, d3d11, d3d12, vulkan, opengl, unknown

    /// Plain-English label, e.g. "DirectX 11", "Vulkan".
    public var displayName: String {
        switch self {
        case .d3d9: "DirectX 9"
        case .d3d10: "DirectX 10"
        case .d3d11: "DirectX 11"
        case .d3d12: "DirectX 12"
        case .vulkan: "Vulkan"
        case .opengl: "OpenGL"
        case .unknown: "Unknown"
        }
    }
}

/// How well a game's graphics API suits a bottle's graphics backend.
public enum GameCompatibility: Sendable, Hashable {
    case good
    /// Runs, but through a slower path. The string explains why in plain English.
    case slower(String)
    /// Will not render with this backend. The string explains why and what to switch to.
    case unsupported(String)
    case unknown

    /// One short sentence suitable for a UI caption.
    public var summary: String {
        switch self {
        case .good: "Graphics should work well in this bottle."
        case .slower(let reason), .unsupported(let reason): reason
        case .unknown: "Couldn't tell which graphics this game uses."
        }
    }
}

/// An installed Steam game found in a bottle's Steam libraries.
public struct SteamGame: Sendable, Hashable, Identifiable {
    public var id: Int { appID }
    public let appID: Int
    public let name: String
    /// Windows path of the game's install folder, e.g. `C:\Program Files (x86)\Steam\steamapps\common\Some Game`.
    public let installFolder: String
    public let graphics: GameGraphicsAPI

    public init(appID: Int, name: String, installFolder: String, graphics: GameGraphicsAPI) {
        self.appID = appID; self.name = name; self.installFolder = installFolder; self.graphics = graphics
    }

    public func compatibility(with backend: GraphicsBackend) -> GameCompatibility {
        switch (backend, graphics) {
        case (.dxvk, _), (_, .unknown):
            .unknown
        case (_, .vulkan), (_, .opengl),
             (.dxmt, .d3d10), (.dxmt, .d3d11), (.d3dmetal, .d3d11), (.d3dmetal, .d3d12):
            .good
        case (.dxmt, .d3d9):
            .slower("DXMT doesn't handle DirectX 9, so it uses Wine's slower built-in translation.")
        case (.dxmt, .d3d12):
            .unsupported("DirectX 12 needs the D3DMetal graphics setting.")
        case (.d3dmetal, .d3d9), (.d3dmetal, .d3d10),
             (.wined3d, .d3d9), (.wined3d, .d3d10), (.wined3d, .d3d11):
            .slower("This game uses Wine's built-in graphics translation, which works but can be slower.")
        case (.wined3d, .d3d12):
            .unsupported("Switch to the D3DMetal graphics setting to play this DirectX 12 game.")
        }
    }
}

extension PaddockService {
    /// Installed, playable Steam games in the bottle (all Steam libraries), sorted by name.
    /// Excludes Steam tools/redistributables. Returns [] if Steam is not installed. Never throws for
    /// unreadable/malformed manifests; it skips them.
    public func installedSteamGames(in bottle: Bottle) -> [SteamGame] {
        guard isSteamInstalled(in: bottle) else { return [] }

        let steam = String(KnownApps.steamWindowsPath.dropLast("steam.exe".count))
        let librariesFile = hostURL(for: steam + #"steamapps\libraryfolders.vdf"#, in: bottle)
        let folders = ValveKeyValues.read(librariesFile)?["libraryfolders"]?.fields ?? [:]
        let libraries = [steam] + folders.keys.sorted().compactMap { key -> String? in
            guard Int(key) != nil, let folder = folders[key] else { return nil }
            return folder.fields?["path"]?.text ?? folder.text
        }
        let installDirSeparators = CharacterSet(charactersIn: "\\/:")
        let excludedNames = ["Steam Linux Runtime", "Steamworks Common", "Redistributable"]
        var games: [Int: SteamGame] = [:]

        for library in libraries where WindowsPath.drive(in: library) != nil {
            let steamapps = library.replacingOccurrences(of: "/", with: "\\")
                .trimmingCharacters(in: CharacterSet(charactersIn: "\\/")) + #"\steamapps\"#
            let steamappsURL = hostURL(for: steamapps, in: bottle)
            guard let manifests = try? FileManager.default.contentsOfDirectory(
                at: steamappsURL, includingPropertiesForKeys: [.isRegularFileKey]
            ) else { continue }

            for manifest in manifests {
                let filename = manifest.lastPathComponent.lowercased()
                guard filename.hasPrefix("appmanifest_"), filename.hasSuffix(".acf"),
                      (try? manifest.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                      let fields = ValveKeyValues.read(manifest)?["appstate"]?.fields,
                      let appID = fields["appid"]?.text.flatMap(Int.init),
                      appID > 0, appID != 228980, games[appID] == nil,
                      let name = fields["name"]?.text, !name.isEmpty,
                      !excludedNames.contains(where: { name.localizedCaseInsensitiveContains($0) }),
                      let flags = fields["stateflags"]?.text.flatMap(UInt64.init), flags & 4 != 0,
                      let installDir = fields["installdir"]?.text,
                      !installDir.isEmpty, installDir != ".", installDir != "..",
                      installDir.rangeOfCharacter(from: installDirSeparators) == nil else { continue }

                let lowercaseName = name.lowercased()
                guard lowercaseName != "proton", !lowercaseName.hasPrefix("proton "),
                      !lowercaseName.hasPrefix("proton-") else { continue }

                let installFolder = steamapps + #"common\"# + installDir
                let folderURL = hostURL(for: installFolder, in: bottle)
                guard InstallFiles.isDirectory(folderURL) else { continue }
                games[appID] = SteamGame(
                    appID: appID, name: name, installFolder: installFolder,
                    graphics: SteamGraphics.knownGames[appID] ??
                        SteamGraphics.detect(in: folderURL.resolvingSymlinksInPath())
                )
            }
        }

        return games.values.sorted {
            let order = $0.name.caseInsensitiveCompare($1.name)
            return order == .orderedSame ? $0.appID < $1.appID : order == .orderedAscending
        }
    }
}

private enum SteamGraphics {
    static let knownGames: [Int: GameGraphicsAPI] = [
        2767030: .d3d12, // Marvel Rivals (Unreal Engine 5; its executable is too deep/large to scan).
    ]

    // Each anchor is a non-letter byte. It lets memchr skip straight to possible matches.
    private static let imports: [(api: GameGraphicsAPI, name: String, bytes: [UInt8], anchor: Int)] = ([
        (.d3d12, "d3d12.dll", 4),
        (.d3d11, "d3d11.dll", 4),
        (.d3d10, "d3d10", 4),
        (.vulkan, "vulkan-1.dll", 6),
        (.d3d9, "d3d9.dll", 3),
        (.opengl, "opengl32.dll", 7),
    ] as [(GameGraphicsAPI, String, Int)]).map { api, name, anchor in
        (api, name, Array(name.utf8), anchor)
    }
    private static let overlap = (imports.map { $0.bytes.count }.max() ?? 1) - 1

    static func detect(in folder: URL) -> GameGraphicsAPI {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys))
        else { return .unknown }
        var best = imports.endIndex
        var scanned = 0
        for case let file as URL in files {
            guard let values = try? file.resourceValues(forKeys: keys) else { continue }
            if values.isDirectory == true, files.level >= 3 {
                files.skipDescendants()
            }
            let ext = file.pathExtension.lowercased()
            guard values.isRegularFile == true, ext == "exe" || ext == "dll",
                  let size = values.fileSize, size <= 150_000_000 else { continue }

            scanned += 1
            if ext == "dll" {
                let name = file.lastPathComponent.lowercased()
                if let match = imports[..<best].firstIndex(where: {
                    $0.api == .d3d10 ? name.hasPrefix($0.name) : name == $0.name
                }) {
                    best = match
                }
            } else {
                best = matchingImport(in: file, size: size, before: best)
            }
            if best == imports.startIndex || scanned == 40 { break }
        }
        return best == imports.endIndex ? .unknown : imports[best].api
    }

    private static func matchingImport(in file: URL, size: Int, before limit: Int) -> Int {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return limit }
        defer { try? handle.close() }
        var best = limit
        var remaining = size
        var tail = Data()
        while remaining > 0, best > imports.startIndex,
              let chunk = try? handle.read(upToCount: min(remaining, 1_048_576)), !chunk.isEmpty {
            remaining -= chunk.count
            tail.append(chunk)
            if let match = tail.withUnsafeBytes({ (buffer: UnsafeRawBufferPointer) in
                imports[..<best].firstIndex { contains($0.bytes, anchoredAt: $0.anchor, in: buffer) }
            }) {
                best = match
            }
            tail = Data(tail.suffix(overlap))
        }
        return best
    }

    private static func contains(
        _ pattern: [UInt8], anchoredAt anchor: Int, in buffer: UnsafeRawBufferPointer
    ) -> Bool {
        let end = buffer.count - pattern.count + anchor + 1
        guard let base = buffer.baseAddress, end > anchor else { return false }
        let anchorByte = Int32(pattern[anchor])
        var cursor = anchor
        while cursor < end, let match = memchr(base + cursor, anchorByte, end - cursor) {
            let offset = UnsafeRawPointer(match) - base
            let start = offset - anchor
            if pattern.indices.allSatisfy({ index in
                let byte = buffer[start + index]
                let lowercase = (65...90).contains(byte) ? byte + 32 : byte
                return lowercase == pattern[index]
            }) {
                return true
            }
            cursor = offset + 1
        }
        return false
    }
}

/// `paddock://play?bottle=<bottle UUID>&app=<Steam app ID>` links, and Dock launcher apps that open them.
public enum GameLauncher {
    public static let scheme = "paddock"

    public static func playURL(bottleID: UUID, appID: Int) -> URL {
        URL(string: "\(scheme)://play?bottle=\(bottleID.uuidString)&app=\(appID)")!
    }

    /// Parses a play URL; nil for anything else.
    public static func parsePlayURL(_ url: URL) -> (bottleID: UUID, appID: Int)? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == scheme, components.host?.lowercased() == "play",
              components.path.isEmpty, components.user == nil, components.password == nil,
              components.port == nil, components.fragment == nil,
              let query = components.queryItems else { return nil }
        let bottles = query.filter { $0.name == "bottle" }
        let apps = query.filter { $0.name == "app" }
        guard bottles.count == 1, apps.count == 1,
              let bottleID = bottles[0].value.flatMap(UUID.init(uuidString:)),
              let appID = apps[0].value.flatMap(Int.init), appID > 0 else { return nil }
        return (bottleID, appID)
    }

    /// Default folder for launcher apps: `~/Applications/Paddock Games`.
    public static var defaultDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications/Paddock Games", isDirectory: true)
    }

    /// Creates a tiny app that opens `playURL`, reusing a launcher for the same Steam app ID.
    /// Returns the app's URL.
    @discardableResult
    public static func createLauncherApp(
        for game: SteamGame, bottle: Bottle, in directory: URL = GameLauncher.defaultDirectory
    ) throws -> URL {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let sanitizedName = game.name.replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "." })
        let name = sanitizedName.isEmpty ? "Steam Game \(game.appID)" : String(sanitizedName)
        let bundleIdentifier = "com.paddock.game.\(game.appID)"
        let staging = directory.appendingPathComponent(".paddock-launcher-\(UUID().uuidString).app", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }

        let contents = staging.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try files.createDirectory(at: macOS, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "CFBundleExecutable": "launch",
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": game.name,
            "CFBundlePackageType": "APPL",
            "LSUIElement": true,
        ]
        let plist = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))

        let launcher = macOS.appendingPathComponent("launch")
        let url = playURL(bottleID: bottle.id, appID: game.appID)
        let script = "#!/bin/sh\nexec /usr/bin/open '\(url.absoluteString)'\n"
        try Data(script.utf8).write(to: launcher)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: launcher.path)

        var candidate = 0
        while true {
            let ending: String
            switch candidate {
            case 0: ending = ".app"
            case 1: ending = " (Paddock).app"
            default: ending = " (Paddock \(candidate)).app"
            }
            var byteBudget = 255 - ending.utf8.count
            var prefix = ""
            for character in name {
                let bytes = String(character).utf8.count
                guard bytes <= byteBudget else { break }
                prefix.append(character)
                byteBudget -= bytes
            }
            if prefix.isEmpty { prefix = "Steam Game \(game.appID)" }
            let destination = directory.appendingPathComponent(prefix + ending, isDirectory: true)

            // Claim a free name atomically before checking whether an existing bundle is ours.
            if renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 { return destination }
            let createError = POSIXErrorCode(rawValue: errno) ?? .EIO
            guard createError == .EEXIST else { throw POSIXError(createError) }

            let existingPlist = destination.appendingPathComponent("Contents/Info.plist")
            if let attributes = try? files.attributesOfItem(atPath: destination.path),
               attributes[.type] as? FileAttributeType == .typeDirectory,
               let data = try? Data(contentsOf: existingPlist),
               let info = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
                as? [String: Any],
               info["CFBundleIdentifier"] as? String == bundleIdentifier {
                if renamex_np(staging.path, destination.path, UInt32(RENAME_SWAP)) == 0 { return destination }
                let replaceError = POSIXErrorCode(rawValue: errno) ?? .EIO
                guard replaceError == .ENOENT else { throw POSIXError(replaceError) }
                continue
            }
            candidate += 1
        }
    }
}
