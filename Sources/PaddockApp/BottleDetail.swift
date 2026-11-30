import AppKit
import BottleKit
import SwiftUI
import UniformTypeIdentifiers

struct BottleDetail: View {
    let model: AppModel
    let bottle: Bottle
    @ViewState private var selectedFile: URL?

    var body: some View {
        Form {
            Section {
                HStack(spacing: 14) {
                    Image(systemName: "shippingbox.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(bottle.name).font(.largeTitle.bold())
                        Text("\(engineName) · \(bottle.settings.windowsVersion.displayName)")
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 8)
            }

            if model.isSteamInstalled(in: bottle) {
                gamesSection
            }

            Section("Programs") {
                if bottle.programs.isEmpty {
                    Text("Run a Windows program to pin it here.")
                        .foregroundStyle(.secondary)
                }
                ForEach(bottle.programs) { program in
                    LabeledContent {
                        Button("Run") { model.launch(program, in: bottle) }
                            .accessibilityLabel("Run \(program.name)")
                            .disabled(model.isBusy)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(program.name)
                                Text(program.windowsPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            .help(program.windowsPath)
                        } icon: {
                            Image(systemName: "app")
                        }
                    }
                }
            }

            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 165), alignment: .leading)], alignment: .leading, spacing: 8) {
                    Button("Run Program…", systemImage: "play", action: chooseExecutable)
                        .disabled(model.isBusy)
                    if !model.isSteamInstalled(in: bottle) {
                        Button("Install Steam", systemImage: "arrow.down.circle") { model.setupSteam(in: bottle) }
                            .disabled(model.isBusy)
                    }
                    Button("Open C: Drive", systemImage: "folder") { model.openDrive(in: bottle) }
                    Button("Wine Config", systemImage: "gearshape") { model.runWineTool("winecfg", in: bottle) }
                        .disabled(model.isBusy)
                    Button("Registry Editor", systemImage: "list.bullet.rectangle") { model.runWineTool("regedit", in: bottle) }
                        .disabled(model.isBusy)
                    Button("Task Manager", systemImage: "chart.bar.xaxis") { model.runWineTool("taskmgr", in: bottle) }
                        .disabled(model.isBusy)
                    Button("Stop All", systemImage: "stop.circle") { model.stopAll(in: bottle) }
                }
                .padding(.vertical, 4)
            }

            Section("Settings") {
                GraphicsPicker(model: model, selection: Binding(
                    get: { bottle.settings.graphics },
                    set: { backend in
                        guard model.backendStatus[backend]?.available == true else { return }
                        model.updateSettings(in: bottle) { $0.graphics = backend }
                    }
                ))
                if model.backendStatus[.dxmt]?.available == false {
                    LabeledContent("DXMT") {
                        Button("Install") { model.installDXMT() }
                    }
                    .help(model.backendStatus[.dxmt]?.detail ?? "")
                }
                Picker("Windows version", selection: setting(\.windowsVersion)) {
                    ForEach(WindowsVersion.allCases, id: \.self) { version in
                        Text(version.displayName).tag(version)
                    }
                }
                Toggle("MSync", isOn: setting(\.msync))
                Toggle("ESync", isOn: setting(\.esync))
                Toggle("Retina mode", isOn: setting(\.retinaMode))
                Toggle("Metal performance HUD", isOn: setting(\.metalHUD))
            }
            .disabled(model.isBusy)

            Section("Environment Variables") {
                KeyValueEditor(entries: bottle.settings.environment, keyLabel: "Variable", valueLabel: "Value") { edit in
                    model.updateSettings(in: bottle, debounce: true) { edit(&$0.environment) }
                }
            }
            .disabled(model.isBusy)

            Section("DLL Overrides") {
                KeyValueEditor(entries: bottle.settings.dllOverrides, keyLabel: "DLL", valueLabel: "Load order") { edit in
                    model.updateSettings(in: bottle, debounce: true) { edit(&$0.dllOverrides) }
                }
            }
            .disabled(model.isBusy)
        }
        .formStyle(.grouped)
        .alert("Pin this program?", isPresented: Binding(
            get: { selectedFile != nil },
            set: { if !$0 { selectedFile = nil } }
        ), presenting: selectedFile) { url in
            Button("Run and Pin") { model.launchFile(url, pin: true, in: bottle) }
            Button("Run Once") { model.launchFile(url, pin: false, in: bottle) }
            Button("Cancel", role: .cancel) {}
        } message: { url in
            Text("Keep \(url.lastPathComponent) in this bottle’s Programs list.")
        }
    }

    private var gamesSection: some View {
        Section {
            if let games = model.steamGames[bottle.id] {
                if games.isEmpty {
                    Text("No installed Steam games found. Install games in Steam, then refresh.")
                        .foregroundStyle(.secondary)
                }
                ForEach(games) { game in
                    LabeledContent {
                        HStack {
                            Button("Play") { model.play(game, in: bottle) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityLabel("Play \(game.name)")
                            Button("Add to Dock", systemImage: "dock.rectangle") { model.addToDock(game, in: bottle) }
                                .buttonStyle(.bordered)
                                .help("Create a \(game.name) app in ~/Applications/Paddock Games that you can drag to the Dock")
                        }
                        .disabled(model.isBusy)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(game.name)
                            Text(game.graphics.displayName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            compatibilityIndicator(for: game.compatibility(with: bottle.settings.graphics))
                                .font(.caption)
                        }
                    }
                }
            }
        } header: {
            HStack {
                Text("Games")
                Spacer()
                Button("Refresh Games", systemImage: "arrow.clockwise") { model.refreshGames(in: bottle) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Refresh Games")
            }
        }
        .task(id: bottle.id) { model.refreshGames(in: bottle) }
    }

    @ViewBuilder
    private func compatibilityIndicator(for compatibility: GameCompatibility) -> some View {
        switch compatibility {
        case .good:
            Label("Compatible", systemImage: "checkmark.circle")
                .labelStyle(.iconOnly)
                .foregroundStyle(.green)
                .help(compatibility.summary)
        case .slower(let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange)
        case .unsupported(let message):
            Label(message, systemImage: "xmark.octagon")
                .foregroundStyle(.red)
        case .unknown:
            Label("Compatibility unknown", systemImage: "questionmark.circle")
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .help(compatibility.summary)
        }
    }

    private var engineName: String {
        model.engines.first { $0.id == bottle.settings.engineID }?.displayName ?? bottle.settings.engineID
    }

    private func setting<Value: Sendable>(
        _ keyPath: WritableKeyPath<BottleSettings, Value> & Sendable
    ) -> Binding<Value> {
        Binding(get: { bottle.settings[keyPath: keyPath] }, set: { value in
            model.updateSettings(in: bottle) { $0[keyPath: keyPath] = value }
        })
    }

    private func chooseExecutable() {
        Task { @MainActor in
            let panel = NSOpenPanel()
            panel.title = "Choose a Windows Program"
            panel.prompt = "Choose"
            panel.canChooseDirectories = false
            panel.allowsMultipleSelection = false
            let extensions = ["exe", "msi", "bat"]
            panel.allowedContentTypes = extensions.compactMap { UTType(filenameExtension: $0) }
            guard await panel.begin() == .OK, let url = panel.url else { return }
            guard extensions.contains(url.pathExtension.lowercased()) else {
                model.errorMessage = "Choose a file ending in .exe, .msi, or .bat."
                return
            }
            selectedFile = url
        }
    }
}

private extension WindowsVersion {
    var displayName: String {
        switch self {
        case .win7: "Windows 7"
        case .win8: "Windows 8"
        case .win81: "Windows 8.1"
        case .win10: "Windows 10"
        case .win11: "Windows 11"
        }
    }
}
