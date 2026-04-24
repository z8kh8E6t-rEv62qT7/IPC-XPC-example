import Cocoa
import QuickLookUI
import SwiftUI

@objc(PreviewViewController)
final class PreviewViewController: NSViewController, QLPreviewingController {
    private let model = PreviewModel()

    override func loadView() {
        view = NSHostingView(rootView: PreviewView(model: model))
        preferredContentSize = NSSize(width: 560, height: 340)
    }

    func preparePreviewOfFile(at url: URL, completionHandler handler: @escaping (Error?) -> Void) {
        title = url.lastPathComponent
        model.configure(fileURL: url)
        handler(nil)
    }
}
