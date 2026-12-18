import SwiftUI
import UIKit

/// The iOS share sheet for one file (`UIActivityViewController`). `onFinished` runs when it ends: shared, saved, or
/// closed. (`ShareLink` does not tell when it ends, so the file could not be deleted after it.)
struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    let onFinished: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        let onFinished = onFinished
        controller.completionWithItemsHandler = { _, _, _, _ in
            Task { @MainActor in onFinished() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
