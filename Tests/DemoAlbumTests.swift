import XCTest
@testable import Verse

/// XCTest, not Swift Testing: the add and remove go through the app's real library files,
/// which parallel tests must not share.
@MainActor
final class DemoAlbumTests: XCTestCase {
    func testDemoAlbumsAddAndRemove() async throws {
        let store = LibraryStore()
        try XCTSkipIf(store.hasDemoAlbums, "demo albums already added on this device")
        await store.addDemoAlbums()
        let demo = store.items.filter { $0.folders.first == "Verse Demo Albums" }
        XCTAssertEqual(demo.count, 6)
        XCTAssertEqual(Set(demo.map(\.album)), ["Test Pattern", "Night Shapes", "Word by Word"])
        let counted = try XCTUnwrap(demo.first { $0.title == "Count In" })
        let raw = try XCTUnwrap(LyricsResolver.cachedRaw(for: counted.id.uuidString))
        XCTAssertFalse(LRCParser.parse(raw).lines[0].words.isEmpty)
        XCTAssertTrue(demo.allSatisfy { Artwork.hasArt(for: $0.id.uuidString) })

        store.removeDemoAlbums()
        store.flush()
        XCTAssertFalse(store.hasDemoAlbums)
        XCTAssertTrue(store.items.filter { $0.folders.first == "Verse Demo Albums" }.isEmpty)
        XCTAssertFalse(demo.contains { Artwork.hasArt(for: $0.id.uuidString) })
    }
}
