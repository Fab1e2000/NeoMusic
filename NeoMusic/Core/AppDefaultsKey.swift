enum AppDefaultsKey {
    static let autoplayEnabled = "playback.autoplayEnabled"
    static let autoplayMode = "playback.autoplayMode"
    static let autoMixThreshold = "playback.autoMixThreshold"
    static let autoMixEnabled = "playback.autoMixEnabled"
    static let songTransitionEnabled = "playback.songTransitionEnabled"
    static let songTransitionStyle = "playback.songTransitionStyle"
    static let crossfadeDuration = "playback.crossfadeDuration"
    static let pinnedAlbums = "pinnedAlbums"
    static let favoriteArtists = "favoriteArtists"
    static let deletedAlbums = "deletedAlbums"
    static let pinnedSongs = "pinnedSongs"
    static let hiddenSongs = "hiddenSongs"
    static let favoriteSongs = "favoriteSongs"
    static let favoriteSongDates = "favoriteSongDates"
    static let pinnedShelfOrder = "pinnedShelfOrder.v1"
    static let libraryArtistPreferences = "libraryArtistPreferences.v1"
    static let appTabOrder = "appTabOrder.v1"
    static let appTabHidden = "appTabHidden.v1"
    static let neteaseWiFiQuality = "netease.quality.wifi"
    static let neteaseCellularQuality = "netease.quality.cellular"
    static let neteaseDownloadQuality = "netease.download.quality"
    static let neteaseDownloadCellular = "netease.download.cellular"
    static let neteaseDeviceID = "netease.device.id.v1"
    static let onlineAudioCacheLimitMB = "playback.onlineCache.limitMB"
    static let onlineAudioCacheCellular = "playback.onlineCache.cellular"
    static let immersiveModeEnabled = "appearance.immersiveModeEnabled"
    static let amllLyricsEnabled = "lyrics.amll.enabled"
    static let lyricsControlsAutoHideEnabled = "player.lyricsControlsAutoHide.enabled"
    static let lyricsControlsAutoHideDuration = "player.lyricsControlsAutoHide.duration"
    static let cachedDeveloperMessage = "account.developerMessage.cache.v1"

    static func onlineSearchHistory(owner: String) -> String {
        "search.history.\(owner).online"
    }
}

enum LyricsControlsAutoHideSettings {
    static let defaultEnabled = true
    static let defaultDuration: Double = 4
    static let durationRange: ClosedRange<Double> = 2...15

    static func clampedDuration(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return defaultDuration }
        return min(max(seconds.rounded(), durationRange.lowerBound), durationRange.upperBound)
    }
}
