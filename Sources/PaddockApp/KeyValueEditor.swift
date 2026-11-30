import SwiftUI

struct KeyValueEditor: View {
    let entries: [String: String]
    let keyLabel: String
    let valueLabel: String
    let change: (@escaping @Sendable (inout [String: String]) -> Void) -> Void
    @ViewState private var draft: Draft?

    private struct Row: Identifiable {
        let key: String
        let value: String
        var id: String { key }
    }

    private struct Draft: Identifiable {
        let id = UUID()
        let originalKey: String?
        var key = ""
        var value = ""
    }

    private var rows: [Row] {
        entries.map { Row(key: $0.key, value: $0.value) }
            .sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if entries.isEmpty {
                Text("No entries").foregroundStyle(.secondary)
            } else {
                Table(rows) {
                    TableColumn(keyLabel) { Text($0.key).textSelection(.enabled) }
                    TableColumn(valueLabel) { Text($0.value).textSelection(.enabled) }
                    TableColumn("Actions") { row in
                        HStack(spacing: 12) {
                            Button {
                                draft = Draft(originalKey: row.key, key: row.key, value: row.value)
                            } label: {
                                Label("Edit \(row.key)", systemImage: "pencil").labelStyle(.iconOnly)
                            }
                            .help("Edit \(row.key)")
                            Button {
                                change { $0.removeValue(forKey: row.key) }
                            } label: {
                                Label("Remove \(row.key)", systemImage: "minus.circle").labelStyle(.iconOnly)
                            }
                            .help("Remove \(row.key)")
                        }
                        .buttonStyle(.borderless)
                    }
                    .width(68)
                }
                .frame(height: min(210, CGFloat(38 + rows.count * 24)))
            }
            Button("Add Entry…", systemImage: "plus") { draft = Draft(originalKey: nil) }
        }
        .padding(.vertical, 4)
        .sheet(item: $draft) { initial in
            EntrySheet(
                initial: initial, existingKeys: Set(entries.keys),
                keyLabel: keyLabel, valueLabel: valueLabel
            ) { key, value in
                change { entries in
                    if let originalKey = initial.originalKey { entries.removeValue(forKey: originalKey) }
                    entries[key] = value
                }
            }
        }
    }

    private struct EntrySheet: View {
        @Environment(\.dismiss) private var dismiss
        @FocusState private var keyFocused: Bool
        @ViewState private var entry: Draft
        let existingKeys: Set<String>
        let keyLabel: String
        let valueLabel: String
        let save: (String, String) -> Void

        init(
            initial: Draft, existingKeys: Set<String>, keyLabel: String, valueLabel: String,
            save: @escaping (String, String) -> Void
        ) {
            _entry = State(initialValue: initial)
            self.existingKeys = existingKeys
            self.keyLabel = keyLabel
            self.valueLabel = valueLabel
            self.save = save
        }

        private var key: String { entry.key.trimmingCharacters(in: .whitespacesAndNewlines) }
        private var isDuplicate: Bool { entry.originalKey != key && existingKeys.contains(key) }

        var body: some View {
            VStack(alignment: .leading, spacing: 16) {
                Text(entry.originalKey == nil ? "Add Entry" : "Edit Entry").font(.title2.bold())
                Form {
                    TextField(keyLabel, text: $entry.key).focused($keyFocused)
                    TextField(valueLabel, text: $entry.value)
                }
                .formStyle(.columns)
                if isDuplicate {
                    Text("An entry with this name already exists.")
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Save") {
                        save(key, entry.value)
                        dismiss()
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(key.isEmpty || isDuplicate)
                }
            }
            .padding(24)
            .frame(width: 390)
            .onAppear { keyFocused = true }
        }
    }
}
