import AVFoundation
import CryptoKit
import Foundation
import UniformTypeIdentifiers

struct LocalTrack: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let albumArtist: String
    let trackNumber: Int
    let duration: Double
    var artworkData: Data?
    let addedDate: Date
    var albumDirectory: String? = nil
    var discNumber: Int? = nil
    var fingerprint: LocalFileFingerprint? = nil
    var artworkKey: String? = nil
    var artworkBackdrop: AlbumArtworkBackdrop? = nil
    var year: Int? = nil
}

struct LocalFileFingerprint: Codable, Sendable, Equatable {
    let version: Int
    let size: Int
    let modified: Date?
    let covers: [String]
}

struct LocalScanResult: Sendable {
    var tracks: [LocalTrack] = []
    var unsupportedCount = 0
    var failures: [String] = []
    var failedDirectoryPaths: [String] = []
    var issues: [String] = []
    var reusedCount = 0
}

actor LocalMusicScanner {
    static let supportedExtensions: Set<String> = ["mp3", "aac", "m4a", "alac", "flac", "wav", "aiff", "aif"]

    private var generation = 0

    static func prepareDirectory(documents: URL) throws -> URL {
        let root = AppStoragePaths.musicDirectory(in: documents)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let instructions = root.appendingPathComponent("如何添加音乐.txt")
        let oldInstructions = """
            将音乐文件放入此文件夹或任意层级子文件夹。
            支持 MP3、AAC/M4A、ALAC、FLAC、WAV、AIFF；不支持的文件会跳过并提示数量。
            优先使用内嵌标签和封面，也可在同目录放置 cover.jpg 或 folder.jpg。
            应用启动、回到前台或资料库下拉刷新时扫描。隐藏文件不会读取。
            文件移动或改名视为删除后新增；移除文件后，资料库会移除相应记录。
            """
        let albumInstructions = oldInstructions.replacingOccurrences(of: "优先使用内嵌标签和封面，也可在同目录放置 cover.jpg 或 folder.jpg。", with: "每个直接包含歌曲的文件夹为一张专辑，以文件夹名显示。歌曲信息优先读取内嵌标签；封面优先内嵌图片，也支持同目录 cover/folder 的 JPG、PNG 等图片（不区分大小写）。")
        let updatedInstructions = albumInstructions.replacingOccurrences(of: "应用启动、回到前台或资料库下拉刷新时扫描。", with: "应用启动或回到前台时自动扫描。")
        let existingInstructions = try? String(contentsOf: instructions, encoding: .utf8)
        if !FileManager.default.fileExists(atPath: instructions.path) || existingInstructions == oldInstructions || existingInstructions == albumInstructions {
            try updatedInstructions.write(to: instructions, atomically: true, encoding: .utf8)
        }
        return root
    }

    private static func folderDisc(_ name: String) -> Int {
        let lower = name.lowercased()
        for prefix in ["disc", "disk", "cd"] where lower.hasPrefix(prefix) {
            let number = lower.dropFirst(prefix.count).trimmingCharacters(in: CharacterSet(charactersIn: " _.-"))
            if !number.isEmpty, number.allSatisfy(\.isNumber), let value = Int(number), value > 0 { return value }
        }
        return 1
    }

    static func storeArtwork(_ data: Data, in directory: URL) throws -> String {
        try Task.checkCancellation()
        let key = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let file = directory.appending(path: key + ".image")
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: file.path, isDirectory: &isDirectory) {
            guard !isDirectory.boolValue else { throw CocoaError(.fileWriteFileExists) }
        } else {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Task.checkCancellation()
            try data.write(to: file, options: .atomic)
        }
        return key
    }

    func scan(root: URL, previousTracks: [LocalTrack] = [], files selectedFiles: [URL]? = nil,
              artworkDirectory: URL? = nil) async throws -> LocalScanResult {
        generation += 1
        let scanGeneration = generation
        let previous = Dictionary(previousTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = LocalScanResult()
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = root.pathComponents
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            AppLogger.library.error("library.scan.root_unavailable")
            throw CocoaError(.fileReadNoSuchFile)
        }
        let listingKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                               .creationDateKey, .isPackageKey, .isHiddenKey]
        let listingProperties = Array(listingKeys)
        var unreadableDirectories: [URL] = []
        var directoryIssues: [String] = []
        var listingFailures: [String] = []
        var listed: [URL] = []
        var coverFilesByDirectory: [String: [URL]] = [:]
        func appendFiles(in directory: URL) throws {
            let children: [URL]
            do { children = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: listingProperties) }
            catch {
                if directory == root {
                    AppLogger.failure(AppLogger.library, "library.scan.list_root", error: error)
                    throw error
                }
                throw DirectoryReadFailure(url: directory, underlying: error)
            }
            var coverFiles: [URL] = []
            for url in children {
                try Task.checkCancellation()
                if LocalAudioMetadataReader.isCoverCandidate(url) { coverFiles.append(url) }
                guard !url.lastPathComponent.hasPrefix(".") else { continue }
                let values: URLResourceValues
                do { values = try url.resourceValues(forKeys: listingKeys) }
                catch {
                    let path = url.pathComponents.dropFirst(rootComponents.count).joined(separator: "/")
                    listingFailures.append(path)
                    unreadableDirectories.append(url)
                    directoryIssues.append("\(path)：\(error.localizedDescription)")
                    continue
                }
                if values.isHidden == true || values.isSymbolicLink == true { continue }
                if values.isDirectory == true {
                    if url.lastPathComponent == "__MACOSX" || values.isPackage == true { continue }
                    do { try appendFiles(in: url) }
                    catch is CancellationError { throw CancellationError() }
                    catch { unreadableDirectories.append(url); directoryIssues.append("\(url.lastPathComponent)：\(error.localizedDescription)") }
                }
                else if values.isRegularFile == true { listed.append(url) }
            }
            if !coverFiles.isEmpty { coverFilesByDirectory[directory.path] = coverFiles }
        }
        if let selectedFiles { listed = selectedFiles }
        else { try appendFiles(in: root) }
        if listed.count > 1 {
            var filesByPath = listed.map { (url: $0, path: $0.path) }
            filesByPath.sort { $0.path < $1.path }
            listed = filesByPath.map(\.url)
        }
        result.failedDirectoryPaths = unreadableDirectories.map { $0.pathComponents.dropFirst(rootComponents.count).joined(separator: "/") }
        result.issues = directoryIssues
        result.failures = listingFailures
        var directoryCover: (id: String, candidates: [URL], signature: [String])?
        var checkedCoverArtwork: (id: String, data: Data?, key: String?)?
        func storeArtwork(_ data: Data) throws -> String? {
            guard let artworkDirectory else { return nil }
            do { return try Self.storeArtwork(data, in: artworkDirectory) }
            catch is CancellationError { throw CancellationError() }
            catch { throw ArtworkWriteFailure(underlying: error) }
        }
        func externalizingArtwork(_ original: LocalTrack) throws -> LocalTrack {
            guard let data = original.artworkData, let key = try storeArtwork(data) else { return original }
            var track = original
            track.artworkData = nil
            track.artworkKey = key
            return track
        }
        for url in listed {
            try Task.checkCancellation()
            let components = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard components.starts(with: rootComponents), components.count > rootComponents.count else {
                throw CocoaError(.fileReadInvalidFileName)
            }
            let relative = components.dropFirst(rootComponents.count).joined(separator: "/")
            guard Self.supportedExtensions.contains(url.pathExtension.lowercased()) else {
                let ext = url.pathExtension.lowercased()
                let knownAudio: Set<String> = ["ogg", "oga", "opus", "wma", "ape", "dsf", "dff", "wv", "mka", "mp2", "aifc", "caf", "ac3", "dts"]
                if knownAudio.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .audio) == true {
                    result.unsupportedCount += 1
                }
                continue
            }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
                let directory = url.deletingLastPathComponent()
                let directoryID = components.dropFirst(rootComponents.count).dropLast().joined(separator: "/")
                let cover: (candidates: [URL], signature: [String])
                if let cached = directoryCover, cached.id == directoryID { cover = (cached.candidates, cached.signature) }
                else {
                    let coverFiles: [URL]
                    var coverLookupFailed = false
                    do {
                        if selectedFiles == nil {
                            coverFiles = coverFilesByDirectory[directory.path, default: []]
                        } else {
                            coverFiles = try manager.contentsOfDirectory(at: directory,
                                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey, .isRegularFileKey])
                                .filter(LocalAudioMetadataReader.isCoverCandidate)
                        }
                    }
                    catch {
                        coverFiles = []
                        coverLookupFailed = true
                        result.issues.append("\(directoryID)：封面目录暂不可读（\(error.localizedDescription)）")
                    }
                    let signature = (coverLookupFailed ? ["unavailable"] : []) + coverFiles.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { url -> String? in
                        guard let attributes = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]), attributes.isSymbolicLink != true else { return nil }
                        return "\(url.lastPathComponent)|\(attributes.fileSize ?? 0)|\(attributes.contentModificationDate?.timeIntervalSince1970 ?? 0)|\(attributes.isSymbolicLink == true)"
                    }
                    cover = (coverFiles, signature)
                    directoryCover = (directoryID, coverFiles, signature)
                }
                let fingerprint = LocalFileFingerprint(version: 2, size: values.fileSize ?? 0, modified: values.contentModificationDate, covers: cover.signature)
                if let old = previous[relative], old.fingerprint == fingerprint {
                    result.tracks.append(try externalizingArtwork(old))
                    result.reusedCount += 1
                    continue
                }
                var metadata = try await LocalAudioMetadataReader.read(url)
                try Task.checkCancellation()
                guard generation == scanGeneration else { throw CancellationError() }
                var artworkKey: String?
                if let embedded = metadata.artworkData {
                    artworkKey = try storeArtwork(embedded)
                    if artworkKey != nil { metadata.artworkData = nil }
                } else {
                    if let checked = checkedCoverArtwork, checked.id == directoryID {
                        metadata.artworkData = checked.data
                        artworkKey = checked.key
                    } else {
                        let data = LocalAudioMetadataReader.coverArtwork(from: cover.candidates)
                        artworkKey = try data.flatMap { try storeArtwork($0) }
                        metadata.artworkData = artworkKey == nil ? data : nil
                        checkedCoverArtwork = (directoryID, metadata.artworkData, artworkKey)
                    }
                }
                result.tracks.append(LocalTrack(id: relative, title: metadata.title.isEmpty ? url.deletingPathExtension().lastPathComponent : metadata.title,
                    artist: metadata.artist.isEmpty ? "未知艺人" : metadata.artist, album: directory.lastPathComponent,
                    albumArtist: metadata.albumArtist.isEmpty ? (metadata.artist.isEmpty ? "未知艺人" : metadata.artist) : metadata.albumArtist,
                    trackNumber: metadata.trackNumber, duration: metadata.duration, artworkData: metadata.artworkData,
                    addedDate: previous[relative]?.addedDate ?? values.creationDate ?? .distantPast,
                    albumDirectory: directoryID, discNumber: metadata.discNumber > 0 ? metadata.discNumber : Self.folderDisc(directory.lastPathComponent),
                    fingerprint: fingerprint, artworkKey: artworkKey, year: metadata.year))
            } catch is CancellationError { throw CancellationError() }
            catch let error as ArtworkWriteFailure { throw error.underlying }
            catch { result.failures.append(relative); result.issues.append("\(relative)：\(error.localizedDescription)") }
        }
        let emitted = Set(result.tracks.map(\.id))
        let failures = Set(result.failures)
        let retained = previousTracks.filter { old in
            !emitted.contains(old.id) && (failures.contains(old.id) || result.failedDirectoryPaths.contains { old.id.hasPrefix($0 + "/") })
        }
        do { result.tracks += try retained.map(externalizingArtwork) }
        catch let error as ArtworkWriteFailure { throw error.underlying }
        try Task.checkCancellation()
        guard generation == scanGeneration else { throw CancellationError() }
        if !result.failures.isEmpty || !result.failedDirectoryPaths.isEmpty {
            AppLogger.library.notice("library.scan.partial files_failed=\(result.failures.count) directories_failed=\(result.failedDirectoryPaths.count)")
        }
        return result
    }
}

private struct DirectoryReadFailure: Error {
    let url: URL
    let underlying: Error
}

private struct ArtworkWriteFailure: Error {
    let underlying: Error
}

