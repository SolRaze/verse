import AVFoundation
import Foundation
import SwiftUI

/// Picks the engine and drives a play. The split (README): AVPlayer for anything that can
/// AirPlay to the car screen (YouTube video + mp4/mov/HLS), VLC for everything else.
/// Lyrics + CarPlay now-playing ride the VLC/audio path; the AVPlayer path is the video path.
///
/// Music-shaped YouTube plays (playlist entries, Spotify/SoundCloud matches) extract the
/// audio-only stream and go through VLC so they get lyrics, CarPlay, and the Live Activity —
/// same treatment as a local file. `item.isVideo` is the routing switch.
@MainActor
@Observable
final class Coordinator {
    enum Engine { case vlc, airplay }

    enum RepeatMode { case off, all, one }

    var engine: Engine = .vlc
    var showPlayer = false
    var busy = false
    var lastError: String?
    private(set) var queue: [LibraryItem] = [] { didSet { persistQueue() } }
    private(set) var queueIndex = 0 { didSet { persistQueue() } }
    private(set) var isShuffled = false
    var repeatMode: RepeatMode = .off

    /// Hold-to-lock on the repeat button (#12). Locked means repeat-one, pinned: tap does nothing
    /// until you hold again. The lock owns the button, which is the point — a stray tap mid-drive
    /// can't knock a track you're looping out of loop.
    private(set) var repeatLocked = false

    /// Restored when shuffle turns off.
    private var originalQueue: [LibraryItem] = []

    /// The start in flight. A newer start cancels it, so a slow lookup can't replace the track
    /// picked after it.
    private var startTask: Task<Void, Never>?
    /// The restored track's lyrics and cover, fetched on its first play.
    private var pendingExtras: (() -> Void)?

    /// Player burger "View Track" / "View Artist": lands in the Library stack. RootView flips
    /// the tab, LibraryView pushes the destination and clears this.
    enum DeepLink: Equatable { case folder([String]), artist(String), album(String) }
    var deepLink: DeepLink?

    func open(_ link: DeepLink) {
        showPlayer = false
        deepLink = link
    }

    /// What the mini bar and video pane show — kept here because the AVPlayer path has no
    /// published metadata of its own.
    private(set) var nowTitle = ""
    private(set) var nowArtist = ""

    let player = Player()
    let airPlayer = AirPlayVideoPlayer()

    /// Play state and play/pause for whichever engine is live. Controls outside the player
    /// sheet use these; `player.toggle()` alone is deaf while video plays through AVPlayer.
    var isPlaying: Bool { engine == .airplay ? airPlayer.isPlaying : player.isPlaying }
    func togglePlayback() {
        switch engine {
        case .vlc: player.toggle()
        case .airplay: airPlayer.isPlaying ? airPlayer.player.pause() : airPlayer.player.play()
        }
    }

    // Strong, not unowned: `start` runs inside a detached Task, so a play can outlive whoever
    // created the store, and LibraryStore holds no reference back — there's no cycle to break.
    private let library: LibraryStore

    var upNext: [LibraryItem] {
        queue.indices.contains(queueIndex + 1) ? Array(queue[(queueIndex + 1)...]) : []
    }

    /// Id of the item now playing, for the now-playing indicator on library rows.
    var nowPlayingItemID: UUID? {
        queue.indices.contains(queueIndex) ? queue[queueIndex].id : nil
    }

    /// The item now playing, for the player's burger menu (like / share / info).
    var nowPlayingItem: LibraryItem? {
        queue.indices.contains(queueIndex) ? queue[queueIndex] : nil
    }

    /// Queue-sheet editing. Offsets are into `upNext` (everything past the current track).
    func removeUpNext(at offsets: IndexSet) {
        for o in offsets.sorted(by: >) where queue.indices.contains(queueIndex + 1 + o) {
            queue.remove(at: queueIndex + 1 + o)
        }
    }

    func moveUpNext(from source: IndexSet, to destination: Int) {
        var next = upNext
        next.move(fromOffsets: source, toOffset: destination)
        queue = Array(queue.prefix(queueIndex + 1)) + next
    }

    /// "Add to Queue > Play Next": right after the current track. Nothing playing = just play it.
    func playNext(_ item: LibraryItem) {
        guard !queue.isEmpty else { return play(item, in: [item]) }
        queue.insert(item, at: min(queueIndex + 1, queue.count))
    }

    /// "Add to Queue > Play Last": end of the queue. Nothing playing = just play it.
    func playLast(_ item: LibraryItem) {
        guard !queue.isEmpty else { return play(item, in: [item]) }
        queue.append(item)
    }

    // MARK: - Queue persistence (survives force-quit; restored paused, nothing autoplays)

    private var queueFile: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("queue.json")
    }
    /// Library tracks are saved as ids and looked up again at launch; a `LibraryItem` carries a
    /// bookmark blob, and playing from Songs queues the whole library. `loose` holds the entries
    /// the library does not own (playlist streams, search results) in full.
    private struct SavedQueue: Codable { var ids: [UUID]; var loose: [LibraryItem]; var index: Int }

    private var queueSaveTask: Task<Void, Never>?
    /// Set by a queue change, cleared by the write. `flushQueue` runs on every trip to the
    /// background and writes nothing when the queue has not moved.
    private var queueDirty = false

    private func persistQueue() {
        queueDirty = true
        queueSaveTask?.cancel()
        queueSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.writeQueueNow()
        }
    }

    /// Write now, dropping any pending coalesced write — iOS can kill a backgrounded app without
    /// warning, so the debounce must not outlive the last moment we are certain to run.
    /// `VerseApp` calls this alongside `library.flush()`.
    func flushQueue() {
        queueSaveTask?.cancel()
        queueSaveTask = nil
        writeQueueNow()
    }

    private func writeQueueNow() {
        guard queueDirty else { return }
        let owned = Set(library.items.map(\.id))
        let saved = SavedQueue(ids: queue.map(\.id), loose: queue.filter { !owned.contains($0.id) },
                               index: queueIndex)
        // Stays dirty on a failed write, so the next flush retries.
        if (try? JSONEncoder().encode(saved).write(to: queueFile, options: .atomic)) != nil {
            queueDirty = false
        }
    }

    /// Rebuilds a saved queue against the library as it is now. Ids that resolve nowhere are
    /// dropped, and the index follows the track that was current, counted by position so a
    /// track queued twice comes back at the right copy.
    nonisolated static func restore(ids: [UUID], loose: [LibraryItem], index: Int,
                        library: [LibraryItem]) -> (queue: [LibraryItem], index: Int) {
        var byID = Dictionary(loose.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for item in library { byID[item.id] = item }
        let queue = ids.compactMap { byID[$0] }
        guard !queue.isEmpty else { return ([], 0) }
        guard ids.indices.contains(index), byID[ids[index]] != nil else {
            return (queue, min(max(0, index), queue.count - 1))
        }
        return (queue, ids[..<index].filter { byID[$0] != nil }.count)
    }

    // MARK: - Sleep timer (Settings › Playback)

    /// Whole minutes left on the timer, counted down once a minute.
    private(set) var sleepMinutes: Int?
    private var sleepTask: Task<Void, Never>?

    func setSleepTimer(minutes: Int?) {
        sleepTask?.cancel()
        sleepTask = nil
        sleepMinutes = minutes
        guard let minutes else { return }
        let end = ContinuousClock.now + .seconds(minutes * 60)
        sleepTask = Task { [weak self] in
            for left in stride(from: minutes - 1, through: 0, by: -1) {
                try? await Task.sleep(until: end - .seconds(left * 60), clock: .continuous)
                guard !Task.isCancelled else { return }
                self?.sleepMinutes = left > 0 ? left : nil
            }
            self?.player.pause()
            self?.airPlayer.player.pause()
        }
    }

    /// AirPlay video holds a security scope on its file; released on the next play or stop.
    /// Miss the release and it leaks one handle per video (#7).
    private var scopedVideoURL: URL?
    private func releaseVideoScope() {
        scopedVideoURL?.stopAccessingSecurityScopedResource()
        scopedVideoURL = nil
    }

    init(library: LibraryStore) {
        self.library = library
        // The stores are built before this, so any file they had to set aside is known here.
        lastError = StoreFile.setAsideMessage
        // A queue file in an older shape fails to decode and starts empty.
        if let data = try? Data(contentsOf: queueFile),
           let saved = try? JSONDecoder().decode(SavedQueue.self, from: data) {
            let restored = Self.restore(ids: saved.ids, loose: saved.loose, index: saved.index,
                                        library: library.items)
            if !restored.queue.isEmpty {
                queue = restored.queue
                queueIndex = restored.index
                queueDirty = false
                primeRestored()
            }
        }
        // Widget and remote buttons come here, so they reach whichever engine is live.
        PlaybackBridge.shared.controls = self
        player.remote = self
        player.onNext = { [weak self] in self?.advance(auto: false) }
        player.onPrevious = { [weak self] in self?.step(-1) }
        player.onFinished = { [weak self] in self?.advance(auto: true) }
        airPlayer.onFinished = { [weak self] in self?.advance(auto: true) }
        player.onPlay = { [weak self] in
            self?.pendingExtras?()
            self?.pendingExtras = nil
        }
        player.onFailed = { [weak self] in
            guard let self else { return }
            lastError = "\(nowTitle.isEmpty ? "This track" : nowTitle) could not be played."
            // On to the next track, without wrapping: a queue of dead streams must not loop.
            step(1)
        }
    }

    /// Launch restore: show the last-playing track in the mini-player and load it paused at its
    /// saved position, so the app opens where it left off. The lock screen follows on the first
    /// play: it needs an active audio session, and that stops other apps' audio. Files only —
    /// re-loading a YouTube stream would need a network fetch on cold start. No play is counted.
    private func primeRestored() {
        guard queue.indices.contains(queueIndex) else { return }
        let item = queue[queueIndex]
        nowTitle = item.title
        nowArtist = item.artist
        guard case .file = item.source, let url = library.resolveURL(item) else { return }
        engine = .vlc
        // No artwork or lyrics here: image(for:) decodes a 600px jpeg on the main actor, and this
        // runs during cold start. Both are fetched on the first play, from any button.
        player.load(Player.Item(url: url, title: item.title, artist: item.artist,
                                album: item.album,
                                scoped: true, resumeKey: item.id.uuidString),
                    lyrics: nil, autoplay: false, resumeToSaved: true)
        pendingExtras = { [weak self] in
            self?.resolveExtras(for: item, mediaURL: url, playbackURL: url, title: item.title)
        }
    }

    func toggleShuffle() {
        isShuffled.toggle()
        let current = queue.indices.contains(queueIndex) ? queue[queueIndex] : nil
        if isShuffled {
            originalQueue = queue
            var rest = queue
            if let c = current { rest.removeAll { $0.id == c.id } }
            rest.shuffle()
            queue = (current.map { [$0] } ?? []) + rest
            queueIndex = 0
        } else {
            if !originalQueue.isEmpty { queue = originalQueue }
            queueIndex = current.flatMap { c in queue.firstIndex { $0.id == c.id } } ?? queueIndex
        }
    }

    func cycleRepeat() {
        guard !repeatLocked else { return }   // #12: locked, so the tap is a no-op
        repeatMode = switch repeatMode { case .off: .all; case .all: .one; case .one: .off }
    }

    /// Hold the repeat button: lock repeat-one from any mode, or unlock back to off (#12).
    func toggleRepeatLock() {
        repeatLocked.toggle()
        repeatMode = repeatLocked ? .one : .off
    }

    /// Advance the queue. `auto` = the track ended on its own (honors repeat-one); manual next
    /// always moves forward. Both wrap when repeat-all is on.
    private func advance(auto: Bool) {
        if auto, repeatMode == .one {
            begin(queue[queueIndex])   // replay the same track
            return
        }
        let next = queueIndex + 1
        if queue.indices.contains(next) {
            queueIndex = next
            begin(queue[next])
        } else if repeatMode == .all, !queue.isEmpty {
            queueIndex = 0
            begin(queue[0])
        }
    }

    /// `resume: true` continues from the track's saved position (the album/launch Resume actions);
    /// a normal tap leaves it false and starts from the beginning.
    func play(_ item: LibraryItem, in allItems: [LibraryItem], resume: Bool = false) {
        replaceQueue(allItems)
        queueIndex = allItems.firstIndex(of: item) ?? 0
        begin(item, resume: resume)
    }

    /// Play a remote playlist from `index`. Every entry becomes a queue item: downloaded ones
    /// play the local file, YouTube ones stream, Spotify/SoundCloud ones get found via one
    /// YouTube search at play time (the `verse-search:` URL below).
    func play(_ playlist: RemotePlaylist, at index: Int) {
        let video = playlist.kind == .youtubeChannel
        let matcher = PlaylistMatcher.Index(library.items)
        replaceQueue(playlist.entries.map { entry in
            if let local = matcher.match(entry) { return local }
            let url = entry.watchURL
                ?? URL(string: "verse-search:?q=\(q(entry.artist + " " + entry.title))")!
            return LibraryItem(title: entry.title, artist: entry.artist,
                               source: .youtube(watchURL: url), isVideo: video)
        })
        guard !queue.isEmpty else { return }   // empty playlist: queue[-1] would crash
        queueIndex = min(index, queue.count - 1)
        begin(queue[queueIndex])
    }

    func skip(_ delta: Int) { step(delta) }

    /// A new queue starts unshuffled: the shuffle state of the one before does not carry over.
    private func replaceQueue(_ items: [LibraryItem]) {
        queue = items
        isShuffled = false
        originalQueue = []
    }

    private func begin(_ item: LibraryItem, resume: Bool = false) {
        startTask?.cancel()
        pendingExtras = nil
        startTask = Task { await start(item, resume: resume) }
    }

    /// A file handed over by Files or a share sheet ("Open in Verse"). Media is imported and
    /// played. A loose `.lrc` goes to the one track its filename names (SPEC §3); with no match
    /// it stays unattached and the user picks through the lyrics finder.
    func open(external url: URL) {
        if url.pathExtension.lowercased() == "lrc" {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let stem = url.deletingPathExtension().lastPathComponent
            guard let raw = try? String(contentsOf: url, encoding: .utf8), !raw.isEmpty else {
                lastError = "Could not read \(url.lastPathComponent)."
                return
            }
            var basenames: [UUID: String] = [:]
            for item in library.items {
                basenames[item.id] = item.basename
                    ?? library.resolveURL(item)?.deletingPathExtension().lastPathComponent
            }
            guard let target = Self.lyricsTarget(stem: stem, in: library.items, basenames: basenames)
            else {
                // The text is kept, not dropped (SPEC §3): the lyrics finder has a paste field.
                UIPasteboard.general.string = raw
                lastError = "No track matches \(url.lastPathComponent). Its text is copied: open the song's lyrics finder and paste it there."
                return
            }
            attachChosenLyrics(raw, to: target)
        } else if let item = library.add(openedFile: url) {
            play(item, in: [item])
        } else {
            lastError = "Verse cannot play \(url.lastPathComponent)."
        }
    }

    /// The one library track a loose lyrics file is named after, case-insensitive: the media
    /// file's basename first (`basenames`, item id to name), then `Title` or `Artist - Title`.
    /// Nil when none or more than one fits.
    nonisolated static func lyricsTarget(stem: String, in items: [LibraryItem],
                                         basenames: [UUID: String] = [:]) -> LibraryItem? {
        let want = stem.lowercased()
        let byFile = items.filter { basenames[$0.id]?.lowercased() == want }
        if !byFile.isEmpty { return byFile.count == 1 ? byFile[0] : nil }
        let hits = items.filter {
            $0.title.lowercased() == want || "\($0.artist) - \($0.title)".lowercased() == want
        }
        return hits.count == 1 ? hits[0] : nil
    }

    /// Lyrics the user chose for `item`: saved, and shown at once when it is the track playing.
    /// Matched on the queue's item id; streams have no resume key to match on.
    /// Not while a start is in flight: `nowPlayingItem` is already the next track then and
    /// `player.current` still the one before it. That load's `resolveExtras` reads the saved
    /// pick from the cache once the track is in.
    func attachChosenLyrics(_ raw: String, to item: LibraryItem) {
        library.attachLyrics(raw, to: item)
        guard !busy, nowPlayingItem?.id == item.id, let url = player.current?.url else { return }
        player.attach(lyrics: LRCParser.parse(raw), artwork: nil, forURL: url)
    }

    private func q(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }

    private func step(_ delta: Int) {
        let next = queueIndex + delta
        guard queue.indices.contains(next) else { return }
        queueIndex = next
        begin(queue[next])
    }

    func jumpTo(_ item: LibraryItem) {
        guard let i = queue.firstIndex(of: item) else { return }
        queueIndex = i
        begin(item)
    }

    private func start(_ item: LibraryItem, resume: Bool = false) async {
        busy = true
        // `lastError` is left alone: a message set just before (a dead stream, launch) stays
        // until its alert is dismissed.
        nowTitle = item.title
        nowArtist = item.artist
        library.recordPlay(item)
        // A cancelled start leaves `busy` to the start that replaced it.
        defer { if !Task.isCancelled { busy = false } }

        do {
            switch item.source {
            case .youtube(var watchURL):
                if watchURL.scheme == "verse-search" {
                    let terms = URLComponents(url: watchURL, resolvingAgainstBaseURL: false)?
                        .queryItems?.first(where: { $0.name == "q" })?.value ?? item.title
                    watchURL = try await PlaylistFetcher.youtubeSearch(terms)
                    try Task.checkCancellation()
                }
                if item.isVideo {
                    let ex = try await YouTubeSource.extract(watchURL: watchURL, audioOnly: false)
                    try Task.checkCancellation()
                    upgradePlaceholderTitle(item, from: ex)
                    engine = .airplay
                    player.stop()
                    releaseVideoScope()
                    airPlayer.skipSegments = []
                    airPlayer.load(url: ex.streamURL)
                    loadSkipSegments(videoID: ex.videoID, for: ex.streamURL)
                } else {
                    // Music: audio-only stream through VLC = lyrics + CarPlay + Live Activity.
                    let ex = try await YouTubeSource.extract(watchURL: watchURL, audioOnly: true)
                    try Task.checkCancellation()
                    engine = .vlc
                    releaseVideoScope()
                    airPlayer.stop()
                    player.load(
                        Player.Item(url: ex.streamURL, title: item.title, artist: item.artist),
                        lyrics: nil)
                    loadSkipSegments(videoID: ex.videoID, for: ex.streamURL)
                    resolveExtras(for: item, mediaURL: nil, playbackURL: ex.streamURL,
                                  title: cleanedTitle(item.title))
                }

            case .file:
                guard let url = library.resolveURL(item) else {
                    throw CocoaError(.fileNoSuchFile)
                }
                if item.isVideo, AirPlayVideoPlayer.canAirPlay(url) {
                    engine = .airplay
                    player.stop()
                    releaseVideoScope()
                    scopedVideoURL = url.startAccessingSecurityScopedResource() ? url : nil
                    airPlayer.skipSegments = []
                    airPlayer.load(url: url)
                } else {
                    engine = .vlc
                    releaseVideoScope()
                    airPlayer.stop()
                    // Artwork is NOT read here — image(for:) decodes a 600px jpeg on the main
                    // actor between the tap and the first sample (issue #4). resolveExtras below
                    // already resolves it off the start path and player.attach publishes it.
                    player.load(
                        Player.Item(url: url, title: item.title, artist: item.artist,
                                    scoped: true, resumeKey: item.id.uuidString),
                        lyrics: nil, resumeToSaved: resume)
                    resolveExtras(for: item, mediaURL: url, playbackURL: url, title: item.title)
                }
            }
            showPlayer = true
        } catch {
            guard !Task.isCancelled else { return }
            lastError = error.localizedDescription
        }
    }

    /// SponsorBlock is asked once the sound has started, and only with its setting on. The
    /// segments go to the stream if it is still the one playing.
    private func loadSkipSegments(videoID: String, for streamURL: URL) {
        guard UserDefaults.standard.bool(forKey: Pref.sponsorBlock) else { return }
        Task {
            let segments = await YouTubeSource.skipSegments(videoID: videoID)
            player.attach(skipSegments: segments, forURL: streamURL)
            airPlayer.attach(skipSegments: segments, forURL: streamURL)
        }
    }

    /// Issue #4: sound first, network after. Lyrics + artwork resolve in the background and
    /// attach if the same track is still playing. The player holds the security scope for
    /// `mediaURL` while this runs, so the AVAsset reads inside are covered.
    private func resolveExtras(for item: LibraryItem, mediaURL: URL?, playbackURL: URL,
                               title: String) {
        Task {
            // Real duration → LRCLIB's exact /api/get match beats fuzzy search (plan phase 1).
            let duration = await LyricsResolver.mediaDuration(mediaURL)
            let lyrics = await LyricsResolver.resolve(
                mediaURL: mediaURL, title: title, artist: item.artist,
                duration: duration, cacheKey: item.id.uuidString)
            var art: UIImage?
            if let mediaURL {
                await Artwork.store(from: mediaURL, key: item.id.uuidString)  // lockscreen/CarPlay cover
                art = Artwork.image(for: item.id.uuidString)
            }
            player.attach(lyrics: lyrics, artwork: art, forURL: playbackURL)
            // In-place metadata: whatever the chain found lives beside the file too.
            if lyrics != nil, case .file = item.source { library.exportLyricsSidecar(item) }
            // Word timing arrives after the line-timed lyrics are already showing. The sidecar
            // keeps the line-timed text: it may be the user's own file.
            if let worded = await LyricsResolver.upgradeWords(
                title: title, artist: item.artist, duration: duration,
                cacheKey: item.id.uuidString) {
                player.attach(lyrics: worded, artwork: nil, forURL: playbackURL)
            }
        }
    }

    /// First successful extraction upgrades a pasted-URL placeholder title.
    private func upgradePlaceholderTitle(_ item: LibraryItem, from ex: YouTubeSource.Extracted) {
        guard case let .youtube(watchURL) = item.source,
              item.title == watchURL.absoluteString else { return }
        library.edit(item.id) {
            $0.title = ex.title
            $0.artist = ex.author
        }
        nowTitle = ex.title
        nowArtist = ex.author
    }

    /// "Song (Official Video) [4K]" ruins exact LRCLIB lookups; the fuzzy fallback still gets
    /// a shot at the noise that survives this.
    private func cleanedTitle(_ title: String) -> String {
        title.replacingOccurrences(of: #"[\(\[][^\)\]]*[\)\]]"#,
                                   with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }
}

extension Coordinator: PlaybackControlling {
    func play() { engine == .airplay ? airPlayer.player.play() : player.play() }
    func pause() { engine == .airplay ? airPlayer.player.pause() : player.pause() }
    func toggle() { togglePlayback() }
    func nextTrack() { advance(auto: false) }
    func previousTrack() { step(-1) }
}
