import Foundation
import Testing
@testable import Verse

/// Whole-list work done once instead of once per row.
struct SpeedTests {
    @Test func cacheListingSkipsMissesAndOtherFiles() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("[00:01.00]a".utf8).write(to: dir.appendingPathComponent("found.lrc"))
        try Data().write(to: dir.appendingPathComponent("miss.lrc"))
        try Data("x".utf8).write(to: dir.appendingPathComponent("other.txt"))
        #expect(nonEmptyStems(in: dir, ext: "lrc") == ["found"])
    }

    @Test func playlistIndexMatchesLocalFilesOnly() throws {
        let file = Verse.LibraryItem(title: "Slow Tide", artist: "Nobody",
                                     source: .file(bookmark: Data()), isVideo: false)
        let stream = Verse.LibraryItem(title: "Night Bus", artist: "Nobody",
                                       source: .youtube(watchURL: URL(string: "https://example.com")!),
                                       isVideo: false)
        let index = PlaylistMatcher.Index([stream, file])
        let hit = index.match(.init(title: "Nobody - Slow Tide (Official Video)", artist: ""))
        #expect(hit?.id == file.id)
        #expect(index.match(.init(title: "Night Bus", artist: "Nobody")) == nil)
    }
}
