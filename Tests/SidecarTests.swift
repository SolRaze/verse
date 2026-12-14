import XCTest
import UIKit
@testable import Verse

/// "Colour From Cover": a solid-red cover must yield a red-ish accent, not grey.
final class DominantColorTests: XCTestCase {
    func testRedImageGivesRedAccent() throws {
        let img = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).image { ctx in
            UIColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1).setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let c = try XCTUnwrap(Artwork.dominantColor(img))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        c.getRed(&r, green: &g, blue: &b, alpha: nil)
        XCTAssertGreaterThan(r, g + 0.3)   // clearly red-dominant
        XCTAssertGreaterThan(r, b + 0.3)
    }
}

/// In-place metadata: sidecar tags win over filename parsing, and a re-import keeps
/// item identity so play counts / likes / id-keyed caches survive.
@MainActor
final class SidecarTests: XCTestCase {

    func testSidecarReadAndReimportKeepsIdentity() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("SidecarTest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("not really audio".utf8).write(to: root.appendingPathComponent("Nobody - Placeholder.mp3"))
        try Data(#"{"title":"Real Title","artist":"Real Artist","liked":true,"album":"Real Album","playCount":5}"#.utf8)
            .write(to: root.appendingPathComponent("Nobody - Placeholder.verse.json"))

        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }   // keep the test-host library clean

        await store.add(pickedURLs: [root])
        let first = try XCTUnwrap(store.items.first { $0.folders == [rootName] })
        XCTAssertEqual(first.title, "Real Title")     // sidecar beat the filename parse
        XCTAssertEqual(first.artist, "Real Artist")
        XCTAssertTrue(first.liked)
        XCTAssertEqual(first.album, "Real Album")     // album rides the sidecar
        XCTAssertEqual(first.playCount, 5)            // play history restored (rebuild path)

        store.recordPlay(first)
        store.edit(first.id) { $0.liked.toggle() }    // `first` is stale here, like a queue copy
        XCTAssertEqual(store.items.first { $0.id == first.id }?.liked, false)
        XCTAssertEqual(store.items.first { $0.id == first.id }?.playCount, 6)
        await store.add(pickedURLs: [root])                 // re-import the same tree
        let again = try XCTUnwrap(store.items.first { $0.folders == [rootName] })
        XCTAssertEqual(again.id, first.id)            // identity survived
        XCTAssertEqual(again.playCount, 6)            // in-app history beats the sidecar's
    }

    /// #6c: a hand-edited field is frozen against auto-fetch, and the freeze rides the sidecar —
    /// if it didn't, a re-import would forget it and the next online pass would undo the edit.
    func testFrozenFieldsSurviveTheSidecar() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("FreezeTest-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        try Data("not really audio".utf8).write(to: root.appendingPathComponent("Nobody - Frozen.mp3"))
        try Data(#"{"title":"Kept Title","artist":"Kept Artist","album":"Kept Album","frozenFields":["title","album"]}"#.utf8)
            .write(to: root.appendingPathComponent("Nobody - Frozen.verse.json"))

        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        let item = try XCTUnwrap(store.items.first { $0.folders == [rootName] })
        XCTAssertTrue(item.isFrozen(.title))
        XCTAssertTrue(item.isFrozen(.album))
        XCTAssertFalse(item.isFrozen(.artist))    // untouched fields still take online metadata
        XCTAssertFalse(item.isFrozen(.artwork))
    }

    private func tempDir(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A store file that does not decode is moved aside, not left to be overwritten.
    func testUnreadableStoreFileIsSetAside() throws {
        let dir = try tempDir("StoreFile")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("library.json")
        try Data("{ not json".utf8).write(to: file)
        XCTAssertNil(StoreFile.load([Verse.LibraryItem].self, from: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let left = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        XCTAssertEqual(left.count, 1)
        XCTAssertTrue(left[0].hasPrefix("library.unreadable-"))
        XCTAssertNotNil(StoreFile.setAsideMessage)
    }

    /// A re-import that lists no media (folder emptied, unreadable, still in iCloud) keeps the
    /// earlier import.
    func testReimportWithNoMediaKeepsItems() async throws {
        let root = try tempDir("EmptyReimport")
        defer { try? FileManager.default.removeItem(at: root) }
        let song = root.appendingPathComponent("Nobody - Kept.mp3")
        try Data("not really audio".utf8).write(to: song)
        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        XCTAssertEqual(store.items.filter { $0.folders.first == rootName }.count, 1)
        try FileManager.default.removeItem(at: song)
        await store.add(pickedURLs: [root])
        XCTAssertEqual(store.items.filter { $0.folders.first == rootName }.count, 1)
    }

    /// Two different folders with one name both stay; picking either again keeps its own key.
    func testSameNameFoldersBothStay() async throws {
        let parentA = try tempDir("SameNameA"), parentB = try tempDir("SameNameB")
        defer { try? FileManager.default.removeItem(at: parentA)
                try? FileManager.default.removeItem(at: parentB) }
        let name = "Music-\(UUID().uuidString)"
        let a = parentA.appendingPathComponent(name), b = parentB.appendingPathComponent(name)
        for (dir, song) in [(a, "Nobody - A.mp3"), (b, "Nobody - B.mp3")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("not really audio".utf8).write(to: dir.appendingPathComponent(song))
        }
        let store = LibraryStore()
        defer { store.removeFolder([name]); store.removeFolder([name + " 2"]); store.flush() }

        await store.add(pickedURLs: [a])
        await store.add(pickedURLs: [b])
        await store.add(pickedURLs: [a])
        XCTAssertEqual(store.items.first { $0.folders == [name] }?.title, "A")
        XCTAssertEqual(store.items.first { $0.folders == [name + " 2"] }?.title, "B")
        XCTAssertEqual(store.items.filter { $0.folders.first?.hasPrefix(name) == true }.count, 2)
    }

    /// Two same-name folders picked at once still get separate keys: the scan runs off the main
    /// actor, and the second import waits for the first.
    func testPicksAtOnceGetSeparateKeys() async throws {
        let parentA = try tempDir("AtOnceA"), parentB = try tempDir("AtOnceB")
        defer { try? FileManager.default.removeItem(at: parentA)
                try? FileManager.default.removeItem(at: parentB) }
        let name = "Music-\(UUID().uuidString)"
        let a = parentA.appendingPathComponent(name), b = parentB.appendingPathComponent(name)
        for (dir, song) in [(a, "Nobody - A.mp3"), (b, "Nobody - B.mp3")] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("not really audio".utf8).write(to: dir.appendingPathComponent(song))
        }
        let store = LibraryStore()
        defer { store.removeFolder([name]); store.removeFolder([name + " 2"]); store.flush() }

        async let first: Void = store.add(pickedURLs: [a])
        async let second: Void = store.add(pickedURLs: [b])
        _ = await (first, second)
        let keys = Set(store.items.compactMap { $0.folders.first }.filter { $0.hasPrefix(name) })
        XCTAssertEqual(keys, [name, name + " 2"])
    }

    /// A stream moved into an imported folder is still there after the folder is imported again.
    func testStreamInFolderSurvivesReimport() async throws {
        let root = try tempDir("StreamReimport")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not really audio".utf8).write(to: root.appendingPathComponent("Nobody - File.mp3"))
        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        let url = URL(string: "https://www.youtube.com/watch?v=\(UUID().uuidString)")!
        store.add(youtubeURL: url)
        let stream = try XCTUnwrap(store.items.last)
        store.move(stream, to: [rootName])
        await store.add(pickedURLs: [root])
        XCTAssertEqual(store.items.first { $0.id == stream.id }?.folders, [rootName])
    }

    /// A file picked on its own and moved into an imported folder in the app stays, with its
    /// history, when the folder is imported again.
    func testLooseFileInFolderSurvivesReimport() async throws {
        let root = try tempDir("LooseReimport"), elsewhere = try tempDir("Elsewhere")
        defer { try? FileManager.default.removeItem(at: root)
                try? FileManager.default.removeItem(at: elsewhere) }
        try Data("not really audio".utf8).write(to: root.appendingPathComponent("Nobody - In.mp3"))
        let name = "Loose \(UUID().uuidString)"
        let file = elsewhere.appendingPathComponent(name + ".mp3")
        try Data("not really audio".utf8).write(to: file)
        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        store.add(pickedFiles: [file])
        let loose = try XCTUnwrap(store.items.first { $0.title == name })
        store.edit(loose.id) { $0.playCount = 3 }
        store.move(loose, to: [rootName])
        await store.add(pickedURLs: [root])
        XCTAssertEqual(store.items.first { $0.id == loose.id }?.playCount, 3)
        XCTAssertEqual(store.items.filter { $0.folders == [rootName] }.count, 2)
        // Saved before `importFolders` existed: where the file is decides.
        store.edit(loose.id) { $0.importFolders = nil }
        await store.add(pickedURLs: [root])
        XCTAssertNotNil(store.items.first { $0.id == loose.id })
        XCTAssertEqual(store.items.filter { $0.folders == [rootName] }.count, 2)
    }

    /// In a picked sidecar folder, two tracks with one file name keep separate sidecars, and a
    /// sidecar saved under the file name alone is still read and copied to its folder path.
    func testPickedSidecarFolderKeepsFolders() async throws {
        let fm = FileManager.default
        let root = try tempDir("PickedSidecar"), sidecars = try tempDir("Sidecars")
        defer { try? fm.removeItem(at: root); try? fm.removeItem(at: sidecars) }
        for album in ["Album A", "Album B"] {
            let dir = root.appendingPathComponent(album)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("not really audio".utf8).write(to: dir.appendingPathComponent("01 Intro.mp3"))
        }
        try Data(#"{"title":"Old Flat","artist":"Someone"}"#.utf8)
            .write(to: sidecars.appendingPathComponent("01 Intro.verse.json"))
        let store = LibraryStore()
        let rootName = root.lastPathComponent
        store.setCustomSidecarFolder(sidecars)
        defer { store.setCustomSidecarFolder(nil); store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        let a = try XCTUnwrap(store.items.first { $0.folders == [rootName, "Album A"] })
        XCTAssertEqual(a.title, "Old Flat")
        let keyedA = sidecars.appendingPathComponent("\(rootName)/Album A/01 Intro.verse.json")
        XCTAssertTrue(fm.fileExists(atPath: keyedA.path))

        store.edit(a.id) { $0.title = "Only A" }
        let b = try XCTUnwrap(store.items.first { $0.folders == [rootName, "Album B"] })
        store.edit(b.id) { $0.title = "Only B" }
        let tagsA = try JSONDecoder().decode(SidecarTags.self, from: Data(contentsOf: keyedA))
        XCTAssertEqual(tagsA.title, "Only A")
    }

    /// A track number set in the app reaches the sidecar beside the file.
    func testTrackNumberReachesTheSidecar() async throws {
        let root = try tempDir("NumberSidecar")
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("not really audio".utf8).write(to: root.appendingPathComponent("Nobody - Numbered.mp3"))
        let store = LibraryStore()
        let rootName = root.lastPathComponent
        defer { store.removeFolder([rootName]); store.flush() }

        await store.add(pickedURLs: [root])
        let item = try XCTUnwrap(store.items.first { $0.folders == [rootName] })
        store.edit(item.id) { $0.trackNumber = 7 }
        let tags = try JSONDecoder().decode(SidecarTags.self, from: Data(contentsOf:
            root.appendingPathComponent("Nobody - Numbered.verse.json")))
        XCTAssertEqual(tags.trackNumber, 7)
    }

    /// An old sidecar has no `frozenFields` key at all; it must still decode, with nothing frozen.
    func testSidecarWithoutFrozenFieldsDecodes() throws {
        let json = #"{"title":"T","artist":"A"}"#
        let tags = try JSONDecoder().decode(SidecarTags.self, from: Data(json.utf8))
        XCTAssertNil(tags.frozenFields)
    }
}

/// A moved file re-imports under its old id when its sidecar matches exactly one missing item.
@MainActor
final class MovedMatchTests: XCTestCase {
    func testMatchesOnlyUnambiguous() {
        func item(_ t: String, _ album: String = "Thriller") -> Verse.LibraryItem {
            var i = Verse.LibraryItem(title: t, artist: "Michael Jackson",
                                      source: .youtube(watchURL: URL(string: "https://y/\(t)")!),
                                      isVideo: false)
            i.album = album
            return i
        }
        let a = item("Beat It"), b = item("Human Nature"), c = item("Human Nature", "Live")
        let tags = SidecarTags(title: "Beat It", artist: "Michael Jackson", album: "Thriller")
        XCTAssertEqual(LibraryStore.movedMatch(for: tags, in: [a, b, c])?.id, a.id)
        XCTAssertNil(LibraryStore.movedMatch(for: tags, in: [b, c]))
        let dup = SidecarTags(title: "Human Nature", artist: "Michael Jackson")
        XCTAssertNil(LibraryStore.movedMatch(for: dup, in: [a, b, c]))
    }
}
