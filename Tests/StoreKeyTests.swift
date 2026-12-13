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
}
