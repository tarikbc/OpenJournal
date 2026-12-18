import SwiftUI
import UIKit

/// The iOS share sheet for one file (`UIActivityViewController`). `onFinished` runs when it ends: shared, saved, or
/// closed; not when a target is cancelled and the sheet stays. (`ShareLink` does not tell when it ends, so the file
/// could not be deleted after it.)
struct ActivityView: UIViewControllerRepresentable {
    let url: URL
    let onFinished: @MainActor @Sendable () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        let onFinished = onFinished
        // A target that was opened and then cancelled (Save to Files, Cancel) leaves the share sheet up: the export
        // ends only when something was shared or saved, or the sheet itself closed.
        controller.completionWithItemsHandler = { activityType, completed, _, _ in
            guard completed || activityType == nil else { return }
            Task { @MainActor in onFinished() }
        }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
