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
        onlinePreviewPage != nil
            || accountPreviewState != nil
    }

    @ViewBuilder
    static func previewRoot(account: NeteaseAccount) -> some View {
        if onlinePreviewPage == "quality" {
            OnlineLibraryPreviewRoot()
        } else if let state = accountPreviewState {
            AccountPreviewRoot(state: state)
        }
    }

    private static var onlinePreviewPage: String? {
        guard let page = argument("-onlineLibraryPreview") else { return nil }
        return page == "quality" ? page : nil
    }

    private static var accountPreviewState: String? {
        guard let state = argument("-neteaseAccountPreview") else { return nil }
        return ["signed-out", "signed-in", "settings"].contains(state) ? state : nil
    }
}
#endif
