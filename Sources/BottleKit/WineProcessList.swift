import Foundation

/// The Windows processes running in a bottle, read from `tasklist`.
struct WineProcessList {
    static let arguments = ["tasklist", "/fo", "csv", "/nh"]
    let images: Set<String>
    var steamRunning: Bool { images.contains("steam.exe") }
    var steamReady: Bool { steamRunning && images.contains(KnownApps.steamWebHelperRealName) }

    static func read(from program: any RunningProgram) async throws -> Self {
        let result = try await program.collectCommandOutput()
        guard result.code == 0 else {
            throw PaddockError.processFailed(command: "tasklist", exitCode: result.code, logFile: program.logFile)
        }
        let images = Set(result.lines.compactMap { line -> String? in
            guard line.stream == .stdout, line.text.first == "\"" else { return nil }
            return line.text.split(separator: "\"", omittingEmptySubsequences: false).dropFirst().first?.lowercased()
        })
        return Self(images: images)
    }
}
