import Foundation
import Testing
@testable import Verse

/// Keys for picked folders and the paths of sidecars in a picked sidecar folder.
@MainActor
struct StoreKeyTests {
    @Test func samePathKeepsItsKey() {
        let key = LibraryStore.rootKey(name: "Music", path: "/a/Music",
                                       known: ["Music 2": "/a/Music"], taken: ["Music", "Music 2"])
        #expect(key == "Music 2")
    }

    @Test func otherFolderWithTheSameNameGetsANumber() {
        #expect(LibraryStore.rootKey(name: "Music", path: "/b/Music",
                                     known: ["Music": "/a/Music"], taken: ["Music"]) == "Music 2")
        #expect(LibraryStore.rootKey(name: "Music", path: "/c/Music", known: [:],
                                     taken: ["Music", "Music 2"]) == "Music 3")
        #expect(LibraryStore.rootKey(name: "Music", path: "/a/Music", known: [:], taken: []) == "Music")
    }

    @Test func sidecarPathKeepsTheFolders() {
        let dir = URL(fileURLWithPath: "/sidecars", isDirectory: true)
        let a = LibraryStore.sidecarBase(in: dir, folders: ["Music", "Album A"], name: "01 Intro")
        let b = LibraryStore.sidecarBase(in: dir, folders: ["Music", "Album B"], name: "01 Intro")
        #expect(a.path == "/sidecars/Music/Album A/01 Intro")
        #expect(a != b)
        #expect(LibraryStore.sidecarBase(in: dir, folders: [], name: "Loose").path == "/sidecars/Loose")
    }

    @Test func albumsWithOneNameInTwoFoldersStayApart() {
        func track(_ folders: [String]) -> Verse.LibraryItem {
            var t = Verse.LibraryItem(title: "t", artist: "a", source: .file(bookmark: Data()),
                                      isVideo: false)
            t.album = "Greatest Hits"
            t.importFolders = folders
            return t
        }
        let one = track(["Music", "Band One", "Greatest Hits"])
        let two = track(["Music", "Band Two", "Greatest Hits"])
        let disc2 = track(["Music", "Band One", "Greatest Hits", "Disc 2"])
        #expect(one.albumKey != two.albumKey)
        #expect(one.albumKey == disc2.albumKey)
        #expect(Verse.LibraryItem.albumName(ofKey: one.albumKey) == "Greatest Hits")
        #expect(Verse.LibraryItem.albumName(ofKey: "Plain Artist") == "Plain Artist")
        var moved = one
        moved.folders = ["Playlists", "Road Trip"]
        #expect(moved.albumKey == one.albumKey)   // an in-app move keeps the album
    }
}
