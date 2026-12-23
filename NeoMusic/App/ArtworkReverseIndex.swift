import Foundation

/// Maintains a bidirectional mapping between stable item IDs and their artwork URLs
/// so artwork completion callbacks can look up affected items in O(1) without manual
/// reverse-dictionary bookkeeping or force unwraps.
struct ArtworkReverseIndex<ID: Hashable, Value> {
    private(set) var valuesByID: [ID: Value] = [:]
    private(set) var idsByURL: [URL: Set<ID>] = [:]
    private var urlByID: [ID: URL] = [:]

    init() {}

    var isEmpty: Bool { valuesByID.isEmpty }
    var count: Int { valuesByID.count }
    var keys: Dictionary<ID, Value>.Keys { valuesByID.keys }
    var values: Dictionary<ID, Value>.Values { valuesByID.values }
    var uniqueURLs: [URL] { Array(idsByURL.keys) }

    subscript(id: ID) -> Value? {
        valuesByID[id]
    }

    func url(for id: ID) -> URL? {
        urlByID[id]
    }

    mutating func removeAll() {
        valuesByID.removeAll()
        idsByURL.removeAll()
        urlByID.removeAll()
    }

    mutating func upsert(_ value: Value, id: ID, url: URL?) {
        if let previousURL = urlByID[id], previousURL != url {
            idsByURL[previousURL]?.remove(id)
            if idsByURL[previousURL]?.isEmpty == true {
                idsByURL.removeValue(forKey: previousURL)
            }
        }
        valuesByID[id] = value
        if let url {
            urlByID[id] = url
            idsByURL[url, default: []].insert(id)
        } else {
            urlByID.removeValue(forKey: id)
        }
    }

    mutating func setURL(_ url: URL?, for id: ID) {
        guard valuesByID[id] != nil else { return }
        if let previousURL = urlByID[id], previousURL != url {
            idsByURL[previousURL]?.remove(id)
            if idsByURL[previousURL]?.isEmpty == true {
                idsByURL.removeValue(forKey: previousURL)
            }
        }
        if let url {
            urlByID[id] = url
            idsByURL[url, default: []].insert(id)
        } else {
            urlByID.removeValue(forKey: id)
        }
    }

    @discardableResult
    mutating func removeValue(forKey id: ID) -> Value? {
        if let previousURL = urlByID.removeValue(forKey: id) {
            idsByURL[previousURL]?.remove(id)
            if idsByURL[previousURL]?.isEmpty == true {
                idsByURL.removeValue(forKey: previousURL)
            }
        }
        return valuesByID.removeValue(forKey: id)
    }

    mutating func replaceAll<S: Sequence>(_ items: S, id: (Value) -> ID, url: (Value) -> URL?) where S.Element == Value {
        removeAll()
        for item in items {
            upsert(item, id: id(item), url: url(item))
        }
    }

    mutating func merge<S: Sequence>(
        _ items: S,
        retaining retainedIDs: Set<ID>,
        id: (Value) -> ID,
        url: (Value) -> URL?
    ) where S.Element == Value {
        filter { key, _ in retainedIDs.contains(key) }
        for item in items {
            upsert(item, id: id(item), url: url(item))
        }
    }

    mutating func filter(keeping predicate: (ID, Value) -> Bool) {
        guard !valuesByID.isEmpty else { return }
        var removed: [ID] = []
        for (id, value) in valuesByID where !predicate(id, value) {
            removed.append(id)
        }
        for id in removed {
            removeValue(forKey: id)
        }
    }

    func ids(for url: URL) -> Set<ID> {
        idsByURL[url] ?? []
    }

    func values(for url: URL) -> [Value] {
        guard let ids = idsByURL[url] else { return [] }
        return ids.compactMap { valuesByID[$0] }
    }

    func values(matching urls: Set<URL>) -> [Value] {
        guard !idsByURL.isEmpty, !urls.isEmpty else { return [] }
        var seen = Set<ID>()
        var matched: [Value] = []
        for url in urls {
            guard let ids = idsByURL[url] else { continue }
            for id in ids where seen.insert(id).inserted {
                if let value = valuesByID[id] {
                    matched.append(value)
                }
            }
        }
        return matched
    }
}

extension ArtworkReverseIndex: Sendable where ID: Sendable, Value: Sendable {}

/// Preserves collection order when multiple positions share the same artwork URL or item ID.
struct OrderedArtworkURLIndex<Element> {
    let elements: [Element]
    private let positionsByURL: [URL: [Int]]

    init(_ elements: [Element], url: (Element) -> URL?) {
        self.elements = elements
        var indices: [URL: [Int]] = [:]
        for (index, element) in elements.enumerated() {
            if let artworkURL = url(element) {
                indices[artworkURL, default: []].append(index)
            }
        }
        self.positionsByURL = indices
    }

    func forEachMatching(_ urls: Set<URL>, url: (Element) -> URL?, _ visit: (Element) -> Void) {
        guard !positionsByURL.isEmpty, !urls.isEmpty else { return }
        if urls.count >= elements.count {
            for element in elements where url(element).map(urls.contains) == true {
                visit(element)
            }
            return
        }
        let matches = urls.flatMap { positionsByURL[$0] ?? [] }
        for index in matches.sorted() {
            visit(elements[index])
        }
    }
}

extension OrderedArtworkURLIndex: Sendable where Element: Sendable {}
