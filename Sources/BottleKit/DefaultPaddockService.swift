import Foundation
import os

public final class DefaultPaddockService: PaddockService {
    let paths: PaddockPaths
    let store: BottleStore
    let parentEnvironment: [String: String]
    let runner: any WineProcessRunner
    let prefixActivity: @Sendable (URL) -> Bool
    static let metadataLock = OSAllocatedUnfairLock(initialState: [URL: BottleReservation]())

    public convenience init() {
        self.init(environment: ProcessInfo.processInfo.environment, runner: FoundationWineProcessRunner())
    }

    init(
        environment: [String: String], runner: any WineProcessRunner,
        prefixActivity: @escaping @Sendable (URL) -> Bool = WinePrefixActivity.isActive
    ) {
        paths = PaddockPaths(environment: environment)
        store = BottleStore(paths: paths)
        parentEnvironment = environment
        self.runner = runner
        self.prefixActivity = prefixActivity
    }

    public var rootDirectory: URL { paths.root }

    public func prefixURL(for bottle: Bottle) -> URL { paths.prefix(bottle.id) }

    public func hostURL(for windowsPath: String, in bottle: Bottle) -> URL {
        WindowsPath.hostURL(for: windowsPath, prefix: prefixURL(for: bottle))
    }

    public func listBottles() throws -> [Bottle] { try store.list() }

    public func bottle(named nameOrID: String) throws -> Bottle {
        try store.bottle(named: nameOrID)
    }

    public func run(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> any RunningProgram {
        try await launch(executable, arguments: arguments, in: bottle, start: runner.startTrackingStartup)
    }

    public func runDetached(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> URL {
        try await launch(executable, arguments: arguments, in: bottle, start: runner.startDetachedTrackingStartup)
    }

    private func launch<Result: Sendable>(
        _ executable: String, arguments: [String], in bottle: Bottle, start: (WineInvocation) throws -> WineStartup<Result>
    ) async throws -> Result {
        let isSteam = isSteamExecutable(executable, in: bottle)
        if isSteam { _ = try await updateSteamSettings(in: bottle) }
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let bottle = try store.read(bottle.id)
        let engineLock = try await lockEngine(for: bottle)
        defer { engineLock.release() }
        let arguments = isSteam ? steamLaunchArguments(arguments) : arguments
        let wineRoot = try await launchWineRoot(for: bottle, allowActiveSession: true, cleanSteamAutostart: isSteam)
        if isSteam { try ensureSteamWebHelperShim(in: bottle) }
        try Task.checkCancellation()
        let startup = try start(programInvocation(executable, arguments: arguments, wineRoot: wineRoot, in: bottle))
        return try await startup.wait(forPrefix: prefixURL(for: bottle), activity: prefixActivity)
    }

    private func programInvocation(
        _ executable: String, arguments: [String], wineRoot: URL, in bottle: Bottle
    ) -> WineInvocation {
        let path: String
        let currentDirectory: URL?
        if let hostURL = hostExecutableURL(executable) {
            path = hostURL.path
            currentDirectory = hostURL.deletingLastPathComponent()
        } else {
            path = executable
            // Windows paths (e.g. pinned programs) start in their own folder, like Explorer does,
            // so programs that load files relative to themselves find them.
            if WindowsPath.drive(in: executable) != nil {
                let folder = hostURL(for: executable, in: bottle).deletingLastPathComponent()
                currentDirectory = InstallFiles.isDirectory(folder) ? folder : nil
            } else {
                currentDirectory = nil
            }
        }

        let filename = path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "wine"
        let command: [String]
        switch (filename as NSString).pathExtension.lowercased() {
        case "msi": command = ["msiexec", "/i", path] + arguments
        case "bat", "cmd": command = ["cmd", "/c", path] + arguments
        default: command = [path] + arguments
        }
        return wineInvocation(
            binary: "wine", arguments: command, logName: filename,
            wineRoot: wineRoot, in: bottle, currentDirectory: currentDirectory
        )
    }

    public func runWineTool(_ tool: String, arguments: [String], in bottle: Bottle) async throws -> Int32 {
        let program: any RunningProgram
        do {
            let lock = try await lockBottle(bottle.id)
            defer { lock.release() }
            let bottle = try store.read(bottle.id)
            let engineLock = try await lockEngine(for: bottle)
            defer { engineLock.release() }
            let wineRoot = try await launchWineRoot(for: bottle, allowActiveSession: true)
            try Task.checkCancellation()
            let startup = try runner.startTrackingStartup(wineInvocation(
                binary: "wine", arguments: [tool] + arguments, logName: tool, wineRoot: wineRoot, in: bottle
            ))
            program = try await startup.wait(forPrefix: prefixURL(for: bottle), activity: prefixActivity)
        }
        return await program.waitUntilExit()
    }

    public func shutdownSteam() async {
        await shutdownSteam(gracePeriod: .seconds(15))
    }

    func shutdownSteam(gracePeriod: Duration) async {
        guard let bottles = try? listBottles() else { return }
        await withTaskGroup(of: Void.self) { tasks in
            for bottle in bottles {
                tasks.addTask { try? await self.shutdownSteam(in: bottle, gracePeriod: gracePeriod) }
            }
        }
    }

    private func shutdownSteam(in bottle: Bottle, gracePeriod: Duration) async throws {
        guard isSteamInstalled(in: bottle) else { return }
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let bottle = try store.read(bottle.id)
        guard isSteamInstalled(in: bottle), isPrefixActive(bottle) else { return }
        let stamp = paths.bottle(bottle.id).appendingPathComponent(".engine-stamp")
        let root = try PreparedWineEngine.stampedRoot(at: stamp) ?? wineserverRoot(for: bottle)

        func command(_ arguments: [String], logName: String) throws -> (any RunningProgram)? {
            try Task.checkCancellation()
            let invocation = wineInvocation(binary: "wine", arguments: arguments, logName: logName, wineRoot: root, in: bottle)
            guard isPrefixActive(bottle) else { return nil }
            return try runner.start(invocation)
        }

        func processList() async throws -> WineProcessList? {
            guard let probe = try command(WineProcessList.arguments, logName: "tasklist") else { return nil }
            return try await WineProcessList.read(from: probe)
        }

        guard try await processList()?.steamRunning == true else { return }
        _ = try? command([KnownApps.steamWindowsPath, "-shutdown"], logName: "steam-shutdown")
        let clock = ContinuousClock()
        let deadline = clock.now + gracePeriod
        while true {
            try await clock.sleep(until: min(deadline, clock.now + .milliseconds(500)))
            let graceExpired = clock.now >= deadline
            guard let processes = try await processList(), processes.steamRunning else { return }
            if graceExpired {
                for image in ["steam.exe", KnownApps.steamWebHelperName, KnownApps.steamWebHelperRealName]
                    where processes.images.contains(image) {
                    guard let kill = try command(["taskkill", "/f", "/im", image], logName: "taskkill") else { return }
                    _ = await kill.waitUntilExit()
                }
                return
            }
        }
    }

    public func stopAll(in bottle: Bottle) async throws {
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let bottle = try store.read(bottle.id)
        try await stopAll(in: bottle, wineRoot: wineserverRoot(for: bottle))
    }

    func stopAndWait(in bottle: Bottle) async throws {
        let root = try wineserverRoot(for: bottle)
        try await stopAll(in: bottle, wineRoot: root)
        try await runWineserver("-w", in: bottle, wineRoot: root)
    }

    private func stopAll(in bottle: Bottle, wineRoot: URL) async throws {
        try await runWineserver("-k", in: bottle, wineRoot: wineRoot)
    }

    private func wineserverRoot(for bottle: Bottle) throws -> URL {
        let base = try baseWineRoot(for: bottle.settings.engineID)
        return installedDerivedRoot(for: bottle) ?? base
    }

    func runWineserver(_ argument: String, in bottle: Bottle, wineRoot: URL, prefix: URL? = nil) async throws {
        let program = try startWine(
            binary: "wineserver", arguments: [argument], logName: "wineserver",
            wineRoot: wineRoot, in: bottle, prefix: prefix
        )
        let code = await program.waitUntilExit()
        guard code == 0 || (argument == "-k" && code == 1) else {
            throw PaddockError.processFailed(command: "wineserver \(argument)", exitCode: code, logFile: program.logFile)
        }
    }

    func startWine(
        binary: String, arguments: [String], logName: String,
        wineRoot: URL, in bottle: Bottle, prefix: URL? = nil
    ) throws -> any RunningProgram {
        try runner.start(wineInvocation(
            binary: binary, arguments: arguments, logName: logName, wineRoot: wineRoot,
            in: bottle, prefix: prefix
        ))
    }

    private func wineInvocation(
        binary: String, arguments: [String], logName: String, wineRoot: URL,
        in bottle: Bottle, prefix: URL? = nil, currentDirectory: URL? = nil
    ) -> WineInvocation {
        let environment = WineEnvironment.build(
            prefix: prefix ?? prefixURL(for: bottle), wineRoot: wineRoot,
            settings: bottle.settings, parent: parentEnvironment
        )
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.dateFormat = "yyyyMMdd-HHmmss"
        let name = logName.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? binary
        let logFile = paths.logs.appendingPathComponent(bottle.id.uuidString, isDirectory: true)
            .appendingPathComponent("\(format.string(from: Date()))-\(name).log")
        return WineInvocation(
            executable: wineRoot.appendingPathComponent("bin/\(binary)"), arguments: arguments,
            environment: environment, currentDirectory: currentDirectory, logFile: logFile
        )
    }

    func checkExit(of program: any RunningProgram, command: String) async throws {
        let code = await program.waitUntilExit()
        guard code == 0 else {
            throw PaddockError.processFailed(command: command, exitCode: code, logFile: program.logFile)
        }
    }

    func hostExecutableURL(_ path: String) -> URL? {
        guard WindowsPath.drive(in: path) == nil, !path.hasPrefix("\\\\") else { return nil }
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") || path.hasPrefix("./") || path.hasPrefix("../")
            || FileManager.default.fileExists(atPath: expanded) else { return nil }
        return URL(fileURLWithPath: expanded).standardizedFileURL
    }
}
