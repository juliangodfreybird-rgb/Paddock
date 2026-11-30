import Foundation
import os

struct BottleReservation: Sendable {
    let name: String
    let engineID: String
}

extension DefaultPaddockService {
    public func createBottle(
        name: String, engineID: String?, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> Bottle {
        var settings = BottleSettings(engineID: engineID ?? defaultEngineID)
        // A base Wine install is enough to create a bottle when DXMT is unavailable.
        if !backendStatus(settings.graphics).available { settings.graphics = .wined3d }
        let createdAt = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        let bottle = try reserve(Bottle(name: name, createdAt: createdAt, settings: settings))
        defer { releaseReservation(for: bottle.id) }
        progress(InstallProgress(phase: "Preparing graphics engine"))
        let engineLock = try await lockEngine(for: bottle)
        defer { engineLock.release() }
        let engine = try await prepareGraphicsEngine(for: bottle)
        let wineRoot = engine.root
        let staging = paths.bottles.appendingPathComponent(bottle.id.uuidString + ".creating", isDirectory: true)
        let prefix = staging.appendingPathComponent("prefix", isDirectory: true)
        let files = FileManager.default
        try files.createDirectory(at: paths.bottles, withIntermediateDirectories: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? InstallFiles.removeIfPresent(staging) }

        do {
            try files.createDirectory(at: prefix, withIntermediateDirectories: false)
            progress(InstallProgress(phase: "Initializing Wine prefix"))
            let boot = try startWine(
                binary: "wine", arguments: ["wineboot", "--init"], logName: "wineboot",
                wineRoot: wineRoot, in: bottle, prefix: prefix
            )
            try await checkExit(of: boot, command: "wineboot --init")
            try await runWineserver("-w", in: bottle, wineRoot: wineRoot, prefix: prefix)
            try Task.checkCancellation()

            progress(InstallProgress(phase: "Setting Windows version"))
            try await configureWindowsVersion(in: bottle, wineRoot: wineRoot, prefix: prefix)

            progress(InstallProgress(phase: "Setting Retina mode"))
            try await configureRetina(in: bottle, wineRoot: wineRoot, prefix: prefix)
            // Let registry writes finish before moving the prefix to its permanent path.
            try await runWineserver("-w", in: bottle, wineRoot: wineRoot, prefix: prefix)

            try engine.writeStamp(to: staging.appendingPathComponent(".engine-stamp"))
            try Task.checkCancellation()
            try publish(bottle, from: staging)
        } catch {
            try? await runWineserver("-k", in: bottle, wineRoot: wineRoot, prefix: prefix)
            throw error
        }

        progress(InstallProgress(phase: "Ready", fractionCompleted: 1))
        return bottle
    }

    public func updateBottle(id: UUID, _ change: @escaping @Sendable (inout Bottle) -> Void) async throws -> Bottle {
        try await modifyBottle(id: id, applyAllSettings: true, change)
    }

    /// Saves a metadata snapshot and applies legacy Retina handling. This can block.
    /// Prefer `updateBottle(id:_:)` to use the latest metadata and apply all settings.
    public func saveBottle(_ bottle: Bottle) throws {
        try waitForBottleOperation {
            _ = try await self.modifyBottle(id: bottle.id, applyAllSettings: false) { $0 = bottle }
        }
    }

    public func renameBottle(_ bottle: Bottle, to newName: String) throws -> Bottle {
        try waitForBottleOperation {
            try await self.updateBottle(id: bottle.id) { $0.name = newName }
        }
    }

    private func modifyBottle(
        id: UUID, applyAllSettings: Bool, _ change: @Sendable (inout Bottle) -> Void
    ) async throws -> Bottle {
        let lock = try await lockBottle(id)
        defer { lock.release() }
        let previous = try Self.metadataLock.withLock { _ in try store.read(id) }
        var candidate = previous
        change(&candidate)
        guard candidate.id == id else {
            throw PaddockError.invalidName("A bottle's UUID cannot be changed.")
        }
        guard candidate != previous else { return previous }
        let engineChanged = previous.settings.engineID != candidate.settings.engineID
        let graphicsChanged = previous.settings.graphics != candidate.settings.graphics
        if applyAllSettings && graphicsChanged { try requireBackend(candidate.settings.graphics) }
        let updated = try reserve(candidate, replacing: previous)
        defer { releaseReservation(for: id) }

        let windowsVersionChanged = applyAllSettings && previous.settings.windowsVersion != updated.settings.windowsVersion
        let retinaChanged = previous.settings.retinaMode != updated.settings.retinaMode
        if (applyAllSettings && (graphicsChanged || engineChanged)) || windowsVersionChanged || retinaChanged {
            let engineLock = try await lockEngine(for: updated)
            defer { engineLock.release() }
            let root = try await launchWineRoot(for: updated)
            if windowsVersionChanged { try await configureWindowsVersion(in: updated, wineRoot: root) }
            if retinaChanged { try await configureRetina(in: updated, wineRoot: root) }
        }
        try Task.checkCancellation()
        return try Self.metadataLock.withLock { _ in
            try store.write(updated)
            return try store.read(id)
        }
    }

    public func cloneBottle(_ bottle: Bottle, newName: String) async throws -> Bottle {
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let source = try Self.metadataLock.withLock { _ in try store.read(bottle.id) }
        let sourceDirectory = try store.deletionDirectory(source.id)
        let clone = try reserve(Bottle(
            name: newName, createdAt: source.createdAt, settings: source.settings, programs: source.programs
        ))
        defer { releaseReservation(for: clone.id) }
        try await stopAndWait(in: source)

        let staging = paths.bottles.appendingPathComponent(".\(clone.id.uuidString).partial", isDirectory: true)
        defer { try? InstallFiles.removeIfPresent(staging) }
        try await NativeUtility.run("/bin/cp", ["-cR", sourceDirectory.path, staging.path])
        try publish(clone, from: staging)
        return clone
    }

    /// Synchronous compatibility API. This can block while Wine shuts down.
    /// Prefer `deleteBottle(id:)` in asynchronous code.
    public func deleteBottle(_ bottle: Bottle) throws {
        try waitForBottleOperation { try await self.deleteBottle(id: bottle.id) }
    }

    public func deleteBottle(id: UUID) async throws {
        let lock = try await lockBottle(id)
        defer { lock.release() }
        let current = try Self.metadataLock.withLock { _ in
            let current = try store.read(id)
            _ = try store.deletionDirectory(id)
            return current
        }
        try await stopAndWait(in: current)
        try Task.checkCancellation()
        try Self.metadataLock.withLock { _ in try store.remove(id) }
    }

    func lockBottle(_ id: UUID) async throws -> InstallationLock {
        let destination = paths.root.appendingPathComponent(".bottle-locks").appendingPathComponent(id.uuidString)
        let lock = try InstallationLock(for: destination)
        try await lock.acquire()
        return lock
    }

    private func reserve(_ candidate: Bottle, replacing previous: Bottle? = nil) throws -> Bottle {
        try Self.metadataLock.withLock { reservations in
            var bottle = candidate
            let name = try store.validateName(bottle.name, excluding: previous?.id)
            let directory = paths.bottle(bottle.id)
            let root = paths.bottles.path
            guard !reservations.contains(where: { pending, reservation in
                pending != directory && pending.deletingLastPathComponent().path == root
                    && reservation.name.caseInsensitiveCompare(name) == .orderedSame
            }) else {
                throw PaddockError.invalidName("A bottle named “\(name)” already exists.")
            }
            if previous?.settings.engineID != bottle.settings.engineID {
                _ = try baseWineRoot(for: bottle.settings.engineID)
            }
            bottle.name = name
            reservations[directory] = BottleReservation(name: name, engineID: bottle.settings.engineID)
            return bottle
        }
    }

    private func releaseReservation(for id: UUID) {
        Self.metadataLock.withLock { reservations in
            _ = reservations.removeValue(forKey: paths.bottle(id))
        }
    }

    private func publish(_ bottle: Bottle, from staging: URL) throws {
        try Self.metadataLock.withLock { _ in
            _ = try store.validateName(bottle.name)
            try store.write(bottle, in: staging)
            try FileManager.default.moveItem(at: staging, to: paths.bottle(bottle.id))
        }
    }

    private func configureWindowsVersion(in bottle: Bottle, wineRoot: URL, prefix: URL? = nil) async throws {
        let version = bottle.settings.windowsVersion.rawValue
        let program = try startWine(
            binary: "wine", arguments: ["winecfg", "/v", version], logName: "winecfg",
            wineRoot: wineRoot, in: bottle, prefix: prefix
        )
        try await checkExit(of: program, command: "winecfg /v \(version)")
    }

    private func configureRetina(in bottle: Bottle, wineRoot: URL, prefix: URL? = nil) async throws {
        let program = try startWine(
            binary: "wine",
            arguments: [
                "reg", "add", #"HKCU\Software\Wine\Mac Driver"#,
                "/v", "RetinaMode", "/t", "REG_SZ", "/d", bottle.settings.retinaMode ? "y" : "n", "/f",
            ],
            logName: "reg", wineRoot: wineRoot, in: bottle, prefix: prefix
        )
        try await checkExit(of: program, command: "reg add RetinaMode")
    }
}

// Only the legacy synchronous APIs use this bridge. Async operations suspend while waiting.
private func waitForBottleOperation<T: Sendable>(_ operation: @escaping @Sendable () async throws -> T) throws -> T {
    let finished = DispatchGroup()
    let result = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
    finished.enter()
    Task.detached {
        defer { finished.leave() }
        do {
            let value = try await operation()
            result.withLock { $0 = .success(value) }
        } catch {
            result.withLock { $0 = .failure(error) }
        }
    }
    finished.wait()
    return try result.withLock { $0! }.get()
}
