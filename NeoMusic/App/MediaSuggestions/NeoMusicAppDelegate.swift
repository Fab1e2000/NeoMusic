import Foundation
import Intents
import UIKit

final class NeoMusicAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        NeteaseDownloadTransport.handleEvents(identifier: identifier, completion: completionHandler)
    }

    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        guard intent is INPlayMediaIntent else { return nil }
        return PlayMediaIntentHandler()
    }
}
