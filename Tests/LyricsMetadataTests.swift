import Foundation
import Testing
@testable import Verse

/// Lyric offsets, track lengths, picked lyrics and feed titles.
struct LyricsMetadataTests {
    @Test func offsetSurvivesTheLrcText() throws {
        let parsed = LRCParser.parse("[offset:+500]\n[00:10.00]a")
        let text = try #require(parsed.lrcText)
        #expect(text.hasPrefix("[offset:+500]"))
        #expect(LRCParser.parse(text).offset == parsed.offset)
        #expect(LRCParser.parse("[00:10.00]a").lrcText?.contains("offset") == false)
    }

    /// One second of silence, 8 kHz mono 16-bit PCM.
    private func wav() throws -> URL {
        let samples = 8000
        func le<T: FixedWidthInteger>(_ v: T) -> Data { withUnsafeBytes(of: v.littleEndian) { Data($0) } }
        var d = Data("RIFF".utf8) + le(UInt32(36 + samples * 2)) + Data("WAVEfmt ".utf8)
        d += le(UInt32(16)) + le(UInt16(1)) + le(UInt16(1)) + le(UInt32(8000)) + le(UInt32(16000))
        d += le(UInt16(2)) + le(UInt16(16)) + Data("data".utf8) + le(UInt32(samples * 2))
        d += Data(count: samples * 2)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        try d.write(to: url)
        return url
    }

    @Test func durationIsReadFromTheFile() async throws {
        let url = try wav()
        defer { try? FileManager.default.removeItem(at: url) }
        let d = try #require(await LyricsResolver.mediaDuration(url))
        #expect(abs(d - 1) < 0.05)
        #expect(await LyricsResolver.mediaDuration(nil) == nil)
    }

    @Test func pickedLyricsOutliveTheCache() async throws {
        let key = "test-" + UUID().uuidString
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("lyrics/\(key).lrc")
        defer { try? FileManager.default.removeItem(at: LyricsResolver.keptDir.appendingPathComponent(key + ".lrc"))
                try? FileManager.default.removeItem(at: cache) }
        LyricsResolver.keep(lrcText: "[00:01.00]kept line", cacheKey: key)
        try FileManager.default.removeItem(at: cache)   // what Clear Caches or iOS does
        #expect(LyricsResolver.cachedRaw(for: key) == "[00:01.00]kept line")
        let back = await LyricsResolver.resolve(mediaURL: nil, title: "", artist: "",
                                                duration: nil, cacheKey: key)
        #expect(back?.lines.first?.text == "kept line")
    }

    @Test func feedTitlesLoseTheirEscapes() {
        #expect(PlaylistFetcher.xmlText("Tom &amp; Jerry &#39;live&#x27; &lt;3") == "Tom & Jerry 'live' <3")
        #expect(PlaylistFetcher.xmlText("no escapes") == "no escapes")
        #expect(PlaylistFetcher.xmlText("A & B &bogus; C") == "A & B &bogus; C")
    }
}
