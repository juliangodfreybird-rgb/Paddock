import Foundation

struct BottleStore: Sendable {
    let paths: PaddockPaths

    func list() throws -> [Bottle] {
        let directories: [URL]
        do {
            directories = try FileManager.default.contentsOfDirectory(
                at: paths.bottles, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return []
        }

        return directories.compactMap { directory -> Bottle? in
            guard let id = UUID(uuidString: directory.lastPathComponent),
                  let bottle = try? decode(directory.appendingPathComponent("bottle.json"), expectedID: id) else { return nil }
            return bottle
        }.sorted {
            let order = $0.name.caseInsensitiveCompare($1.name)
            if order == .orderedSame { return $0.id.uuidString < $1.id.uuidString }
            return order == .orderedAscending
        }
    }

    func bottle(named nameOrID: String) throws -> Bottle {
        let bottles = try list()
        if let id = UUID(uuidString: nameOrID), let bottle = bottles.first(where: { $0.id == id }) {
            return bottle
        }
        guard let bottle = bottles.first(where: { $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame }) else {
            throw PaddockError.bottleNotFound(nameOrID)
        }
        return bottle
    }

    func read(_ id: UUID) throws -> Bottle {
        do {
            return try decode(paths.metadata(id), expectedID: id)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            throw PaddockError.bottleNotFound(id.uuidString)
        }
    }

    func validateName(_ name: String, excluding id: UUID? = nil) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PaddockError.invalidName("A bottle name cannot be empty.") }
        guard try !list().contains(where: {
            $0.id != id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) else {
            throw PaddockError.invalidName("A bottle named “\(trimmed)” already exists.")
        }
        return trimmed
    }

    func write(_ bottle: Bottle, in directory: URL? = nil) throws {
        let directory = directory ?? paths.bottle(bottle.id)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(bottle)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: directory.appendingPathComponent("bottle.json"), options: .atomic)
    }

    func remove(_ id: UUID) throws {
        try FileManager.default.removeItem(at: deletionDirectory(id))
    }

    func deletionDirectory(_ id: UUID) throws -> URL {
        let root = paths.bottles.standardizedFileURL
        let directory = paths.bottle(id).standardizedFileURL
        let resolvedRoot = root.resolvingSymlinksInPath()
        let resolvedDirectory = directory.resolvingSymlinksInPath()
        guard !root.path.isEmpty, directory.path.hasPrefix(root.path + "/"),
              directory.lastPathComponent == id.uuidString,
              resolvedDirectory.path == resolvedRoot.appendingPathComponent(id.uuidString).path,
              try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw CocoaError(.fileWriteInvalidFileName, userInfo: [NSURLErrorKey: directory])
        }
        return directory
    }

    private func decode(_ url: URL, expectedID: UUID) throws -> Bottle {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let bottle = try decoder.decode(Bottle.self, from: Data(contentsOf: url))
        guard bottle.id == expectedID else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        return bottle
    }
}
