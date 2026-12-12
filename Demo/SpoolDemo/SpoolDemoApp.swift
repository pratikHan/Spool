import Spool
import SwiftUI

@main
struct SpoolDemoApp: App {
    @State private var feed = FeedModel(videos: SampleVideo.all)

    var body: some Scene {
        WindowGroup {
            FeedView(feed: feed)
                .preferredColorScheme(.dark)
        }
    }
}
