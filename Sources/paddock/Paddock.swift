import ArgumentParser
import BottleKit

@main
struct PaddockCLI: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "paddock",
        abstract: "Manage Wine engines and bottles, and run Windows programs on macOS.",
        subcommands: [
            Engine.self, BottleCommand.self, Graphics.self, Run.self,
            WineTool.self, Stop.self, Steam.self,
        ]
    )

    static func main() async {
        await main(passthroughArguments(Array(CommandLine.arguments.dropFirst())))
    }

    private static func passthroughArguments(_ arguments: [String]) -> [String] {
        guard let command = arguments.first, command == "run" || command == "tool" else {
            return arguments
        }
        // Put the terminator at the executable boundary so Paddock's options
        // are parsed only before it, even when the caller omits the separator.
        var operandCount = 0
        for index in arguments.indices.dropFirst() {
            let argument = arguments[index]
            if argument == "--" { return arguments }
            if argument.hasPrefix("-") && argument != "-" { continue }
            operandCount += 1
            if operandCount == 2 {
                let boundary = index + 1
                guard boundary < arguments.count, arguments[boundary] != "--" else { return arguments }
                var terminated = arguments
                terminated.insert("--", at: boundary)
                return terminated
            }
        }
        return arguments
    }
}

extension BottleKit.GraphicsBackend: ArgumentParser.ExpressibleByArgument {}
extension BottleKit.WindowsVersion: ArgumentParser.ExpressibleByArgument {}
