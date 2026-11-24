import AppKit
import OSLog
import os

private let log = Logger(subsystem: "com.happys1ngh.freeroam", category: "music")

/// Talks to the Spotify desktop app. Playlists come from Spotify's
/// command-line tool through `SpotifyLibrary`, and a station plays through
/// the tool too, because it starts a song without bringing Spotify forward.
/// `SpotifyRelay` then keeps the station's next song in the queue.
///
/// Everything else goes through AppleScript, the way `MusicBridge` talks
/// to Music: every script runs one at a time and is sent to Spotify's
/// process, so it can never start Spotify. A Spotify without the tool plays
/// stations through AppleScript too, which brings Spotify forward.
enum SpotifyBridge: MusicAppBridge {
    static let bundleID = "com.spotify.client"
    /// The tool lists playlists only while Spotify runs, and can list none
    /// while Spotify is still signing in.
    static let listsSavedPlaylists = false
    /// Listing goes through the tool, which reaches Spotify over a local
    /// socket rather than Apple Events, so it needs no Automation permission.
    /// Without the tool it lists the playlists saved last time.
    static let needsPermissionToList = false

    // AppleScript isn't thread-safe, and this keeps slow Apple Events off the
    // main thread. `MusicBridge.execute` also holds a lock across both apps.
    private static let queue = DispatchQueue(label: "com.happys1ngh.freeroam.spotify")
    /// The playlist `play(playlistID:track:)` last tuned. A track can be in
    /// several playlists, and this is the one `nowPlaying()` names.
    private static let lastTuned = OSAllocatedUnfairLock<String?>(initialState: nil)
    /// Whether the last tune went through the command-line tool, which
    /// plays a song on its own rather than inside its playlist.
    private static let tunedWithTool = OSAllocatedUnfairLock(initialState: false)

    struct Order: Equatable, Sendable {
        let shuffling: Bool
        let repeating: Bool
    }

    /// Your shuffle and repeat from before Free Roam first changed them.
    /// They're put back when a tune leaves nothing playing, and on a pause.
    private static let savedOrder = OSAllocatedUnfairLock<Order?>(initialState: nil)

    /// How long a tune waits through ads a free account plays first. One
    /// runs up to 30 seconds, and two can play back to back.
    static let adWait = Duration.seconds(60)

    static var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Never prompts. Spotify has to be running for macOS to answer. The
    /// answer goes to Spotify's own memory, not Music's.
    static func permission() -> MusicPermission {
        let permission = MusicBridge.permission(forApp: bundleID, askingIfNeeded: false)
        MusicPermissionMemory.record(permission, for: .spotify)
        return permission
    }

    /// Shows macOS's prompt to let Free Roam control Spotify if you haven't
    /// answered it yet, and waits for your answer. Spotify has to be running.
    static func requestPermission() async -> MusicPermission {
        // The check blocks its thread for as long as the prompt is up.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let permission = MusicBridge.permission(forApp: bundleID, askingIfNeeded: true)
                MusicPermissionMemory.record(permission, for: .spotify)
                continuation.resume(returning: permission)
            }
        }
    }

    /// Opens Spotify hidden, so the app you're in stays active and in front,
    /// and waits until it answers scripts. The first script raises macOS's
    /// prompt if Free Roam hasn't been allowed or refused yet.
    static func launch() async throws {
        try await openHidden()
        try await waitUntilAnswering()
    }

    /// Opens Spotify hidden without waiting for it to answer scripts.
    static func openHidden() async throws {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            throw MusicBridgeError.notInstalled
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.hides = true
        // Spotify shows its window during a launch anyway.
        await SpotifyWindow.keepHidden(for: SpotifyWindow.launchWatch)
        _ = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// Spotify is listed as running before it takes scripts, so this waits
    /// until it answers one, and then for the command-line tool. The script
    /// raises macOS's prompt if Free Roam hasn't been allowed or refused yet.
    static func waitUntilAnswering() async throws {
        try await MusicBridge.retryWhileStarting(for: .seconds(20)) {
            try await run("return sound volume") { _ in }
        }
        await waitForTool()
    }

    /// The tool reaches Spotify a moment after its scripts do. Spotify
    /// still signed out after the wait has nobody to sign in, so it's shown
    /// for its login window.
    private static func waitForTool() async {
        guard SpotifyCLI.executable != nil else { return }
        let deadline = ContinuousClock.now + .seconds(10)
        var last: SpotifyCLI.Status?
        while ContinuousClock.now < deadline {
            last = try? await SpotifyCLI.status()
            if let last, last.running, last.logged_in {
                SpotifyCLI.note(signedIn: true)
                return
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        if let last, last.running, !last.logged_in {
            log.notice("Nobody is signed in to Spotify")
            await SpotifyWindow.showForSignIn()
            return
        }
        log.error("Spotify's command-line tool didn't answer within 10 s of the launch")
    }

    // MARK: - Library

    static func playlists() async throws -> [Playlist] {
        try await SpotifyLibrary.shared.listPlaylists()
    }

    static func trackDurations(playlistID: String) async throws -> [TimeInterval] {
        try await savedTracks(playlistID).map(\.duration)
    }

    static func tracks(playlistID: String) async throws -> [Track] {
        try await savedTracks(playlistID).map {
            Track(title: $0.title, artist: $0.artist, album: $0.album, duration: $0.duration)
        }
    }

    static func trackCountAndAlbums(playlistID: String) async throws -> (trackCount: Int, albums: [String]) {
        let tracks = try await savedTracks(playlistID)
        return (tracks.count, tracks.prefix(MusicBridge.coverAlbumTracks).map(\.album))
    }

    /// The saved cover of a track, downloaded from Spotify's image host, or
    /// nil when it has none or the download fails.
    static func artwork(playlistID: String, track: Int) async throws -> Data? {
        let tracks = try await savedTracks(playlistID)
        guard tracks.indices.contains(track - 1), let url = tracks[track - 1].artworkURL else { return nil }
        guard SpotifyURI.isTrustedArtwork(url) else {
            log.error("Not downloading artwork from \(url.host() ?? "?", privacy: .public)")
            return nil
        }
        return try await ArtworkDownload.data(from: url)
    }

    private static func savedPlaylists() async -> [SpotifyPlaylist] {
        await MainActor.run { SpotifyLibrary.shared.playlists }
    }

    private static func savedTracks(_ id: String) async throws -> [SpotifyTrack] {
        guard SpotifyURI.isBaseID(id) else { throw MusicBridgeError.invalidPersistentID(id) }
        return try await SpotifyLibrary.shared.tracks(of: id)
    }

    // MARK: - Playing

    /// Plays track `number` (1-based) of a playlist and returns the track's
    /// URI once Spotify says it's playing it, or nil when it didn't within
    /// the wait. Through the tool, the song plays on its own and
    /// `SpotifyRelay` queues the rest. Through AppleScript, it plays inside
    /// its playlist, and with repeat on Spotify plays on in order by itself.
    static func play(playlistID: String, track number: Int) async throws -> String? {
        let tracks = try await savedTracks(playlistID)
        guard tracks.indices.contains(number - 1) else { return nil }
        let uri = tracks[number - 1].uri
        guard SpotifyURI.isTrack(uri) else { throw MusicBridgeError.invalidPersistentID(uri) }
        lastTuned.withLock { $0 = playlistID }
        await SpotifyRelay.shared.stop()
        let clock = ContinuousClock()
        let played = clock.now
        let reached: Bool
        do {
            reached = try await playAndWait(uri, in: playlistID)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A free account refused, or Spotify failed partway.
            try? await restoreOrder()
            throw error
        }
        if reached, tunedWithTool.withLock({ $0 }) {
            await SpotifyRelay.shared.air(playlistID: playlistID, index: number - 1, uris: tracks.map(\.uri))
        }
        let milliseconds = (clock.now - played) / .milliseconds(1)
        guard reached else {
            log.error("""
                Spotify didn't get to track \(number) of playlist \(playlistID, privacy: .public) \
                within \(milliseconds, format: .fixed(precision: 0)) ms
                """)
            return nil
        }
        log.notice("""
            Spotify was playing track \(number) of playlist \(playlistID, privacy: .public) \
            \(milliseconds, format: .fixed(precision: 0)) ms after it was told to
            """)
        return uri
    }

    /// Plays `uri` and waits until it's playing, through the tool if it can
    /// and AppleScript otherwise. Spotify plays a free account's ad first
    /// and then the song, so the wait runs on through the ad, and if the
    /// song hasn't started once the ad is over, it's played once more.
    private static func playAndWait(_ uri: String, in playlistID: String) async throws -> Bool {
        var outcome = try await playOnce(uri, in: playlistID)
        if outcome == .missedAfterAd {
            log.notice("Spotify didn't play the song after its ad, so it's played again")
            outcome = try await playOnce(uri, in: playlistID)
        }
        return outcome == .reached
    }

    private static func playOnce(_ uri: String, in playlistID: String) async throws -> Wait {
        if try await playWithTool(uri) { return try await waitUntilPlaying(uri) }
        try await rememberOrder()
        await SpotifyWindow.keepHidden(for: SpotifyWindow.playWatch)
        try await run("""
            set shuffling to false
            set repeating to true
            play track "\(uri)" in context "\(SpotifyURI.playlist(playlistID))"
            """) { _ in }
        return try await waitUntilPlaying(uri)
    }

    /// Plays `uri` through the tool, after taking out the songs queued for
    /// the last station. False when the tool isn't there or failed, for
    /// AppleScript to play it instead. When `uri` is the playlist
    /// `missingPlaylist` and the tool says it's gone, throws `playlistMissing`.
    private static func playWithTool(_ uri: String, missingPlaylist: String? = nil) async throws -> Bool {
        guard SpotifyCLI.executable != nil else {
            tunedWithTool.withLock { $0 = false }
            return false
        }
        // The tool plays without Automation, but seeking, pausing and the
        // volume dip all need it, so a song Free Roam couldn't then control
        // never starts.
        try await requirePermission()
        do {
            try await SpotifyCLI.clearQueue()
            try await SpotifyCLI.play(uri)
        } catch is CancellationError {
            throw CancellationError()
        } catch MusicBridgeError.notRunning {
            throw MusicBridgeError.notRunning
        } catch MusicBridgeError.signedOut {
            await SpotifyWindow.showForSignIn()
            throw MusicBridgeError.signedOut
        } catch where missingPlaylist != nil && SpotifyCLI.saysMissing(error) {
            throw MusicBridgeError.playlistMissing(missingPlaylist ?? "")
        } catch {
            log.error("Spotify's command-line tool couldn't play, so AppleScript will: \(String(describing: error), privacy: .public)")
            tunedWithTool.withLock { $0 = false }
            return false
        }
        tunedWithTool.withLock { $0 = true }
        return true
    }

    /// Throws `notPermitted` unless Free Roam may control Spotify. Not yet
    /// asked, macOS's prompt shows, as it would for the first script.
    private static func requirePermission() async throws {
        var answer = permission()
        if answer == .notAsked { answer = await requestPermission() }
        guard answer == .allowed else {
            log.error("Not playing through Spotify's command-line tool: Automation is \(answer.label, privacy: .public)")
            throw MusicBridgeError.notPermitted
        }
    }

    /// The fallback for when `play(playlistID:track:)` doesn't reach its
    /// track: the playlist on shuffle and repeat, which Spotify starts on
    /// whichever track it likes. Returns whether either was set otherwise,
    /// and the track (1-based) it started on, or 0 when it isn't one of the
    /// saved tracks.
    static func play(playlistID: String) async throws -> (orderChanged: Bool, track: Int) {
        guard SpotifyURI.isBaseID(playlistID) else { throw MusicBridgeError.invalidPersistentID(playlistID) }
        let tracks = try await savedTracks(playlistID)
        lastTuned.withLock { $0 = playlistID }
        await SpotifyRelay.shared.stop()
        let orderChanged: Bool
        let started: String?
        do {
            try await rememberOrder()
            orderChanged = try await run("""
                set alreadyOnAir to shuffling is true and repeating is true
                set shuffling to true
                set repeating to true
                return not alreadyOnAir
                """) { $0.booleanValue }
            if try await !playWithTool(SpotifyURI.playlist(playlistID), missingPlaylist: playlistID) {
                await SpotifyWindow.keepHidden(for: SpotifyWindow.playWatch)
                try await run("play track \"\(SpotifyURI.playlist(playlistID))\"") { _ in }
            }
            // The shuffle plays the playlist itself, so nothing is relayed.
            tunedWithTool.withLock { $0 = false }
            started = try await waitUntilPlaying { _ in true }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try? await restoreOrder()
            throw error
        }
        guard let started else {
            // Nothing to keep shuffling, so your own order comes back.
            log.error("Spotify played nothing from playlist \(playlistID, privacy: .public), so shuffle and repeat are put back")
            try await restoreOrder()
            return (false, 0)
        }
        // Spotify can read shuffle as changed back just after `play`.
        try await keepOnAir()
        guard let index = tracks.firstIndex(where: { $0.uri == started }) else {
            return (orderChanged, 0)
        }
        return (orderChanged, index + 1)
    }

    /// Through the tool, repeat goes off, so a song on its own doesn't loop
    /// instead of playing the queue's next song. Through AppleScript, repeat
    /// on and shuffle off: the playlist plays on in its own order, which is
    /// the order of the clock. A set just after `play` can be undone, so
    /// this is sent again once the tune has settled.
    static func keepOnClock() async throws {
        try await rememberOrder()
        if tunedWithTool.withLock({ $0 }) {
            try await run("set repeating to false") { _ in }
            return
        }
        try await run("""
            set shuffling to false
            set repeating to true
            """) { _ in }
    }

    static func keepOnAir() async throws {
        try await rememberOrder()
        try await run("""
            set shuffling to true
            set repeating to true
            """) { _ in }
    }

    /// Reads your shuffle and repeat before Free Roam first changes them.
    private static func rememberOrder() async throws {
        guard savedOrder.withLock({ $0 }) == nil else { return }
        let order = try await run("return {shuffling, repeating}") { result in
            Order(shuffling: result.atIndex(1)?.booleanValue ?? false, repeating: result.atIndex(2)?.booleanValue ?? false)
        }
        savedOrder.withLock { saved in
            if saved == nil { saved = order }
        }
    }

    /// Puts back the shuffle and repeat `rememberOrder()` read, if Free Roam
    /// has changed them since.
    private static func restoreOrder() async throws {
        guard let order = savedOrder.withLock({ saved in
            defer { saved = nil }
            return saved
        }) else { return }
        try await run(restoreScript(order)) { _ in }
    }

    static func restoreScript(_ order: Order) -> String {
        """
        set shuffling to \(order.shuffling)
        set repeating to \(order.repeating)
        """
    }

    enum Wait: Equatable {
        case reached
        case missed
        /// An ad played, and the song didn't follow it in time.
        case missedAfterAd
    }

    /// When a wait for a tune gives up: `limit` after it began, or with an
    /// ad on, `adWait` after the ad began, and then `limit` after it ended.
    static func waitDeadline(
        started: ContinuousClock.Instant, limit: Duration,
        adStarted: ContinuousClock.Instant?, adEnded: ContinuousClock.Instant?
    ) -> ContinuousClock.Instant {
        guard let adStarted else { return started + limit }
        guard let adEnded else { return adStarted + adWait }
        return min(adEnded + limit, adStarted + adWait + limit)
    }

    /// Asks which track is playing every `interval` until it's one `accept`
    /// takes, and returns its URI, or nil once `limit` has passed. A track
    /// more than a few seconds in is the one playing before the tune, not a
    /// new `play`. Throws `CancellationError` once cancelled, even after the
    /// last read, so the caller doesn't seek for a pick that's been replaced.
    private static func waitUntilPlaying(
        within limit: Duration = .seconds(3),
        every interval: Duration = .milliseconds(100),
        accept: (String) -> Bool
    ) async throws -> String? {
        let started = ContinuousClock.now
        var adStarted: ContinuousClock.Instant?
        var adEnded: ContinuousClock.Instant?
        while true {
            try Task.checkCancellation()
            let uri = try await run("""
                if player state is not playing then return ""
                set trackURI to id of current track
                if trackURI starts with "spotify:ad:" then return trackURI
                if player position >= 5 then return ""
                return trackURI
                """) { $0.stringValue ?? "" }
            try Task.checkCancellation()
            if SpotifyURI.isAd(uri) {
                if adStarted == nil { log.notice("Spotify is playing an ad first, so the tune waits for it") }
                adStarted = adStarted ?? .now
            } else {
                if adStarted != nil, adEnded == nil { adEnded = .now }
                if !uri.isEmpty, accept(uri) { return uri }
            }
            let deadline = waitDeadline(started: started, limit: limit, adStarted: adStarted, adEnded: adEnded)
            guard ContinuousClock.now < deadline else { return nil }
            try await Task.sleep(for: interval)
        }
    }

    /// Waits until Spotify plays `uri` from near its start, and says
    /// whether it did within `limit`, which an ad first extends. A play sent
    /// just after a pause can leave the song loaded but paused, so that
    /// gets one `play`.
    private static func waitUntilPlaying(_ uri: String, within limit: Duration = .seconds(3)) async throws -> Wait {
        let clock = ContinuousClock()
        let started = clock.now
        var adStarted: ContinuousClock.Instant?
        var adEnded: ContinuousClock.Instant?
        var nudged = false
        while true {
            try Task.checkCancellation()
            let reading = try await run("""
                set stateText to player state as text
                set trackURI to ""
                set elapsed to 0
                try
                    set trackURI to id of current track
                    set elapsed to player position
                end try
                return {stateText, trackURI, elapsed}
                """) { result in
                (result.atIndex(1)?.stringValue ?? "", result.atIndex(2)?.stringValue ?? "", result.atIndex(3)?.doubleValue ?? 0)
            }
            try Task.checkCancellation()
            if SpotifyURI.isAd(reading.1) {
                if adStarted == nil { log.notice("Spotify is playing an ad first, so the tune waits for it") }
                adStarted = adStarted ?? clock.now
            } else if adStarted != nil, adEnded == nil {
                adEnded = clock.now
            }
            if reading.1 == uri {
                if reading.0 == "playing", reading.2 < 5 { return .reached }
                if reading.0 == "paused", !nudged, clock.now - started > .milliseconds(500) {
                    nudged = true
                    log.notice("Spotify loaded the song paused, so it's told to play")
                    try await run("play") { _ in }
                }
            }
            let deadline = waitDeadline(started: started, limit: limit, adStarted: adStarted, adEnded: adEnded)
            guard clock.now < deadline else { return adStarted == nil ? .missed : .missedAfterAd }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Moves the current track to `position` seconds and returns where
    /// Spotify says it is afterwards. Until a track has loaded, Spotify
    /// refuses the position, which returns nil.
    static func seek(to position: TimeInterval) async throws -> TimeInterval? {
        do {
            // AppleScript reals always use a dot, and "%f" never uses the locale's comma.
            return try await run("""
                set player position to \(String(format: "%.2f", position))
                return player position
                """) { $0.doubleValue }
        } catch MusicBridgeError.script(let code, _) where code == errAEWriteDenied {
            return nil
        }
    }

    /// Plays on if Spotify has paused or stopped, and returns the state it
    /// was in, or nil when it was playing.
    static func resume() async throws -> String? {
        try await run("""
            if player state is playing then return ""
            set previousState to player state as text
            play
            return previousState
            """) { result in
            let state = result.stringValue ?? ""
            return state.isEmpty ? nil : state
        }
    }

    /// Pausing ends the station, so your shuffle and repeat come back.
    static func pause() async throws {
        await SpotifyRelay.shared.stop()
        try await run("pause") { _ in }
        try await restoreOrder()
    }

    /// The saved playlist Spotify is playing a track of, or nil when it's
    /// paused or stopped or playing something that isn't saved. Spotify
    /// can't say which playlist it plays from, so the playlist last tuned
    /// wins when the track is in several.
    static func nowPlaying() async throws -> NowPlaying? {
        let uri = try await run("""
            if player state is not playing then return ""
            return id of current track
            """) { $0.stringValue ?? "" }
        guard !uri.isEmpty else { return nil }
        return nowPlaying(trackURI: uri, in: await savedPlaylists(), preferring: lastTuned.withLock { $0 })
    }

    static func nowPlaying(trackURI: String, in playlists: [SpotifyPlaylist], preferring preferredID: String?) -> NowPlaying? {
        let preferred = playlists.filter { $0.id == preferredID }
        for playlist in preferred + playlists {
            guard let tracks = playlist.tracks, let index = tracks.firstIndex(where: { $0.uri == trackURI }) else { continue }
            return NowPlaying(playlistID: playlist.id, trackIndex: index, trackCount: tracks.count)
        }
        return nil
    }

    // MARK: - Volume

    /// Spotify's own volume, 0–100, which sits under the system volume.
    static func volume() async throws -> Int {
        try await run("return sound volume") { Int($0.int32Value) }
    }

    static func setVolume(_ volume: Int) async throws {
        try await run(volumeScript(volume)) { _ in }
    }

    /// Blocks until Spotify has the new volume, for when Free Roam is about
    /// to quit and can't wait for an answer. It waits `delay` after the
    /// scripts already queued, so a change doesn't come too soon after the
    /// last one.
    static func setVolumeNow(_ volume: Int, after delay: Duration) throws {
        _ = try queue.sync {
            Thread.sleep(forTimeInterval: delay / .seconds(1))
            return try execute(volumeScript(volume))
        }
    }

    private static func volumeScript(_ volume: Int) -> String {
        "set sound volume to \(min(max(volume, 0), 100))"
    }

    // MARK: - Scripts

    static func run<Value: Sendable>(
        _ source: String,
        parse: @escaping @Sendable (NSAppleEventDescriptor) -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try parse(execute(source)) })
            }
        }
    }

    /// Only ever called on `queue`. Runs `body` in the Spotify that's
    /// running when its turn comes, and throws `notRunning` when none is.
    private static func execute(_ body: String) throws -> NSAppleEventDescriptor {
        let spotify = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first { !$0.isTerminated }
        guard let spotify else { throw MusicBridgeError.notRunning }
        do {
            let result = try MusicBridge.execute(body, terms: bundleID, in: spotify.processIdentifier)
            MusicPermissionMemory.record(allowed: true, for: .spotify)
            return result
        } catch MusicBridgeError.notPermitted {
            MusicPermissionMemory.record(allowed: false, for: .spotify)
            throw MusicBridgeError.notPermitted
        }
    }
}

/// Downloads a cover, and refuses to follow a redirect off Spotify's image host.
private final class ArtworkDownload: NSObject, URLSessionTaskDelegate {
    private static let maxBytes = 5_000_000

    static func data(from url: URL) async throws -> Data? {
        let session = URLSession(configuration: .ephemeral, delegate: ArtworkDownload(), delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, data.count <= maxBytes else { return nil }
        return data
    }

    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest
    ) async -> URLRequest? {
        guard let url = request.url, SpotifyURI.isTrustedArtwork(url) else { return nil }
        return request
    }
}
