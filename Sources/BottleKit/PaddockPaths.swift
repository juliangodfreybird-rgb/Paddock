import Foundation

struct PaddockPaths: Sendable {
    let root: URL

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        if let override = environment["PADDOCK_ROOT"], !override.isEmpty {
            root = URL(fileURLWithPath: override, isDirectory: true).standardizedFileURL
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Paddock", isDirectory: true)
        }
    }

    var bottles: URL { root.appendingPathComponent("bottles", isDirectory: true) }
    var engines: URL { root.appendingPathComponent("engines", isDirectory: true) }
    var components: URL { root.appendingPathComponent("components", isDirectory: true) }
    var logs: URL { root.appendingPathComponent("logs", isDirectory: true) }
    var downloads: URL { root.appendingPathComponent("downloads", isDirectory: true) }

    func bottle(_ id: UUID) -> URL {
        bottles.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    func metadata(_ id: UUID) -> URL {
        bottle(id).appendingPathComponent("bottle.json")
    }

    func prefix(_ id: UUID) -> URL {
        bottle(id).appendingPathComponent("prefix", isDirectory: true)
    }

    func engine(_ id: String) -> URL {
        engines.appendingPathComponent(id, isDirectory: true)
    }

    func component(_ backend: GraphicsBackend) -> URL {
        components.appendingPathComponent(backend.rawValue, isDirectory: true)
    }
}

enum EngineCatalog {
    static let defaultID = "wine-staging-11.21"

    static let entries = [
        EngineDescriptor(
            id: defaultID, displayName: "Wine Staging 11.21", version: "11.21",
            downloadURL: URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.21/wine-staging-11.21-osx64.tar.xz")!
        ),
        EngineDescriptor(
            id: "wine-devel-11.21", displayName: "Wine Devel 11.21", version: "11.21",
            downloadURL: URL(string: "https://github.com/Gcenx/macOS_Wine_builds/releases/download/11.21/wine-devel-11.21-osx64.tar.xz")!
        ),
    ]

    static func descriptor(id: String) throws -> EngineDescriptor {
        guard let descriptor = entries.first(where: { $0.id == id }) else {
            throw PaddockError.engineNotInstalled(id)
        }
        return descriptor
    }

    static func wineRoot(in directory: URL, remainingDepth: Int = 5) -> URL? {
        let files = FileManager.default
        if InstallFiles.isFile(directory.appendingPathComponent("bin/wine")),
           InstallFiles.isFile(directory.appendingPathComponent("bin/wineserver")) {
            return directory
        }
        guard remainingDepth > 0,
              let children = try? files.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                options: [.skipsHiddenFiles]
              ) else { return nil }
        for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            guard let values = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink == false else { continue }
            if let root = wineRoot(in: child, remainingDepth: remainingDepth - 1) { return root }
        }
        return nil
    }
}
