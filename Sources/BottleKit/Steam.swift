import Foundation

extension DefaultPaddockService {
    public func isSteamInstalled(in bottle: Bottle) -> Bool {
        InstallFiles.isFile(hostURL(for: KnownApps.steamWindowsPath, in: bottle))
    }

    public func installSteam(
        in bottle: Bottle, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws -> Bottle {
        let installer = paths.downloads.appendingPathComponent("SteamSetup.exe")
        try await ensureSteamInstaller(at: installer, progress: progress)
        progress(InstallProgress(phase: "Installing Steam"))
        let program = try await run(installer.path, arguments: ["/S"], in: bottle)
        try await checkExit(of: program, command: "SteamSetup.exe /S")
        progress(InstallProgress(phase: "Verifying Steam installation"))
        guard isSteamInstalled(in: bottle) else {
            throw PaddockError.downloadFailed("The installer finished, but Steam was not found in the bottle. See \(program.logFile.path).")
        }

        _ = try await updateSteamSettings(in: bottle, pinSteam: true)
        let lock = try await lockBottle(bottle.id)
        defer { lock.release() }
        let updated = try store.read(bottle.id)
        let engineLock = try await lockEngine(for: updated)
        defer { engineLock.release() }
        _ = try await launchWineRoot(for: updated, cleanSteamAutostart: true)
        try ensureSteamWebHelperShim(in: updated)
        progress(InstallProgress(phase: "Installed", fractionCompleted: 1))
        return updated
    }

    public func launchSteamGame(appID: Int, in bottle: Bottle) async throws -> any RunningProgram {
        try await run(
            KnownApps.steamWindowsPath,
            arguments: KnownApps.steamDefaultArguments + ["-applaunch", String(appID)],
            in: bottle
        )
    }

    func disableSteamAutostart(in bottle: Bottle, wineRoot: URL) async throws {
        guard !isPrefixActive(bottle) else { throw PaddockError.prefixBusy(bottle.name) }
        let key = #"HKCU\Software\Microsoft\Windows\CurrentVersion\Run"#
        guard try await steamRunKeyCommand(["query", key, "/v", "Steam"], in: bottle, wineRoot: wineRoot) else { return }
        try await waitForPrefixToIdle(bottle)
        guard !isPrefixActive(bottle) else { throw PaddockError.prefixBusy(bottle.name) }
        _ = try await steamRunKeyCommand(["delete", key, "/v", "Steam", "/f"], in: bottle, wineRoot: wineRoot)
    }

    private func steamRunKeyCommand(_ arguments: [String], in bottle: Bottle, wineRoot: URL) async throws -> Bool {
        let program = try startWine(
            binary: "wine", arguments: ["reg"] + arguments,
            logName: "reg", wineRoot: wineRoot, in: bottle
        )
        let result = try await program.collectCommandOutput()
        if result.code == 0 { return true }
        if result.code == 1, result.lines.contains(where: { registryEntryMissing($0.text) }) { return false }
        throw PaddockError.processFailed(
            command: "reg \(arguments[0]) Steam", exitCode: result.code, logFile: program.logFile
        )
    }

    private func registryEntryMissing(_ line: String) -> Bool {
        let message = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return [
            "unable to find the specified registry value",
            "unable to find the specified registry key",
            "the system was unable to find the specified registry key or value",
            "the system cannot find the file specified",
        ].contains { message == $0 || message == "reg: " + $0 || message == "error: " + $0 }
    }

    private func ensureSteamInstaller(
        at installer: URL, progress: @escaping @Sendable (InstallProgress) -> Void
    ) async throws {
        if InstallFiles.isFile(installer) { return }
        let lock = try InstallationLock(for: installer)
        try await lock.acquire()
        defer { lock.release() }
        if !InstallFiles.isFile(installer) {
            try await InstallerDownload.download(KnownApps.steamInstallerURL, to: installer, progress: progress)
        }
    }
}
