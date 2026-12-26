#if DEBUG
import SwiftUI
import AVFoundation

@MainActor
enum DebugLaunchRouter {
    static func argument(_ key: String) -> String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: key) else { return nil }
        return arguments.dropFirst(index + 1).first
    }

    #if targetEnvironment(simulator)
    static func playbackTestContainer() -> AppContainer? {
        guard ProcessInfo.processInfo.arguments.contains("-uiTestLocalPlayback") else { return nil }
        let root = URL.temporaryDirectory.appending(path: "NeoMusicPlaybackUITest")
        let documents = root.appending(path: "Documents")
        let music = AppStoragePaths.musicDirectory(in: documents)
        do {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
            let format = AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16000)!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].initialize(repeating: 0, count: Int(buffer.frameLength))
            let file = try AVAudioFile(forWriting: music.appending(path: "PlaybackProbe.wav"), settings: format.settings)
            for _ in 0..<60 { try file.write(from: buffer) }
        } catch {
            fatalError("Cannot prepare playback UI test: \(error)")
        }
        return AppContainer(documents: documents, store: root.appending(path: "Library"))
    }
    #endif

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
