import Foundation

/// Pure, idempotent legacy song-ID normalizer migrating pre-Phase-2 relative file-path IDs
/// (`网易云/...` and legacy download paths) to canonical logical IDs (`netease:<owner>:<song>`)
/// across UserDefaults, playlists, and playback queues with zero data loss.
@MainActor
enum LegacySongIDNormalizer {
    static func normalizeID(_ rawID: String, map: [String: String]) -> String {
        map[rawID] ?? rawID
    }

    /// Removes owned managed-download file-path keys from local-only `UserDefaults` sets
    /// (`favoriteSongs`, `favoriteSongDates`, `pinnedSongs`, `hiddenSongs`).
    /// Pure local files and unowned legacy files (not present in `map`) are left untouched.
    @discardableResult
    static func normalizeUserDefaults(_ defaults: UserDefaults, map: [String: String]) -> Bool {
        guard !map.isEmpty else { return false }
        var changed = false

        for key in [AppDefaultsKey.favoriteSongs, AppDefaultsKey.pinnedSongs, AppDefaultsKey.hiddenSongs] {
            if let existing = defaults.stringArray(forKey: key),
               existing.contains(where: { map[$0] != nil }) {
                let filtered = existing.filter { map[$0] == nil }
                defaults.set(filtered, forKey: key)
                changed = true
            }
        }

        if var dates = defaults.dictionary(forKey: AppDefaultsKey.favoriteSongDates) as? [String: Double] {
            var datesChanged = false
            for key in Array(dates.keys) where map[key] != nil {
                dates.removeValue(forKey: key)
                datesChanged = true
            }
            if datesChanged {
                defaults.set(dates, forKey: AppDefaultsKey.favoriteSongDates)
                changed = true
            }
        }

        return changed
    }

    /// Runs full idempotent legacy normalization across UserDefaults, PlaylistLibrary, and NowPlayingModel.
    @discardableResult
    static func normalizeAll(
        map: [String: String],
        defaults: UserDefaults,
        playlistLibrary: PlaylistLibrary,
        player: NowPlayingModel,
        resolveSong: @MainActor (String) -> LibrarySongItem?
    ) -> Bool {
        guard !map.isEmpty else { return false }
        let defaultsChanged = normalizeUserDefaults(defaults, map: map)
        let playlistsChanged = playlistLibrary.normalizeLegacySongIDs(map: map, resolveSong: resolveSong)
        let queueChanged = player.normalizeLegacySongIDs(map: map, resolveSong: resolveSong)
        return defaultsChanged || playlistsChanged || queueChanged
    }
}
