import Foundation
import Testing
@testable import FreeRoam

@MainActor
struct SpotifyLibraryTests {
    private func playlist(_ id: String, tracks: [String]?) -> SpotifyPlaylist {
        SpotifyPlaylist(
            id: id, name: id,
            tracks: tracks?.map { SpotifyTrack(uri: $0, title: $0, artist: "", album: "", duration: 1, artworkURL: nil) },
            readAt: Date(timeIntervalSince1970: 0)
        )
    }

    private let a = "37i9dQZF1DXcBWIGoYBM5M"
    private let b = "37i9dQZF1DX0XUsuxWHRQd"
    private let t1 = "spotify:track:4HCOHRCSQelz2GPX8iTamO"
    private let t2 = "spotify:track:2sFepQNyl1WjpROruP8bJ0"
    private let t3 = "spotify:track:3zOYmiNOuyDL0ClxJcEJ0T"

    @Test func mapsTheTrackOnToItsPlaylist() {
        let playlists = [playlist(a, tracks: [t1, t2]), playlist(b, tracks: [t3])]
        let now = SpotifyBridge.nowPlaying(trackURI: t2, in: playlists, preferring: nil)
        #expect(now == NowPlaying(playlistID: a, trackIndex: 1, trackCount: 2))
        #expect(SpotifyBridge.nowPlaying(trackURI: t3, in: playlists, preferring: a)?.playlistID == b)
    }

    @Test func prefersThePlaylistLastTuned() {
        let playlists = [playlist(a, tracks: [t1, t2]), playlist(b, tracks: [t3, t2])]
        #expect(SpotifyBridge.nowPlaying(trackURI: t2, in: playlists, preferring: nil)?.playlistID == a)
        let preferred = SpotifyBridge.nowPlaying(trackURI: t2, in: playlists, preferring: b)
        #expect(preferred == NowPlaying(playlistID: b, trackIndex: 1, trackCount: 2))
    }

    @Test func isNilForATrackNoPlaylistHas() {
        #expect(SpotifyBridge.nowPlaying(trackURI: t3, in: [playlist(a, tracks: [t1])], preferring: a) == nil)
        #expect(SpotifyBridge.nowPlaying(trackURI: t1, in: [playlist(b, tracks: nil)], preferring: b) == nil)
        #expect(SpotifyBridge.nowPlaying(trackURI: t1, in: [], preferring: nil) == nil)
    }

    @Test func aNewListKeepsTheSongsReadAndPicksUpRenamesAndOrder() {
        let saved = [playlist(a, tracks: [t1]), playlist(b, tracks: [t2])]
        let merged = SpotifyLibrary.merging([.init(id: b, name: "Gym"), .init(id: a, name: a)], into: saved)
        #expect(merged.map(\.id) == [b, a])
        #expect(merged[0].name == "Gym")
        #expect(merged[0].tracks == saved[1].tracks)
        #expect(merged[1].tracks == saved[0].tracks)
    }

    @Test func aNewPlaylistHasNoSongsUntilTheyreReadAndAnUnlistedOneGoes() {
        let merged = SpotifyLibrary.merging([.init(id: b, name: "New")], into: [playlist(a, tracks: [t1])])
        #expect(merged == [SpotifyPlaylist(id: b, name: "New")])
    }

    @Test func startsEmptyFromAnUnreadableFile() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        try Data("not json".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        #expect(SpotifyLibrary(fileURL: file).playlists.isEmpty)
    }

    @Test func readsThePlaylistsSavedLastTime() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let saved = [playlist(a, tracks: [t1, t2]), playlist(b, tracks: nil)]
        try JSONEncoder().encode(saved).write(to: file)
        #expect(SpotifyLibrary(fileURL: file).playlists == saved)
    }
}

struct SpotifyCLITests {
    private func decode<Value: Decodable>(_ type: Value.Type, _ json: String) throws -> Value {
        try JSONDecoder().decode(type, from: Data(json.utf8))
    }

    @Test func listsOnlyPlaylists() throws {
        let page = try decode(SpotifyCLI.LibraryPage.self, """
            {"items":[
              {"uri":"spotify:playlist:2PJciHGfJOgxiVQOY9JYJC","name":"GYM","type":"playlist","artists":[]},
              {"uri":"spotify:folder:abc","name":"Folder","type":"folder"},
              {"uri":"spotify:playlist:short","name":"Bad","type":"playlist"},
              {"uri":"spotify:playlist:2PJciHGfJOgxiVQOY9JYJC\\"; beep","name":"Bad","type":"playlist"}
            ],"total":4,"has_more":false}
            """)
        #expect(SpotifyCLI.playlists(in: page) == [.init(id: "2PJciHGfJOgxiVQOY9JYJC", name: "GYM")])
    }

    @Test func readsLengthsInSecondsWithBiggerCovers() throws {
        let lookup = try decode(SpotifyCLI.Lookup.self, """
            {"entities":[
              {"uri":"spotify:track:1jFtGMCWES8Z9UfivWVhuy","type":"Song","name":"ASTARR",
               "image_url":"https://i.scdn.co/image/ab67616d000048514cadfcf434bb64da26040f93",
               "metadata":[{"field":"duration","value":"195000"}]},
              {"uri":"spotify:track:46rkcCiXR478qcWERtneL7","image_url":"https://evil.example/x.jpg",
               "metadata":[{"field":"duration","value":"182000"}]},
              {"uri":"spotify:track:3z9y6N0U84V1tAF0kaFylH","metadata":[]},
              {"uri":"spotify:track:7vUfIIQiH3K3J5tmN46HE5","metadata":[{"field":"duration","value":"0"}]}
            ]}
            """)
        let details = SpotifyCLI.details(in: lookup)
        #expect(details.count == 2)
        #expect(details["spotify:track:1jFtGMCWES8Z9UfivWVhuy"] == .init(
            duration: 195,
            artworkURL: URL(string: "https://i.scdn.co/image/ab67616d00001e024cadfcf434bb64da26040f93")
        ))
        #expect(details["spotify:track:46rkcCiXR478qcWERtneL7"] == .init(duration: 182, artworkURL: nil))
    }

    @Test func leavesOutSongsWithoutALength() throws {
        let page = try decode(SpotifyCLI.PlaylistPage.self, """
            {"uri":"spotify:playlist:61JX6jLHrIaT57YeiJgKlF","name":"Repeat","track_count":2,"tracks":[
              {"type":"track","uri":"spotify:track:46rkcCiXR478qcWERtneL7","name":"Shining Koka",
               "artists":["Dilpreet Dhillon","Mehar Vaani"],"album":"Next Chapter","position":0},
              {"type":"track","uri":"spotify:track:3z9y6N0U84V1tAF0kaFylH","name":"Bullet","artists":[],"position":1}
            ]}
            """)
        let tracks = SpotifyCLI.tracks(page.tracks ?? [], details: ["spotify:track:46rkcCiXR478qcWERtneL7": .init(duration: 182, artworkURL: nil)])
        #expect(tracks == [SpotifyTrack(
            uri: "spotify:track:46rkcCiXR478qcWERtneL7", title: "Shining Koka",
            artist: "Dilpreet Dhillon, Mehar Vaani", album: "Next Chapter", duration: 182, artworkURL: nil
        )])
    }

    @Test func pagesOnTheOffsetEvenWhenAPageCameBackShortOrEmpty() {
        #expect(SpotifyCLI.nextOffset(after: 0, pageSize: 100, trackCount: 250) == 100)
        #expect(SpotifyCLI.nextOffset(after: 200, pageSize: 100, trackCount: 250) == nil)
        #expect(SpotifyCLI.nextOffset(after: 0, pageSize: 100, trackCount: 100) == nil)
        #expect(SpotifyCLI.nextOffset(after: 0, pageSize: 100, trackCount: 0) == nil)
    }

    @Test func keepsOnlyPlayableSongsFromAMixedPlaylist() throws {
        let page = try decode(SpotifyCLI.PlaylistPage.self, """
            {"name":"Mixed","track_count":5,"tracks":[
              {"type":"track","uri":"spotify:track:46rkcCiXR478qcWERtneL7","name":"Song"},
              {"type":"episode","uri":"spotify:episode:4HCOHRCSQelz2GPX8iTamO","name":"Pod"},
              {"type":"track","uri":"spotify:local:Justice::Flower:224","name":"Local"},
              {"type":"local","name":"No URI"},
              {"type":"track","uri":"spotify:track:3z9y6N0U84V1tAF0kaFylH"}
            ]}
            """)
        let songs = SpotifyCLI.playable(page.tracks ?? [])
        #expect(songs.compactMap(\.uri) == ["spotify:track:46rkcCiXR478qcWERtneL7", "spotify:track:3z9y6N0U84V1tAF0kaFylH"])
    }

    @Test func readsAnEmptyPlaylist() throws {
        let page = try decode(SpotifyCLI.PlaylistPage.self, #"{"name":"Empty","track_count":0}"#)
        #expect(SpotifyCLI.playable(page.tracks ?? []).isEmpty)
        #expect(SpotifyCLI.nextOffset(after: 0, pageSize: 100, trackCount: page.track_count) == nil)
    }

    @Test func countsOnlyTheSongsAddedToTheQueue() throws {
        let queue = try decode(SpotifyCLI.Queue.self, """
            {"currently_playing":{"uri":"spotify:track:46rkcCiXR478qcWERtneL7","provider":"context"},
             "next_tracks":[
               {"uri":"spotify:track:3z9y6N0U84V1tAF0kaFylH","provider":"queue"},
               {"uri":"spotify:track:1jFtGMCWES8Z9UfivWVhuy","provider":"queue"},
               {"uri":"spotify:track:46rkcCiXR478qcWERtneL7","provider":"context"},
               {"uri":"spotify:track:7vUfIIQiH3K3J5tmN46HE5","provider":"queue"}
             ],"revision":"1"}
            """)
        #expect(SpotifyCLI.queuedCount(in: queue) == 2)
        #expect(SpotifyCLI.queuedCount(in: try decode(SpotifyCLI.Queue.self, "{}")) == 0)
    }

    @Test func takesOutOnlyTheSongsFreeRoamQueued() throws {
        let yours = "spotify:track:3z9y6N0U84V1tAF0kaFylH"
        let ours = "spotify:track:1jFtGMCWES8Z9UfivWVhuy"
        let later = "spotify:track:7vUfIIQiH3K3J5tmN46HE5"
        let queue = try decode(SpotifyCLI.Queue.self, """
            {"next_tracks":[
               {"uri":"\(ours)","provider":"queue"},
               {"uri":"\(yours)","provider":"queue"},
               {"uri":"\(ours)","provider":"queue"},
               {"uri":"\(later)","provider":"context"}
             ]}
            """)
        // Last first, so each removal leaves the earlier indexes in place.
        #expect(SpotifyCLI.indexesToRemove(in: queue, ours: [ours, later]) == [2, 0])
        #expect(SpotifyCLI.indexesToRemove(in: queue, ours: []) == [])
    }

    @Test func turnsAnAnswerItCantReadIntoAClearError() {
        #expect(throws: SpotifyCLI.Failure.unreadable) {
            try SpotifyCLI.parse(SpotifyCLI.PlaylistPage.self, from: Data(#"{"title":"Renamed fields"}"#.utf8))
        }
        #expect(throws: SpotifyCLI.Failure.unreadable) {
            try SpotifyCLI.parse(SpotifyCLI.LibraryPage.self, from: Data("Logged in: yes".utf8))
        }
        #expect(SpotifyCLI.Failure.missing.errorDescription?.contains("newer") == false)
    }

    @Test func tellsADeletedPlaylistFromOtherFailures() {
        #expect(SpotifyCLI.saysMissing(SpotifyCLI.Failure.failed("playlist get failed: Playlist not found")))
        #expect(SpotifyCLI.saysMissing(SpotifyCLI.Failure.failed("playlist get failed: HTTP 404")))
        #expect(!SpotifyCLI.saysMissing(SpotifyCLI.Failure.failed("playlist get failed: client connection failed")))
        #expect(!SpotifyCLI.saysMissing(MusicBridgeError.notRunning))
    }

    @Test func readsWhetherAnyoneIsSignedIn() throws {
        #expect(try SpotifyCLI.parse(SpotifyCLI.Status.self, from: Data(#"{"running":true,"logged_in":false}"#.utf8))
            == .init(running: true, logged_in: false))
        #expect(SpotifyCLI.failure(message: "Spotify is not logged in") as? MusicBridgeError == .signedOut)
    }

    @Test func tellsWhenSpotifyIsFirstFoundSignedOut() {
        SpotifyCLI.note(signedIn: true)
        #expect(SpotifyCLI.note(signedIn: false))
        #expect(SpotifyCLI.isSignedOut)
        #expect(!SpotifyCLI.note(signedIn: false))
        #expect(!SpotifyCLI.note(signedIn: true))
        #expect(!SpotifyCLI.isSignedOut)
    }

    @Test func tellsSpotifyNotRunningFromOtherFailures() {
        #expect(SpotifyCLI.failure(message: "Spotify desktop client is not running") as? MusicBridgeError == .notRunning)
        #expect(SpotifyCLI.failure(message: "playlist get failed: client connection failed") as? SpotifyCLI.Failure
            == .failed("playlist get failed: client connection failed"))
    }
}

struct SpotifyTuneTests {
    private let start = ContinuousClock.now

    @Test func givesUpOnASongAfterTheLimitWithoutAnAd() {
        let deadline = SpotifyBridge.waitDeadline(started: start, limit: .seconds(3), adStarted: nil, adEnded: nil)
        #expect(deadline == start + .seconds(3))
    }

    @Test func waitsThroughAnAdUpToTheCap() {
        let adStarted = start + .seconds(1)
        let during = SpotifyBridge.waitDeadline(started: start, limit: .seconds(3), adStarted: adStarted, adEnded: nil)
        #expect(during == adStarted + SpotifyBridge.adWait)
    }

    @Test func givesTheSongTheLimitAgainOnceTheAdEnds() {
        let adStarted = start + .seconds(1)
        let after = SpotifyBridge.waitDeadline(
            started: start, limit: .seconds(3), adStarted: adStarted, adEnded: adStarted + .seconds(30)
        )
        #expect(after == adStarted + .seconds(33))
        // An ad that ran past the cap gets no more than the limit after it.
        let late = SpotifyBridge.waitDeadline(
            started: start, limit: .seconds(3), adStarted: adStarted, adEnded: adStarted + .seconds(90)
        )
        #expect(late == adStarted + SpotifyBridge.adWait + .seconds(3))
    }

    @Test func putsBackBothShuffleAndRepeat() {
        let script = SpotifyBridge.restoreScript(.init(shuffling: false, repeating: true))
        #expect(script == "set shuffling to false\nset repeating to true")
    }
}

struct SpotifyRelayTests {
    private let songs = [
        "spotify:track:46rkcCiXR478qcWERtneL7",
        "spotify:track:3z9y6N0U84V1tAF0kaFylH",
        "spotify:track:1jFtGMCWES8Z9UfivWVhuy",
    ]

    private func airing(at index: Int) -> SpotifyRelay.Airing {
        SpotifyRelay.Airing(playlistID: "61JX6jLHrIaT57YeiJgKlF", index: index, uris: songs, tune: UUID())
    }

    @Test func movesOnWhenTheQueuedSongStarts() {
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[1], airing: airing(at: 0)) == .advanced)
    }

    @Test func goesRoundToTheTopAfterTheLastSong() {
        #expect(airing(at: 2).nextIndex == 0)
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[0], airing: airing(at: 2)) == .advanced)
    }

    @Test func ignoresPausesSeeksAndAds() {
        #expect(SpotifyRelay.event(state: "Paused", trackID: songs[1], airing: airing(at: 0)) == .ignored)
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[0], airing: airing(at: 0)) == .ignored)
        #expect(SpotifyRelay.event(state: "Playing", trackID: "spotify:ad:000000012bd5e4de", airing: airing(at: 0)) == .ignored)
        #expect(SpotifyRelay.event(state: "Playing", trackID: nil, airing: airing(at: 0)) == .ignored)
    }

    @Test func asksTheQueueWhenAOneSongStationComesRound() throws {
        let one = SpotifyRelay.Airing(playlistID: "61JX6jLHrIaT57YeiJgKlF", index: 0, uris: [songs[0]], tune: UUID())
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[0], airing: one) == .sameSongAgain)
        #expect(SpotifyRelay.event(state: "Paused", trackID: songs[0], airing: one) == .ignored)
        let twice = SpotifyRelay.Airing(playlistID: "61JX6jLHrIaT57YeiJgKlF", index: 0, uris: [songs[0], songs[0], songs[1]], tune: UUID())
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[0], airing: twice) == .sameSongAgain)

        let queued = try JSONDecoder().decode(SpotifyCLI.Queue.self, from: Data("""
            {"next_tracks":[{"uri":"\(songs[0])","provider":"queue"},{"uri":"\(songs[1])","provider":"context"}]}
            """.utf8))
        #expect(SpotifyCLI.isQueued(songs[0], in: queued))
        #expect(!SpotifyCLI.isQueued(songs[1], in: queued))
    }

    @Test func stopsFollowingASongItDidntQueue() {
        #expect(SpotifyRelay.event(state: "Playing", trackID: songs[2], airing: airing(at: 0)) == .otherTrack)
    }
}
