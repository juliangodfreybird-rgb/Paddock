import BottleKit
import SwiftUI

struct TaskProgressView: View {
    let progress: InstallProgress

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 14) {
                if let fraction = progress.fractionCompleted, fraction.isFinite {
                    Text(progress.phase).lineLimit(2)
                    Spacer(minLength: 12)
                    ProgressView(value: min(1, max(0, fraction)))
                        .frame(width: 160)
                        .accessibilityLabel(progress.phase)
                } else {
                    ProgressView().controlSize(.small)
                    Text(progress.phase).lineLimit(2)
                    Spacer()
                }
            }
            .font(.callout)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(.regularMaterial)
    }
}
