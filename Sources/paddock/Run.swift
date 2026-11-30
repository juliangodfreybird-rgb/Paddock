import ArgumentParser
import BottleKit

struct Run: ServiceCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a Windows program inside a bottle.",
        usage: "paddock run [--detach] <bottle> <executable> [--] [args ...]",
        discussion: """
            Arguments after the executable go to the Windows program. You can use `--` to mark the boundary.

            Examples
              paddock run MyBottle game.exe --windowed
              paddock run --detach MyBottle game.exe -- --windowed
            """
    )

    @Flag(help: "Print the log path and return immediately. Place before the executable.")
    var detach = false

    @Argument(help: "Bottle name or ID.")
    var bottle: String

    @Argument(help: "macOS or Windows path to an executable, installer, or batch file.")
    var executable: String

    @Argument(parsing: .postTerminator, help: "Arguments to pass to the Windows program.")
    var args: [String] = []

    func execute() async throws {
        let service = service
        let bottle = try service.bottle(named: bottle)
        if detach {
            print(try await service.runDetached(executable, arguments: args, in: bottle).path)
        } else {
            let program = try await service.run(executable, arguments: args, in: bottle)
            try await streamOutput(of: program)
        }
    }
}
