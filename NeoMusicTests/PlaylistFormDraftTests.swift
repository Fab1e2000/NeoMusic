@testable import FrontAMPages
import XCTest
@testable import NeoMusic

@MainActor
final class PlaylistFormDraftTests: XCTestCase {
    func testAddMusicBecomesAvailableOnlyAfterCloudDraftLoads() async throws {
        let gate = SessionActivation()
        let entered = expectation(description: "Editor requested its baseline")
        let baseline = LibrarySongItem(id: "original", title: "Original", artist: "", album: "",
                                      albumArtist: "", trackNumber: 0, artwork: .missing)
        let addition = LibrarySongItem(id: "addition", title: "Addition", artist: "", album: "",
                                      albumArtist: "", trackNumber: 0, artwork: .missing)
        let writer = SuspendedWriter(gate: gate, entered: entered, baseline: [baseline])
        var item = LibraryPlaylistItem(id: "cloud", title: "Playlist", artwork: .playlist)
        item.isAccountEditable = true
        let library = PlaylistLibrary(playlists: [item])
        library.accountWriter = writer
        let draft = PlaylistEditingDraft()
        let loading = Task { @MainActor in
            try await draft.load(item.id, from: library, initialText: nil)?.id
        }
        await fulfillment(of: [entered], timeout: 5)
        XCTAssertFalse(draft.isReady)
        draft.add([addition], prepend: true)
        XCTAssertTrue(draft.tracks.isEmpty)
        try await gate.complete()
        let loadedID = try await loading.value
        XCTAssertEqual(loadedID, item.id)
        XCTAssertTrue(draft.isReady)
        XCTAssertEqual(draft.original?.songIDs, [baseline.id])
        draft.add([addition], prepend: true)
        XCTAssertEqual(draft.tracks.map(\.id), [addition.id, baseline.id])
        let reloaded = try await draft.load(item.id, from: library, initialText: nil)
        XCTAssertNil(reloaded)
        XCTAssertEqual(draft.tracks.map(\.id), [addition.id, baseline.id])
        XCTAssertEqual(writer.reads, 1)
    }

    private final class SuspendedWriter: AccountPlaylistWriting {
        let gate: SessionActivation
        let entered: XCTestExpectation
        let baseline: [LibrarySongItem]
        var reads = 0
        let accountDeletionMessage = ""
        let isSignedInForPlaylists = true
        init(gate: SessionActivation, entered: XCTestExpectation, baseline: [LibrarySongItem]) {
            self.gate = gate
            self.entered = entered
            self.baseline = baseline
        }
        func editingTracks(in id: String) async throws -> [LibrarySongItem] {
            reads += 1
            _ = try await gate.activate { [entered] in entered.fulfill() }
            return baseline
        }
        func createAccountPlaylist(title: String, isPublic: Bool, folderID: String?) async throws -> String {
            XCTFail("Opening the editor must not create a playlist")
            return ""
        }
        func apply(_ change: AccountPlaylistEdit, to id: String) async throws -> Int {
            XCTFail("Loading the draft must not write")
            return 0
        }
    }

    func testNewPlaylistIsUnchangedUntilItHasMeaningfulTitleOrCover() {
        let initial = PlaylistDraftSnapshot()

        XCTAssertFalse(initial.hasChanges(title: ""))
        XCTAssertFalse(initial.hasChanges(title: " \n\t "))
        XCTAssertTrue(initial.hasChanges(title: "新的播放列表"))
        XCTAssertTrue(initial.hasChanges(title: "", hasCoverChange: true))
    }

    func testTitleChangesBecomeCleanWhenRestoredToSavedValue() {
        let initial = PlaylistDraftSnapshot(title: " 原来的标题\n")

        XCTAssertFalse(initial.hasChanges(title: "原来的标题"))
        XCTAssertTrue(initial.hasChanges(title: "新的标题"))
        XCTAssertFalse(initial.hasChanges(title: "\t原来的标题 "))
    }

    func testDescriptionChangesArePreservedAndCanBeReverted() {
        let initial = PlaylistDraftSnapshot(title: "播放列表", description: "原来的描述")

        XCTAssertFalse(initial.hasChanges(title: "播放列表", description: "原来的描述"))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", description: "新的描述"))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", description: "原来的描述\n"))
        XCTAssertFalse(initial.hasChanges(title: "播放列表", description: "原来的描述"))
    }

    func testSongMembershipAndOrderChangesCanBeReverted() {
        let initial = PlaylistDraftSnapshot(title: "播放列表", songIDs: ["first", "second"])

        XCTAssertFalse(initial.hasChanges(title: "播放列表", songIDs: ["first", "second"]))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", songIDs: ["second", "first"]))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", songIDs: ["first", "second", "third"]))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", songIDs: ["first"]))
        XCTAssertTrue(initial.hasChanges(title: "播放列表", songIDs: []))
        XCTAssertFalse(initial.hasChanges(title: "播放列表", songIDs: ["first", "second"]))
    }

    func testCoverChangeMakesOtherwiseUnchangedDraftDirty() {
        let initial = PlaylistDraftSnapshot(title: "播放列表", description: "描述", songIDs: ["song"])

        XCTAssertTrue(initial.hasChanges(title: "播放列表", description: "描述", songIDs: ["song"], hasCoverChange: true))
        XCTAssertFalse(initial.hasChanges(title: "播放列表", description: "描述", songIDs: ["song"], hasCoverChange: false))
    }
}
