import ArgumentParser
import BottleKit

struct WineTool: ServiceCommand {
    static let configuration = CommandConfiguration(
        commandName: "tool",
        abstract: "Run a Wine tool inside a bottle.",
        usage: "paddock tool [--detach] <bottle> <tool> [--] [args ...]",
        discussion: """
            Arguments after the tool go to Wine. You can use `--` to mark the boundary.

            Examples
              paddock tool MyBottle reg query 'HKCU\\Software\\Wine'
              paddock tool MyBottle regedit -- /S settings.reg
            """
    )

    @Flag(help: "Print the log path and return immediately. Place before the tool.")
    var detach = false

    @Argument(help: "Bottle name or ID.")
    var bottle: String

    @Argument(help: "Wine tool to run, such as winecfg, regedit, taskmgr, control, or uninstaller.")
    var tool: String

    @Argument(parsing: .postTerminator, help: "Arguments to pass to the Wine tool.")
    var args: [String] = []

    func execute() async throws {
        let service = service
        let bottle = try service.bottle(named: bottle)
        if detach {
            print(try await service.runDetached(tool, arguments: args, in: bottle).path)
        } else {
            let program = try await service.run(tool, arguments: args, in: bottle)
            try await streamOutput(of: program)
        }
    }
}
