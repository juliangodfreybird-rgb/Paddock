import CryptoKit
import Foundation
import os

private enum DXMT {
    static let version = "v0.80"
    static let winemacEngineID = "wine-staging-11.21"
    static let winemacPath = "lib/wine/x86_64-unix/winemac.so"
    /// Paddock-patched mmdevapi (stops saved audio device names nesting "Speakers (Speakers (...))").
    static let mmdevapiPath = "lib/wine/x86_64-windows/mmdevapi.dll"
    static let url = URL(string: "https://github.com/3Shain/dxmt/releases/download/v0.80/dxmt-v0.80-builtin.tar.gz")!
    static let dlls = ["d3d11.dll", "dxgi.dll", "d3d10core.dll", "winemetal.dll"]
    static let files = dlls.map { "x86_64-windows/\($0)" }
        + dlls.map { "i386-windows/\($0)" }
        + ["x86_64-unix/winemetal.so"]
}

private struct DerivedEngineManifest: Codable, Equatable {
    let baseEngineID: String
    let baseWineModificationDate: Date
    let baseWineSize: Int
    let componentVersion: String
    let files: [OverlayFile]
    var buildID: UUID?

    func matchesFiles(in root: URL) -> Bool {
        files.allSatisfy { file in
            (try? OverlayFile(at: root.appendingPathComponent(file.path), path: file.path,
                              verifyContents: file.digest != nil)) == file
        }
    }
}

private struct OverlayFile: Codable, Equatable {
    enum Kind: String, Codable { case file, directory, symbolicLink }

    let path: String
    let kind: Kind
    let size: Int
    let symlinkTarget: String?
    let digest: Data?

    init(at url: URL, path: String, verifyContents: Bool) throws {
        let files = FileManager.default
        let attributes = try files.attributesOfItem(atPath: url.path)
        self.path = path
        switch attributes[.type] as? FileAttributeType {
        case .typeDirectory: kind = .directory
        case .typeSymbolicLink: kind = .symbolicLink
        case .typeRegular: kind = .file
        default: throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: url])
        }
        size = kind == .directory ? 0 : (attributes[.size] as? NSNumber)?.intValue ?? 0
        symlinkTarget = kind == .symbolicLink ? try files.destinationOfSymbolicLink(atPath: url.path) : nil
        digest = verifyContents && kind == .file ? try Data(SHA256.hash(data: Data(contentsOf: url))) : nil
    }
}

private struct GraphicsOverlay {
    let source: URL
    let destination: String
    var verifyContents = false

    func manifestFiles() throws -> [OverlayFile] {
        let entry = try OverlayFile(at: source, path: destination, verifyContents: verifyContents)
        guard entry.kind == .directory else { return [entry] }
        let children = try FileManager.default.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)
        return try [entry] + children.flatMap { child in
            try GraphicsOverlay(source: child, destination: destination + "/" + child.lastPathComponent).manifestFiles()
        }
    }
}

extension DefaultPaddockService {
    public func backendStatus(_ backend: GraphicsBackend) -> (available: Bool, detail: String) {
        switch backend {
        case .wined3d:
            return (true, "Built into Wine")
        case .dxmt:
            let warning = "DXMT windows may fail on engines other than \(DXMT.winemacEngineID) because no Paddock winemac build exists for those engines."
            if dxmtFilesPresent(in: dxmtComponent) {
                return (true, "DXMT \(DXMT.version) installed. \(warning)")
            } else {
                return (false, "Install DXMT \(DXMT.version) with `paddock graphics install dxmt`. \(warning)")
            }
        case .d3dmetal:
            if InstallFiles.isDirectory(d3dmetalComponent.appendingPathComponent("D3DMetal.framework")) {
                return (true, "D3DMetal.framework installed")
            } else {
                return (false, "Copy D3DMetal.framework from Apple’s Game Porting Toolkit to \(d3dmetalComponent.path).")
            }
        case .dxvk:
            return (false, "Coming in Phase 2")
        }
    }

    public func installBackendComponents(
        _ backend: GraphicsBackend, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        if backend != .dxmt {
            try requireBackend(backend)
            progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
            return
        }

        let lock = try InstallationLock(for: dxmtComponent)
        try await lock.acquire()
        defer { lock.release() }
        if dxmtFilesPresent(in: dxmtComponent) {
            progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
            return
        }

        let archive = paths.downloads.appendingPathComponent(DXMT.url.lastPathComponent)
        try await InstallerDownload.download(DXMT.url, to: archive, progress: progress)
        let staging = paths.component(.dxmt).appendingPathComponent(DXMT.version + ".partial")
        try InstallFiles.removeIfPresent(staging)
        defer { try? InstallFiles.removeIfPresent(staging) }

        progress(InstallProgress(phase: "Extracting"))
        try await InstallFiles.extract(archive, into: staging)
        let extracted = staging.appendingPathComponent(DXMT.version, isDirectory: true)
        guard dxmtFilesPresent(in: extracted) else {
            throw PaddockError.downloadFailed("The DXMT archive did not contain the expected builtin files.")
        }
        try InstallFiles.removeIfPresent(dxmtComponent)
        try FileManager.default.moveItem(at: extracted, to: dxmtComponent)
        progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
    }

    public func applyGraphics(to bottle: Bottle) async throws {
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let engineLock = try await lockEngine(for: bottle)
        defer { engineLock.release() }
        _ = try await launchWineRoot(for: bottle)
    }

    func lockEngine(for bottle: Bottle) async throws -> InstallationLock {
        _ = try EngineCatalog.descriptor(id: bottle.settings.engineID)
        let lock = try InstallationLock(for: paths.engine(bottle.settings.engineID))
        try await lock.acquire()
        return lock
    }

    func selectedWineRoot(for bottle: Bottle) throws -> URL? {
        if derivedDirectory(for: bottle) != nil { return installedDerivedRoot(for: bottle) }
        return try baseWineRoot(for: bottle.settings.engineID)
    }

    // The caller holds the base engine lock through all uses that can start a wineserver.
    func prepareGraphicsEngine(for bottle: Bottle) async throws -> PreparedWineEngine {
        let backend = bottle.settings.graphics
        try requireBackend(backend)
        let engineID = bottle.settings.engineID
        guard let destination = derivedDirectory(for: bottle) else {
            return try PreparedWineEngine(root: baseWineRoot(for: engineID), directory: paths.engine(engineID))
        }
        _ = try EngineCatalog.descriptor(id: engineID)
        let base = paths.engine(engineID)
        let baseRoot = try baseWineRoot(for: engineID)
        let (version, overlays) = try graphicsOverlays(for: backend, engineID: engineID)
        let installsWinemac = backend == .dxmt && engineID == DXMT.winemacEngineID
        let backupPath = DXMT.winemacPath + ".orig"
        let binWine = baseRoot.appendingPathComponent("bin/wine").resolvingSymlinksInPath()
        let values = try binWine.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
        guard let modificationDate = values.contentModificationDate, let size = values.fileSize else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: binWine])
        }
        let manifestName = "manifest.json"
        let manifestURL = destination.appendingPathComponent(manifestName)
        let installedManifest = try? JSONDecoder().decode(DerivedEngineManifest.self, from: Data(contentsOf: manifestURL))
        var manifest = try DerivedEngineManifest(
            baseEngineID: engineID, baseWineModificationDate: modificationDate, baseWineSize: size,
            componentVersion: version, files: overlays.flatMap { try $0.manifestFiles() }.sorted { $0.path < $1.path },
            buildID: installedManifest?.buildID
        )
        let installedRoot = installedDerivedRoot(for: bottle)
        if let installed = installedRoot, installedManifest == manifest,
           manifest.matchesFiles(in: installed),
           !installsWinemac || FileManager.default.fileExists(atPath: installed.appendingPathComponent(backupPath).path) {
            return try PreparedWineEngine(root: installed, directory: destination)
        }
        if let deferred = try deferEngineRebuild(for: bottle, destination: destination, installedRoot: installedRoot) {
            return deferred
        }

        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(destination.lastPathComponent + ".partial", isDirectory: true)
        try InstallFiles.removeIfPresent(staging)
        defer { try? InstallFiles.removeIfPresent(staging) }
        try await NativeUtility.run("/bin/cp", ["-cR", base.path, staging.path])
        guard let wineRoot = EngineCatalog.wineRoot(in: staging) else {
            throw PaddockError.engineNotInstalled(engineID)
        }
        if installsWinemac {
            try preserveOriginalWinemac(in: wineRoot, previousRoot: installedRoot)
        }
        for overlay in overlays {
            try InstallFiles.replaceCopy(from: overlay.source, to: wineRoot.appendingPathComponent(overlay.destination))
        }
        guard manifest.matchesFiles(in: wineRoot) else {
            throw PaddockError.backendUnavailable(backend, reason: "The overlay files changed while the engine was being built.")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        manifest.buildID = UUID()
        try encoder.encode(manifest).write(to: staging.appendingPathComponent(manifestName), options: .atomic)
        try Task.checkCancellation()
        if let deferred = try deferEngineRebuild(for: bottle, destination: destination, installedRoot: installedRoot) {
            return deferred
        }
        try InstallFiles.publishDirectory(staging, to: destination)
        guard let installed = installedDerivedRoot(for: bottle) else {
            throw PaddockError.engineNotInstalled(bottle.settings.engineID)
        }
        return try PreparedWineEngine(root: installed, directory: destination)
    }

    private func deferEngineRebuild(
        for bottle: Bottle, destination: URL, installedRoot: URL?
    ) throws -> PreparedWineEngine? {
        let candidates = try [bottle] + store.list()
        let destinationPath = destination.resolvingSymlinksInPath().path
        let hasExistingEngine = InstallFiles.isDirectory(destination)
        guard let active = candidates.first(where: { candidate in
            guard isPrefixActive(candidate) else { return false }
            if derivedDirectory(for: candidate) == destination { return true }
            let stamp = paths.bottle(candidate.id).appendingPathComponent(".engine-stamp")
            // An unstamped live prefix may have failed an update before saving its new engine.
            guard let stamped = PreparedWineEngine.stampedRoot(at: stamp) else { return hasExistingEngine }
            return stamped.path == destinationPath || stamped.path.hasPrefix(destinationPath + "/")
        }) else { return nil }

        guard let installedRoot else { throw PaddockError.prefixBusy(active.name) }
        Logger(subsystem: "Paddock", category: "Graphics").warning(
            "Deferred rebuilding \(destination.lastPathComponent, privacy: .public) because bottle \(active.name, privacy: .public) is active."
        )
        return try PreparedWineEngine(root: installedRoot, directory: destination)
    }

    func installedDerivedRoot(for bottle: Bottle) -> URL? {
        guard let directory = derivedDirectory(for: bottle),
              (try? EngineCatalog.descriptor(id: bottle.settings.engineID)) != nil else { return nil }
        return EngineCatalog.wineRoot(in: directory)
    }

    private func derivedDirectory(for bottle: Bottle) -> URL? {
        let id = bottle.settings.engineID
        switch bottle.settings.graphics {
        case .dxmt: return paths.engine(id + "+dxmt-" + DXMT.version)
        case .d3dmetal: return paths.engine(id + "+d3dmetal")
        case .wined3d, .dxvk: return nil
        }
    }

    private var dxmtComponent: URL {
        paths.component(.dxmt).appendingPathComponent(DXMT.version, isDirectory: true)
    }

    private var d3dmetalComponent: URL { paths.component(.d3dmetal) }

    private func dxmtFilesPresent(in directory: URL) -> Bool {
        DXMT.files.allSatisfy { InstallFiles.isFile(directory.appendingPathComponent($0)) }
    }

    func requireBackend(_ backend: GraphicsBackend) throws {
        let status = backendStatus(backend)
        guard status.available else { throw PaddockError.backendUnavailable(backend, reason: status.detail) }
    }

    private func preserveOriginalWinemac(in root: URL, previousRoot: URL?) throws {
        let files = FileManager.default
        let backupPath = DXMT.winemacPath + ".orig"
        let backup = root.appendingPathComponent(backupPath)
        guard !files.fileExists(atPath: backup.path) else { return }
        let previous = previousRoot?.appendingPathComponent(backupPath)
        let original = previous.flatMap { files.fileExists(atPath: $0.path) ? $0 : nil }
            ?? root.appendingPathComponent(DXMT.winemacPath)
        try files.copyItem(at: original, to: backup)
    }

    private func graphicsOverlays(
        for backend: GraphicsBackend, engineID: String
    ) throws -> (version: String, overlays: [GraphicsOverlay]) {
        switch backend {
        case .dxmt:
            var overlays = DXMT.files.map { file in
                GraphicsOverlay(source: dxmtComponent.appendingPathComponent(file), destination: "lib/wine/" + file)
            }
            if engineID == DXMT.winemacEngineID {
                guard let winemac = Bundle.module.url(
                    forResource: "winemac-dxmt-" + DXMT.winemacEngineID, withExtension: "so"
                ) else {
                    throw PaddockError.backendUnavailable(backend, reason: "The bundled Paddock winemac.so is missing.")
                }
                overlays.append(GraphicsOverlay(source: winemac, destination: DXMT.winemacPath, verifyContents: true))
                guard let mmdevapi = Bundle.module.url(
                    forResource: "mmdevapi-" + DXMT.winemacEngineID, withExtension: "dll"
                ) else {
                    throw PaddockError.backendUnavailable(backend, reason: "The bundled Paddock mmdevapi.dll is missing.")
                }
                overlays.append(GraphicsOverlay(source: mmdevapi, destination: DXMT.mmdevapiPath, verifyContents: true))
            }
            return (DXMT.version, overlays)
        case .d3dmetal:
            return d3dmetalOverlays()
        case .wined3d, .dxvk:
            return ("", [])
        }
    }

    private func d3dmetalOverlays() -> (version: String, overlays: [GraphicsOverlay]) {
        let framework = d3dmetalComponent.appendingPathComponent("D3DMetal.framework")
        var overlays = [GraphicsOverlay(source: framework, destination: "lib/external/D3DMetal.framework")]
        let shared = d3dmetalComponent.appendingPathComponent("libd3dshared.dylib")
        if InstallFiles.isFile(shared) {
            overlays.append(GraphicsOverlay(source: shared, destination: "lib/external/" + shared.lastPathComponent))
        }
        let builtins = d3dmetalComponent.appendingPathComponent("wine/x86_64-windows")
        if InstallFiles.isDirectory(builtins) {
            for dll in ["d3d11.dll", "dxgi.dll", "d3d12.dll"] {
                overlays.append(GraphicsOverlay(
                    source: builtins.appendingPathComponent(dll), destination: "lib/wine/x86_64-windows/" + dll
                ))
            }
        }
        let version = ["Resources/Info.plist", "Info.plist"].compactMap { path -> String? in
            guard let data = try? Data(contentsOf: framework.appendingPathComponent(path)),
                  let info = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
            else { return nil }
            return (info["CFBundleShortVersionString"] as? String) ?? (info["CFBundleVersion"] as? String)
        }.first ?? "unversioned"
        return (version, overlays)
    }
}
