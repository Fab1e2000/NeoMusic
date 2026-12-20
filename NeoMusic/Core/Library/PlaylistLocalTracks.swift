import Foundation

struct PlaylistLocalTrack: Codable, Equatable, Sendable {
    var id: String
    var before: String?

    static func capture(_ ids: [String], localIDs: Set<String>) -> [Self] {
        var next: String?
        var result: [Self] = []
        for id in ids.reversed() {
            if localIDs.contains(id) { result.append(Self(id: id, before: next)) }
            else { next = id }
        }
        return result.reversed()
    }

    static func merged(_ remote: [String], local: [Self], complete: Bool = true) -> [String] {
        guard !local.isEmpty else { return remote }
        _ = complete
        let buckets = Dictionary(grouping: local, by: \.before)
        var route: [String] = []
        var placedLocal = Set<String>()
        for id in remote {
            for entry in buckets[id, default: []] {
                route.append(entry.id)
                placedLocal.insert(entry.id)
            }
            route.append(id)
        }
        // Keep local tracks anchored before unfetched online pages or at the tail even when `complete == false`.
        let known = Set(remote)
        for entry in local where !placedLocal.contains(entry.id) && (entry.before.map { !known.contains($0) } ?? true) {
            route.append(entry.id)
        }
        return route
    }
}
