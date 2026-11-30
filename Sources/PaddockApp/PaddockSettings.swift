import BottleKit
import SwiftUI

struct PaddockSettings: View {
    @Bindable var model: AppModel

    var body: some View {
        TabView {
            engines
                .tabItem { Label("Engines", systemImage: "gearshape.2") }
            graphics
                .tabItem { Label("Graphics", systemImage: "display") }
            about
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 570, height: 380)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let progress = model.progress { TaskProgressView(progress: progress) }
        }
        .paddockError($model.settingsErrorMessage)
    }

    private var engines: some View {
        Form {
            Section("Wine Engines") {
                if model.engines.isEmpty {
                    Text("No engines are available.").foregroundStyle(.secondary)
                }
                ForEach(model.engines) { engine in
                    let installed = engine.installedRoot != nil
                    let inUse = model.bottles.contains { $0.settings.engineID == engine.id }
                    LabeledContent {
                        if installed {
                            Button("Remove") { model.removeEngine(engine.id) }
                                .disabled(model.isBusy || inUse)
                                .help(inUse ? "This engine is used by a bottle." : "Remove this engine")
                        } else {
                            Button("Install") { model.installEngine(engine.id) }
                                .disabled(model.isBusy)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(engine.displayName)
                            Text("\(engine.version) · \(installed ? "Installed" : "Available to download")")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var graphics: some View {
        Form {
            Section("Graphics Backends") {
                ForEach(GraphicsBackend.allCases) { backend in
                    let status = model.backendStatus[backend]
                    LabeledContent {
                        if backend == .dxmt && status?.available == false {
                            Button("Install") { model.installDXMT(reportsInSettings: true) }
                                .disabled(model.isBusy)
                        } else if let status {
                            Image(systemName: status.available ? "checkmark.circle" : "minus.circle")
                                .foregroundStyle(status.available ? Color.green : Color.secondary)
                                .accessibilityLabel(status.available ? "Available" : "Unavailable")
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(backend.displayName)
                            if let status {
                                Text(status.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            Section("D3DMetal") {
                Text("Place D3DMetal from Apple’s Game Porting Toolkit in the following folder inside Paddock’s data directory.")
                let directory = model.rootDirectory?.appendingPathComponent("components/d3dmetal", isDirectory: true)
                Text(directory?.path ?? "<root>/components/d3dmetal/")
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                Button("Check Availability") { model.checkGraphicsAvailability() }
                    .disabled(model.isBusy)
            }
        }
        .formStyle(.grouped)
    }

    private var about: some View {
        VStack(spacing: 10) {
            Image(systemName: "shippingbox.fill")
                .font(.system(size: 44))
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text("Paddock").font(.largeTitle.bold())
            Text("Run Windows programs on your Mac with Wine.")
                .foregroundStyle(.secondary)
            if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String {
                Text("Version \(version)").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
