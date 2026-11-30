import ArgumentParser
import BottleKit

struct Graphics: ParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Inspect and install graphics backends.",
        subcommands: [Status.self, Install.self]
    )

    struct Status: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Show availability and details for each graphics backend.")

        func execute() async throws {
            let service = service
            let rows = GraphicsBackend.allCases.map { backend in
                let status = service.backendStatus(backend)
                return [backend.rawValue, yesNo(status.available), status.detail]
            }
            printTable(["BACKEND", "AVAILABLE", "DETAIL"], rows: rows)
        }
    }

    struct Install: ServiceCommand {
        static let configuration = CommandConfiguration(abstract: "Install the components for a graphics backend.")

        @Argument(help: "Graphics backend to install.")
        var backend: GraphicsBackend

        func execute() async throws {
            let service = service
            try await withProgress { progress in
                try await service.installBackendComponents(backend, progress: progress)
            }
            print("Installed components for \(backend.rawValue).")
        }
    }
}
