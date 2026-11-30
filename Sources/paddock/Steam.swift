import ArgumentParser
import BottleKit

struct Steam: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Install Steam and launch the Steam client or a game.",
        subcommands: [Install.self, Launch.self, Games.self]
    )

    struct Install: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Install Steam in a bottle.")

        @Argument(help: "Bottle name or ID.")
        var bottle: String

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: bottle)
            let updated = try await withProgress { progress in
                try await service.installSteam(in: bottle, progress: progress)
            }
            print("Steam is installed in \(updated.name).")
        }
    }

    struct Launch: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Launch Steam, optionally opening a game by its app ID.")

        @Argument(help: "Bottle name or ID.")
        var bottle: String

        @Option(help: "Steam app ID to launch, as shown in the game's Steam store URL.")
        var app: Int?

        func execute() async throws {
            let service = service
            let bottle = try service.bottle(named: bottle)
            let program: any RunningProgram
            if let app {
                program = try await service.launchSteamGame(appID: app, in: bottle)
            } else {
                program = try await service.run(
                    KnownApps.steamWindowsPath,
                    arguments: KnownApps.steamDefaultArguments,
                    in: bottle
                )
            }
            try await streamOutput(of: program)
        }
    }
    struct Games: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "List installed Steam games and how their graphics suit the bottle.")

        @Argument(help: "Bottle name or ID.")
        var bottle: String

        func execute() async throws {
            let bottle = try service.bottle(named: bottle)
            let games = service.installedSteamGames(in: bottle)
            if games.isEmpty { print("No installed Steam games found in \(bottle.name).") }
            for game in games {
                let fit = game.compatibility(with: bottle.settings.graphics).summary
                print("\(game.appID)\t\(game.name)\t\(game.graphics.displayName)\t\(fit)")
            }
        }
    }
}
