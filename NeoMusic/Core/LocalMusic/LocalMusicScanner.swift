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
    var provenance: LocalTrackProvenance? = nil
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
    private static let knownUnsupportedAudioExtensions: Set<String> = [
        "ogg", "oga", "opus", "wma", "ape", "dsf", "dff", "wv", "mka", "mp2", "aifc", "caf", "ac3", "dts"
    ]
    private static let folderDiscTrimCharacters = CharacterSet(charactersIn: " _.-")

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

    private static func explicitDiscFolderNumber(_ name: String) -> Int? {
        let lower = name.lowercased()
        for prefix in ["disc", "disk", "cd"] where lower.hasPrefix(prefix) {
            let number = lower.dropFirst(prefix.count).trimmingCharacters(in: Self.folderDiscTrimCharacters)
            if !number.isEmpty, number.allSatisfy(\.isNumber), let value = Int(number), value > 0 { return value }
        }
        return nil
    }

    private static func folderDisc(_ name: String) -> Int {
        explicitDiscFolderNumber(name) ?? 1
    }

    private static func resolveAlbumIdentity(
        taggedAlbum: String,
        directoryID: String,
        leafDirectoryName: String
    ) -> (album: String, albumDirectory: String?) {
        let trimmedTag = taggedAlbum.trimmingCharacters(in: .whitespacesAndNewlines)
        let validTag = (!trimmedTag.isEmpty && trimmedTag != "——") ? trimmedTag : nil
        guard !directoryID.isEmpty else {
            return (validTag ?? "", nil)
        }
        var effectiveDirectory = directoryID
        var fallbackFolderAlbum = leafDirectoryName
        if explicitDiscFolderNumber(leafDirectoryName) != nil,
           let slash = directoryID.lastIndex(of: "/"),
           slash > directoryID.startIndex {
            let parentDirectory = String(directoryID[..<slash])
            if !parentDirectory.isEmpty {
                effectiveDirectory = parentDirectory
                if let parentSlash = parentDirectory.lastIndex(of: "/") {
                    fallbackFolderAlbum = String(parentDirectory[parentDirectory.index(after: parentSlash)...])
                } else {
                    fallbackFolderAlbum = parentDirectory
                }
            }
        }
        return (validTag ?? fallbackFolderAlbum, effectiveDirectory)
    }

    static func storeArtwork(_ data: Data, in directory: URL) throws -> String {
        try Task.checkCancellation()
        let key = SHA256.hexDigest(of: data)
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

    private static func realDirectoryURL(_ url: URL) -> URL {
        guard let resolved = url.path.withCString({ Darwin.realpath($0, nil) }) else {
            return url
        }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    func scan(root: URL, previousTracks: [LocalTrack] = [], files selectedFiles: [URL]? = nil,
              artworkDirectory: URL? = nil) async throws -> LocalScanResult {
        generation += 1
        let scanGeneration = generation
        let previous = Dictionary(previousTracks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result = LocalScanResult()
        let standardizedRoot = root.standardizedFileURL.resolvingSymlinksInPath()
        let rootComponents = standardizedRoot.pathComponents
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: standardizedRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            AppLogger.library.error("library.scan.root_unavailable")
            throw CocoaError(.fileReadNoSuchFile)
        }
        let scanRoot = Self.realDirectoryURL(standardizedRoot)
        let listingKeys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                               .creationDateKey, .fileSizeKey, .contentModificationDateKey,
                                               .isPackageKey, .isHiddenKey]
        let listingProperties = Array(listingKeys)
        let rootPath = scanRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        func relativePath(of url: URL) -> String? {
            let filePath = url.path
            if filePath.hasPrefix(rootPrefix), filePath.count > rootPrefix.count {
                return String(filePath.dropFirst(rootPrefix.count))
            }
            let components = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            guard components.starts(with: rootComponents), components.count > rootComponents.count else {
                return nil
            }
            return components.dropFirst(rootComponents.count).joined(separator: "/")
        }
        var unreadableDirectories: [URL] = []
        var directoryIssues: [String] = []
        var listingFailures: [String] = []
        var listed: [URL] = []
        var coverFilesByDirectory: [String: [URL]] = [:]
        func appendFiles(in directory: URL) throws {
            let children: [URL]
            do {
                let fetched = try manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: listingProperties)
                children = fetched
            } catch {
                if directory == scanRoot {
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
                do {
                    let fetched = try url.resourceValues(forKeys: listingKeys)
                    values = fetched
                } catch {
                    let path = relativePath(of: url) ?? url.lastPathComponent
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
        else { try appendFiles(in: scanRoot) }
        if listed.count > 1 {
            var filesByPath = listed.map { (url: $0, path: $0.path) }
            filesByPath.sort { $0.path < $1.path }
            listed = filesByPath.map(\.url)
        }
        result.failedDirectoryPaths = unreadableDirectories.compactMap(relativePath(of:))
        result.issues = directoryIssues
        result.failures = listingFailures
        var directoryCover: (id: String, candidates: [URL], signature: [String])?
        var checkedCoverArtwork: (id: String, data: Data?, key: String?)?
        struct ArtworkStorage {
            let directory: URL?
            var created = false
            var knownKeys: Set<String> = []

            init(directory: URL?, manager: FileManager) {
                self.directory = directory
                if let directory, let existingFiles = try? manager.contentsOfDirectory(atPath: directory.path) {
                    created = true
                    knownKeys.reserveCapacity(existingFiles.count)
                    for file in existingFiles where file.hasSuffix(".image") {
                        knownKeys.insert(String(file.dropLast(6)))
                    }
                }
            }

            mutating func store(_ data: Data) throws -> String? {
                guard let directory else { return nil }
                try Task.checkCancellation()
                let key = SHA256.hexDigest(of: data)
                if knownKeys.contains(key) { return key }
                let manager = FileManager.default
                do {
                    if !created {
                        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
                        created = true
                    }
                    let file = directory.appending(path: key + ".image")
                    var isDir: ObjCBool = false
                    if manager.fileExists(atPath: file.path, isDirectory: &isDir) {
                        guard !isDir.boolValue else { throw CocoaError(.fileWriteFileExists) }
                    } else {
                        try Task.checkCancellation()
                        try data.write(to: file, options: .atomic)
                    }
                    knownKeys.insert(key)
                    return key
                } catch is CancellationError { throw CancellationError() }
                catch { throw ArtworkWriteFailure(underlying: error) }
            }

            mutating func externalize(_ original: LocalTrack) throws -> LocalTrack {
                guard let data = original.artworkData, let key = try store(data) else { return original }
                var track = original
                track.artworkData = nil
                track.artworkKey = key
                return track
            }
        }
        var artworkStorage = ArtworkStorage(directory: artworkDirectory, manager: manager)

        struct PendingRead: Sendable {
            let slotIndex: Int
            let url: URL
            let relative: String
            let directory: URL
            let directoryID: String
            let creationDate: Date?
            let fingerprint: LocalFileFingerprint
            let coverCandidates: [URL]
        }

        var orderedSlots: [LocalTrack?] = []
        orderedSlots.reserveCapacity(listed.count)
        var pendingReads: [PendingRead] = []

        for url in listed {
            try Task.checkCancellation()
            let relative: String
            let directoryID: String
            if selectedFiles == nil, url.path.hasPrefix(rootPrefix), url.path.count > rootPrefix.count {
                let relSub = url.path.dropFirst(rootPrefix.count)
                relative = String(relSub)
                if let lastSlash = relSub.lastIndex(of: "/") {
                    directoryID = String(relSub[..<lastSlash])
                } else {
                    directoryID = ""
                }
            } else {
                let components = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
                guard components.starts(with: rootComponents), components.count > rootComponents.count else {
                    let invalidName = url.lastPathComponent
                    result.failures.append(invalidName)
                    result.issues.append("\(invalidName)：文件路径不在音乐目录中。")
                    continue
                }
                relative = components.dropFirst(rootComponents.count).joined(separator: "/")
                directoryID = components.dropFirst(rootComponents.count).dropLast().joined(separator: "/")
            }
            let ext = url.pathExtension.lowercased()
            guard Self.supportedExtensions.contains(ext) else {
                if Self.knownUnsupportedAudioExtensions.contains(ext) || UTType(filenameExtension: ext)?.conforms(to: .audio) == true {
                    result.unsupportedCount += 1
                }
                continue
            }
            do {
                let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .creationDateKey])
                let directory = url.deletingLastPathComponent()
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
                let fingerprint = LocalFileFingerprint(version: 4, size: values.fileSize ?? 0, modified: values.contentModificationDate, covers: cover.signature)
                if let old = previous[relative], old.fingerprint == fingerprint {
                    orderedSlots.append(try artworkStorage.externalize(old))
                    result.reusedCount += 1
                    continue
                }
                let slotIndex = orderedSlots.count
                orderedSlots.append(nil)
                pendingReads.append(PendingRead(
                    slotIndex: slotIndex, url: url, relative: relative, directory: directory,
                    directoryID: directoryID, creationDate: values.creationDate,
                    fingerprint: fingerprint, coverCandidates: cover.candidates))
            } catch is CancellationError { throw CancellationError() }
            catch let error as ArtworkWriteFailure { throw error.underlying }
            catch { result.failures.append(relative); result.issues.append("\(relative)：\(error.localizedDescription)") }
        }

        if !pendingReads.isEmpty {
            enum ReadOutcome: Sendable {
                case success(Int, LocalAudioMetadata)
                case failure(Int, String, String)
            }
            var metadataBySlot: [Int: LocalAudioMetadata] = Dictionary(minimumCapacity: pendingReads.count)
            var failureByPendingIndex: [Int: (relative: String, description: String)] = [:]
            let maxConcurrency = 6
            try await withThrowingTaskGroup(of: ReadOutcome.self) { group in
                var nextIndex = 0
                func submitNext() {
                    guard nextIndex < pendingReads.count else { return }
                    let idx = nextIndex
                    let item = pendingReads[idx]
                    nextIndex += 1
                    group.addTask {
                        try Task.checkCancellation()
                        do {
                            let meta = try await LocalAudioMetadataReader.read(item.url)
                            return .success(idx, meta)
                        } catch is CancellationError {
                            throw CancellationError()
                        } catch {
                            return .failure(idx, item.relative, error.localizedDescription)
                        }
                    }
                }
                for _ in 0..<min(maxConcurrency, pendingReads.count) { submitNext() }
                while let outcome = try await group.next() {
                    try Task.checkCancellation()
                    switch outcome {
                    case .success(let idx, let meta):
                        metadataBySlot[idx] = meta
                    case .failure(let idx, let rel, let desc):
                        failureByPendingIndex[idx] = (rel, desc)
                    }
                    submitNext()
                }
            }
            try Task.checkCancellation()
            guard generation == scanGeneration else { throw CancellationError() }

            for (idx, item) in pendingReads.enumerated() {
                try Task.checkCancellation()
                if let failure = failureByPendingIndex[idx] {
                    result.failures.append(failure.relative)
                    result.issues.append("\(failure.relative)：\(failure.description)")
                    continue
                }
                guard var metadata = metadataBySlot[idx] else { continue }
                do {
                    var artworkKey: String?
                    if let embedded = metadata.artworkData {
                        artworkKey = try artworkStorage.store(embedded)
                        if artworkKey != nil { metadata.artworkData = nil }
                    } else {
                        if let checked = checkedCoverArtwork, checked.id == item.directoryID {
                            metadata.artworkData = checked.data
                            artworkKey = checked.key
                        } else {
                            let data = LocalAudioMetadataReader.coverArtwork(from: item.coverCandidates)
                            artworkKey = try data.flatMap { try artworkStorage.store($0) }
                            metadata.artworkData = artworkKey == nil ? data : nil
                            checkedCoverArtwork = (item.directoryID, metadata.artworkData, artworkKey)
                        }
                    }
                    let resolvedAlbum = Self.resolveAlbumIdentity(
                        taggedAlbum: metadata.album,
                        directoryID: item.directoryID,
                        leafDirectoryName: item.directory.lastPathComponent
                    )
                    orderedSlots[item.slotIndex] = LocalTrack(
                        id: item.relative,
                        title: metadata.title.isEmpty ? item.url.deletingPathExtension().lastPathComponent : metadata.title,
                        artist: metadata.artist.isEmpty ? "未知艺人" : metadata.artist,
                        album: resolvedAlbum.album,
                        albumArtist: metadata.albumArtist.isEmpty ? (metadata.artist.isEmpty ? "未知艺人" : metadata.artist) : metadata.albumArtist,
                        trackNumber: metadata.trackNumber, duration: metadata.duration, artworkData: metadata.artworkData,
                        addedDate: previous[item.relative]?.addedDate ?? item.creationDate ?? .distantPast,
                        albumDirectory: resolvedAlbum.albumDirectory,
                        discNumber: metadata.discNumber > 0 ? metadata.discNumber : Self.folderDisc(item.directory.lastPathComponent),
                        fingerprint: item.fingerprint, artworkKey: artworkKey, year: metadata.year, provenance: metadata.provenance)
                } catch is CancellationError { throw CancellationError() }
                catch let error as ArtworkWriteFailure { throw error.underlying }
                catch { result.failures.append(item.relative); result.issues.append("\(item.relative)：\(error.localizedDescription)") }
            }
        }

        result.tracks = orderedSlots.compactMap { $0 }
        let emitted = Set(result.tracks.map(\.id))
        let failures = Set(result.failures)
        let retained = previousTracks.filter { old in
            !emitted.contains(old.id) && (failures.contains(old.id) || result.failedDirectoryPaths.contains { old.id.hasPrefix($0 + "/") })
        }
        do {
            for old in retained {
                result.tracks.append(try artworkStorage.externalize(old))
            }
        }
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

