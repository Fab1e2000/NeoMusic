import Foundation

enum LibraryRecentAdditions {
    static let datedOrderThreshold = 1_000_000_000

    private struct Ranked {
        enum Content {
            case collection(LibraryShelfItem)
            case song(LibrarySongItem)
        }

        let id: String
        let date: Date?
        let undatedOrder: Int
        let content: Content

        var item: LibraryShelfItem {
            switch content {
            case .collection(let collection): return collection
            case .song(let song):
                return LibraryShelfItem(id: id, title: song.title, subtitle: song.artist, artwork: song.artwork,
                    isFavorite: song.isFavorite, addedOrder: LibraryRecentAdditions.addedOrder(for: date),
                    songID: song.id)
            }
        }
    }

    static func ordered(collections: [(LibraryShelfItem, Date?)], songs: [(LibrarySongItem, Date?)],
                        limit: Int? = nil) -> [LibraryShelfItem] {
        if let limit, limit <= 0 { return [] }
        var songsByID: [String: (song: LibrarySongItem, addedAt: Date?)] = [:]
        for (song, addedAt) in songs {
            let previous = songsByID[song.id]
            let latestAddedAt = [previous?.addedAt, addedAt].compactMap { $0 }.max()
            let preferredSong: LibrarySongItem
            if !song.isFavorite, let previous, previous.song.isFavorite {
                preferredSong = previous.song
            } else {
                preferredSong = song
            }
            songsByID[song.id] = (preferredSong, latestAddedAt)
        }
        func precedes(_ lhs: Ranked, _ rhs: Ranked) -> Bool {
            switch (lhs.date, rhs.date) {
            case let (left?, right?) where left != right: return left > right
            case (nil, .some): return false
            case (.some, nil): return true
            case (nil, nil) where lhs.undatedOrder != rhs.undatedOrder: return lhs.undatedOrder > rhs.undatedOrder
            default: return lhs.id < rhs.id
            }
        }
        let count = collections.count + songsByID.count
        let maximum = limit ?? count
        let isLimited = maximum < count
        var shelf: [Ranked] = []
        shelf.reserveCapacity(isLimited ? maximum + 1 : count)
        func include(_ candidate: Ranked) {
            guard isLimited else {
                shelf.append(candidate)
                return
            }
            let index = shelf.firstIndex { precedes(candidate, $0) } ?? shelf.endIndex
            guard index < maximum else { return }
            shelf.insert(candidate, at: index)
            if shelf.count > maximum { shelf.removeLast() }
        }
        for (item, date) in collections {
            include(Ranked(id: item.id, date: date, undatedOrder: item.addedOrder, content: .collection(item)))
        }
        for (song, date) in songsByID.values {
            include(Ranked(id: "recent-song:\(song.id)", date: date, undatedOrder: 0, content: .song(song)))
        }
        if !isLimited { shelf.sort(by: precedes) }
        return shelf.map(\.item)
    }

    static func date(forAddedOrder order: Int) -> Date? {
        guard order >= datedOrderThreshold else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(order))
    }

    static func addedOrder(for date: Date?) -> Int {
        guard let date else { return 0 }
        return Int(exactly: date.timeIntervalSince1970.rounded(.towardZero)) ?? 0
    }
}
