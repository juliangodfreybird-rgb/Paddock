import ArgumentParser
import BottleKit

struct Stop: ServiceCommand {
    static let configuration = CommandConfiguration(
        abstract: "Stop all processes running in a bottle."
    )

    @Argument(help: "Bottle name or ID.")
    var bottle: String

    func execute() async throws {
        let service = service
        let bottle = try service.bottle(named: bottle)
        try await service.stopAll(in: bottle)
    }
}
