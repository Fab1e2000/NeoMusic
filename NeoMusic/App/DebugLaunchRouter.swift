#if DEBUG
import SwiftUI

@MainActor
enum DebugLaunchRouter {
    static func argument(_ key: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: key) else { return nil }
        return arguments.dropFirst(index + 1).first
    }

    static var isPreviewLaunch: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        let directPreviews = [
            "-smokeJourney",
            "-frontendReviewPreview",
            "-libraryArtistsPreview",
            "-searchPreview",
            "-downloadsPreview",
            "-homeFeedPreview"
        ]
        return directPreviews.contains(where: arguments.contains)
            || homePreviewMode != nil
            || onlinePreviewPage != nil
            || accountPreviewState != nil
    }

    @ViewBuilder
    static func previewRoot(account: NeteaseAccount) -> some View {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-smokeJourney") {
            SmokeJourneyPreview().environment(account)
        } else if arguments.contains("-frontendReviewPreview") {
            FrontendReviewPreview().environment(account)
        } else if let index = arguments.firstIndex(of: "-libraryArtistsPreview") {
            let scene = arguments.dropFirst(index + 1).first.flatMap(LibraryArtistsPreview.Scene.init(rawValue:))
            LibraryArtistsPreview(scene: scene ?? .artistsList)
        } else if arguments.contains("-searchPreview") {
            SearchPreviewRoot().environment(account)
        } else if arguments.contains("-downloadsPreview") {
            DownloadsPreview()
        } else if arguments.contains("-homeFeedPreview") {
            HomeFeedPreview().environment(account)
        } else if let mode = homePreviewMode {
            HomeRecommendationPreview(mode: mode)
                .environment(account)
        } else if let page = onlinePreviewPage {
            if page == "quality" {
                OnlineLibraryPreviewRoot()
            } else {
                OnlineLibraryShellPreview(initialPage: page).environment(account)
            }
        } else if let state = accountPreviewState {
            AccountPreviewRoot(state: state)
        }
    }

    private static var homePreviewMode: HomeRecommendationPreview.Mode? {
        argument("-homeRecommendationPreview").flatMap(HomeRecommendationPreview.Mode.init(rawValue:))
    }

    private static var onlinePreviewPage: String? {
        guard let page = argument("-onlineLibraryPreview") else { return nil }
        return ["playlists", "favorites", "detail", "queue", "quality"].contains(page) ? page : nil
    }

    private static var accountPreviewState: String? {
        guard let state = argument("-neteaseAccountPreview") else { return nil }
        return ["signed-out", "signed-in", "settings"].contains(state) ? state : nil
    }
}
#endif
