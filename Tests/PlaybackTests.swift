import AVFoundation
import XCTest
@testable import Verse

/// Queue and engine wiring. XCTest, not Swift Testing: a Coordinator owns the app's one queue
/// file and remote command targets, so these must not run alongside each other.
@MainActor
final class PlaybackTests: XCTestCase {
    /// Items whose bookmark resolves nowhere: a start fails at once, with no network.
    private func items(_ n: Int) -> [Verse.LibraryItem] {
        (0..<n).map { Verse.LibraryItem(title: "t\($0)", artist: "", source: .file(bookmark: Data()),
                                  isVideo: false) }
    }

    func testNewQueueStartsUnshuffled() {
        let c = Coordinator(library: LibraryStore())
        let first = items(6), second = items(4)
        c.play(first[0], in: first)
        c.toggleShuffle()
        c.play(second[0], in: second)
        XCTAssertFalse(c.isShuffled)
        c.toggleShuffle()
        c.toggleShuffle()
        XCTAssertEqual(c.upNext.map(\.id), second.dropFirst().map(\.id))
    }

    func testWidgetAndRemoteGoThroughTheCoordinator() {
        let c = Coordinator(library: LibraryStore())
        XCTAssertTrue(PlaybackBridge.shared.controls === c)
        XCTAssertTrue(c.player.remote === c)
    }

    func testFailedTrackSaysSoAndMovesOnWithoutWrapping() {
        let c = Coordinator(library: LibraryStore())
        let queue = items(2)
        c.repeatMode = .all
        c.play(queue[0], in: queue)
        c.player.onFailed?()
        XCTAssertEqual(c.nowPlayingItemID, queue[1].id)
        XCTAssertNotNil(c.lastError)
        c.player.onFailed?()
        XCTAssertEqual(c.nowPlayingItemID, queue[1].id)   // last track: no wrap to the first
    }

    func testLoadStartsTheNewTrackAtZero() {
        let player = Player()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("none.mp3")
        let key = UUID().uuidString
        player.seek(to: 42)
        player.load(.init(url: url, title: "A", artist: "", resumeKey: key), lyrics: nil,
                    autoplay: false)
        XCTAssertEqual(player.position, 0)
        player.load(.init(url: url, title: "B", artist: "", resumeKey: UUID().uuidString),
                    lyrics: nil, autoplay: false)
        XCTAssertEqual(UserDefaults.standard.double(forKey: "resume." + key), 0)
        player.stop()
    }

    func testLateSkipSegmentsReachOnlyTheirTrack() {
        let player = Player()
        let a = URL(string: "https://example.com/a")!, b = URL(string: "https://example.com/b")!
        player.load(.init(url: a, title: "A", artist: ""), lyrics: nil, autoplay: false)
        player.attach(skipSegments: [(start: 5, end: 20)], forURL: b)
        XCTAssertTrue(player.current?.skipSegments.isEmpty ?? false)
        player.attach(skipSegments: [(start: 5, end: 20)], forURL: a)
        XCTAssertEqual(player.current?.skipSegments.first?.end, 20)
        player.stop()
    }

    func testVideoEndReachesTheQueue() async {
        let video = AirPlayVideoPlayer()
        let ended = expectation(description: "end of video reported")
        video.onFinished = { ended.fulfill() }
        video.load(url: FileManager.default.temporaryDirectory.appendingPathComponent("none.mp4"))
        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification,
                                        object: video.player.currentItem)
        await fulfillment(of: [ended], timeout: 2)
        video.stop()
    }
}
