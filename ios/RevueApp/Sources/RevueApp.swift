import SwiftUI

@main
struct RevueApp: App {
    init() {
        LegacyWhisperStorageCleanup.purgeIfNeeded()
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
        }
    }
}
