import AppKit
import BottleKit
import CoreFoundation
import SwiftUI

// Select the property wrapper when the SDK also declares a State macro.
typealias ViewState<Value> = SwiftUI.State<Value>

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static let service: any PaddockService = ProcessInfo.processInfo.environment["PADDOCK_FAKE"] == "1"
        ? PreviewPaddockService() : Paddock.makeService()
    private var terminationStarted = false
    private var terminationReplied = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if terminationReplied { return .terminateNow }
        guard !terminationStarted else { return .terminateLater }
        terminationStarted = true

        let service = Self.service
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(30)) {
            self.scheduleTerminationReply()
        }
        Task.detached {
            await service.shutdownSteam()
            self.scheduleTerminationReply()
        }
        return .terminateLater
    }

    private nonisolated func scheduleTerminationReply() {
        // AppKit can run a modal loop while waiting for the reply.
        let loop = CFRunLoopGetMain()
        let modes = [RunLoop.Mode.default.rawValue, RunLoop.Mode.modalPanel.rawValue]
        CFRunLoopPerformBlock(loop, modes as CFArray) {
            MainActor.assumeIsolated {
                guard !self.terminationReplied else { return }
                self.terminationReplied = true
                NSApp.reply(toApplicationShouldTerminate: true)
            }
        }
        CFRunLoopWakeUp(loop)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
}

@main
struct PaddockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ViewState private var model: AppModel

    init() {
        _model = State(initialValue: AppModel(service: AppDelegate.service))
    }

    var body: some Scene {
        WindowGroup("Paddock", id: "main") {
            MainWindow(model: model)
                .frame(minWidth: 820, minHeight: 620)
                .task { model.loadIfNeeded() }
                .onOpenURL { model.handleOpenURL($0) }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                    model.refreshSteamStatus()
                }
        }
        .defaultSize(width: 1040, height: 760)
        .handlesExternalEvents(matching: ["*"])

        WindowGroup("Program Log", id: "program-log", for: UUID.self) { $id in
            if let id, let session = model.logSessions[id] {
                LogWindow(session: session)
                    .onDisappear { model.closeLogWindow(id) }
            } else {
                ContentUnavailableView("Log Session Unavailable", systemImage: "doc.text")
            }
        }
        .defaultSize(width: 720, height: 430)
        .handlesExternalEvents(matching: [])

        Settings {
            PaddockSettings(model: model)
                .task { model.loadIfNeeded() }
        }
    }
}
