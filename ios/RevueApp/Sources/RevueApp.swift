import SwiftUI
import UIKit

@main
struct RevueApp: App {
    var body: some Scene {
        WindowGroup {
            RootReviewContainer()
                .ignoresSafeArea()
        }
    }
}

private struct RootReviewContainer: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> ReviewShellViewController {
        ReviewShellViewController()
    }

    func updateUIViewController(_ uiViewController: ReviewShellViewController, context: Context) {}
}
