import Foundation

final class PreviewModel: ObservableObject {
    @Published var fileURL: URL?
    @Published var progress: Int = 0
    @Published var currentFile: String = ""
    @Published var finalMessage: String = ""
    @Published var isRunning: Bool = false

    private let brokerClient = BrokerClient()

    var fileName: String {
        fileURL?.lastPathComponent ?? "No file"
    }

    var filePath: String {
        fileURL?.path ?? ""
    }

    func configure(fileURL: URL) {
        self.fileURL = fileURL
        progress = 0
        currentFile = ""
        finalMessage = ""
        isRunning = false
        BrokerClient.logQuickLookEvent("prepare preview path=\(fileURL.path)")
    }

    func start() {
        guard !isRunning else { return }
        guard let fileURL else {
            finalMessage = "No preview file is available."
            return
        }

        isRunning = true
        progress = 0
        currentFile = "starting"
        finalMessage = ""

        brokerClient.startTask(
            filePath: fileURL.path,
            message: "button-click",
            progress: { [weak self] percent, fileName in
                self?.progress = percent.intValue
                self?.currentFile = fileName
            },
            completion: { [weak self] success, finalMessage in
                self?.isRunning = false
                if success.boolValue {
                    self?.progress = 100
                }
                self?.finalMessage = finalMessage
            }
        )
    }
}
