import Testing
import Darwin
import Foundation
import os
@testable import BottleKit

@Test func environmentSetsWineDefaultsAndInheritsParent() {
    let prefix = URL(fileURLWithPath: "/tmp/Test Bottle/prefix")
    let wineRoot = URL(fileURLWithPath: "/opt/Paddock Wine")
    var settings = BottleSettings(engineID: EngineCatalog.defaultID)
    settings.esync = true
    settings.metalHUD = true

    let environment = WineEnvironment.build(
        prefix: prefix, wineRoot: wineRoot, settings: settings,
        parent: ["PATH": "/usr/bin:/bin", "HOME": "/tmp", "WINEPREFIX": "/ignored"]
    )

    #expect(environment["HOME"] == "/tmp")
    #expect(environment["WINEPREFIX"] == prefix.path)
    #expect(environment["WINEDEBUG"] == "-all")
    #expect(environment["WINEMSYNC"] == "1")
    #expect(environment["WINEESYNC"] == "1")
    #expect(environment["MTL_HUD_ENABLED"] == "1")
    #expect(environment["WINEDLLOVERRIDES"] == "dxgi,d3d11,d3d10core=b")
    #expect(environment["PATH"] == "/opt/Paddock Wine/bin:/usr/bin:/bin")
}

@Test func environmentAppliesUserSettingsLast() {
    let path = URL(fileURLWithPath: "/tmp/prefix")
    var settings = BottleSettings(engineID: EngineCatalog.defaultID)
    settings.graphics = .wined3d
    settings.msync = false
    let parent = ["WINEDEBUG": "+warn", "WINEDLLOVERRIDES": "d3d11=n"]
    let defaults = WineEnvironment.build(prefix: path, wineRoot: path, settings: settings, parent: parent)
    #expect(defaults["WINEDEBUG"] == "+warn")
    #expect(defaults["WINEDLLOVERRIDES"] == "")
    #expect(defaults["WINEMSYNC"] == nil)
    #expect(defaults["WINEESYNC"] == nil)
    #expect(defaults["MTL_HUD_ENABLED"] == nil)

    settings.environment = ["PATH": "/custom", "WINEDEBUG": "+loaddll", "WINEDLLOVERRIDES": "test=n"]
    let custom = WineEnvironment.build(prefix: path, wineRoot: path, settings: settings, parent: parent)
    #expect(custom["PATH"] == "/custom")
    #expect(custom["WINEDEBUG"] == "+loaddll")
    #expect(custom["WINEDLLOVERRIDES"] == "test=n")
}

@Test func environmentKeepsTheCanonicalPrefixAndEngineBinaries() {
    let prefix = URL(fileURLWithPath: "/tmp/bottle/staging/../prefix")
    let root = URL(fileURLWithPath: "/opt/Wine")
    var settings = BottleSettings(engineID: EngineCatalog.defaultID)
    settings.environment = ["WINEPREFIX": "/other/prefix", "WINESERVER": "/other/server", "WINELOADER": "/other/loader"]
    let environment = WineEnvironment.build(prefix: prefix, wineRoot: root, settings: settings, parent: [:])

    #expect(environment["WINEPREFIX"] == "/tmp/bottle/prefix")
    #expect(environment["WINESERVER"] == "/opt/Wine/bin/wineserver")
    #expect(environment["WINELOADER"] == "/opt/Wine/bin/wine")
}

@Test func overrideMergeReplacesIndividualDLLsWithinGroupsAndSortsKeys() {
    let merged = WineEnvironment.mergeOverrides(
        ["dxgi,d3d11,d3d10core": "b", "version": "n,b"],
        ["dxgi": "n", "d3d11": "n,b", "aaa": "b", "version": "b"]
    )
    #expect(merged == "aaa=b;d3d10core=b;d3d11=n,b;dxgi=n;version=b")
}

@Test func hostURLHandlesMixedSeparatorsAndResolvesMappedDrive() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    let prefix = service.prefixURL(for: bottle)
    let devices = prefix.appendingPathComponent("dosdevices")
    let target = fixture.root.appendingPathComponent("Shared Volume")
    try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: devices.appendingPathComponent("d:").path, withDestinationPath: "../../../../Shared Volume"
    )

    #expect(service.hostURL(for: #"c:\foo/bar.exe"#, in: bottle).path == prefix.path + "/drive_c/foo/bar.exe")
    #expect(service.hostURL(for: "D:/Games/Example.exe", in: bottle).path == target.path + "/Games/Example.exe")
    #expect(service.hostURL(for: KnownApps.steamWindowsPath, in: bottle).path
        == prefix.path + "/drive_c/Program Files (x86)/Steam/steam.exe")

    try FileManager.default.createSymbolicLink(
        atPath: devices.appendingPathComponent("c:").path, withDestinationPath: "../../../../Shared Volume"
    )
    let steam = target.appendingPathComponent("Program Files (x86)/Steam/steam.exe")
    #expect(service.hostURL(for: KnownApps.steamWindowsPath, in: bottle).path == steam.path)
    #expect(!service.isSteamInstalled(in: bottle))
    try fixture.write("Steam fixture", to: steam)
    #expect(service.isSteamInstalled(in: bottle))
}

@Test func storeRoundTripsJSONSkipsCorruptionAndSortsNames() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    #expect(service.rootDirectory == fixture.root)
    #expect(try service.listBottles().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: fixture.root.path))
    let zebra = fixture.bottle(name: "Zebra")
    var alpha = fixture.bottle(name: "alpha")
    alpha.programs = [Program(name: "Editor", windowsPath: #"C:\edit.exe"#)]
    try service.store.write(zebra)
    try service.store.write(alpha)
    try fixture.write("bad json", to: service.paths.metadata(UUID()))

    #expect(try service.listBottles() == [alpha, zebra])
    #expect(try service.bottle(named: "ALPHA") == alpha)
    #expect(try service.bottle(named: zebra.id.uuidString.lowercased()) == zebra)
    #expect(throws: PaddockError.self) { try service.bottle(named: "unknown") }

    let json = try String(contentsOf: service.paths.metadata(alpha.id), encoding: .utf8)
    #expect(json.contains("\n  \"createdAt\" : \"2025-01-01T00:00:00Z\",\n  \"id\""))
    alpha.settings.metalHUD = true
    try service.saveBottle(alpha)
    #expect(try service.bottle(named: "alpha") == alpha)
    _ = try fixture.installFakeEngine()
    try service.deleteBottle(alpha)
    #expect(try service.listBottles() == [zebra])
}

@Test func storeRejectsMetadataWithAUUIDFromAnotherDirectory() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    let requestedID = UUID()
    let corruptDirectory = service.paths.bottle(requestedID)
    try service.store.write(bottle)
    try service.store.write(bottle, in: corruptDirectory)

    #expect(try service.listBottles() == [bottle])
    #expect(throws: CocoaError.self) { try service.store.read(requestedID) }
    await #expect(throws: CocoaError.self) { try await service.deleteBottle(id: requestedID) }
    #expect(try service.store.read(bottle.id) == bottle)
    #expect(FileManager.default.fileExists(atPath: corruptDirectory.path))
    #expect(fixture.runner.calls.isEmpty)
}

@Test func deletionRejectsASymlinkOutsideTheBottlesDirectory() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    let outside = fixture.root.appendingPathComponent("outside")
    try service.store.write(bottle, in: outside)
    try FileManager.default.createDirectory(at: service.paths.bottles, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: service.paths.bottle(bottle.id), withDestinationURL: outside)

    await #expect(throws: CocoaError.self) { try await service.deleteBottle(id: bottle.id) }
    #expect(FileManager.default.fileExists(atPath: outside.appendingPathComponent("bottle.json").path))
    #expect(fixture.runner.calls.isEmpty)
}

@Test func deletionPreservesTheBottleWhenTheEngineIsMissingOrWaitFails() async throws {
    let fixture = PaddockFixture { $0.arguments == ["-w"] ? 8 : 0 }
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    try service.store.write(bottle)

    do {
        try await service.deleteBottle(id: bottle.id)
        Issue.record("Deletion should fail when the engine is missing.")
    } catch PaddockError.engineNotInstalled(let id) {
        #expect(id == bottle.settings.engineID)
    }
    #expect(fixture.runner.calls.isEmpty)
    #expect(try service.store.read(bottle.id) == bottle)

    _ = try fixture.installFakeEngine()
    do {
        try await service.deleteBottle(id: bottle.id)
        Issue.record("Deletion should fail when wineserver cannot wait.")
    } catch PaddockError.processFailed(let command, let exitCode, _) {
        #expect(command == "wineserver -w")
        #expect(exitCode == 8)
    }
    #expect(fixture.runner.calls.map(\.arguments) == [["-k"], ["-w"]])
    #expect(try service.store.read(bottle.id) == bottle)
}

@Test func cloneAndRenamePreserveMetadataAndCopyThePrefix() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    var original = fixture.bottle(name: "Original")
    original.programs = [Program(name: "My app", windowsPath: #"C:\app.exe"#)]
    try service.store.write(original)
    try fixture.write("contents", to: service.prefixURL(for: original).appendingPathComponent("user.reg"))
    let renamed = try service.renameBottle(original, to: "  Renamed ")
    let clone = try await service.cloneBottle(original, newName: "Snapshot")

    #expect(renamed.name == "Renamed")
    #expect(renamed.id == original.id)
    #expect(clone.id != original.id)
    #expect(clone.name == "Snapshot")
    #expect(clone.programs == original.programs)
    #expect(clone.settings == original.settings)
    let copiedRegistry = service.prefixURL(for: clone).appendingPathComponent("user.reg")
    #expect(try String(contentsOf: copiedRegistry, encoding: .utf8) == "contents")
    #expect(try service.listBottles() == [renamed, clone])
    #expect(throws: PaddockError.self) { try service.renameBottle(renamed, to: "snapshot") }
    #expect(fixture.runner.calls.map(\.arguments) == [["-k"], ["-w"]])
    #expect(fixture.runner.calls.allSatisfy { $0.environment["WINEPREFIX"] == service.prefixURL(for: original).path })
}

@Test func catalogFindsWineWithinTheDepthLimitAndReusesAnInstalledEngine() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let installedRoot = try fixture.installFakeEngine()
    let deep = service.paths.engine("wine-devel-11.21").appendingPathComponent("a/b/c/d/e/f/bin/wine")
    try fixture.write("", to: deep)

    let catalog = try await service.availableEngines()
    #expect(catalog.map(\.id) == ["wine-staging-11.21", "wine-devel-11.21"])
    #expect(catalog.map { $0.downloadURL.lastPathComponent }
        == ["wine-staging-11.21-osx64.tar.xz", "wine-devel-11.21-osx64.tar.xz"])
    #expect(catalog[0].installedRoot?.resolvingSymlinksInPath().path == installedRoot.resolvingSymlinksInPath().path)
    #expect(catalog[1].installedRoot == nil)
    #expect(try service.installedEngines() == [catalog[0]])
    let reused = try await service.installEngine(id: EngineCatalog.defaultID) { _ in }
    #expect(reused == catalog[0])
    #expect(!FileManager.default.fileExists(atPath: service.paths.downloads.path))
}

@Test func removalRefusesEnginesReferencedBySavedBottles() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let engineRoot = try fixture.installFakeEngine()
    try service.store.write(fixture.bottle(name: "Games"))
    try service.store.write(fixture.bottle(name: "Utilities"))

    do {
        try service.removeEngine(id: EngineCatalog.defaultID)
        Issue.record("Deletion should fail when bottles reference the engine.")
    } catch {
        #expect(error.localizedDescription.contains("Games"))
        #expect(error.localizedDescription.contains("Utilities"))
    }
    #expect(FileManager.default.fileExists(atPath: engineRoot.path))
}

@Test func defaultEnginePrefersACompleteInstalledCatalogEntry() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service: any PaddockService = fixture.service
    #expect(service.defaultEngineID == EngineCatalog.defaultID)
    let incomplete = fixture.service.paths.engine(EngineCatalog.defaultID).appendingPathComponent("bin/wine")
    try fixture.write("incomplete", to: incomplete)
    let alternate = "wine-devel-11.21"
    _ = try fixture.installFakeEngine(id: alternate)

    #expect(service.defaultEngineID == alternate)
    let bottle = try await service.createBottle(name: "Alternate Engine", engineID: nil) { _ in }
    #expect(bottle.settings.engineID == alternate)
}

@Test func backendStatusReportsOnlyInstalledComponents() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    #expect(service.backendStatus(.wined3d).available)
    #expect(!service.backendStatus(.dxmt).available)
    #expect(service.backendStatus(.dxmt).detail.contains("Install"))
    #expect(!service.backendStatus(.d3dmetal).available)
    let dxvk = service.backendStatus(.dxvk)
    #expect(!dxvk.available)
    #expect(dxvk.detail == "Coming in Phase 2")
    var bottle = fixture.bottle()
    bottle.settings.graphics = .d3dmetal
    let missingMetal = bottle
    await #expect(throws: PaddockError.self) { try await service.applyGraphics(to: missingMetal) }
    bottle.settings.graphics = .dxvk
    let dxvkBottle = bottle
    await #expect(throws: PaddockError.self) { try await service.applyGraphics(to: dxvkBottle) }

    try fixture.installFakeDXMT()
    try fixture.write("framework", to: service.paths.component(.d3dmetal).appendingPathComponent("D3DMetal.framework/D3DMetal"))
    #expect(service.backendStatus(.dxmt).available)
    #expect(service.backendStatus(.d3dmetal).available)
}

@Test func dxmtDerivesAnEngineAndLaunchesFromIt() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let base = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    let library = "lib/wine/x86_64-windows/"
    try fixture.write("base d3d11", to: base.appendingPathComponent(library + "d3d11.dll"))
    try fixture.write("base nvapi", to: base.appendingPathComponent(library + "nvapi64.dll"))
    var bottle = fixture.bottle()
    bottle.settings.graphics = .dxmt
    let command = #"C:\Games\app.exe"#
    try service.store.write(bottle)
    let program = try await service.run(command, arguments: ["-test"], in: bottle)
    #expect(await program.waitUntilExit() == 0)

    let invocation = try #require(fixture.runner.calls.last)
    let derived = invocation.executable.deletingLastPathComponent().deletingLastPathComponent()
    #expect(derived.path.contains("engines/wine-staging-11.21+dxmt-v0.80/"))
    #expect(invocation.arguments == [command, "-test"])
    #expect(invocation.environment["WINEDLLOVERRIDES"] == "dxgi,d3d11,d3d10core=b")
    #expect(try String(contentsOf: derived.appendingPathComponent(library + "d3d11.dll"), encoding: .utf8) == "d3d11")
    #expect(try String(contentsOf: derived.appendingPathComponent(library + "nvapi64.dll"), encoding: .utf8) == "base nvapi")
    #expect(try String(contentsOf: base.appendingPathComponent(library + "d3d11.dll"), encoding: .utf8) == "base d3d11")
    #expect(FileManager.default.fileExists(atPath: derived.appendingPathComponent("lib/wine/i386-windows/winemetal.dll").path))
    #expect(FileManager.default.fileExists(atPath: derived.appendingPathComponent("lib/wine/x86_64-unix/winemetal.so").path))
    let manifest = service.paths.engine("wine-staging-11.21+dxmt-v0.80").appendingPathComponent("manifest.json")
    #expect(FileManager.default.fileExists(atPath: manifest.path))

    let dll = derived.appendingPathComponent(library + "d3d11.dll")
    try FileManager.default.removeItem(at: dll)
    try await service.applyGraphics(to: bottle)
    #expect(try String(contentsOf: dll, encoding: .utf8) == "d3d11")

    try fixture.write("new Wine build", to: base.appendingPathComponent("bin/wine"))
    try await service.applyGraphics(to: bottle)
    #expect(try String(contentsOf: derived.appendingPathComponent("bin/wine"), encoding: .utf8) == "new Wine build")

    try await service.deleteBottle(id: bottle.id)
    try service.removeEngine(id: EngineCatalog.defaultID)
    #expect(!FileManager.default.fileExists(atPath: derived.path))
    #expect(try service.installedEngines().isEmpty)
}

@Test func d3dmetalUsesUserSuppliedFrameworkAndOptionalFiles() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let base = try fixture.installFakeEngine()
    let component = service.paths.component(.d3dmetal)
    try fixture.write("framework", to: component.appendingPathComponent("D3DMetal.framework/D3DMetal"))
    try fixture.write("shared", to: component.appendingPathComponent("libd3dshared.dylib"))
    for dll in ["d3d11.dll", "dxgi.dll", "d3d12.dll"] {
        try fixture.write(dll, to: component.appendingPathComponent("wine/x86_64-windows/\(dll)"))
    }

    var bottle = fixture.bottle()
    bottle.settings.graphics = .d3dmetal
    try await service.applyGraphics(to: bottle)
    let derived = try #require(service.installedDerivedRoot(for: bottle))
    #expect(try String(contentsOf: derived.appendingPathComponent("lib/external/D3DMetal.framework/D3DMetal"), encoding: .utf8) == "framework")
    #expect(try String(contentsOf: derived.appendingPathComponent("lib/external/libd3dshared.dylib"), encoding: .utf8) == "shared")
    #expect(try String(contentsOf: derived.appendingPathComponent("lib/wine/x86_64-windows/d3d12.dll"), encoding: .utf8) == "d3d12.dll")
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("lib/external").path))
}

@Test func dxmtInstallsWinemacAndRebuildsOnManifestOrContentMismatch() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let base = try fixture.installFakeEngine(id: "wine-staging-11.21")
    try fixture.installFakeDXMT()
    var bottle = fixture.bottle()
    bottle.settings.graphics = .dxmt
    let path = "lib/wine/x86_64-unix/winemac.so"
    let resource = try #require(Bundle.module.url(forResource: "winemac-dxmt-wine-staging-11.21", withExtension: "so"))
    let bundledWinemac = try Data(contentsOf: resource)

    try await service.applyGraphics(to: bottle)
    let derived = try #require(service.installedDerivedRoot(for: bottle))
    let winemac = derived.appendingPathComponent(path)
    let backup = derived.appendingPathComponent(path + ".orig")
    let original = try Data(contentsOf: base.appendingPathComponent(path))
    #expect(try Data(contentsOf: winemac) == bundledWinemac)
    #expect(try Data(contentsOf: backup) == original)
    let mmdevapiResource = try #require(Bundle.module.url(forResource: "mmdevapi-wine-staging-11.21", withExtension: "dll"))
    #expect(try Data(contentsOf: derived.appendingPathComponent("lib/wine/x86_64-windows/mmdevapi.dll"))
        == Data(contentsOf: mmdevapiResource))
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent(path + ".orig").path))

    let manifest = service.paths.engine("wine-staging-11.21+dxmt-v0.80").appendingPathComponent("manifest.json")
    let currentManifest = try Data(contentsOf: manifest)
    var legacy = try #require(JSONSerialization.jsonObject(with: currentManifest) as? [String: Any])
    let entries = try #require(legacy["files"] as? [[String: Any]])
    try #require(entries.contains { $0["path"] as? String == path })
    legacy["files"] = entries.filter { $0["path"] as? String != path }
    let legacyManifest = try JSONSerialization.data(withJSONObject: legacy)
    try legacyManifest.write(to: manifest)
    try await service.applyGraphics(to: bottle)
    let rebuiltManifest = try Data(contentsOf: manifest)
    #expect(rebuiltManifest != legacyManifest)
    #expect(try Data(contentsOf: winemac) == bundledWinemac)

    try fixture.write("existing backup", to: backup)
    try Data(repeating: 0, count: bundledWinemac.count).write(to: winemac)
    try await service.applyGraphics(to: bottle)
    #expect(try Data(contentsOf: manifest) != rebuiltManifest)
    #expect(try Data(contentsOf: winemac) == bundledWinemac)
    #expect(try String(contentsOf: backup, encoding: .utf8) == "existing backup")
    #expect(try Data(contentsOf: base.appendingPathComponent(path)) == original)

    let repairedManifest = try Data(contentsOf: manifest)
    try await service.applyGraphics(to: bottle)
    #expect(try Data(contentsOf: manifest) == repairedManifest)
}

@Test func dxmtLeavesOtherEnginesWinemacInPlace() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let id = "wine-devel-11.21"
    let base = try fixture.installFakeEngine(id: id)
    try fixture.installFakeDXMT()
    var bottle = fixture.bottle()
    bottle.settings.engineID = id
    bottle.settings.graphics = .dxmt

    try await service.applyGraphics(to: bottle)
    let derived = try #require(service.installedDerivedRoot(for: bottle))
    let path = "lib/wine/x86_64-unix/winemac.so"
    #expect(try Data(contentsOf: derived.appendingPathComponent(path)) == Data(contentsOf: base.appendingPathComponent(path)))
    #expect(!FileManager.default.fileExists(atPath: derived.appendingPathComponent(path + ".orig").path))
    #expect(FileManager.default.fileExists(atPath: derived.appendingPathComponent("lib/wine/x86_64-unix/winemetal.so").path))
    let status = service.backendStatus(.dxmt)
    #expect(status.available)
    #expect(status.detail.contains("DXMT windows may fail"))
    #expect(status.detail.contains("no Paddock winemac build exists"))
}

@Test func createAndSaveUseTheRegistryOnlyWhenNeeded() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    let phases = OSAllocatedUnfairLock<[String]>(initialState: [])
    var bottle = try await service.createBottle(name: "Games", engineID: nil) { progress in
        phases.withLock { $0.append(progress.phase) }
    }

    let regCommand = ["reg", "add", #"HKCU\Software\Wine\Mac Driver"#, "/v", "RetinaMode", "/t", "REG_SZ", "/d"]
    #expect(phases.withLock { $0 }.last == "Ready")
    #expect(bottle.settings.engineID == EngineCatalog.defaultID)
    #expect(bottle.settings.graphics == .dxmt)
    #expect(try service.bottle(named: "games") == bottle)
    #expect(fixture.runner.calls.map(\.arguments) == [
        ["wineboot", "--init"], ["-w"], ["winecfg", "/v", "win10"], regCommand + ["n", "/f"], ["-w"],
    ])
    let derived = try #require(service.installedDerivedRoot(for: bottle))
    #expect(fixture.runner.calls.allSatisfy { $0.executable.deletingLastPathComponent().deletingLastPathComponent().path == derived.path })
    let stamp = try String(contentsOf: service.paths.bottle(bottle.id).appendingPathComponent(".engine-stamp"), encoding: .utf8)
    #expect(stamp.split(separator: "\n").first == Substring(derived.standardizedFileURL.path))
    let stagingPrefix = service.paths.bottles.appendingPathComponent(bottle.id.uuidString + ".creating/prefix")
    #expect(fixture.runner.calls.allSatisfy { $0.environment["WINEPREFIX"] == stagingPrefix.path })
    await #expect(throws: PaddockError.self) {
        try await service.createBottle(name: "games", engineID: nil) { _ in }
    }
    try service.saveBottle(bottle)
    #expect(fixture.runner.calls.count == 5)
    bottle.settings.retinaMode = true
    try service.saveBottle(bottle)
    #expect(fixture.runner.calls.last?.arguments == regCommand + ["y", "/f"])
    #expect(try service.bottle(named: "games").settings.retinaMode)
    try service.deleteBottle(bottle)
    #expect(fixture.runner.calls.suffix(2).map(\.arguments) == [["-k"], ["-w"]])
    #expect(try service.listBottles().isEmpty)
}

@Test func createUsesWineD3DWhenOnlyTheBaseEngineIsInstalled() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    _ = try fixture.installFakeEngine()
    let bottle = try await fixture.service.createBottle(name: "Base Wine", engineID: nil) { _ in }
    #expect(bottle.settings.graphics == .wined3d)
    #expect(fixture.runner.calls.count == 5)
}

@Test func createCleansUpStagingWhenConfigurationFails() async throws {
    let fixture = PaddockFixture { $0.arguments.first == "winecfg" ? 3 : 0 }
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()

    do {
        _ = try await service.createBottle(name: "Unfinished", engineID: nil) { progress in
            guard progress.phase == "Setting Windows version" else { return }
            #expect((try? service.listBottles().isEmpty) == true)
            let directories = try? FileManager.default.contentsOfDirectory(
                at: service.paths.bottles, includingPropertiesForKeys: nil
            )
            #expect(directories?.count == 1)
            #expect(directories?.first?.pathExtension == "creating")
            if let staging = directories?.first {
                #expect(!FileManager.default.fileExists(atPath: staging.appendingPathComponent("bottle.json").path))
            }
        }
        Issue.record("Creation should fail when winecfg fails.")
    } catch PaddockError.processFailed(let command, let exitCode, _) {
        #expect(command == "winecfg /v win10")
        #expect(exitCode == 3)
    }
    #expect(try service.listBottles().isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: service.paths.bottles.path).isEmpty)
    #expect(fixture.runner.calls.last?.arguments == ["-k"])
}

@Test func updateDoesNotPersistWhenTheBackendIsUnavailable() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service: any PaddockService = fixture.service
    let bottle = fixture.bottle()
    try fixture.service.store.write(bottle)

    do {
        _ = try await service.updateBottle(id: bottle.id) {
            $0.settings.graphics = .dxvk
            $0.name = "Changed"
        }
        Issue.record("An unavailable backend should prevent the update.")
    } catch PaddockError.backendUnavailable(let backend, _) {
        #expect(backend == .dxvk)
    }
    #expect(try fixture.service.store.read(bottle.id) == bottle)
    #expect(fixture.runner.calls.isEmpty)
}

@Test func updateRunsWinecfgForWindowsVersionChangesAndChecksItsExitCode() async throws {
    let fixture = PaddockFixture { $0.arguments.last == "win7" ? 5 : 0 }
    defer { fixture.cleanUp() }
    let service: any PaddockService = fixture.service
    _ = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try fixture.service.store.write(bottle)

    let updated = try await service.updateBottle(id: bottle.id) { $0.settings.windowsVersion = .win11 }
    #expect(updated.settings.windowsVersion == .win11)
    #expect(fixture.runner.calls.map(\.arguments) == [["wineboot", "-u"], ["winecfg", "/v", "win11"]])
    #expect(fixture.runner.calls.first?.environment["WINEPREFIX"] == service.prefixURL(for: bottle).path)
    do {
        _ = try await service.updateBottle(id: bottle.id) { $0.settings.windowsVersion = .win7 }
        Issue.record("An unsuccessful winecfg should prevent the update.")
    } catch PaddockError.processFailed(let command, let exitCode, _) {
        #expect(command == "winecfg /v win7")
        #expect(exitCode == 5)
    }
    #expect(try fixture.service.store.read(bottle.id) == updated)
}

@Test func runChoosesInstallerAndCommandWrappersAndSetsWorkingDirectory() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let wineRoot = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    let installer = fixture.root.appendingPathComponent("setup folder/Setup.MSI")
    let scripts = service.hostURL(for: #"c:\scripts\start.CMD"#, in: bottle).deletingLastPathComponent()
    try FileManager.default.createDirectory(at: scripts, withIntermediateDirectories: true)
    _ = try await service.run(installer.path, arguments: ["/quiet"], in: bottle)
    _ = try await service.run(#"c:\scripts\start.CMD"#, arguments: ["test"], in: bottle)
    _ = try await service.run(#"C:\missing\game.exe"#, arguments: [], in: bottle)
    #expect(try await service.runWineTool("reg", arguments: ["query"], in: bottle) == 0)
    try await service.stopAll(in: bottle)

    #expect(fixture.runner.calls.first?.arguments == ["wineboot", "-u"])
    let calls = Array(fixture.runner.calls.dropFirst())
    #expect(calls[0].arguments == ["msiexec", "/i", installer.path, "/quiet"])
    #expect(calls[0].currentDirectory?.path == installer.deletingLastPathComponent().path)
    #expect(calls[1].arguments == ["cmd", "/c", #"c:\scripts\start.CMD"#, "test"])
    #expect(calls[1].currentDirectory?.resolvingSymlinksInPath().path == scripts.resolvingSymlinksInPath().path)
    #expect(calls[2].arguments == [#"C:\missing\game.exe"#])
    #expect(calls[2].currentDirectory == nil)
    #expect(calls[3].arguments == ["reg", "query"])
    #expect(calls[4].executable.resolvingSymlinksInPath().path
        == wineRoot.appendingPathComponent("bin/wineserver").resolvingSymlinksInPath().path)
    #expect(calls[4].environment["WINEPREFIX"] == service.prefixURL(for: bottle).path)
    #expect(calls[4].arguments == ["-k"])

    let detachedLog = try await (service as any PaddockService).runDetached(installer.path, arguments: ["/quiet"], in: bottle)
    let detached = try #require(fixture.runner.detachedCalls.first)
    #expect(detachedLog == detached.logFile)
    #expect(detached.arguments == calls[0].arguments)
    #expect(detached.environment == calls[0].environment)
    #expect(detached.currentDirectory == calls[0].currentDirectory)
}

@Test func launchesAndWineToolsUseSavedBottleSettings() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let latestEngine = try fixture.installFakeEngine(id: "wine-devel-11.21").resolvingSymlinksInPath()
    let stale = fixture.bottle()
    var latest = stale
    latest.settings.engineID = "wine-devel-11.21"
    latest.settings.environment = ["SAVED_SETTING": "latest"]
    try service.store.write(latest)

    _ = try await service.run(#"C:\game.exe"#, arguments: [], in: stale)
    _ = try await service.runDetached(#"C:\game.exe"#, arguments: [], in: stale)
    _ = try await service.runWineTool("reg", arguments: ["query"], in: stale)
    try await service.stopAll(in: stale)
    #expect(fixture.runner.allCalls.count == 5)
    for call in fixture.runner.allCalls {
        #expect(call.executable.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().path
            == latestEngine.path)
        #expect(call.environment["SAVED_SETTING"] == "latest")
    }
}

@Test func steamReusesTheInstallerAndPinsTheProgramOnce() async throws {
    let cleanup = ["reg", "delete", #"HKCU\Software\Microsoft\Windows\CurrentVersion\Run"#, "/v", "Steam", "/f"]
    let query = ["reg", "query"] + cleanup.dropFirst(2).dropLast()
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    let installer = service.paths.downloads.appendingPathComponent("SteamSetup.exe")
    try fixture.write("cached", to: installer)
    try fixture.write("installed", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))
    let updated = try await service.installSteam(in: bottle) { _ in }
    let again = try await service.installSteam(in: bottle) { _ in }
    _ = try await service.launchSteamGame(appID: 105, in: again)
    _ = try await service.runDetached(KnownApps.steamWindowsPath, arguments: [], in: again)

    #expect(updated == again)
    #expect(updated.programs.map(\.name) == ["Steam"])
    #expect(updated.programs.first?.arguments == KnownApps.steamDefaultArguments)
    #expect(try service.bottle(named: bottle.name) == updated)
    let steam = [KnownApps.steamWindowsPath] + KnownApps.steamDefaultArguments
    #expect(fixture.runner.allCalls.map(\.arguments) == [
        query, cleanup, ["wineboot", "-u"],
        [installer.path, "/S"], query, cleanup,
        [installer.path, "/S"], query, cleanup,
        query, cleanup, steam + ["-applaunch", "105"],
        query, cleanup, steam,
    ])
    #expect(fixture.runner.detachedCalls.map(\.arguments) == [steam])
    let prefix = service.prefixURL(for: bottle).path
    let cleanups = fixture.runner.calls.filter { $0.arguments == cleanup }
    #expect(cleanups.allSatisfy { $0.executable.lastPathComponent == "wine" && $0.environment["WINEPREFIX"] == prefix })
}

@Test func shutdownSteamOnlyForcesSteamImagesAfterGracePeriod() async throws {
    var settings = BottleSettings(engineID: EngineCatalog.defaultID)
    settings.graphics = .wined3d
    func bottle(_ name: String) -> Bottle {
        Bottle(name: name, createdAt: Date(), settings: settings)
    }
    let (idle, missing, unrelated) = (bottle("Idle"), bottle("Missing"), bottle("Unrelated"))
    let (failing, graceful, stubborn) = (bottle("Failing"), bottle("Graceful"), bottle("Stubborn"))
    let probes = OSAllocatedUnfairLock(initialState: [String: Int]())
    let fixture = PaddockFixture(
        exitCode: { call in
            call.arguments == tasklistArguments && call.environment["WINEPREFIX"]?.contains(failing.id.uuidString) == true ? 1 : 0
        },
        output: { call in
            guard call.arguments == tasklistArguments, let prefix = call.environment["WINEPREFIX"] else { return [] }
            let count = probes.withLock { counts in
                counts[prefix, default: 0] += 1
                return counts[prefix, default: 0]
            }
            if prefix.contains(stubborn.id.uuidString) {
                return tasklistOutput(["Steam.EXE", "steamwebhelper.exe", "steamwebhelper_real.exe", "other.exe"])
            }
            if prefix.contains(graceful.id.uuidString) && count == 1 {
                return tasklistOutput(["Steam.EXE"])
            }
            return tasklistOutput(["steamwebhelper.exe", "other.exe"])
        },
        prefixActivity: { !$0.path.contains(idle.id.uuidString) }
    )
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    for bottle in [idle, missing, unrelated, failing, graceful, stubborn] {
        try service.store.write(bottle)
        if bottle.id != missing.id {
            try fixture.write("Steam", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))
        }
    }

    await service.shutdownSteam(gracePeriod: .milliseconds(20))

    func calls(in bottle: Bottle) -> [[String]] {
        fixture.runner.allCalls.filter { $0.environment["WINEPREFIX"] == service.prefixURL(for: bottle).path }
            .map(\.arguments)
    }
    let shutdown = [KnownApps.steamWindowsPath, "-shutdown"]
    #expect(calls(in: idle).isEmpty)
    #expect(calls(in: missing).isEmpty)
    #expect(calls(in: unrelated) == [tasklistArguments])
    #expect(calls(in: failing) == [tasklistArguments])
    #expect(calls(in: graceful) == [tasklistArguments, shutdown, tasklistArguments])
    #expect(calls(in: stubborn) == [
        tasklistArguments, shutdown, tasklistArguments,
        ["taskkill", "/f", "/im", "steam.exe"],
        ["taskkill", "/f", "/im", "steamwebhelper.exe"],
        ["taskkill", "/f", "/im", "steamwebhelper_real.exe"],
    ])
    for call in fixture.runner.allCalls {
        #expect(call.executable.lastPathComponent == "wine")
    }
}

@Test func shutdownSteamProbesOtherBottlesWhileOneBottleIsLocked() async throws {
    var settings = BottleSettings(engineID: EngineCatalog.defaultID)
    settings.graphics = .wined3d
    let locked = Bottle(name: "A Locked Bottle", settings: settings)
    let launchFinished = OSAllocatedUnfairLock(initialState: false)
    let fixture = PaddockFixture(prefixActivity: { prefix in
        !prefix.path.contains(locked.id.uuidString) || launchFinished.withLock { $0 }
    })
    defer { fixture.cleanUp() }
    let service = fixture.service
    let available = fixture.bottle(name: "B Available Bottle")
    _ = try fixture.installFakeEngine()
    for bottle in [locked, available] {
        try service.store.write(bottle)
        try fixture.write("Steam", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))
    }

    let lock = try await service.lockBottle(locked.id)
    let shutdown = Task { await service.shutdownSteam() }
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while fixture.runner.allCalls.isEmpty, clock.now < deadline {
        try? await Task.sleep(for: .milliseconds(10))
    }
    #expect(fixture.runner.allCalls.map { $0.environment["WINEPREFIX"] } == [service.prefixURL(for: available).path])
    launchFinished.withLock { $0 = true }
    lock.release()
    await shutdown.value
    #expect(fixture.runner.allCalls.map { $0.environment["WINEPREFIX"] } == [
        service.prefixURL(for: available).path, service.prefixURL(for: locked).path,
    ])
}

private let tasklistArguments = ["tasklist", "/fo", "csv", "/nh"]

private func tasklistOutput(_ imageNames: [String]) -> [LogLine] {
    imageNames.map { LogLine(stream: .stdout, text: #""\#($0)","123","Console","1","123 K""#) }
}

@Test func steamWrapsEachCEFHelperAndKeepsValveExecutables() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    try fixture.write("cached", to: service.paths.downloads.appendingPathComponent("SteamSetup.exe"))
    let steam = service.hostURL(for: KnownApps.steamWindowsPath, in: bottle)
    try fixture.write("Steam", to: steam)
    let cef = steam.deletingLastPathComponent().appendingPathComponent("bin/cef")
    let directories = ["cef.win7", "cef.win10x64", "cef.win-missing", "cef.linux"]
    let helpers = directories.map {
        cef.appendingPathComponent($0).appendingPathComponent(KnownApps.steamWebHelperName)
    }
    let backups = helpers.map { $0.deletingLastPathComponent().appendingPathComponent(KnownApps.steamWebHelperRealName) }
    let files = FileManager.default
    try files.createDirectory(at: helpers[2].deletingLastPathComponent(), withIntermediateDirectories: true)
    try fixture.write("not a directory", to: cef.appendingPathComponent("cef.win-file"))
    let valveOne = String(repeating: "a", count: 1_050_000)
    let valveTwo = String(repeating: "b", count: 1_050_000)
    try fixture.write(valveOne, to: helpers[0])
    try fixture.write(valveTwo, to: helpers[1])
    try fixture.write("inapplicable", to: helpers[3])

    let installed = try await service.installSteam(in: bottle) { _ in }
    let shim = try Data(contentsOf: helpers[0])
    #expect(shim.starts(with: [0x4D, 0x5A]))
    #expect(try Data(contentsOf: helpers[1]) == shim)
    #expect(try Data(contentsOf: backups[0]) == Data(valveOne.utf8))
    #expect(try Data(contentsOf: backups[1]) == Data(valveTwo.utf8))
    #expect(!files.fileExists(atPath: helpers[2].path))
    #expect(try Data(contentsOf: helpers[3]) == Data("inapplicable".utf8))

    let oldDate = Date(timeIntervalSince1970: 10_000)
    try files.setAttributes([.modificationDate: oldDate], ofItemAtPath: helpers[0].path)
    _ = try await service.run(KnownApps.steamWindowsPath, arguments: [], in: installed)
    #expect(try helpers[0].resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == oldDate)
    #expect(try Data(contentsOf: backups[0]) == Data(valveOne.utf8))

    let replacement = Data(repeating: 0x42, count: 1_050_000)
    try replacement.write(to: helpers[0], options: .atomic)
    _ = try await service.runDetached(steam.path, arguments: [], in: installed)
    #expect(try Data(contentsOf: helpers[0]) == shim)
    #expect(try Data(contentsOf: backups[0]) == replacement)
    #expect(try Data(contentsOf: backups[1]) == Data(valveTwo.utf8))

    try files.createDirectory(at: backups[2], withIntermediateDirectories: true)
    try fixture.write(valveOne, to: helpers[2])
    let launchCount = fixture.runner.allCalls.count
    await #expect(throws: POSIXError.self) {
        _ = try await service.launchSteamGame(appID: 105, in: installed)
    }
    #expect(try Data(contentsOf: helpers[2]) == Data(valveOne.utf8))
    #expect(fixture.runner.allCalls.dropFirst(launchCount).allSatisfy { $0.arguments.first == "reg" })
}

@Test func steamLaunchMigratesLegacyPinsAndPreservesUserOverridesAndArguments() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let legacy = ["-cef-disable-gpu-compositing", "-cef-in-process-gpu", "-cef-disable-sandbox"]
    let custom = ["-silent", "-noverifyfiles"]
    var bottle = fixture.bottle()
    bottle.settings.dllOverrides = ["bcrypt": "n,b", "NCRYPT,crypt32": "n", "user32": "b"]
    let steam = Program(name: "Steam", windowsPath: #"c:/program files (x86)/steam/STEAM.EXE"#, arguments: legacy)
    let customSteam = Program(name: "Silent Steam", windowsPath: KnownApps.steamWindowsPath, arguments: custom)
    let unrelated = Program(name: "Unrelated", windowsPath: #"C:\Other\steam.exe"#, arguments: legacy)
    bottle.programs = [steam, customSteam, unrelated]
    try service.store.write(bottle)
    try fixture.write("Steam", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))

    _ = try await service.run(steam.windowsPath, arguments: legacy, in: bottle)
    let saved = try service.store.read(bottle.id)
    #expect(saved.settings.dllOverrides == [
        "bcrypt": "n,b", "NCRYPT,crypt32": "n", "gameoverlayrenderer": "d", "gameoverlayrenderer64": "d", "user32": "b",
    ])
    #expect(saved.programs.map(\.id) == bottle.programs.map(\.id))
    #expect(saved.programs.map(\.arguments) == [KnownApps.steamDefaultArguments, custom, legacy])
    #expect(fixture.runner.calls.last?.arguments == [steam.windowsPath] + KnownApps.steamDefaultArguments)
    #expect(fixture.runner.calls.last?.environment["WINEDLLOVERRIDES"] ==
        "NCRYPT,crypt32=n;bcrypt=n,b;gameoverlayrenderer=d;gameoverlayrenderer64=d;user32=b")

    _ = try await service.runDetached(customSteam.windowsPath, arguments: custom, in: bottle)
    let defaults = KnownApps.steamDefaultArguments.filter { !custom.contains($0) }
    #expect(fixture.runner.detachedCalls.last?.arguments == [customSteam.windowsPath] + defaults + custom)
    #expect(try service.store.read(bottle.id) == saved)
}

@Test func engineStampUpdatesForGraphicsSwitchesAndSamePathRebuilds() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let base = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    let stamp = service.paths.bottle(bottle.id).appendingPathComponent(".engine-stamp")

    try await service.applyGraphics(to: bottle)
    let baseStamp = try Data(contentsOf: stamp)
    #expect(fixture.runner.calls.map(\.arguments) == [["wineboot", "-u"]])
    #expect(fixture.runner.calls.first?.executable.resolvingSymlinksInPath().path
        == base.appendingPathComponent("bin/wine").resolvingSymlinksInPath().path)

    let dxmt = try await service.updateBottle(id: bottle.id) { $0.settings.graphics = .dxmt }
    let dxmtStamp = try Data(contentsOf: stamp)
    let derived = try #require(service.installedDerivedRoot(for: dxmt))
    #expect(dxmtStamp != baseStamp)
    #expect(fixture.runner.calls.last?.arguments == ["wineboot", "-u"])
    #expect(fixture.runner.calls.last?.executable.path == derived.appendingPathComponent("bin/wine").path)

    let toolExit = try await service.runWineTool("reg", arguments: ["query"], in: dxmt)
    #expect(toolExit == 0)
    #expect(fixture.runner.calls.count == 3)
    #expect(fixture.runner.calls.last?.arguments == ["reg", "query"])
    #expect(try Data(contentsOf: stamp) == dxmtStamp)

    try FileManager.default.removeItem(at: derived.appendingPathComponent("lib/wine/x86_64-windows/winemetal.dll"))
    _ = try await service.runDetached(#"C:\game.exe"#, arguments: [], in: dxmt)
    #expect(fixture.runner.calls.last?.arguments == ["wineboot", "-u"])
    #expect(fixture.runner.calls.count == 4)
    #expect(try Data(contentsOf: stamp) != dxmtStamp)
    #expect(fixture.runner.detachedCalls.last?.executable.path == derived.appendingPathComponent("bin/wine").path)

    _ = try await service.updateBottle(id: bottle.id) { $0.settings.graphics = .wined3d }
    #expect(fixture.runner.calls.count == 5)
    #expect(try Data(contentsOf: stamp) == baseStamp)
}

@Test func failedPrefixUpdatePreventsLaunchAndRetriesWithSavedEngine() async throws {
    let fixture = PaddockFixture { call in
        call.arguments == ["wineboot", "-u"] && call.executable.path.contains("+dxmt-") ? 9 : 0
    }
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    try await service.applyGraphics(to: bottle)

    do {
        _ = try await service.updateBottle(id: bottle.id) { $0.settings.graphics = .dxmt }
        Issue.record("The game should wait for a successful prefix update.")
    } catch PaddockError.processFailed(let command, let exitCode, _) {
        #expect(command == "wineboot -u")
        #expect(exitCode == 9)
    }
    #expect(fixture.runner.detachedCalls.isEmpty)
    #expect(!FileManager.default.fileExists(atPath: service.paths.bottle(bottle.id).appendingPathComponent(".engine-stamp").path))

    _ = try await service.run(#"C:\game.exe"#, arguments: [], in: bottle)
    #expect(fixture.runner.calls.suffix(2).map(\.arguments) == [["wineboot", "-u"], [#"C:\game.exe"#]])
}

@Test func wineSocketDirectoryUsesPrefixDeviceAndInode() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let prefix = fixture.root.appendingPathComponent("prefix")
    #expect(WinePrefixActivity.serverDirectory(for: prefix, uid: 123) == nil)
    try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
    var info = stat()
    try #require(stat(prefix.path, &info) == 0)
    let device = String(UInt64(bitPattern: Int64(info.st_dev)), radix: 16)
    let inode = String(info.st_ino, radix: 16)
    let expected = "/tmp/.wine-123/server-\(device)-\(inode)"
    #expect(WinePrefixActivity.serverDirectory(for: prefix, uid: 123)?.path == expected)

    let alias = fixture.root.appendingPathComponent("alias")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: prefix)
    #expect(WinePrefixActivity.serverDirectory(for: alias, uid: 123)?.path == expected)
}

@Test func livePrefixDefersSameRootUpdatesAndRejectsEngineChanges() async throws {
    let active = OSAllocatedUnfairLock(initialState: false)
    let fixture = PaddockFixture(prefixActivity: { _ in active.withLock { $0 } })
    defer { fixture.cleanUp() }
    let service = fixture.service
    let base = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    let bottle = fixture.bottle(name: "Busy")
    try service.store.write(bottle)
    try fixture.write("Steam", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))
    try await service.applyGraphics(to: bottle)

    // Change the fingerprint without changing the engine's root.
    try fixture.write("changed loader", to: base.appendingPathComponent("bin/wine"))
    active.withLock { $0 = true }
    let initialCalls = fixture.runner.allCalls.count
    _ = try await service.runDetached(KnownApps.steamWindowsPath, arguments: [], in: bottle)
    #expect(fixture.runner.allCalls.count == initialCalls + 1)
    #expect(fixture.runner.detachedCalls.last?.executable.resolvingSymlinksInPath().path
        == base.appendingPathComponent("bin/wine").resolvingSymlinksInPath().path)

    do {
        _ = try await service.updateBottle(id: bottle.id) { $0.settings.graphics = .dxmt }
        Issue.record("An active Wine session cannot switch engines.")
    } catch PaddockError.prefixBusy(let name) {
        #expect(name == "Busy")
    }
    #expect(fixture.runner.allCalls.count == initialCalls + 1)
    #expect(try service.store.read(bottle.id).settings.graphics == .wined3d)

    active.withLock { $0 = false }
    _ = try await service.runDetached(#"C:\game.exe"#, arguments: [], in: bottle)
    #expect(fixture.runner.calls.last?.arguments == ["wineboot", "-u"])
}

@Test func derivedEngineRebuildWaitsForAnotherBottlesActiveSession() async throws {
    var idle = Bottle(name: "Idle", settings: BottleSettings(engineID: EngineCatalog.defaultID))
    idle.settings.graphics = .dxmt
    let busy = Bottle(name: "Busy", settings: idle.settings)
    let active = OSAllocatedUnfairLock(initialState: false)
    let fixture = PaddockFixture(prefixActivity: { prefix in
        prefix.deletingLastPathComponent().lastPathComponent == busy.id.uuidString && active.withLock { $0 }
    })
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    try fixture.installFakeDXMT()
    try service.store.write(idle)
    try service.store.write(busy)
    try await service.applyGraphics(to: busy)
    try await service.applyGraphics(to: idle)
    let derived = try #require(service.installedDerivedRoot(for: idle))
    let overlay = derived.appendingPathComponent("lib/wine/x86_64-windows/d3d11.dll")
    let component = service.paths.component(.dxmt).appendingPathComponent("v0.80/x86_64-windows/d3d11.dll")
    try fixture.write("new DLL contents", to: component)

    // The saved configuration can change independently of the session's stamped engine.
    var changed = busy
    changed.settings.graphics = .wined3d
    try service.store.write(changed)
    active.withLock { $0 = true }
    let bootCount = fixture.runner.calls.count
    _ = try await service.runDetached(#"C:\game.exe"#, arguments: [], in: idle)
    #expect(try String(contentsOf: overlay, encoding: .utf8) == "d3d11")
    #expect(fixture.runner.calls.count == bootCount)

    active.withLock { $0 = false }
    _ = try await service.runDetached(#"C:\game.exe"#, arguments: [], in: idle)
    #expect(try String(contentsOf: overlay, encoding: .utf8) == "new DLL contents")
    #expect(fixture.runner.calls.count == bootCount + 1)
}

@Test func steamRecoversMissingHelperAndRejectsTwoMarkedShims() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    let cef = service.hostURL(for: KnownApps.steamWindowsPath, in: bottle).deletingLastPathComponent()
        .appendingPathComponent("bin/cef/cef.win64")
    let helper = cef.appendingPathComponent(KnownApps.steamWebHelperName)
    let real = cef.appendingPathComponent(KnownApps.steamWebHelperRealName)
    let valve = String(repeating: "V", count: 1_050_000)
    try fixture.write(valve, to: real)
    try fixture.write("interrupted write", to: helper.appendingPathExtension("tmp"))

    try service.ensureSteamWebHelperShim(in: bottle)
    #expect(try Data(contentsOf: helper).starts(with: [0x4D, 0x5A]))
    #expect(!FileManager.default.fileExists(atPath: helper.appendingPathExtension("tmp").path))
    #expect(try String(contentsOf: real, encoding: .utf8) == valve)

    let largeMarkedShim = valve + "PADDOCK-STEAMWEBHELPER-SHIM-v7"
    try fixture.write(largeMarkedShim, to: helper)
    try service.ensureSteamWebHelperShim(in: bottle)
    #expect(try String(contentsOf: helper, encoding: .utf8) == largeMarkedShim)
    #expect(try String(contentsOf: real, encoding: .utf8) == valve)

    try fixture.write("PADDOCK-STEAMWEBHELPER-SHIM-v1", to: real)
    do {
        try service.ensureSteamWebHelperShim(in: bottle)
        Issue.record("Steam must be repaired if both executables are shims.")
    } catch {
        #expect(error.localizedDescription.contains("Verify Steam files"))
    }
    #expect(try String(contentsOf: helper, encoding: .utf8) == largeMarkedShim)
}

@Test(arguments: ["missing-query", "missing-delete", "failed-delete", "failed-query"])
func steamRunKeyCleanupDistinguishesMissingFromFailure(scenario: String) async throws {
    let failingVerb = scenario.hasSuffix("query") ? "query" : "delete"
    let missing = scenario.hasPrefix("missing")
    let fixture = PaddockFixture(exitCode: { call in
        call.arguments.starts(with: ["reg", failingVerb]) ? 1 : 0
    }, output: { call in
        guard call.arguments.starts(with: ["reg", failingVerb]) else { return [] }
        let text = missing ? "reg: Unable to find the specified registry value" : "Access denied"
        return [LogLine(stream: .stderr, text: text)]
    })
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try service.store.write(bottle)
    try fixture.write("Steam", to: service.hostURL(for: KnownApps.steamWindowsPath, in: bottle))

    if missing {
        try await service.applyGraphics(to: bottle)
        #expect(fixture.runner.calls.last?.arguments == ["wineboot", "-u"])
        #expect(fixture.runner.calls.contains { $0.arguments.starts(with: ["reg", "delete"]) } == (failingVerb == "delete"))
    } else {
        do {
            try await service.applyGraphics(to: bottle)
            Issue.record("A registry failure should abort the prefix update.")
        } catch PaddockError.processFailed(let command, let code, let log) {
            #expect(command == "reg \(failingVerb) Steam")
            #expect(code == 1)
            #expect(log == fixture.runner.calls.last?.logFile)
        }
        #expect(!fixture.runner.calls.contains { $0.arguments.first == "wineboot" })
    }
}

@Test func stopAllAcceptsWineserverExitOneAndDeletionStillChecksWait() async throws {
    let fixture = PaddockFixture { $0.arguments == ["-k"] ? 1 : 8 }
    defer { fixture.cleanUp() }
    let service = fixture.service
    _ = try fixture.installFakeEngine()
    let bottle = fixture.bottle()
    try service.store.write(bottle)

    try await service.stopAll(in: bottle)
    #expect(fixture.runner.calls.map(\.arguments) == [["-k"]])
    do {
        try await service.deleteBottle(id: bottle.id)
        Issue.record("Deletion should fail while wineserver cannot finish waiting.")
    } catch PaddockError.processFailed(let command, let exitCode, _) {
        #expect(command == "wineserver -w")
        #expect(exitCode == 8)
    }
    #expect(fixture.runner.calls.map(\.arguments) == [["-k"], ["-k"], ["-w"]])
    #expect(try service.store.read(bottle.id) == bottle)
}

@Test func runnerStreamsBothPipesFlushesPartialLinesAndKeepsLogs() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let runner = FoundationWineProcessRunner()
    let invocation = WineInvocation(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", #"printf 'first\r\nsecond'; printf 'error\n' >&2; exit 7"#],
        environment: [:], currentDirectory: nil, logFile: fixture.root.appendingPathComponent("native.log")
    )
    let program = try runner.start(invocation)
    let simultaneous = try runner.start(invocation)
    var stdout: [String] = []
    var stderr: [String] = []
    for await line in program.output {
        switch line.stream {
        case .stdout: stdout.append(line.text)
        case .stderr: stderr.append(line.text)
        case .paddock: Issue.record("Unexpected Paddock output")
        }
    }
    #expect(await program.waitUntilExit() == 7)
    #expect(await program.waitUntilExit() == 7)
    #expect(await simultaneous.waitUntilExit() == 7)
    #expect(simultaneous.logFile != program.logFile)
    #expect(stdout == ["first", "second"])
    #expect(stderr == ["error"])
    let log = try String(contentsOf: program.logFile, encoding: .utf8)
    #expect(["first\r\nseconderror\n", "error\nfirst\r\nsecond", "first\r\nerror\nsecond"].contains(log))
}

@Test func runnerStreamsOutputFromChildrenAfterLauncherExit() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let marker = fixture.root.appendingPathComponent("launcher-exited")
    let invocation = WineInvocation(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", childWaitScript + "\n(produce_output \"$1\") &\nexit 7", "paddock-test", marker.path],
        environment: [:], currentDirectory: nil, logFile: fixture.root.appendingPathComponent("inherited.log")
    )
    let program = try FoundationWineProcessRunner().start(invocation)
    #expect(await program.waitUntilExit() == 7)
    try fixture.write("", to: marker)

    var lines: [String] = []
    for await line in program.output { lines.append(line.text) }
    #expect(lines.sorted() == ["late stderr", "late stdout"])
}

@Test func runnerBoundsBufferedOutputAndPreservesLongLinesInTheLog() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let invocation = WineInvocation(
        executable: URL(fileURLWithPath: "/usr/bin/awk"),
        arguments: [#"BEGIN { for (i = 0; i < 30000; i++) print i; for (i = 0; i < 65555; i++) printf "x" }"#],
        environment: [:], currentDirectory: nil, logFile: fixture.root.appendingPathComponent("large.log")
    )
    let program = try FoundationWineProcessRunner().start(invocation)
    #expect(await program.waitUntilExit() == 0)
    var lines: [String] = []
    for await line in program.output { lines.append(line.text) }

    let first = try #require(lines.first.flatMap { Int($0) })
    #expect(first > 0)
    #expect(lines.suffix(2).map { $0.utf8.count } == [65_536, 19])
    let expected = (0..<30_000).map { "\($0)\n" }.joined() + String(repeating: "x", count: 65_555)
    #expect(try Data(contentsOf: program.logFile) == Data(expected.utf8))
}

@Test func detachedRunnerReturnsBeforeExitAndWritesBothStreamsDirectly() async throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let marker = fixture.root.appendingPathComponent("detached")
    let invocation = WineInvocation(
        executable: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", childWaitScript + "\nproduce_output \"$1\"", "paddock-test", marker.path],
        environment: [:], currentDirectory: nil, logFile: fixture.root.appendingPathComponent("detached.log")
    )
    let log = try FoundationWineProcessRunner().startDetached(invocation)
    try fixture.write("", to: marker)

    let expected = Data("late stdout\nlate stderr\n".utf8)
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(2)
    while clock.now < deadline, try Data(contentsOf: log) != expected {
        try await Task.sleep(for: .milliseconds(10))
    }
    #expect(log == invocation.logFile)
    #expect(try Data(contentsOf: log) == expected)
}

private let childWaitScript = #"""
produce_output() {
    attempts=0
    while [ ! -f "$1" ]; do
        attempts=$((attempts + 1))
        [ "$attempts" -lt 100 ] || return 9
        /bin/sleep 0.02
    done
    printf 'late stdout\n'
    printf 'late stderr\n' >&2
}
"""#

private struct PaddockFixture {
    let root: URL
    let runner: FakeWineRunner
    let service: DefaultPaddockService

    init(
        exitCode: @escaping @Sendable (WineInvocation) -> Int32 = { _ in 0 },
        output: @escaping @Sendable (WineInvocation) -> [LogLine] = { _ in [] },
        prefixActivity: @escaping @Sendable (URL) -> Bool = { _ in false },
        program: @escaping @Sendable (WineInvocation) -> (any RunningProgram)? = { _ in nil }
    ) {
        let root = FileManager.default.temporaryDirectory
            .resolvingSymlinksInPath()
            .appendingPathComponent("PaddockTests-\(UUID().uuidString)", isDirectory: true)
            .standardizedFileURL
        let runner = FakeWineRunner(output: output, exitCode: exitCode, program: program)
        self.root = root
        self.runner = runner
        service = DefaultPaddockService(
            environment: ["PADDOCK_ROOT": root.path, "PATH": "/usr/bin:/bin"],
            runner: runner, prefixActivity: prefixActivity
        )
    }

    func bottle(name: String = "Test Bottle") -> Bottle {
        var settings = BottleSettings(engineID: EngineCatalog.defaultID)
        settings.graphics = .wined3d
        return Bottle(name: name, createdAt: Date(timeIntervalSince1970: 1_735_689_600), settings: settings)
    }

    func installFakeEngine(id: String = EngineCatalog.defaultID) throws -> URL {
        let wineRoot = service.paths.engine(id)
            .appendingPathComponent("Wine Staging.app/Contents/Resources/wine")
        try write("fixture", to: wineRoot.appendingPathComponent("bin/wine"))
        try write("fixture", to: wineRoot.appendingPathComponent("bin/wineserver"))
        try write("original winemac for \(id)", to: wineRoot.appendingPathComponent("lib/wine/x86_64-unix/winemac.so"))
        return wineRoot
    }

    func installFakeDXMT() throws {
        let component = service.paths.component(.dxmt).appendingPathComponent("v0.80")
        for arch in ["x86_64-windows", "i386-windows"] {
            for dll in ["d3d11", "dxgi", "d3d10core", "winemetal"] {
                try write(dll, to: component.appendingPathComponent("\(arch)/\(dll).dll"))
            }
        }
        try write("ignored", to: component.appendingPathComponent("x86_64-windows/nvapi64.dll"))
        try write("ignored", to: component.appendingPathComponent("x86_64-windows/nvngx.dll"))
        try write("winemetal", to: component.appendingPathComponent("x86_64-unix/winemetal.so"))
    }

    func write(_ string: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(string.utf8).write(to: file)
    }

    func cleanUp() { try? FileManager.default.removeItem(at: root) }
}

private final class FakeWineRunner: WineProcessRunner {
    private struct Call: Sendable {
        let invocation: WineInvocation
        let isDetached: Bool
    }

    private let invocations = OSAllocatedUnfairLock<[Call]>(initialState: [])
    private let output: @Sendable (WineInvocation) -> [LogLine]
    private let exitCode: @Sendable (WineInvocation) -> Int32
    private let program: @Sendable (WineInvocation) -> (any RunningProgram)?

    var allCalls: [WineInvocation] { invocations.withLock { $0.map(\.invocation) } }
    var calls: [WineInvocation] { invocations.withLock { $0.filter { !$0.isDetached }.map(\.invocation) } }
    var detachedCalls: [WineInvocation] { invocations.withLock { $0.filter(\.isDetached).map(\.invocation) } }

    init(
        output: @escaping @Sendable (WineInvocation) -> [LogLine],
        exitCode: @escaping @Sendable (WineInvocation) -> Int32,
        program: @escaping @Sendable (WineInvocation) -> (any RunningProgram)?
    ) {
        self.output = output
        self.exitCode = exitCode
        self.program = program
    }

    func start(_ invocation: WineInvocation) throws -> any RunningProgram {
        invocations.withLock { $0.append(Call(invocation: invocation, isDetached: false)) }
        return program(invocation)
            ?? FinishedProgram(logFile: invocation.logFile, exitCode: exitCode(invocation), lines: output(invocation))
    }

    func startDetached(_ invocation: WineInvocation) throws -> URL {
        invocations.withLock { $0.append(Call(invocation: invocation, isDetached: true)) }
        return invocation.logFile
    }
}

private final class FinishedProgram: RunningProgram {
    let logFile: URL
    let output: AsyncStream<LogLine>
    private let exitCode: Int32

    init(logFile: URL, exitCode: Int32, lines: [LogLine]) {
        self.logFile = logFile
        self.exitCode = exitCode
        output = AsyncStream { continuation in
            for line in lines { continuation.yield(line) }
            continuation.finish()
        }
    }

    func waitUntilExit() async -> Int32 { exitCode }
    func terminate() {}
}

private final class WaitingProgram: RunningProgram {
    let logFile: URL
    let output = AsyncStream<LogLine> { $0.finish() }
    private let exit = AsyncStream<Int32>.makeStream()
    private let terminated = OSAllocatedUnfairLock(initialState: false)

    init(logFile: URL) { self.logFile = logFile }

    var wasTerminated: Bool { terminated.withLock { $0 } }

    func waitUntilExit() async -> Int32 {
        for await code in exit.stream { return code }
        return 0
    }

    func terminate() {
        terminated.withLock { $0 = true }
        exit.continuation.yield(15)
        exit.continuation.finish()
    }
}

@Test func steamGamesDiscoverInstalledGamesAcrossLibraries() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let service = fixture.service
    let bottle = fixture.bottle()
    let steam = service.hostURL(for: KnownApps.steamWindowsPath, in: bottle)
    let steamapps = steam.deletingLastPathComponent().appendingPathComponent("steamapps")
    let library = fixture.root.appendingPathComponent("mapped-drive")
    let devices = service.prefixURL(for: bottle).appendingPathComponent("dosdevices")
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: devices, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: devices.appendingPathComponent("d:"), withDestinationURL: library)
    try fixture.write(#"""
        "libraryfolders"
        {
            "0" { "path" "C:\\Program Files (x86)\\Steam" }
            "1" { "path" "D:\\Steam Library\\" }
        }
        """#, to: steamapps.appendingPathComponent("libraryfolders.vdf"))

    let mappedSteamapps = service.hostURL(for: #"D:\Steam Library\steamapps"#, in: bottle)
    try writeSteamGameManifest(100, "Zebra", installDir: "Zebra", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(100, "Duplicate", installDir: "Duplicate", in: mappedSteamapps, fixture: fixture)
    try writeSteamGameManifest(101, "apple", installDir: "Apple Custom", flags: 260,
                               in: mappedSteamapps, fixture: fixture)
    try writeSteamGameManifest(228980, "Common Tools", installDir: "Common Tools", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(102, "Shared Redistributables", installDir: "Shared", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(103, "Installing", installDir: "Installing", flags: 2,
                               in: steamapps, fixture: fixture)
    try writeSteamGameManifest(104, "Missing", installDir: "Missing", installed: false,
                               in: mappedSteamapps, fixture: fixture)
    try writeSteamGameManifest(106, "Protonwar", installDir: "Protonwar", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(107, "Proton Experimental", installDir: "Experimental", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(108, "pRoToN", installDir: "Proton", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(109, "PROTON-GE", installDir: "Proton-GE", in: steamapps, fixture: fixture)

    #expect(service.installedSteamGames(in: bottle).isEmpty)
    try fixture.write("Steam", to: steam)
    let games = service.installedSteamGames(in: bottle)
    #expect(games.map(\.appID) == [101, 106, 100])
    #expect(games.map(\.name) == ["apple", "Protonwar", "Zebra"])
    #expect(games.first?.installFolder == #"D:\Steam Library\steamapps\common\Apple Custom"#)
}

@Test func steamGamesDetectKnownGraphicsAndExecutableImports() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let bottle = fixture.bottle()
    let steam = fixture.service.hostURL(for: KnownApps.steamWindowsPath, in: bottle)
    let steamapps = steam.deletingLastPathComponent().appendingPathComponent("steamapps")
    try fixture.write("Steam", to: steam)
    try writeSteamGameManifest(2767030, "Known Game", installDir: "Known Game", in: steamapps, fixture: fixture)
    try writeSteamGameManifest(105, "Example", installDir: "Example", installed: false,
                               in: steamapps, fixture: fixture)
    try fixture.write("", to: steamapps.appendingPathComponent("common/Known Game/d3d11.dll"))
    let target = fixture.root.appendingPathComponent("LinkedGame", isDirectory: true)
    try fixture.write("", to: target.appendingPathComponent("OPENGL32.DLL"))
    try FileManager.default.createSymbolicLink(at: steamapps.appendingPathComponent("common/Example"),
                                               withDestinationURL: target)
    let executable = target.appendingPathComponent("bin/game.EXE")
    try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(),
                                            withIntermediateDirectories: true)
    // Put the import across a read boundary in a binary containing NUL bytes.
    var bytes = Data(count: 1_048_573)
    bytes.append(contentsOf: "D3D9.DLL".utf8)
    try bytes.write(to: executable)

    let games = fixture.service.installedSteamGames(in: bottle)
    #expect(games.first { $0.appID == 2767030 }?.graphics == .d3d12)
    #expect(games.first { $0.appID == 105 }?.graphics == .d3d9)
}

@Test func steamGameCompatibilityMatchesGraphicsBackend() {
    func game(_ api: GameGraphicsAPI) -> SteamGame {
        SteamGame(appID: 105, name: "Example", installFolder: #"C:\Example"#, graphics: api)
    }

    #expect(game(.d3d10).compatibility(with: .dxmt) == .good)
    #expect(game(.vulkan).compatibility(with: .dxmt) == .good)
    #expect(game(.d3d9).compatibility(with: .dxmt) ==
            .slower("DXMT doesn't handle DirectX 9, so it uses Wine's slower built-in translation."))
    #expect(game(.d3d12).compatibility(with: .dxmt).summary ==
            "DirectX 12 needs the D3DMetal graphics setting.")
    #expect(game(.d3d12).compatibility(with: .d3dmetal) == .good)
    #expect(game(.d3d10).compatibility(with: .d3dmetal).summary.contains("slower"))
    #expect(game(.d3d11).compatibility(with: .wined3d).summary.contains("slower"))
    #expect(game(.d3d12).compatibility(with: .wined3d).summary.contains("D3DMetal"))
    #expect(game(.opengl).compatibility(with: .wined3d) == .good)
    #expect(game(.vulkan).compatibility(with: .dxvk) == .unknown)
    #expect(game(.unknown).compatibility(with: .d3dmetal) == .unknown)
    #expect(GameCompatibility.good.summary == "Graphics should work well in this bottle.")
    #expect(GameCompatibility.unknown.summary == "Couldn't tell which graphics this game uses.")
    #expect(GameGraphicsAPI.d3d11.displayName == "DirectX 11")
}

@Test func gameLauncherParsesPlayURLsAndRejectsInvalidOnes() throws {
    let bottleID = UUID()
    let playURL = GameLauncher.playURL(bottleID: bottleID, appID: 620)
    let parsed = try #require(GameLauncher.parsePlayURL(playURL))
    #expect(parsed.bottleID == bottleID)
    #expect(parsed.appID == 620)

    let mixedCaseURL = try #require(URL(string: "PaDdOcK://PLAY?bottle=\(bottleID)&app=620"))
    let mixedCase = try #require(GameLauncher.parsePlayURL(mixedCaseURL))
    #expect(mixedCase.bottleID == bottleID)
    #expect(mixedCase.appID == 620)

    let invalid = [
        "https://play?bottle=\(bottleID)&app=620",
        "paddock://install?bottle=\(bottleID)&app=620",
        "paddock://play/other?bottle=\(bottleID)&app=620",
        "paddock://play?bottle=invalid&app=620",
        "paddock://play?app=620",
        "paddock://play?bottle=\(bottleID)",
        "paddock://play?bottle=\(bottleID)&app=0",
        "paddock://play?bottle=\(bottleID)&app=-1",
        "paddock://play?bottle=\(bottleID)&app=game",
        "paddock://play?bottle=\(bottleID)&app=620&app=105",
    ]
    for value in invalid {
        let url = try #require(URL(string: value))
        #expect(GameLauncher.parsePlayURL(url) == nil)
    }
}

@Test func gameLauncherCreatesAndReplacesExecutableAppBundle() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let bottle = fixture.bottle()
    let game = SteamGame(appID: 620, name: "Some: Game/Two", installFolder: #"C:\Some Game"#, graphics: .vulkan)
    let directory = fixture.root.appendingPathComponent("Launchers", isDirectory: true)
    let app = try GameLauncher.createLauncherApp(for: game, bottle: bottle, in: directory)
    #expect(app.deletingLastPathComponent().path == directory.path)
    #expect(app.lastPathComponent == "Some- Game-Two.app")

    let launcher = app.appendingPathComponent("Contents/MacOS/launch")
    let playURL = GameLauncher.playURL(bottleID: bottle.id, appID: game.appID)
    #expect(try String(contentsOf: launcher, encoding: .utf8) ==
            "#!/bin/sh\nexec /usr/bin/open '\(playURL.absoluteString)'\n")
    let attributes = try FileManager.default.attributesOfItem(atPath: launcher.path)
    #expect((attributes[.posixPermissions] as? Int) == 0o755)

    let plist = try Data(contentsOf: app.appendingPathComponent("Contents/Info.plist"))
    let propertyList = try PropertyListSerialization.propertyList(from: plist, options: [], format: nil)
    let info = try #require(propertyList as? [String: Any])
    #expect(info["CFBundleIdentifier"] as? String == "com.paddock.game.620")
    #expect(info["CFBundleName"] as? String == game.name)
    #expect(info["CFBundleExecutable"] as? String == "launch")
    #expect(info["CFBundlePackageType"] as? String == "APPL")
    #expect(info["LSUIElement"] as? Bool == true)

    let otherBottle = fixture.bottle()
    #expect(try GameLauncher.createLauncherApp(for: game, bottle: otherBottle, in: directory) == app)
    let replacementURL = GameLauncher.playURL(bottleID: otherBottle.id, appID: game.appID)
    #expect(try String(contentsOf: launcher, encoding: .utf8).contains(replacementURL.absoluteString))
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path) == [app.lastPathComponent])
}

@Test func gameLauncherPreservesForeignBundlesAndReusesItsOwn() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let bottle = fixture.bottle()
    let game = SteamGame(appID: 105, name: "Example", installFolder: #"C:\Example"#, graphics: .unknown)
    let directory = fixture.root.appendingPathComponent("Launchers", isDirectory: true)
    let foreignApp = directory.appendingPathComponent("Example.app", isDirectory: true)
    let foreignFile = foreignApp.appendingPathComponent("Contents/MacOS/original")
    try fixture.write("foreign launcher", to: foreignFile)
    let plist = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.example.foreign"], format: .xml, options: 0
    )
    try plist.write(to: foreignApp.appendingPathComponent("Contents/Info.plist"))

    let app = try GameLauncher.createLauncherApp(for: game, bottle: bottle, in: directory)
    #expect(app.lastPathComponent == "Example (Paddock).app")
    #expect(try String(contentsOf: foreignFile, encoding: .utf8) == "foreign launcher")

    let otherBottle = fixture.bottle()
    #expect(try GameLauncher.createLauncherApp(for: game, bottle: otherBottle, in: directory) == app)
    let launcher = app.appendingPathComponent("Contents/MacOS/launch")
    let replacementURL = GameLauncher.playURL(bottleID: otherBottle.id, appID: game.appID)
    #expect(try String(contentsOf: launcher, encoding: .utf8).contains(replacementURL.absoluteString))
    #expect(try String(contentsOf: foreignFile, encoding: .utf8) == "foreign launcher")

    let otherGame = SteamGame(appID: 106, name: game.name, installFolder: game.installFolder, graphics: .unknown)
    let numbered = try GameLauncher.createLauncherApp(for: otherGame, bottle: bottle, in: directory)
    #expect(numbered.lastPathComponent == "Example (Paddock 2).app")
}

@Test func gameLauncherSanitizesAndTruncatesBundleNames() throws {
    let fixture = PaddockFixture()
    defer { fixture.cleanUp() }
    let bottle = fixture.bottle()
    let directory = fixture.root.appendingPathComponent("Launchers", isDirectory: true)
    let longName = String(repeating: "a", count: 300)
    let cases = [
        (105, "  ...Hidden Game  ", "Hidden Game.app"),
        (106, "", "Steam Game 106.app"),
        (107, " ... ", "Steam Game 107.app"),
        (108, longName, String(repeating: "a", count: 251) + ".app"),
        (109, longName, String(repeating: "a", count: 241) + " (Paddock).app"),
        (110, String(repeating: "👩‍💻", count: 30), String(repeating: "👩‍💻", count: 22) + ".app"),
    ]
    for (appID, name, expectedFilename) in cases {
        let game = SteamGame(appID: appID, name: name, installFolder: #"C:\Example"#, graphics: .unknown)
        let app = try GameLauncher.createLauncherApp(for: game, bottle: bottle, in: directory)
        #expect(app.lastPathComponent == expectedFilename)
        #expect(app.lastPathComponent.utf8.count <= 255)
    }
}

private func writeSteamGameManifest(
    _ appID: Int, _ name: String, installDir: String, flags: UInt64 = 4, installed: Bool = true,
    in steamapps: URL, fixture: PaddockFixture
) throws {
    try fixture.write("""
        "AppState"
        {
            "appid" "\(appID)"
            "name" "\(name)"
            "StateFlags" "\(flags)"
            "installdir" "\(installDir)"
        }
        """, to: steamapps.appendingPathComponent("appmanifest_\(appID).acf"))
    if installed {
        try FileManager.default.createDirectory(at: steamapps.appendingPathComponent("common/\(installDir)"),
                                                withIntermediateDirectories: true)
    }
}
