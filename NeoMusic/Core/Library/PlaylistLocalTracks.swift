import Foundation

/// Each device-only track follows its successor when the online order changes.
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
        let buckets = Dictionary(grouping: local, by: \.before)
        var route: [String] = []
        for id in remote {
            route.append(contentsOf: buckets[id, default: []].map(\.id))
            route.append(id)
        }
        if complete {
            let known = Set(remote)
            route.append(contentsOf: local.filter { $0.before.map { !known.contains($0) } ?? true }.map(\.id))
        }
        return route
    }
}
