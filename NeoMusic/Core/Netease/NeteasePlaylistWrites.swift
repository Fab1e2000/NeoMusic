import Foundation

enum PlaylistWriteFailure: LocalizedError {
    case message(String), creationUnconfirmed
    var errorDescription: String? {
        switch self {
        case .message(let message): message
        case .creationUnconfirmed: "请在网易云歌单列表核对本次创建结果。"
        }
    }
}

/// Membership and ordering are separate writes. Retain the acknowledged baseline if a later step fails.
struct NeteasePartialTrackWrite: LocalizedError {
    let original: [Int64]
    let intermediate: [Int64]
    let target: [Int64]
    let cause: any Error

    var errorDescription: String? { cause.localizedDescription }
}

enum NeteaseTrackChange: Sendable {
    case prepend([Int64])
    case remove(Set<Int64>)
    case edit(original: [Int64], desired: [Int64])

    func order(from current: [Int64]) throws -> [Int64] {
        switch self {
        case .prepend(let selection):
            var seen = Set(current)
            return selection.filter { seen.insert($0).inserted } + current
        case .remove(let ids):
            return current.filter { !ids.contains($0) }
        case let .edit(original, desired):
            if current == desired { return desired }
            guard original == current else {
                throw PlaylistWriteFailure.message("歌单曲序已更新，请重新打开编辑页后再排序。")
            }
            return desired
        }
    }
}

enum NeteasePlaylistChange: Sendable {
    case confirmCreation(isPublic: Bool)
    case name(String), description(String), cover(Data), publish, tracks(NeteaseTrackChange), delete
}

extension NeteaseMusicClient {
    @concurrent func createPlaylist(name: String, isPublic: Bool, credential: NeteaseCredential) async throws -> Int64 {
        struct Response: Decodable {
            struct Created: Decodable { let id: Int64 }
            let playlist: Created?
            let id: Int64?
        }
        let data = try await transport.requestWeb(path: "/api/playlist/create", fields: [
            "name": name, "privacy": isPublic ? 0 : 10, "type": "NORMAL"
        ], credential: credential)
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard let id = response.playlist?.id ?? response.id, id > 0 else { throw NeteaseAccountError.invalidResponse }
        return id
    }

    @concurrent func write(_ change: NeteasePlaylistChange, id: Int64, owner: Int64,
                           credential: NeteaseCredential) async throws -> NeteasePlaylistDetail? {
        func readDetail() async throws -> NeteasePlaylistDetail {
            let value = try await detail(id: id, credential: credential, trackLimit: 0)
            guard value.playlist.id == id, value.playlist.isManageable(by: owner) else { throw PlaylistWriteFailure.message("只能编辑自己的普通歌单。") }
            return value
        }
        let before = try await readDetail()
        var expectedOrder: [Int64]?
        var coverID: Int64?
        switch change {
        case .confirmCreation(let isPublic):
            guard before.playlist.privacy == (isPublic ? 0 : 10) else {
                throw PlaylistWriteFailure.message("歌单已创建，但公开范围未能确认。请到网易云音乐核对。")
            }
            return before
        case .name(let title):
            if before.playlist.title != title {
                _ = try await transport.requestWeb(path: "/api/playlist/update/name", fields: ["id": id, "name": title], credential: credential)
            }
        case .description(let text):
            if (before.playlist.description ?? "") != text {
                _ = try await transport.requestWeb(path: "/api/playlist/desc/update", fields: ["id": id, "desc": text], credential: credential)
            }
        case .publish:
            guard before.playlist.privacy == 10 || before.playlist.privacy == 0 else { throw NeteaseAccountError.invalidResponse }
            if before.playlist.privacy == 10 {
                _ = try await transport.requestWeb(path: "/api/playlist/update/privacy", fields: ["id": id, "privacy": 0], credential: credential)
            }
        case .cover(let data):
            let imageID = try await uploadPlaylistCover(data, credential: credential)
            _ = try await transport.requestWeb(path: "/api/playlist/cover/update", fields: ["id": id, "coverImgId": imageID], credential: credential)
            coverID = imageID
        case .delete:
            _ = try await transport.requestWeb(path: "/api/playlist/remove", fields: ["ids": "[\(id)]"], credential: credential)
            return nil
        case .tracks(let change):
            let original = before.orderedTrackIDs
            guard original.count == before.playlist.trackCount, Set(original).count == original.count else {
                throw PlaylistWriteFailure.message("网易云返回的曲目列表不完整，请刷新后再编辑。")
            }
            let desired = try change.order(from: original)
            expectedOrder = desired
            if desired != original {
                let wanted = Set(desired), known = Set(original)
                let removing = original.filter { !wanted.contains($0) }
                let adding = desired.filter { !known.contains($0) }
                func writeTracks(_ ids: [Int64], operation: String) async throws {
                    let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
                    _ = try await transport.requestWeb(path: "/api/playlist/manipulate/tracks",
                        fields: ["pid": id, "trackIds": json, "op": operation, "imme": "true"], credential: credential)
                }
                var intermediate = original
                do {
                    if !removing.isEmpty {
                        try await writeTracks(removing, operation: "del")
                        intermediate = original.filter(wanted.contains)
                    }
                    if !adding.isEmpty {
                        try await writeTracks(adding, operation: "add")
                        intermediate += adding
                    }
                    let current = adding.isEmpty && removing.isEmpty ? original : try await readDetail().orderedTrackIDs
                    let survivors = original.filter(wanted.contains)
                    guard current.count == wanted.count, Set(current) == wanted, current.filter(known.contains) == survivors else {
                        throw PlaylistWriteFailure.message("歌单内容已变化，请刷新核对后再编辑。")
                    }
                    intermediate = current
                    if current != desired { try await writeTracks(desired, operation: "update") }
                } catch {
                    try Task.checkCancellation()
                    guard intermediate != original else { throw error }
                    throw NeteasePartialTrackWrite(original: original, intermediate: intermediate, target: desired, cause: error)
                }
            }
        }
        let result: NeteasePlaylistDetail
        do {
            result = try await detail(id: id, credential: credential, trackLimit: NeteasePlaylistDetail.initialPageSize)
        } catch {
            try Task.checkCancellation()
            guard let expectedOrder, expectedOrder != before.orderedTrackIDs else { throw error }
            throw NeteasePartialTrackWrite(original: before.orderedTrackIDs, intermediate: expectedOrder,
                                          target: expectedOrder, cause: error)
        }
        let verified: Bool
        switch change {
        case .name(let value): verified = result.playlist.title == value
        case .description(let value): verified = (result.playlist.description ?? "") == value
        case .publish: verified = result.playlist.privacy == 0
        case .cover: verified = result.playlist.coverID == coverID
        case .tracks:
            verified = result.orderedTrackIDs == expectedOrder
            if !verified, let expectedOrder, before.orderedTrackIDs != expectedOrder {
                throw NeteasePartialTrackWrite(original: before.orderedTrackIDs, intermediate: expectedOrder, target: expectedOrder,
                    cause: PlaylistWriteFailure.message("网易云尚未确认这次修改，请刷新歌单后核对。"))
            }
        case .confirmCreation, .delete: verified = false
        }
        guard verified else { throw PlaylistWriteFailure.message("网易云尚未确认这次修改，请刷新歌单后核对。") }
        return result
    }

    @concurrent private func uploadPlaylistCover(_ data: Data, credential: NeteaseCredential) async throws -> Int64 {
        struct Allocation: Decodable {
            struct Object: Decodable {
                let objectKey: String
                let token: String
                let docId: Int64

                private enum CodingKeys: String, CodingKey { case objectKey, token, docId, docIdStr }

                init(from decoder: Decoder) throws {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    objectKey = try fields.decode(String.self, forKey: .objectKey)
                    token = try fields.decode(String.self, forKey: .token)
                    if let text = try fields.decodeIfPresent(String.self, forKey: .docIdStr),
                       let value = Int64(text) { docId = value }
                    else if let value = try? fields.decode(Int64.self, forKey: .docId) { docId = value }
                    else {
                        let text = try fields.decode(String.self, forKey: .docId)
                        guard let value = Int64(text) else { throw NeteaseAccountError.invalidResponse }
                        docId = value
                    }
                }
            }
            let result: Object
        }
        let payload = try await transport.requestWeb(path: "/api/nos/token/alloc", fields: [
            "bucket": "yyimgs", "ext": "jpg", "filename": "cover.jpg", "local": false,
            "nos_product": 0, "type": "other", "return_body": #"{"code":200,"size":"$(ObjectSize)"}"#
        ], credential: credential)
        let object = try JSONDecoder().decode(Allocation.self, from: payload).result
        var url = URL(string: "https://nosup-hz1.127.net/yyimgs")!.appending(path: object.objectKey)
        url.append(queryItems: [.init(name: "offset", value: "0"), .init(name: "complete", value: "true"),
                                .init(name: "version", value: "1.0")])
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue(object.token, forHTTPHeaderField: "x-nos-token")
        request.setValue("image/jpeg", forHTTPHeaderField: "Content-Type")
        try await transport.uploadCover(data, request: request)
        return object.docId
    }
}
