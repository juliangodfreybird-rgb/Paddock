import BottleKit
import Foundation

final class PreviewPaddockService: PaddockService, @unchecked Sendable {
    private struct State {
        var bottles: [Bottle] = []
        var engine = EngineDescriptor(
            id: "preview-wine",
            displayName: "Wine Preview",
            version: "1.0",
            downloadURL: URL(fileURLWithPath: "/dev/null")
        )
        var hasDXMT = false
        var steamInstalled: Set<Bottle.ID> = []
        var processes: [Bottle.ID: [PreviewProgram]] = [:]
        var deletingBottles: Set<Bottle.ID> = []
    }

    let rootDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("Paddock Preview", isDirectory: true)
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
    private let lock = NSLock()
    private var state = State()

    var defaultEngineID: String { lock.withLock { state.engine.id } }

    func availableEngines() async throws -> [EngineDescriptor] {
        lock.withLock { [state.engine] }
    }

    func installedEngines() throws -> [EngineDescriptor] {
        lock.withLock { state.engine.installedRoot == nil ? [] : [state.engine] }
    }

    func installEngine(
        id: String, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> EngineDescriptor {
        try await simulate("Installing preview engine", progress: progress)
        return try lock.withLock {
            guard id == state.engine.id else { throw PaddockError.engineNotInstalled(id) }
            state.engine.installedRoot = rootDirectory.appendingPathComponent("engines/\(id)")
            return state.engine
        }
    }

    func removeEngine(id: String) throws {
        try lock.withLock {
            guard !state.bottles.contains(where: { $0.settings.engineID == id }) else {
                throw AppActionError(message: "A bottle is using this engine.")
            }
            if state.engine.id == id { state.engine.installedRoot = nil }
        }
    }

    func listBottles() throws -> [Bottle] {
        lock.withLock { state.bottles }
    }

    func bottle(named nameOrID: String) throws -> Bottle {
        try lock.withLock {
            guard let bottle = state.bottles.first(where: {
                $0.id.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame
                    || $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame
            }) else { throw PaddockError.bottleNotFound(nameOrID) }
            return bottle
        }
    }

    func createBottle(
        name: String, engineID: String?, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> Bottle {
        try await simulate("Creating preview bottle", progress: progress)
        return try lock.withLock {
            try validateName(name)
            let id = engineID ?? state.engine.id
            guard state.engine.id == id, state.engine.installedRoot != nil else {
                throw PaddockError.engineNotInstalled(id)
            }
            guard state.hasDXMT else {
                throw PaddockError.backendUnavailable(.dxmt, reason: "DXMT is not installed.")
            }
            let bottle = Bottle(name: name, settings: BottleSettings(engineID: id))
            try FileManager.default.createDirectory(
                at: hostURL(for: "C:\\", in: bottle), withIntermediateDirectories: true
            )
            state.bottles.append(bottle)
            return bottle
        }
    }

    func saveBottle(_ bottle: Bottle) throws {
        try lock.withLock {
            let index = try index(of: bottle)
            try validateName(bottle.name, excluding: bottle.id)
            state.bottles[index] = bottle
        }
    }

    func updateBottle(id: UUID, _ change: @escaping @Sendable (inout Bottle) -> Void) async throws -> Bottle {
        try lock.withLock {
            let index = try index(of: id)
            let previous = state.bottles[index]
            var updated = previous
            change(&updated)
            updated.id = id
            try validateName(updated.name, excluding: id)
            if updated.settings.engineID != previous.settings.engineID {
                guard state.engine.id == updated.settings.engineID, state.engine.installedRoot != nil else {
                    throw PaddockError.engineNotInstalled(updated.settings.engineID)
                }
            }
            if updated.settings.graphics != previous.settings.graphics {
                let backend = updated.settings.graphics
                let status = backendStatus(backend, hasDXMT: state.hasDXMT)
                guard status.available else {
                    throw PaddockError.backendUnavailable(backend, reason: status.detail)
                }
            }
            state.bottles[index] = updated
            return updated
        }
    }

    func renameBottle(_ bottle: Bottle, to newName: String) throws -> Bottle {
        try lock.withLock {
            let index = try index(of: bottle)
            try validateName(newName, excluding: bottle.id)
            state.bottles[index].name = newName
            return state.bottles[index]
        }
    }

    func cloneBottle(_ bottle: Bottle, newName: String) async throws -> Bottle {
        try lock.withLock {
            let original = state.bottles[try index(of: bottle)]
            try validateName(newName)
            let copy = Bottle(name: newName, settings: original.settings, programs: original.programs)
            let directory = prefixURL(for: copy).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            do {
                try FileManager.default.copyItem(at: prefixURL(for: original), to: prefixURL(for: copy))
            } catch {
                try? FileManager.default.removeItem(at: directory)
                throw error
            }
            state.bottles.append(copy)
            if state.steamInstalled.contains(original.id) { state.steamInstalled.insert(copy.id) }
            return copy
        }
    }

    func deleteBottle(_ bottle: Bottle) throws {
        try lock.withLock {
            let index = try index(of: bottle)
            state.processes[bottle.id]?.forEach { $0.terminate() }
            try removeBottle(at: index)
        }
    }

    func deleteBottle(id: UUID) async throws {
        let processes = try lock.withLock {
            _ = try index(of: id)
            state.deletingBottles.insert(id)
            let processes = state.processes[id, default: []]
            processes.forEach { $0.terminate() }
            return processes
        }
        for process in processes { _ = await process.waitUntilExit() }
        try lock.withLock {
            state.deletingBottles.remove(id)
            try removeBottle(at: index(of: id))
        }
    }

    // Call with the lock held.
    private func removeBottle(at index: Int) throws {
        let bottle = state.bottles[index]
        try FileManager.default.removeItem(at: prefixURL(for: bottle).deletingLastPathComponent())
        state.bottles.remove(at: index)
        state.steamInstalled.remove(bottle.id)
        state.processes.removeValue(forKey: bottle.id)
    }

    func prefixURL(for bottle: Bottle) -> URL {
        rootDirectory.appendingPathComponent("bottles/\(bottle.id.uuidString)/prefix", isDirectory: true)
    }

    func hostURL(for windowsPath: String, in bottle: Bottle) -> URL {
        let relative = windowsPath.dropFirst(2).replacingOccurrences(of: "\\", with: "/")
        let drive = prefixURL(for: bottle).appendingPathComponent("drive_c", isDirectory: true)
        return relative.split(separator: "/").reduce(drive) { url, component in
            url.appendingPathComponent(String(component))
        }
    }

    func backendStatus(_ backend: GraphicsBackend) -> (available: Bool, detail: String) {
        lock.withLock { backendStatus(backend, hasDXMT: state.hasDXMT) }
    }

    private func backendStatus(_ backend: GraphicsBackend, hasDXMT: Bool) -> (available: Bool, detail: String) {
        switch backend {
        case .wined3d: (true, "Built into Wine")
        case .dxmt: hasDXMT ? (true, "Installed for preview") : (false, "DXMT is not installed.")
        case .d3dmetal: (false, "Requires Apple's Game Porting Toolkit.")
        case .dxvk: (false, "DXVK and MoltenVK are unavailable in preview.")
        }
    }

    func installBackendComponents(
        _ backend: GraphicsBackend, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        guard backend == .dxmt else {
            throw PaddockError.backendUnavailable(backend, reason: backendStatus(backend).detail)
        }
        try await simulate("Installing DXMT", progress: progress)
        lock.withLock { state.hasDXMT = true }
    }

    func applyGraphics(to bottle: Bottle) async throws {
        let backend = bottle.settings.graphics
        let status = backendStatus(backend)
        guard status.available else { throw PaddockError.backendUnavailable(backend, reason: status.detail) }
    }

    func run(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> any RunningProgram {
        try start(executable, arguments: arguments, in: bottle, detached: false)
    }

    func runDetached(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> URL {
        try start(executable, arguments: arguments, in: bottle, detached: true).logFile
    }

    private func start(_ executable: String, arguments: [String], in bottle: Bottle, detached: Bool) throws -> PreviewProgram {
        let id = bottle.id
        let process = try lock.withLock {
            _ = try index(of: bottle)
            let process = try PreviewProgram(
                command: ([executable] + arguments).joined(separator: " "), root: rootDirectory, detached: detached
            )
            state.processes[id, default: []].append(process)
            return process
        }
        Task { [weak self] in
            _ = await process.waitUntilExit()
            guard let self else { return }
            lock.withLock {
                state.processes[id]?.removeAll { $0 === process }
                if state.processes[id]?.isEmpty == true { state.processes.removeValue(forKey: id) }
            }
        }
        return process
    }

    func runWineTool(_ tool: String, arguments: [String], in bottle: Bottle) async throws -> Int32 {
        let process = try await run(tool, arguments: arguments, in: bottle)
        return await process.waitUntilExit()
    }

    func stopAll(in bottle: Bottle) async throws {
        try lock.withLock {
            _ = try index(of: bottle)
            state.processes.removeValue(forKey: bottle.id)?.forEach { $0.terminate() }
        }
    }

    func installSteam(
        in bottle: Bottle, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> Bottle {
        try await simulate("Installing preview Steam", progress: progress)
        return try lock.withLock {
            let index = try index(of: bottle)
            state.steamInstalled.insert(bottle.id)
            if !state.bottles[index].programs.contains(where: { $0.windowsPath == KnownApps.steamWindowsPath }) {
                state.bottles[index].programs.append(Program(
                    name: "Steam", windowsPath: KnownApps.steamWindowsPath, arguments: KnownApps.steamDefaultArguments
                ))
            }
            return state.bottles[index]
        }
    }

    func isSteamInstalled(in bottle: Bottle) -> Bool {
        lock.withLock { state.steamInstalled.contains(bottle.id) }
    }

    func launchSteamGame(appID: Int, in bottle: Bottle) async throws -> any RunningProgram {
        guard isSteamInstalled(in: bottle) else {
            throw AppActionError(message: "Install Steam before launching a Steam game.")
        }
        return try await run(
            KnownApps.steamWindowsPath, arguments: KnownApps.steamDefaultArguments + ["-applaunch", String(appID)], in: bottle
        )
    }

    // Call with the lock held.
    private func index(of bottle: Bottle) throws -> Int {
        try index(of: bottle.id)
    }

    // Call with the lock held.
    private func index(of id: Bottle.ID) throws -> Int {
        guard !state.deletingBottles.contains(id) else {
            throw AppActionError(message: "This bottle is being deleted.")
        }
        guard let index = state.bottles.firstIndex(where: { $0.id == id }) else {
            throw PaddockError.bottleNotFound(id.uuidString)
        }
        return index
    }

    // Call with the lock held.
    private func validateName(_ name: String, excluding id: Bottle.ID? = nil) throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !state.bottles.contains(where: {
                  $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame
              }) else { throw PaddockError.invalidName(name) }
    }

    private func simulate(
        _ phase: String, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        for step in 0...4 {
            progress(InstallProgress(phase: phase, fractionCompleted: Double(step) / 4))
            if step < 4 { try await Task.sleep(for: .milliseconds(160)) }
        }
    }
}

private final class PreviewProgram: RunningProgram {
    let logFile: URL
    let output: AsyncStream<LogLine>
    private let task: Task<Int32, Never>

    init(command: String, root: URL, detached: Bool) throws {
        let directory = root.appendingPathComponent("logs", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("\(UUID().uuidString).log")
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        let (output, continuation) = AsyncStream<LogLine>.makeStream()
        self.logFile = file
        self.output = output
        task = Task.detached {
            defer {
                try? handle.close()
                continuation.finish()
            }
            let lines = [
                LogLine(stream: .paddock, text: "Preview launch: \(command)"),
                LogLine(stream: .stdout, text: "Preparing the preview process."),
                LogLine(stream: .stderr, text: "Preview mode. No Windows process was started."),
                LogLine(stream: .stdout, text: "Preview process finished.")
            ]
            for line in lines {
                if Task.isCancelled { return 143 }
                if !detached { continuation.yield(line) }
                try? handle.write(contentsOf: Data((line.text + "\n").utf8))
                do { try await Task.sleep(for: .seconds(1)) }
                catch { return 143 }
            }
            return 0
        }
    }

    func waitUntilExit() async -> Int32 { await task.value }
    func terminate() { task.cancel() }
}
