import Foundation

extension DefaultPaddockService {
    public func availableEngines() async throws -> [EngineDescriptor] { catalogWithInstalledRoots() }

    public func installedEngines() throws -> [EngineDescriptor] {
        catalogWithInstalledRoots().filter { $0.installedRoot != nil }
    }

    public func installEngine(
        id: String, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> EngineDescriptor {
        var descriptor = try EngineCatalog.descriptor(id: id)
        let destination = paths.engine(id)
        let lock = try InstallationLock(for: destination)
        try await lock.acquire()
        defer { lock.release() }
        if let root = EngineCatalog.wineRoot(in: destination) {
            descriptor.installedRoot = root
            progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
            return descriptor
        }

        let archive = paths.downloads.appendingPathComponent(descriptor.downloadURL.lastPathComponent)
        try await InstallerDownload.download(descriptor.downloadURL, to: archive, progress: progress)
        let staging = paths.engine(id + ".partial")
        try InstallFiles.removeIfPresent(staging)
        defer { try? InstallFiles.removeIfPresent(staging) }

        progress(InstallProgress(phase: "Extracting"))
        try await InstallFiles.extract(archive, into: staging)
        progress(InstallProgress(phase: "Clearing quarantine"))
        try await NativeUtility.run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", staging.path])
        guard let stagedRoot = EngineCatalog.wineRoot(in: staging) else {
            throw PaddockError.downloadFailed("The Wine archive did not contain a root with bin/wine and bin/wineserver.")
        }
        try Task.checkCancellation()
        try InstallFiles.publishDirectory(staging, to: destination)
        descriptor.installedRoot = stagedRoot.pathComponents.dropFirst(staging.pathComponents.count)
            .reduce(destination) { $0.appendingPathComponent($1, isDirectory: true) }
        progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
        return descriptor
    }

    public func removeEngine(id: String) throws {
        _ = try EngineCatalog.descriptor(id: id)
        let destination = paths.engine(id)
        try Self.metadataLock.withLock { reservations in
            let saved = try store.list().filter { $0.settings.engineID == id }.map(\.name)
            let pending = reservations.compactMap { directory, reservation in
                directory.deletingLastPathComponent().path == paths.bottles.path && reservation.engineID == id
                    ? reservation.name : nil
            }
            let names = Set(saved + pending).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            guard names.isEmpty else { throw EngineInUse(id: id, bottleNames: names) }
            guard InstallFiles.isDirectory(paths.engines) else { return }
            let lock = try InstallationLock(for: destination)
            guard try lock.tryAcquire() else {
                throw CocoaError(.fileLocking, userInfo: [NSURLErrorKey: destination])
            }
            defer { lock.release() }
            let directories = try FileManager.default.contentsOfDirectory(
                at: paths.engines, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
            )
            for directory in directories where directory.lastPathComponent.hasPrefix(id + "+") {
                try InstallFiles.removeIfPresent(directory)
            }
            try InstallFiles.removeIfPresent(paths.engine(id + ".partial"))
            try InstallFiles.removeIfPresent(destination)
        }
    }

    public var defaultEngineID: String {
        let catalog = EngineCatalog.entries
        return (catalog.first { EngineCatalog.wineRoot(in: paths.engine($0.id)) != nil } ?? catalog[0]).id
    }

    func baseWineRoot(for id: String) throws -> URL {
        _ = try EngineCatalog.descriptor(id: id)
        guard let root = EngineCatalog.wineRoot(in: paths.engine(id)) else {
            throw PaddockError.engineNotInstalled(id)
        }
        return root
    }

    private func catalogWithInstalledRoots() -> [EngineDescriptor] {
        EngineCatalog.entries.map { entry in
            var descriptor = entry
            descriptor.installedRoot = EngineCatalog.wineRoot(in: paths.engine(entry.id))
            return descriptor
        }
    }
}

private struct EngineInUse: LocalizedError {
    let id: String
    let bottleNames: [String]

    var errorDescription: String? {
        let names = bottleNames.map { "“\($0)”" }.joined(separator: ", ")
        return "Cannot remove Wine engine “\(id)” because these bottles use it: \(names)."
    }
}
