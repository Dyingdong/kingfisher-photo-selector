import SwiftUI

@main
struct KingfisherPhotoSelectorApp: App {
    @NSApplicationDelegateAdaptor(ComparisonQuitDelegate.self) private var comparisonQuit

    var body: some Scene {
        WindowGroup("Kingfisher-PhotoSelector") {
            ComparisonHome()
        }
        .defaultSize(width: 1060, height: 740)
    }
}
