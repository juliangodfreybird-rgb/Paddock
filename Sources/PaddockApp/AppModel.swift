import AppKit
import BottleKit
import Observation

struct BackendStatus {
    let available: Bool
    let detail: String
}

@MainActor @Observable
final class LogSession: Identifiable {
    let id = UUID()
    let title: String
    let process: any RunningProgram
    private static let lineLimit = 5_000
    private var lines: [LogLine] = []
    private(set) var lineCount = 0
    private(set) var exitCode: Int32?
    private(set) var windowClosed = false
    @ObservationIgnored private var reader: Task<Void, Never>?

    init(title: String, process: any RunningProgram, onExit: @escaping @MainActor () -> Void) {
        self.title = title
        self.process = process
        reader = Task { [weak self] in
            defer { self?.reader = nil }
            for await line in process.output {
                guard !Task.isCancelled else { break }
                self?.append(line)
            }
        }
        Task { [weak self] in
            let exitCode = await process.waitUntilExit()
            self?.exitCode = exitCode
            onExit()
            if self?.reader != nil {
                try? await Task.sleep(for: .seconds(1))
                self?.reader?.cancel()
            }
        }
    }

    var lineIDs: Range<Int> { (lineCount - lines.count)..<lineCount }

    func line(at id: Int) -> LogLine? {
        guard lineIDs.contains(id) else { return nil }
        return lines[id % Self.lineLimit]
    }

    func closeWindow() {
        windowClosed = true
        reader?.cancel()
        lines.removeAll()
    }

    private func append(_ line: LogLine) {
        if lines.count == Self.lineLimit {
            lines[lineCount % Self.lineLimit] = line
        } else {
            lines.append(line)
        }
        lineCount += 1
    }
}

@MainActor @Observable
final class AppModel {
    typealias ProgressHandler = @Sendable (InstallProgress) -> Void
    private typealias SettingsEdit = (id: Bottle.ID, change: @Sendable (inout BottleSettings) -> Void)

    private let service: any PaddockService
    private var didLoad = false
    @ObservationIgnored private var settingsEdits: [SettingsEdit] = []
    @ObservationIgnored private var pendingTextEdits: [SettingsEdit] = []
    @ObservationIgnored private var textEditTimer: Task<Void, Never>?
    @ObservationIgnored private var gamesGeneration: [UUID: Int] = [:]
    private var steamInstalled: Set<Bottle.ID> = []
    private(set) var bottles: [Bottle] = []
    private(set) var steamGames: [UUID: [SteamGame]] = [:]
    var selection: Bottle.ID?
    private(set) var engines: [EngineDescriptor] = []
    private(set) var rootDirectory: URL?
    private(set) var backendStatus: [GraphicsBackend: BackendStatus] = [:]
    private(set) var progress: InstallProgress?
    var errorMessage: String?
    private(set) var logSessions: [UUID: LogSession] = [:]
    private(set) var pendingLogWindows: [UUID] = []
    var settingsErrorMessage: String?

    init(service: any PaddockService) {
        self.service = service
    }

    var selectedBottle: Bottle? { bottles.first { $0.id == selection } }
    var isBusy: Bool { progress != nil }
    var defaultEngineID: String { service.defaultEngineID }

    func loadIfNeeded() {
        guard !didLoad else { return }
        didLoad = true
        refresh()
    }

    func refresh() {
        perform("Loading Paddock") { _ in
            self.rootDirectory = self.service.rootDirectory
            self.refreshBackends()
            try self.refreshBottles()
            self.engines = try self.service.installedEngines()
            try await self.refreshEngines()
        }
    }

    func createBottle(name: String, engineID: String, graphics: GraphicsBackend) {
        perform("Creating bottle") { report in
            try await self.ensureEngine(id: engineID, report: report)
            try await self.ensureDXMT(report: report)
            let bottle = try await self.service.createBottle(name: name, engineID: engineID, progress: report)
            self.upsert(bottle)
            self.selection = bottle.id
            if bottle.settings.graphics != graphics {
                try await self.saveSettings(id: bottle.id) { $0.graphics = graphics }
            }
        }
    }

    func rename(_ bottle: Bottle, to name: String) {
        perform("Renaming bottle") { _ in
            self.upsert(try self.service.renameBottle(bottle, to: name))
        }
    }

    func clone(_ bottle: Bottle, as name: String) {
        perform("Cloning bottle") { _ in
            let clone = try await self.service.cloneBottle(bottle, newName: name)
            self.upsert(clone)
            self.selection = clone.id
        }
    }

    func delete(_ bottle: Bottle) {
        perform("Deleting bottle") { _ in
            try await self.service.deleteBottle(id: bottle.id)
            self.removeBottle(id: bottle.id)
        }
    }

    func updateSettings(
        in bottle: Bottle, debounce: Bool = false, _ change: @escaping @Sendable (inout BottleSettings) -> Void
    ) {
        let edit = (bottle.id, change)
        guard debounce else {
            settingsEdits.append(edit)
            saveNextSettingsEdit()
            return
        }
        pendingTextEdits.append(edit)
        textEditTimer?.cancel()
        textEditTimer = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self else { return }
            settingsEdits.append(contentsOf: pendingTextEdits)
            pendingTextEdits.removeAll()
            textEditTimer = nil
            saveNextSettingsEdit()
        }
    }

    private func saveNextSettingsEdit() {
        guard !isBusy, !settingsEdits.isEmpty else { return }
        let edit = settingsEdits.removeFirst()
        perform("Saving bottle settings") { _ in
            try await self.saveSettings(id: edit.id, edit.change)
        }
    }

    private func saveSettings(
        id: Bottle.ID, _ change: @escaping @Sendable (inout BottleSettings) -> Void
    ) async throws {
        do {
            upsert(try await service.updateBottle(id: id) { change(&$0.settings) })
        } catch {
            let updateError = error
            do {
                upsert(try service.bottle(named: id.uuidString))
            } catch PaddockError.bottleNotFound {
                removeBottle(id: id)
            } catch {
                throw AppActionError(message: "\(updateError.localizedDescription) Reloading the saved bottle also failed: \(error.localizedDescription)")
            }
            throw updateError
        }
    }

    func launch(_ program: Program, in bottle: Bottle) {
        runAction {
            let process = try await self.service.run(program.windowsPath, arguments: program.arguments, in: bottle)
            self.addLog(title: program.name, process: process)
        }
    }

    func refreshGames(in bottle: Bottle) {
        Task { await loadGames(in: bottle) }
    }

    private func loadGames(in bottle: Bottle) async {
        let generation = gamesGeneration[bottle.id, default: 0] + 1
        gamesGeneration[bottle.id] = generation
        let service = self.service
        let games = await Task.detached { service.installedSteamGames(in: bottle) }.value
        guard gamesGeneration[bottle.id] == generation,
              bottles.contains(where: { $0.id == bottle.id }) else { return }
        steamGames[bottle.id] = games
    }

    func play(_ game: SteamGame, in bottle: Bottle) {
        playSteamGame(appID: game.appID, title: game.name, in: bottle)
    }

    private func playSteamGame(appID: Int, title: String, in bottle: Bottle) {
        runAction {
            let process = try await self.service.launchSteamGame(appID: appID, in: bottle)
            self.addLog(title: title, process: process)
        }
    }

    func addToDock(_ game: SteamGame, in bottle: Bottle) {
        runAction {
            let url = try await Task.detached {
                try GameLauncher.createLauncherApp(for: game, bottle: bottle)
            }.value
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func handleOpenURL(_ url: URL) {
        guard let link = GameLauncher.parsePlayURL(url) else { return }
        loadIfNeeded()
        runAction {
            if !self.bottles.contains(where: { $0.id == link.bottleID }) {
                try self.refreshBottles()
            }
            guard let bottle = self.bottles.first(where: { $0.id == link.bottleID }) else {
                throw PaddockError.bottleNotFound(link.bottleID.uuidString)
            }
            let cachedGames = self.steamGames[bottle.id]
            let title = cachedGames?.first(where: { $0.appID == link.appID })?.name ?? "Steam game \(link.appID)"
            self.playSteamGame(appID: link.appID, title: title, in: bottle)
            if cachedGames == nil { self.refreshGames(in: bottle) }
        }
    }

    func launchFile(_ url: URL, pin: Bool, in bottle: Bottle) {
        let name = url.deletingPathExtension().lastPathComponent
        guard pin else {
            launch(Program(name: name, windowsPath: url.path), in: bottle)
            return
        }
        perform("Launching \(name)") { _ in
            let current = try self.service.bottle(named: bottle.id.uuidString)
            let path = self.pinnedPath(for: url, in: current)
            let process = try await self.service.run(url.path, arguments: [], in: current)
            self.addLog(title: name, process: process)
            let saved = try await self.service.updateBottle(id: current.id) { bottle in
                if !bottle.programs.contains(where: { $0.windowsPath == path && $0.arguments.isEmpty }) {
                    bottle.programs.append(Program(name: name, windowsPath: path))
                }
            }
            self.upsert(saved)
        }
    }

    func runWineTool(_ tool: String, in bottle: Bottle) {
        runAction {
            let exitCode = try await self.service.runWineTool(tool, arguments: [], in: bottle)
            guard exitCode == 0 else {
                throw PaddockError.processFailed(command: tool, exitCode: exitCode, logFile: nil)
            }
        }
    }

    func stopAll(in bottle: Bottle) {
        runAction { try await self.service.stopAll(in: bottle) }
    }

    func revealBottle(_ bottle: Bottle) {
        runAction {
            NSWorkspace.shared.activateFileViewerSelecting([self.service.prefixURL(for: bottle)])
        }
    }

    func openDrive(in bottle: Bottle) {
        runAction {
            let url = self.service.hostURL(for: "C:\\", in: bottle)
            guard NSWorkspace.shared.open(url) else {
                throw AppActionError(message: "Finder could not open \(url.path).")
            }
        }
    }

    func installEngine(_ id: String) {
        perform("Installing Wine engine", reportsInSettings: true) { report in
            self.upsertEngine(try await self.service.installEngine(id: id, progress: report))
        }
    }

    func removeEngine(_ id: String) {
        perform("Removing Wine engine", reportsInSettings: true) { _ in
            let service = self.service
            try await Task.detached { try service.removeEngine(id: id) }.value
            if let index = self.engines.firstIndex(where: { $0.id == id }) {
                self.engines[index].installedRoot = nil
            }
        }
    }

    func checkGraphicsAvailability() {
        perform("Checking graphics availability") { _ in self.refreshBackends() }
    }

    func installDXMT(reportsInSettings: Bool = false) {
        perform("Installing DXMT", reportsInSettings: reportsInSettings) { report in
            try await self.ensureDXMT(report: report)
        }
    }

    /// One-click setup: a bottle named "Steam" with the engine, DXMT and Steam installed.
    func setupSteam(in selectedBottle: Bottle? = nil) {
        perform("Setting up Steam") { report in
            let existing: Bottle?
            if let selectedBottle {
                existing = try self.service.bottle(named: selectedBottle.id.uuidString)
            } else {
                do { existing = try self.service.bottle(named: "Steam") }
                catch PaddockError.bottleNotFound { existing = nil }
            }
            if let existing { self.upsert(existing) }
            let engineID = existing?.settings.engineID ?? self.service.defaultEngineID
            try await self.ensureEngine(id: engineID, report: report)
            try await self.ensureDXMT(report: report)
            let bottle: Bottle
            if let existing {
                bottle = existing
            } else {
                report(InstallProgress(phase: "Creating the Steam bottle"))
                bottle = try await self.service.createBottle(name: "Steam", engineID: engineID, progress: report)
                self.upsert(bottle)
            }
            self.selection = bottle.id
            try await self.ensureSteam(in: bottle, report: report)
        }
    }

    func isSteamInstalled(in bottle: Bottle) -> Bool { steamInstalled.contains(bottle.id) }

    func refreshSteamStatus() {
        steamInstalled = Set(bottles.filter { service.isSteamInstalled(in: $0) }.map(\.id))
    }

    private func ensureSteam(in bottle: Bottle, report: @escaping ProgressHandler) async throws {
        defer { refreshSteamStatus() }
        guard !service.isSteamInstalled(in: bottle) else { return }
        report(InstallProgress(phase: "Installing Steam"))
        upsert(try await service.installSteam(in: bottle, progress: report))
    }

    private func ensureEngine(id: String, report: @escaping ProgressHandler) async throws {
        if try service.installedEngines().contains(where: { $0.id == id }) { return }
        report(InstallProgress(phase: "Installing Wine engine"))
        let installed = try await service.installEngine(id: id, progress: report)
        upsertEngine(installed)
    }

    private func ensureDXMT(report: @escaping ProgressHandler) async throws {
        if service.backendStatus(.dxmt).available { return }
        report(InstallProgress(phase: "Installing DXMT"))
        defer { refreshBackends() }
        try await service.installBackendComponents(.dxmt, progress: report)
    }

    private func refreshBottles() throws {
        bottles = try service.listBottles()
        if !bottles.contains(where: { $0.id == selection }) { selection = bottles.first?.id }
        refreshSteamStatus()
    }

    private func refreshEngines() async throws {
        engines = try await service.availableEngines()
    }

    private func refreshBackends() {
        backendStatus = Dictionary(uniqueKeysWithValues: GraphicsBackend.allCases.map { backend in
            let status = service.backendStatus(backend)
            return (backend, BackendStatus(available: status.available, detail: status.detail))
        })
    }

    private func upsert(_ bottle: Bottle) {
        if let index = bottles.firstIndex(where: { $0.id == bottle.id }) {
            bottles[index] = bottle
        } else {
            bottles.append(bottle)
        }
        if service.isSteamInstalled(in: bottle) {
            steamInstalled.insert(bottle.id)
        } else {
            steamInstalled.remove(bottle.id)
        }
    }

    private func removeBottle(id: Bottle.ID) {
        bottles.removeAll { $0.id == id }
        steamInstalled.remove(id)
        steamGames.removeValue(forKey: id)
        gamesGeneration[id]? += 1
        settingsEdits.removeAll { $0.id == id }
        pendingTextEdits.removeAll { $0.id == id }
        if selection == id { selection = bottles.first?.id }
    }

    private func upsertEngine(_ engine: EngineDescriptor) {
        if let index = engines.firstIndex(where: { $0.id == engine.id }) {
            engines[index] = engine
        } else {
            engines.append(engine)
        }
    }

    private func pinnedPath(for url: URL, in bottle: Bottle) -> String {
        let drive = service.hostURL(for: "C:\\", in: bottle).standardizedFileURL.pathComponents
        let file = url.standardizedFileURL.pathComponents
        guard file.starts(with: drive) else { return url.path }
        return "C:\\" + file.dropFirst(drive.count).joined(separator: "\\")
    }

    private func addLog(title: String, process: any RunningProgram) {
        let session = LogSession(title: title, process: process) { [weak self] in
            self?.pruneLogSessions()
        }
        logSessions[session.id] = session
        pendingLogWindows.append(session.id)
    }

    func closeLogWindow(_ id: UUID) {
        logSessions[id]?.closeWindow()
        pruneLogSessions()
    }

    private func pruneLogSessions() {
        logSessions = logSessions.filter { !$0.value.windowClosed || $0.value.exitCode == nil }
    }

    func takePendingLogWindows() -> [UUID] {
        defer { pendingLogWindows.removeAll() }
        return pendingLogWindows
    }

    private func runAction(_ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do { try await action() }
            catch { errorMessage = error.localizedDescription }
        }
    }

    private func perform(
        _ phase: String,
        reportsInSettings: Bool = false,
        _ action: @escaping @MainActor (@escaping ProgressHandler) async throws -> Void
    ) {
        guard !isBusy else { return }
        progress = InstallProgress(phase: phase)
        let (updates, continuation) = AsyncStream<InstallProgress>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let observer = Task {
            for await update in updates { progress = update }
        }
        Task {
            do { try await action { continuation.yield($0) } }
            catch {
                if reportsInSettings {
                    settingsErrorMessage = error.localizedDescription
                } else {
                    errorMessage = error.localizedDescription
                }
            }
            continuation.finish()
            await observer.value
            progress = nil
            saveNextSettingsEdit()
        }
    }
}

struct AppActionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
