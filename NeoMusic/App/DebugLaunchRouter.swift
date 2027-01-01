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
        let autoMix = ProcessInfo.processInfo.arguments.contains("-uiTestAutoMix")
        let root = URL.temporaryDirectory.appending(path: "NeoMusicPlaybackUITest")
        let documents = root.appending(path: "Documents")
        let music = AppStoragePaths.musicDirectory(in: documents)
        do {
            if FileManager.default.fileExists(atPath: root.path) {
                try FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: music, withIntermediateDirectories: true)
            let format = AVAudioFormat(standardFormatWithSampleRate: autoMix ? 44100 : 16000, channels: 1)!
            let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate))!
            buffer.frameLength = buffer.frameCapacity
            buffer.floatChannelData![0].initialize(repeating: 0, count: Int(buffer.frameLength))
            let file = try AVAudioFile(forWriting: music.appending(path: "PlaybackProbe.wav"), settings: format.settings)
            for _ in 0..<60 { try file.write(from: buffer) }
            file.close()
            if autoMix {
                let next = try AVAudioFile(forWriting: music.appending(path: "QueueDestination.wav"), settings: format.settings)
                for _ in 0..<90 { try next.write(from: buffer) }
                next.close()
                let lines = stride(from: 0, to: 90, by: 4).map {
                    String(format: "[%02d:%02d.00]Destination %d", $0 / 60, $0 % 60, $0)
                }
                try lines.joined(separator: "\n").write(to: music.appending(path: "QueueDestination.lrc"),
                                                       atomically: true, encoding: .utf8)
            }
            let original = (0..<10).map { String(format: "[00:%02d.00]Player preview %d", $0 * 6, $0) }.joined(separator: "\n")
            let translation = (0..<10).map { String(format: "[00:%02d.00]播放器预览 %d", $0 * 6, $0) }.joined(separator: "\n")
            let lyrics = LyricsDocument.storedText(original: original, translation: translation)
            try lyrics.write(to: music.appending(path: "PlaybackProbe.lrc"), atomically: true, encoding: .utf8)
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
            let cover = renderer.image { ctx in
                UIColor(red: 0.85, green: 0.42, blue: 0.16, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
                UIColor(red: 0.28, green: 0.48, blue: 0.82, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 24))
            }
            if let png = cover.pngData() {
                try png.write(to: music.appending(path: "cover.png"), options: .atomic)
            }
        } catch {
            fatalError("Cannot prepare playback UI test: \(error)")
        }
        if autoMix {
            // Fix only the plan. Both decks, pitch processing, promotion and lyrics use the real playback path.
            let player = NowPlayingModel(queue: [], currentIndex: 0, isPlaying: false, elapsed: 0) {
                let backend = PlaybackAudioBackend { _, _, _, _, _ in
                    AutoMixTransitionPlan(kind: .smart, outgoingStartTime: 16, incomingStartTime: 30,
                                          duration: 6, outgoingEndPlaybackRate: 1, incomingStartPlaybackRate: 1.15,
                                          styleID: .quickSwap)
                }
                return LocalPlaybackEngine(backend: backend)
            }
            return AppContainer(documents: documents, store: root.appending(path: "Library"), player: player)
        }
        let container = AppContainer(documents: documents, store: root.appending(path: "Library"))
        if ProcessInfo.processInfo.arguments.contains("-uiTestSingAlong") {
            let probe4ChURL = root.appending(path: "PlaybackProbe4Ch.wav")
            try? writeFourChannelProbeWAV(to: probe4ChURL, durationSeconds: 60)
            container.runtime.configureSingAlongOverride(UITestSingAlongProvider(probe4ChURL: probe4ChURL))
        }
        return container
    }

    @MainActor
    private struct UITestSingAlongProvider: RemotePlaybackResourceProviding {
        let probe4ChURL: URL

        var supportsSingAlong: Bool { true }
        func resolveOfflineResource(for songID: String) -> PlaybackResource? { nil }
        func resolveOnlineResource(for songID: String) async throws -> PlaybackResource {
            throw URLError(.userAuthenticationRequired)
        }
        func probeSingAlongAvailability(for songID: String) async -> Bool? {
            songID == "PlaybackProbe.wav"
        }
        func resolveSingAlongResource(for songID: String, initialVocalLevel: Float) async throws -> PlaybackResource? {
            guard songID == "PlaybackProbe.wav",
                  FileManager.default.fileExists(atPath: probe4ChURL.path) else {
                return nil
            }
            return PlaybackResource(
                url: probe4ChURL,
                songID: songID,
                disablesAutoMix: true,
                channelMix: .fourChannelSingAlong(initialVocalLevel: initialVocalLevel)
            )
        }
    }

    static func playbackTestAccount() -> NeteaseAccount? {
        guard ProcessInfo.processInfo.arguments.contains("-uiTestLocalPlayback") else { return nil }
        let root = URL.temporaryDirectory.appending(path: "NeoMusicPlaybackUITest")
        let neteaseRoot = root.appending(path: "Netease")
        let musicDir = AppStoragePaths.musicDirectory(in: root.appending(path: "Documents"))
        let client = NeteaseAccountClient()
        let credentialStore = NeteaseCredentialStore(operations: .ephemeralEmpty)
        let avatarClient = NeteaseAvatarClient()
        let avatarSnapshotStore = NeteaseAvatarSnapshotStore(fileURL: neteaseRoot.appending(path: "avatar.plist"))
        let musicClient = NeteaseMusicClient(transport: client)
        let music = NeteaseMusicStore(client: musicClient, directory: neteaseRoot.appending(path: "Music"))
        let downloads = NeteaseDownloadStore(
            client: musicClient,
            directory: neteaseRoot.appending(path: "Downloads"),
            musicDirectory: musicDir
        )
        return NeteaseAccount(
            readSession: { try await credentialStore.read() },
            saveSession: { try await credentialStore.save($0) },
            deleteSession: { try await credentialStore.delete() },
            validateCredential: { try await client.profile(credential: $0) },
            cachedAvatar: { await avatarClient.cachedData(for: $0) },
            loadAvatar: { try await avatarClient.data(for: $0) },
            clearAvatarCache: {
                avatarSnapshotStore.clear()
                avatarClient.clearCache()
            },
            clearSessionCookies: { client.clearSessionCookies(for: $0) },
            loadStartupAvatar: { await avatarSnapshotStore.loadInBackground() },
            music: music,
            home: NeteaseHomeStore(client: musicClient),
            artists: NeteaseArtistStore(client: musicClient),
            downloads: downloads,
            search: NeteaseSearchStore(client: NeteaseSearchClient(transport: client)),
            saveAvatarSnapshot: { await avatarSnapshotStore.save($0, for: $1) }
        )
    }

    private static func writeFourChannelProbeWAV(to url: URL, durationSeconds: Int) throws {
        let sampleRate: UInt32 = 16_000
        let channels: UInt16 = 4
        let frames = Int(sampleRate) * durationSeconds
        let byteRate = sampleRate * UInt32(channels) * 2
        let blockAlign = channels * 2
        let dataBytes = UInt32(frames * Int(blockAlign))
        var header = Data(capacity: 44)
        header.append(Data("RIFF".utf8))
        var chunkSize = UInt32(36 + dataBytes).littleEndian
        header.append(Data(bytes: &chunkSize, count: 4))
        header.append(Data("WAVEfmt ".utf8))
        var fmtSize = UInt32(16).littleEndian
        header.append(Data(bytes: &fmtSize, count: 4))
        var audioFormat = UInt16(1).littleEndian // PCM Int16
        header.append(Data(bytes: &audioFormat, count: 2))
        var ch = channels.littleEndian
        header.append(Data(bytes: &ch, count: 2))
        var sr = sampleRate.littleEndian
        header.append(Data(bytes: &sr, count: 4))
        var br = byteRate.littleEndian
        header.append(Data(bytes: &br, count: 4))
        var ba = blockAlign.littleEndian
        header.append(Data(bytes: &ba, count: 2))
        var bps = UInt16(16).littleEndian
        header.append(Data(bytes: &bps, count: 2))
        header.append(Data("data".utf8))
        var ds = dataBytes.littleEndian
        header.append(Data(bytes: &ds, count: 4))

        FileManager.default.createFile(atPath: url.path, contents: header)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        // Write 1-second silent chunks (zero-filled 4-channel PCM Int16) to keep memory tiny and fast.
        let oneSecondChunk = Data(count: Int(byteRate))
        for _ in 0..<durationSeconds {
            try handle.write(contentsOf: oneSecondChunk)
        }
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
