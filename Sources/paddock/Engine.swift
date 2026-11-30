import ArgumentParser
import BottleKit
import Darwin
import Foundation

struct Engine: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List, install, and remove Wine engines.",
        subcommands: [List.self, Install.self, Remove.self]
    )

    struct List: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "List the Wine engine catalog and installation status.")

        func execute() async throws {
            let engines = try await service.availableEngines()
            printTable(["ID", "VERSION", "INSTALLED"], rows: engines.map {
                [$0.id, $0.version, yesNo($0.installedRoot != nil)]
            })
        }
    }

    struct Install: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Install a Wine engine from the catalog.")

        @Argument(help: "Engine ID. Defaults to the first engine in the catalog.")
        var id: String?

        func execute() async throws {
            let service = service
            let engineID: String
            if let id {
                engineID = id
            } else {
                engineID = try await defaultEngine(in: service).id
            }
            let engine = try await withProgress { progress in
                try await service.installEngine(id: engineID, progress: progress)
            }
            print("Installed \(engine.id).")
        }
    }

    struct Remove: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Remove an installed Wine engine.")

        @Argument(help: "ID of the engine to remove.")
        var id: String

        @Flag(help: "Remove without prompting for confirmation.")
        var yes = false

        func execute() async throws {
            if !yes {
                guard isatty(STDIN_FILENO) == 1 else {
                    throw CommandError("Pass --yes to confirm removal of \(id) without an interactive terminal.")
                }
                writeStandardError("Remove \(id)? [y/N] ")
                let reply = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard reply == "y" || reply == "yes" else {
                    print("Removal cancelled.")
                    return
                }
            }
            try service.removeEngine(id: id)
            print("Removed \(id).")
        }
    }
}
