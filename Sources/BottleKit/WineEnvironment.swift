import Foundation

enum WineEnvironment {
    static func build(
        prefix: URL,
        wineRoot: URL,
        settings: BottleSettings,
        parent: [String: String]
    ) -> [String: String] {
        var environment = parent
        environment["WINEDEBUG"] = parent["WINEDEBUG"] ?? "-all"
        if settings.msync { environment["WINEMSYNC"] = "1" }
        if settings.esync { environment["WINEESYNC"] = "1" }
        if settings.metalHUD { environment["MTL_HUD_ENABLED"] = "1" }
        environment["WINEDLLOVERRIDES"] = mergeOverrides(
            backendOverrides(for: settings.graphics), settings.dllOverrides
        )
        let bin = wineRoot.appendingPathComponent("bin").path
        environment["PATH"] = parent["PATH"].map { bin + ":" + $0 } ?? bin
        environment.merge(settings.environment) { _, setting in setting }
        environment["WINEPREFIX"] = prefix.standardizedFileURL.path
        environment["WINESERVER"] = wineRoot.appendingPathComponent("bin/wineserver").path
        environment["WINELOADER"] = wineRoot.appendingPathComponent("bin/wine").path
        return environment
    }

    static func mergeOverrides(_ backend: [String: String], _ settings: [String: String]) -> String {
        addingMissingOverrides(backend, to: settings)
            .sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ";")
    }

    static func addingMissingOverrides(_ defaults: [String: String], to existing: [String: String]) -> [String: String] {
        let existingNames = Set(existing.keys.flatMap { $0.split(separator: ",").map { $0.lowercased() } })
        var overrides = existing
        for (group, mode) in defaults {
            let remaining = group.split(separator: ",").filter { !existingNames.contains($0.lowercased()) }
            if !remaining.isEmpty {
                overrides[remaining.joined(separator: ",")] = mode
            }
        }
        return overrides
    }

    private static func backendOverrides(for backend: GraphicsBackend) -> [String: String] {
        switch backend {
        case .wined3d, .dxvk: [:]
        case .dxmt: ["dxgi,d3d11,d3d10core": "b"]
        case .d3dmetal: ["dxgi,d3d11,d3d12": "b"]
        }
    }
}

enum WindowsPath {
    static func drive(in path: String) -> Character? {
        let characters = Array(path.utf8.prefix(2))
        guard characters.count == 2, characters[1] == 58 else { return nil }
        switch characters[0] {
        case 65...90: return Character(Unicode.Scalar(characters[0] + 32))
        case 97...122: return Character(Unicode.Scalar(characters[0]))
        default: return nil
        }
    }

    static func hostURL(for path: String, prefix: URL) -> URL {
        let drive = drive(in: path)
        let devices = prefix.appendingPathComponent("dosdevices", isDirectory: true)
        var driveRoot = prefix.appendingPathComponent("drive_c", isDirectory: true)
        if let drive {
            let mapping = devices.appendingPathComponent("\(drive):", isDirectory: true)
            if let destination = try? FileManager.default.destinationOfSymbolicLink(atPath: mapping.path) {
                driveRoot = URL(fileURLWithPath: destination, isDirectory: true, relativeTo: devices)
                    .absoluteURL.resolvingSymlinksInPath()
            } else if drive != "c" {
                driveRoot = mapping.resolvingSymlinksInPath()
            }
        }

        let relativePath = drive == nil ? path[...] : path.dropFirst(2)
        var components: [Substring] = []
        for component in relativePath.split(whereSeparator: { $0 == "/" || $0 == "\\" }) {
            switch component {
            case ".": continue
            case "..": _ = components.popLast()
            default: components.append(component)
            }
        }
        return components.reduce(driveRoot) { $0.appendingPathComponent(String($1)) }
    }
}
