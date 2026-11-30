import ArgumentParser
import BottleKit
import Darwin
import Foundation
import os

protocol ServiceCommand: AsyncParsableCommand {
    func execute() async throws
}

extension ServiceCommand {
    var service: any PaddockService { Paddock.makeService() }

    func run() async throws {
        do {
            try await execute()
        } catch let code as ExitCode {
            throw code
        } catch {
            writeStandardError("error: \(error.localizedDescription)\n")
            throw ExitCode.failure
        }
    }
}

struct CommandError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) {
        self.message = message
    }
}

func writeStandardError(_ message: String) {
    FileHandle.standardError.write(Data(message.utf8))
}

func writeStandardOutput(_ message: String) {
    FileHandle.standardOutput.write(Data(message.utf8))
}

func printTable(_ headings: [String], rows: [[String]]) {
    let widths = headings.indices.map { column in
        rows.reduce(headings[column].count) { max($0, $1[column].count) }
    }
    for row in [headings] + rows {
        print(row.enumerated().map { column, value in
            guard column < widths.count - 1 else { return value }
            return value + String(repeating: " ", count: widths[column] - value.count + 2)
        }.joined())
    }
}

func yesNo(_ value: Bool) -> String {
    value ? "yes" : "no"
}

func requireBackend(_ backend: GraphicsBackend, in service: any PaddockService) throws {
    let status = service.backendStatus(backend)
    guard status.available else {
        throw PaddockError.backendUnavailable(backend, reason: status.detail)
    }
}

func withProgress<T>(
    _ operation: (@escaping @Sendable (InstallProgress) -> Void) async throws -> T
) async rethrows -> T {
    let printer = ProgressPrinter()
    defer { printer.finish() }
    return try await operation { printer.update($0) }
}

private struct ProgressPrinter {
    private struct State {
        var phase: String?
        var milestone: Int?
        var finished = false
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let isTerminal = isatty(STDERR_FILENO) == 1

    func update(_ progress: InstallProgress) {
        state.withLock { state in
            guard !state.finished else { return }
            let line: String
            let milestone: Int?
            if let fraction = progress.fractionCompleted, fraction.isFinite {
                let percent = Int(min(max(fraction, 0), 1) * 100)
                let filled = percent / 10
                milestone = filled
                let bar = String(repeating: "#", count: filled)
                    + String(repeating: "-", count: 10 - filled)
                line = "[\(progress.phase)] \(bar) \(percent)%"
            } else {
                milestone = nil
                line = "[\(progress.phase)]"
            }
            let phaseChanged = state.phase != progress.phase
            if isTerminal {
                var size = winsize()
                let width = ioctl(STDERR_FILENO, TIOCGWINSZ, &size) == 0 && size.ws_col > 0
                    ? Int(size.ws_col) : 80
                let prefix = phaseChanged && state.phase != nil ? "\n" : "\r\u{1B}[2K"
                writeStandardError(prefix + String(line.prefix(width)))
            } else {
                guard phaseChanged || (milestone ?? -1) > (state.milestone ?? -1) else { return }
                writeStandardError(line + "\n")
            }
            state.phase = progress.phase
            state.milestone = milestone
        }
    }

    func finish() {
        state.withLock { state in
            state.finished = true
            if isTerminal && state.phase != nil {
                writeStandardError("\n")
            }
        }
    }
}

func defaultEngine(in service: any PaddockService) async throws -> EngineDescriptor {
    guard let engine = try await service.availableEngines().first else {
        throw CommandError("No Wine engines are available in the catalog.")
    }
    return engine
}

func streamOutput(of program: any RunningProgram) async throws {
    let code = await withTaskGroup(of: Void.self) { tasks in
        tasks.addTask {
            for await line in program.output {
                guard !Task.isCancelled else { break }
                let message = line.text.hasSuffix("\n") ? line.text : line.text + "\n"
                switch line.stream {
                case .stderr:
                    writeStandardError(message)
                case .stdout, .paddock:
                    writeStandardOutput(message)
                }
            }
        }

        let code = await program.waitUntilExit()
        tasks.addTask { try? await Task.sleep(for: .seconds(1)) }
        await tasks.next()
        tasks.cancelAll()
        return code
    }
    try checkExitCode(code)
}

func checkExitCode(_ code: Int32) throws {
    if code != 0 {
        throw ExitCode(code)
    }
}
