import AppKit
import BottleKit
import SwiftUI

struct LogWindow: View {
    let session: LogSession

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView([.vertical, .horizontal]) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(session.lineIDs, id: \.self) { id in
                            if let line = session.line(at: id) {
                                Text(verbatim: line.text.isEmpty ? " " : line.text)
                                    .foregroundStyle(lineColor(line.stream))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(14)
                }
                .defaultScrollAnchor(.bottom)
                .onChange(of: session.lineCount, initial: true) {
                    proxy.scrollTo("end", anchor: .bottomLeading)
                }
            }

            Divider()

            HStack {
                Group {
                    if let exitCode = session.exitCode {
                        Label("Exited with code \(exitCode)", systemImage: "stop.circle")
                    } else {
                        Label("Running", systemImage: "play.circle")
                    }
                }
                .foregroundStyle(.secondary)
                Spacer()
                Button("Reveal Log File", systemImage: "folder") {
                    NSWorkspace.shared.activateFileViewerSelecting([session.process.logFile])
                }
                Button("Stop", systemImage: "stop.fill") { session.process.terminate() }
                    .disabled(session.exitCode != nil)
            }
            .padding(12)
        }
        .navigationTitle("\(session.title) Log")
        .frame(minWidth: 485, minHeight: 280)
    }

    private func lineColor(_ stream: LogLine.Stream) -> Color {
        switch stream {
        case .stdout: .primary
        case .stderr: .orange
        case .paddock: .secondary
        }
    }
}
