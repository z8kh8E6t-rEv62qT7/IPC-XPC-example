import SwiftUI

struct PreviewView: View {
    @ObservedObject var model: PreviewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.fileName)
                    .font(.title2.weight(.semibold))
                    .lineLimit(2)
                Text(model.filePath)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }

            ProgressView(value: Double(model.progress), total: 100)
                .progressViewStyle(.linear)

            HStack(spacing: 12) {
                Button {
                    model.start()
                } label: {
                    Label(model.isRunning ? "Running" : "Send", systemImage: model.isRunning ? "hourglass" : "paperplane")
                }
                .disabled(model.isRunning || model.fileURL == nil)
                .keyboardShortcut(.defaultAction)

                Text("\(model.progress)%")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(model.currentFile.isEmpty ? "Idle" : model.currentFile)
                    .font(.system(.body, design: .monospaced))
                    .lineLimit(2)

                if !model.finalMessage.isEmpty {
                    Text(model.finalMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(4)
                        .textSelection(.enabled)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(24)
        .frame(minWidth: 520, minHeight: 300)
    }
}
