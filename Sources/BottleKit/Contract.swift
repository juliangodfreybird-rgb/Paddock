// Contract.swift — the shared blueprint every Paddock component builds against.
// Owned by the architect. Do NOT change existing signatures without coordination;
// additive changes (new optional fields with defaults, new methods with default
// implementations) are fine.

import Foundation

// MARK: - Graphics

/// How Direct3D calls are translated to Metal for a bottle.
public enum GraphicsBackend: String, Codable, CaseIterable, Sendable, Identifiable {
    /// Wine's built-in OpenGL-based translator. Always available, slowest.
    case wined3d
    /// DXMT: D3D10/11 -> Metal directly. The default for DirectX 10/11 games.
    case dxmt
    /// Apple Game Porting Toolkit's D3DMetal. User must supply it (licensing).
    case d3dmetal
    /// DXVK -> Vulkan -> MoltenVK -> Metal.
    case dxvk

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .wined3d: "WineD3D (compatibility)"
        case .dxmt: "DXMT (DirectX 11 → Metal)"
        case .d3dmetal: "D3DMetal (Game Porting Toolkit)"
        case .dxvk: "DXVK + MoltenVK"
        }
    }
}

// MARK: - Settings & models

public enum WindowsVersion: String, Codable, CaseIterable, Sendable {
    case win7, win8, win81, win10, win11
}

public struct BottleSettings: Codable, Hashable, Sendable {
    public var engineID: String
    public var windowsVersion: WindowsVersion = .win10
    public var graphics: GraphicsBackend = .dxmt
    public var msync: Bool = true
    public var esync: Bool = false
    public var retinaMode: Bool = false
    public var metalHUD: Bool = false
    /// Extra environment variables applied at launch (win over defaults).
    public var environment: [String: String] = [:]
    /// DLL overrides, e.g. ["d3d11": "n,b"]. Merged after the backend's own overrides.
    public var dllOverrides: [String: String] = [:]

    public init(engineID: String) { self.engineID = engineID }
}

/// A launchable Windows program the user has pinned in a bottle.
public struct Program: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID = UUID()
    public var name: String
    /// Windows-style path inside the bottle, e.g. `C:\Program Files (x86)\Steam\steam.exe`.
    public var windowsPath: String
    public var arguments: [String] = []

    public init(name: String, windowsPath: String, arguments: [String] = []) {
        self.name = name; self.windowsPath = windowsPath; self.arguments = arguments
    }
}

/// A self-contained Windows environment (a Wine prefix plus Paddock metadata).
/// On disk: `<bottlesDir>/<id>/bottle.json` and `<bottlesDir>/<id>/prefix/` (WINEPREFIX).
public struct Bottle: Codable, Hashable, Sendable, Identifiable {
    public var id: UUID
    public var name: String
    public var createdAt: Date
    public var settings: BottleSettings
    public var programs: [Program]

    public init(id: UUID = UUID(), name: String, createdAt: Date = Date(),
                settings: BottleSettings, programs: [Program] = []) {
        self.id = id; self.name = name; self.createdAt = createdAt
        self.settings = settings; self.programs = programs
    }
}

/// A Wine build Paddock can use.
public struct EngineDescriptor: Codable, Hashable, Sendable, Identifiable {
    /// Stable id, e.g. "wine-staging-11.21".
    public var id: String
    public var displayName: String
    public var version: String
    public var downloadURL: URL
    /// Path to the extracted Wine root (folder containing bin/wine), when installed.
    public var installedRoot: URL?

    public init(id: String, displayName: String, version: String, downloadURL: URL, installedRoot: URL? = nil) {
        self.id = id; self.displayName = displayName; self.version = version
        self.downloadURL = downloadURL; self.installedRoot = installedRoot
    }
}

public struct InstallProgress: Sendable {
    public var phase: String          // "Downloading", "Extracting", ...
    public var fractionCompleted: Double? // 0...1, nil when indeterminate
    public init(phase: String, fractionCompleted: Double? = nil) {
        self.phase = phase; self.fractionCompleted = fractionCompleted
    }
}

public struct LogLine: Sendable {
    public enum Stream: Sendable { case stdout, stderr, paddock }
    public var stream: Stream
    public var text: String
    public init(stream: Stream, text: String) { self.stream = stream; self.text = text }
}

/// A running Windows process.
public protocol RunningProgram: AnyObject, Sendable {
    var logFile: URL { get }
    /// Live output; finishes when the process exits.
    var output: AsyncStream<LogLine> { get }
    /// Waits for exit and returns the exit code.
    func waitUntilExit() async -> Int32
    func terminate()
}

public enum PaddockError: Error, LocalizedError, Sendable {
    case bottleNotFound(String)
    case engineNotInstalled(String)
    case backendUnavailable(GraphicsBackend, reason: String)
    case downloadFailed(String)
    case processFailed(command: String, exitCode: Int32, logFile: URL?)
    case invalidName(String)
    case prefixBusy(String)

    public var errorDescription: String? {
        switch self {
        case .bottleNotFound(let s): "No bottle named or with id “\(s)”."
        case .engineNotInstalled(let s): "Wine engine “\(s)” is not installed. Run `paddock engine install`."
        case .backendUnavailable(let b, let r): "\(b.displayName) is unavailable: \(r)"
        case .downloadFailed(let s): "Download failed: \(s)"
        case .processFailed(let c, let code, let log): "“\(c)” exited with code \(code).\(log.map { " Log: \($0.path)" } ?? "")"
        case .invalidName(let s): "Invalid name: \(s)"
        case .prefixBusy(let name): "Quit the programs running in bottle \(name) (e.g. Steam) first, or run `paddock stop \(name)`."
        }
    }
}

// MARK: - Well-known constants

public enum KnownApps {
    public static let steamInstallerURL = URL(string: "https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe")!
    public static let steamWindowsPath = #"C:\Program Files (x86)\Steam\steam.exe"#
    /// Launch flags that work around Steam's embedded browser (CEF) problems under Wine on macOS.
    /// Verified on M5 / macOS 26 / wine-staging 11.21 / DXMT v0.80 together with the steamwebhelper shim.
    /// `-noverifyfiles` stops Steam restoring Valve's steamwebhelper.exe over the shim on every start.
    public static let steamDefaultArguments = ["-no-cef-sandbox", "-cef-single-process", "-noverifyfiles", "-cef-disable-gpu-compositing"]
    /// DLL overrides every Steam bottle needs: Wine's own BCrypt/NCrypt (Chromium TLS) and a disabled
    /// Steam overlay (its D3D11 hook deadlocks games on DXMT).
    public static let steamDllOverrides = ["bcrypt": "b", "ncrypt": "b", "gameoverlayrenderer": "d", "gameoverlayrenderer64": "d"]
    /// Steam's Chromium helper; replaced in every `bin/cef/cef.win*` folder by Paddock's shim, with
    /// Valve's original kept alongside as `steamwebhelper_real.exe`.
    public static let steamWebHelperName = "steamwebhelper.exe"
    public static let steamWebHelperRealName = "steamwebhelper_real.exe"
}

// MARK: - The service facade (CLI and app talk ONLY to this)

public protocol PaddockService: Sendable {
    // Locations
    var rootDirectory: URL { get }   // ~/Library/Application Support/Paddock

    // Engines
    func availableEngines() async throws -> [EngineDescriptor]   // catalog incl. installed state
    func installedEngines() throws -> [EngineDescriptor]
    func installEngine(id: String, progress: @escaping @Sendable (InstallProgress) -> Void) async throws -> EngineDescriptor
    func removeEngine(id: String) throws

    // Bottles
    func listBottles() throws -> [Bottle]
    /// Looks up by exact id string or case-insensitive name.
    func bottle(named nameOrID: String) throws -> Bottle
    /// Creates metadata + runs `wineboot --init`, sets Windows version, installs graphics backend.
    func createBottle(name: String, engineID: String?, progress: @escaping @Sendable (InstallProgress) -> Void) async throws -> Bottle
    func saveBottle(_ bottle: Bottle) throws
    func renameBottle(_ bottle: Bottle, to newName: String) throws -> Bottle
    func cloneBottle(_ bottle: Bottle, newName: String) async throws -> Bottle
    func deleteBottle(_ bottle: Bottle) throws
    func prefixURL(for bottle: Bottle) -> URL          // the WINEPREFIX
    /// Converts `C:\...` to a macOS URL inside the prefix.
    func hostURL(for windowsPath: String, in bottle: Bottle) -> URL

    // Graphics
    func backendStatus(_ backend: GraphicsBackend) -> (available: Bool, detail: String)
    func installBackendComponents(_ backend: GraphicsBackend, progress: @escaping @Sendable (InstallProgress) -> Void) async throws
    /// Applies the bottle's chosen backend (overrides/registry). Safe to call repeatedly.
    func applyGraphics(to bottle: Bottle) async throws

    // Running things
    /// Runs a macOS path to a .exe/.msi/.bat, or a Windows path, inside the bottle.
    func run(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> any RunningProgram
    /// Runs a Wine tool (winecfg, regedit, wineboot, reg, taskmgr...) and waits for it.
    func runWineTool(_ tool: String, arguments: [String], in bottle: Bottle) async throws -> Int32
    /// Kills every process in the bottle (wineserver -k).
    func stopAll(in bottle: Bottle) async throws
    /// Shuts down running Steam instances during app termination.
    func shutdownSteam() async

    // Convenience flows
    func installSteam(in bottle: Bottle, progress: @escaping @Sendable (InstallProgress) -> Void) async throws -> Bottle
    func launchSteamGame(appID: Int, in bottle: Bottle) async throws -> any RunningProgram

    // MARK: Phase 1.1 additions (review fixes)

    /// The engine id used when none is specified (first catalog entry that is installed, else catalog default).
    var defaultEngineID: String { get }
    /// THE way to change a bottle. Re-reads the latest saved bottle by id, applies `change`,
    /// validates it (e.g. graphics backend available), applies side effects to the prefix
    /// (Windows version via winecfg, Retina registry, graphics), and persists ONLY if all succeed.
    /// Returns the saved bottle. Prefer this over `saveBottle` everywhere.
    func updateBottle(id: UUID, _ change: @escaping @Sendable (inout Bottle) -> Void) async throws -> Bottle
    /// Async, non-blocking delete. Stops the bottle's processes and waits for them to exit;
    /// throws instead of deleting if they cannot be stopped.
    func deleteBottle(id: UUID) async throws
    /// Launches without holding pipes in this process: output goes straight to the returned log file,
    /// so the caller may exit immediately (used by `paddock run --detach`).
    func runDetached(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> URL
    /// True if Steam's executable actually exists in the bottle's C: drive.
    func isSteamInstalled(in bottle: Bottle) -> Bool
}

// Defaults so older conformers (e.g. the app's fake service) keep compiling.
public extension PaddockService {
    func shutdownSteam() async {}
    var defaultEngineID: String { "wine-staging-11.21" }
    func updateBottle(id: UUID, _ change: @escaping @Sendable (inout Bottle) -> Void) async throws -> Bottle {
        var b = try bottle(named: id.uuidString)
        change(&b)
        try saveBottle(b)
        return b
    }
    func deleteBottle(id: UUID) async throws { try deleteBottle(bottle(named: id.uuidString)) }
    func runDetached(_ executable: String, arguments: [String], in bottle: Bottle) async throws -> URL {
        try await run(executable, arguments: arguments, in: bottle).logFile
    }
    func isSteamInstalled(in bottle: Bottle) -> Bool {
        FileManager.default.fileExists(atPath: hostURL(for: KnownApps.steamWindowsPath, in: bottle).path)
    }
}
