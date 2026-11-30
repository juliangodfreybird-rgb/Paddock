import ArgumentParser
import BottleKit
import Foundation

struct BottleCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "bottle",
        abstract: "Create, inspect, and manage Windows environments.",
        subcommands: [List.self, Create.self, Info.self, Rename.self, Clone.self, Delete.self, Set.self]
    )

    struct List: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "List bottles and their graphics, engine, and Windows version.")

        func execute() async throws {
            let bottles = try service.listBottles()
            printTable(["NAME", "GRAPHICS", "ENGINE", "WINDOWS VERSION"], rows: bottles.map {
                [$0.name, $0.settings.graphics.rawValue, $0.settings.engineID, $0.settings.windowsVersion.rawValue]
            })
        }
    }

    struct Create: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Create and initialize a Windows environment.")

        @Argument(help: "Name for the new bottle.")
        var name: String

        @Option(help: "Wine engine ID to use for this bottle.")
        var engine: String?

        @Option(help: "Graphics backend to apply after creating the bottle.")
        var graphics: GraphicsBackend?

        func execute() async throws {
            let service = service
            if let graphics { try requireBackend(graphics, in: service) }
            var bottle = try await withProgress { progress in
                try await service.createBottle(name: name, engineID: engine, progress: progress)
            }
            if let graphics {
                do {
                    bottle = try await service.updateBottle(id: bottle.id) {
                        $0.settings.graphics = graphics
                    }
                } catch {
                    let updateError = error
                    do {
                        try await service.deleteBottle(id: bottle.id)
                    } catch {
                        throw CommandError("Could not configure \(bottle.name): \(updateError.localizedDescription) Cleanup also failed: \(error.localizedDescription)")
                    }
                    throw CommandError("Could not configure \(bottle.name): \(updateError.localizedDescription) The new bottle was deleted.")
                }
            }
            print("Created \(bottle.name).")
        }
    }

    struct Info: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Show the bottle's settings, pinned programs, and Wine prefix.")

        @Argument(help: "Bottle name or ID.")
        var name: String

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: name)
            let settings = bottle.settings
            print("Name: \(bottle.name)")
            print("ID: \(bottle.id.uuidString)")
            print("Created: \(bottle.createdAt.ISO8601Format())")
            print("Prefix: \(service.prefixURL(for: bottle).path)")
            print("Engine: \(settings.engineID)")
            print("Windows version: \(settings.windowsVersion.rawValue)")
            print("Graphics: \(settings.graphics.rawValue)")
            print("MSync: \(yesNo(settings.msync))")
            print("ESync: \(yesNo(settings.esync))")
            print("Retina: \(yesNo(settings.retinaMode))")
            print("Metal HUD: \(yesNo(settings.metalHUD))")
            printEntries("Environment", settings.environment)
            printEntries("DLL overrides", settings.dllOverrides)
            print("Programs:")
            if bottle.programs.isEmpty {
                print("  (none)")
            }
            for program in bottle.programs {
                print("  \(program.name) (\(program.id.uuidString))")
                print("    Path: \(program.windowsPath)")
                print("    Arguments: \(String(reflecting: program.arguments))")
            }
        }

        private func printEntries(_ heading: String, _ entries: [String: String]) {
            print("\(heading):")
            if entries.isEmpty {
                print("  (none)")
            }
            for (key, value) in entries.sorted(by: { $0.key < $1.key }) {
                print("  \(key)=\(value)")
            }
        }
    }

    struct Rename: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Change a bottle's name.")

        @Argument(help: "Bottle name or ID.")
        var name: String

        @Argument(help: "New name for the bottle.")
        var new: String

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: name)
            let renamed = try service.renameBottle(bottle, to: new)
            print("Renamed \(bottle.name) to \(renamed.name).")
        }
    }

    struct Clone: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Copy a bottle and its Wine prefix to a new bottle.")

        @Argument(help: "Bottle name or ID.")
        var name: String

        @Argument(help: "Name for the cloned bottle.")
        var new: String

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: name)
            let cloned = try await service.cloneBottle(bottle, newName: new)
            print("Cloned \(bottle.name) as \(cloned.name).")
        }
    }

    struct Delete: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Permanently delete a bottle and its Wine prefix.")

        @Argument(help: "Bottle name or ID.")
        var name: String

        @Flag(help: "Delete without prompting for confirmation.")
        var yes = false

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: name)
            if !yes {
                writeStandardOutput("Delete \(bottle.name)? [y/N] ")
                let reply = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard reply == "y" || reply == "yes" else {
                    print("Deletion cancelled.")
                    return
                }
            }
            try await service.deleteBottle(id: bottle.id)
            print("Deleted \(bottle.name).")
        }
    }

    struct Set: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Update settings on an existing bottle.")

        @Argument(help: "Bottle name or ID.")
        var name: String

        @Option(help: "Graphics backend to use.")
        var graphics: GraphicsBackend?

        @Option(help: "Windows version reported to programs.")
        var windowsVersion: WindowsVersion?

        @Flag(inversion: .prefixedNo, help: "Enable or disable MSync.")
        var msync: Bool?

        @Flag(inversion: .prefixedNo, help: "Enable or disable ESync.")
        var esync: Bool?

        @Flag(inversion: .prefixedNo, help: "Enable or disable Retina mode.")
        var retina: Bool?

        @Flag(inversion: .prefixedNo, help: "Enable or disable the Metal HUD.")
        var hud: Bool?

        @Option(help: ArgumentHelp("Set a launch environment variable. Repeat for each entry.", valueName: "KEY=VALUE"))
        var env: [String] = []

        @Option(help: ArgumentHelp("Remove a launch environment variable. Repeat for each key.", valueName: "KEY"))
        var unsetEnv: [String] = []

        @Option(help: ArgumentHelp("Set a DLL override, for example d3d11=n,b. Repeat for each entry.", valueName: "name=mode"))
        var dll: [String] = []

        @Option(help: ArgumentHelp("Remove a DLL override. Repeat for each DLL.", valueName: "name"))
        var unsetDll: [String] = []

        func execute() async throws {
            let environment = try assignments(env, option: "--env", format: "KEY=VALUE")
            let dllOverrides = try assignments(dll, option: "--dll", format: "name=mode")
            let service = service
            if let graphics { try requireBackend(graphics, in: service) }
            let id = try service.bottle(named: name).id
            let bottle = try await service.updateBottle(id: id) { bottle in
                if let graphics { bottle.settings.graphics = graphics }
                if let windowsVersion { bottle.settings.windowsVersion = windowsVersion }
                if let msync { bottle.settings.msync = msync }
                if let esync { bottle.settings.esync = esync }
                if let retina { bottle.settings.retinaMode = retina }
                if let hud { bottle.settings.metalHUD = hud }

                bottle.settings.environment.merge(environment) { _, new in new }
                bottle.settings.dllOverrides.merge(dllOverrides) { _, new in new }
                for key in unsetEnv {
                    bottle.settings.environment.removeValue(forKey: key)
                }
                for name in unsetDll {
                    bottle.settings.dllOverrides.removeValue(forKey: name)
                }
            }
            print("Updated \(bottle.name).")
        }

        private func assignments(_ entries: [String], option: String, format: String) throws -> [String: String] {
            var result: [String: String] = [:]
            for entry in entries {
                guard let separator = entry.firstIndex(of: "="), separator != entry.startIndex else {
                    throw CommandError("\(option) expects \(format), got \(String(reflecting: entry)).")
                }
                let key = String(entry[..<separator])
                result[key] = String(entry[entry.index(after: separator)...])
            }
            return result
        }
    }
}
