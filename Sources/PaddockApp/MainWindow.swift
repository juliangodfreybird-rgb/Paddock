import BottleKit
import SwiftUI

struct MainWindow: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow
    @ViewState private var editor: BottleEditor?
    @ViewState private var pendingDeletion: Bottle?

    var body: some View {
        NavigationSplitView {
            List(selection: $model.selection) {
                Section("Bottles") {
                    ForEach(model.bottles) { bottle in
                        Label {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(bottle.name).lineLimit(1)
                                Text(bottle.settings.graphics.shortName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "shippingbox")
                        }
                        .tag(bottle.id)
                        .contextMenu { bottleMenu(bottle) }
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 175, ideal: 215, max: 280)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        editor = .create
                    } label: {
                        Label("New Bottle", systemImage: "plus")
                    }
                    .help("New Bottle")
                    .disabled(model.isBusy)
                }
            }
        } detail: {
            if let bottle = model.selectedBottle {
                BottleDetail(model: model, bottle: bottle)
                    .id(bottle.id)
            } else if model.bottles.isEmpty {
                if model.isBusy && model.backendStatus.isEmpty {
                    Color.clear
                } else {
                    ContentUnavailableView {
                        Label("No Bottles Yet", systemImage: "shippingbox")
                    } description: {
                        Text("Create a bottle to give your Windows programs their own space.")
                    } actions: {
                        Button("Set up for Steam") { model.setupSteam() }
                            .buttonStyle(.borderedProminent)
                        Button("New Bottle…") { editor = .create }
                    }
                    .disabled(model.isBusy)
                }
            } else {
                ContentUnavailableView("Select a Bottle", systemImage: "sidebar.left")
            }
        }
        .navigationTitle("Paddock")
        .sheet(item: $editor) { BottleEditorSheet(model: model, editor: $0) }
        .confirmationDialog(
            "Delete \(pendingDeletion?.name ?? "bottle")?",
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { if !$0 { pendingDeletion = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDeletion
        ) { bottle in
            Button("Delete Bottle", role: .destructive) { model.delete(bottle) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The bottle’s Windows files and pinned programs will be permanently deleted.")
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let progress = model.progress { TaskProgressView(progress: progress) }
        }
        .onChange(of: model.pendingLogWindows, initial: true) {
            for id in model.takePendingLogWindows() {
                openWindow(id: "program-log", value: id)
            }
        }
        .paddockError($model.errorMessage)
    }

    @ViewBuilder
    private func bottleMenu(_ bottle: Bottle) -> some View {
        Button("Rename…") { editor = .rename(bottle) }
            .disabled(model.isBusy)
        Button("Clone…") { editor = .clone(bottle) }
            .disabled(model.isBusy)
        Button("Delete…", role: .destructive) { pendingDeletion = bottle }
            .disabled(model.isBusy)
        Divider()
        Button("Show in Finder") { model.revealBottle(bottle) }
    }
}

private enum BottleEditor: Identifiable {
    case create
    case rename(Bottle)
    case clone(Bottle)

    var id: String {
        switch self {
        case .create: "create"
        case .rename(let bottle): "rename-\(bottle.id)"
        case .clone(let bottle): "clone-\(bottle.id)"
        }
    }

    var title: String {
        switch self {
        case .create: "New Bottle"
        case .rename: "Rename Bottle"
        case .clone: "Clone Bottle"
        }
    }

    var action: String {
        switch self {
        case .create: "Create"
        case .rename: "Rename"
        case .clone: "Clone"
        }
    }

    var initialName: String {
        switch self {
        case .create: ""
        case .rename(let bottle): bottle.name
        case .clone(let bottle): "\(bottle.name) Copy"
        }
    }
}

private struct BottleEditorSheet: View {
    let model: AppModel
    let editor: BottleEditor
    @Environment(\.dismiss) private var dismiss
    @FocusState private var nameFocused: Bool
    @ViewState private var name: String
    @ViewState private var engineID: String
    @ViewState private var graphics: GraphicsBackend = .dxmt

    init(model: AppModel, editor: BottleEditor) {
        self.model = model
        self.editor = editor
        _name = State(initialValue: editor.initialName)
        _engineID = State(initialValue: model.defaultEngineID)
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var canSubmit: Bool {
        guard !model.isBusy, !cleanName.isEmpty else { return false }
        if case .create = editor {
            return !engineID.isEmpty && (graphics == .dxmt || model.backendStatus[graphics]?.available == true)
        }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(editor.title).font(.title2.bold())
            Form {
                TextField("Name", text: $name)
                    .focused($nameFocused)
                if case .create = editor {
                    if model.engines.isEmpty {
                        LabeledContent("Wine engine", value: "No engines available")
                    } else {
                        Picker("Wine engine", selection: $engineID) {
                            ForEach(model.engines) { engine in
                                Text(engine.installedRoot == nil ? "\(engine.displayName) (download)" : engine.displayName)
                                    .tag(engine.id)
                            }
                        }
                    }
                    GraphicsPicker(model: model, selection: $graphics, offersDXMTDownload: true)
                }
            }
            .formStyle(.columns)

            if case .create = editor, model.backendStatus[.dxmt]?.available == false {
                Text("Paddock downloads DXMT to initialize the new bottle.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(editor.action, action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear { nameFocused = true }
    }

    private func submit() {
        guard canSubmit else { return }
        switch editor {
        case .create: model.createBottle(name: cleanName, engineID: engineID, graphics: graphics)
        case .rename(let bottle): model.rename(bottle, to: cleanName)
        case .clone(let bottle): model.clone(bottle, as: cleanName)
        }
        dismiss()
    }
}

struct GraphicsPicker: View {
    let model: AppModel
    @Binding var selection: GraphicsBackend
    var offersDXMTDownload = false

    var body: some View {
        Picker("Graphics backend", selection: $selection) {
            ForEach(GraphicsBackend.allCases) { backend in
                let available = model.backendStatus[backend]?.available == true
                let canDownload = offersDXMTDownload && backend == .dxmt
                Text(optionTitle(backend, available: available, canDownload: canDownload))
                    .tag(backend)
                    .disabled(!available && !canDownload)
                    .help(model.backendStatus[backend]?.detail ?? "Availability has not been checked.")
            }
        }
        .pickerStyle(.menu)
        .help(model.backendStatus[selection]?.detail ?? "Availability has not been checked.")
    }

    private func optionTitle(_ backend: GraphicsBackend, available: Bool, canDownload: Bool) -> String {
        if available { return backend.displayName }
        return backend.displayName + (canDownload ? " · download" : " · unavailable")
    }
}

extension GraphicsBackend {
    var shortName: String {
        switch self {
        case .wined3d: "WineD3D"
        case .dxmt: "DXMT"
        case .d3dmetal: "D3DMetal"
        case .dxvk: "DXVK + MoltenVK"
        }
    }
}

extension View {
    func paddockError(_ message: Binding<String?>) -> some View {
        alert("Paddock", isPresented: Binding(
            get: { message.wrappedValue != nil },
            set: { if !$0 { message.wrappedValue = nil } }
        ), presenting: message.wrappedValue) { _ in
            Button("OK") { message.wrappedValue = nil }
        } message: { error in
            Text(error)
        }
    }
}
