import AppKit
import Carbon.OpenScripting
import Testing
@testable import FreeRoam

struct MusicBridgeTests {
    @Test func acceptsPersistentIDs() {
        #expect(MusicBridge.isPersistentID("B965EB2A37B2731C"))
    }

    @Test(arguments: [
        "",
        "b965eb2a37b2731c",
        "B965EB2A37B2731",
        "B965EB2A37B2731C0",
        "B965EB2A37B2731\"",
        "\" & (do shell script \"say hi\") & \"",
    ])
    func rejectsAnythingElse(_ id: String) {
        #expect(!MusicBridge.isPersistentID(id))
    }

    @Test func refusesToScriptAnInvalidID() async {
        await #expect(throws: MusicBridgeError.self) {
            _ = try await MusicBridge.play(playlistID: "\"; beep")
        }
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.trackDurations(playlistID: "\"; beep")
        }
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.tracks(playlistID: "\"; beep")
        }
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.artwork(playlistID: "\"; beep", track: 1)
        }
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.trackCountAndAlbums(playlistID: "\"; beep")
        }
    }

    @Test func retriesWhileMusicIsStarting() async throws {
        var tries = 0
        try await MusicBridge.retryWhileStarting(for: .seconds(5), every: .milliseconds(1)) {
            tries += 1
            if tries < 3 { throw MusicBridgeError.script(code: connectionInvalid, message: "Connection is invalid.") }
        }
        #expect(tries == 3)
    }

    @Test func stopsRetryingAfterTheLimit() async {
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.retryWhileStarting(for: .milliseconds(100), every: .milliseconds(10)) {
                throw MusicBridgeError.script(code: errAETimeout, message: "AppleEvent timed out.")
            }
        }
        #expect(clock.now - started < .seconds(1))
    }

    @Test func doesNotRetryOtherErrors() async {
        var tries = 0
        await #expect(throws: MusicBridgeError.self) {
            try await MusicBridge.retryWhileStarting(for: .seconds(5), every: .milliseconds(1)) {
                tries += 1
                throw MusicBridgeError.notPermitted
            }
        }
        #expect(tries == 1)
    }

    @Test func launchesAtOnceWhenOptionIsUp() async throws {
        var checks = 0
        _ = try await MusicBridge.waitForOptionUp(every: .milliseconds(1)) {
            checks += 1
            return false
        }
        #expect(checks == 1)
    }

    @Test func waitsForOptionToComeUpBeforeLaunching() async throws {
        var checks = 0
        _ = try await MusicBridge.waitForOptionUp(every: .milliseconds(1)) {
            checks += 1
            return checks < 4
        }
        #expect(checks == 4)
    }

    /// A newer pick cancels a tune waiting for ⌥, which leaves Music closed.
    @Test func stopsWaitingForOptionOnceCancelled() async {
        let clock = ContinuousClock()
        let started = clock.now
        let wait = Task {
            try await MusicBridge.waitForOptionUp(every: .milliseconds(5)) { true }
        }
        try? await Task.sleep(for: .milliseconds(20))
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
        #expect(clock.now - started < .seconds(1))
    }

    @Test func givesUpRatherThanLaunchWithOptionHeld() async {
        let clock = ContinuousClock()
        let started = clock.now
        await #expect(throws: MusicBridgeError.optionHeld) {
            try await MusicBridge.waitForOptionUp(for: .milliseconds(50), every: .milliseconds(5)) { true }
        }
        #expect(clock.now - started < .seconds(1))
    }

    /// Music takes `play` a few hundred milliseconds late, and until then
    /// says it's stopped or on another playlist.
    @Test func waitsUntilMusicPlaysThePlaylist() async throws {
        var reads = 0
        let track = try await MusicBridge.waitUntilPlaying(every: .milliseconds(1)) {
            reads += 1
            return reads < 4 ? 0 : 7
        }
        #expect(track == 7)
        #expect(reads == 4)
    }

    @Test func doesNotWaitWhenMusicIsAlreadyPlaying() async throws {
        var reads = 0
        let track = try await MusicBridge.waitUntilPlaying(every: .milliseconds(1)) {
            reads += 1
            return 3
        }
        #expect(track == 3)
        #expect(reads == 1)
    }

    @Test func givesUpWaitingOnceTheLimitHasPassed() async throws {
        let clock = ContinuousClock()
        let started = clock.now
        let track = try await MusicBridge.waitUntilPlaying(within: .milliseconds(50), every: .milliseconds(5)) { 0 }
        #expect(track == 0)
        #expect(clock.now - started < .seconds(1))
    }

    /// A newer pick cancels the tune, which stops the wait between reads.
    @Test func stopsWaitingOnceCancelled() async {
        let wait = Task {
            try await MusicBridge.waitUntilPlaying(within: .seconds(30), every: .milliseconds(5)) { 0 }
        }
        try? await Task.sleep(for: .milliseconds(20))
        wait.cancel()
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    /// A cancel that lands while Music answers still throws, even when Music
    /// named the track, so a replaced tune never seeks over the next pick.
    @Test func aCancelDuringAReadStopsWithoutATrack() async {
        let wait = Task {
            try await MusicBridge.waitUntilPlaying(every: .milliseconds(1)) {
                withUnsafeCurrentTask { $0?.cancel() }
                return 5
            }
        }
        await #expect(throws: CancellationError.self) { try await wait.value }
    }

    @Test func passesOnAnErrorFromMusic() async {
        await #expect(throws: MusicBridgeError.notRunning) {
            try await MusicBridge.waitUntilPlaying(every: .milliseconds(1)) { throw MusicBridgeError.notRunning }
        }
    }

    @Test func parsesPlaylistsAndDropsUnexpectedIDs() {
        let result = NSAppleEventDescriptor.list()
        result.insert(list(["B965EB2A37B2731C", "not an id", "E5B25C359F6E2F36"]), at: 1)
        result.insert(list(["Drive", "Broken", "\"; quoted & odd"]), at: 2)

        #expect(MusicBridge.parsePlaylists(result) == [
            Playlist(id: "B965EB2A37B2731C", name: "Drive"),
            Playlist(id: "E5B25C359F6E2F36", name: "\"; quoted & odd"),
        ])
    }

    @Test func parsesAnEmptyLibrary() {
        let result = NSAppleEventDescriptor.list()
        result.insert(list([]), at: 1)
        result.insert(list([]), at: 2)

        #expect(MusicBridge.parsePlaylists(result).isEmpty)
    }

    @Test func parsesWhatMusicIsPlaying() {
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(string: "B965EB2A37B2731C"), at: 1)
        result.insert(NSAppleEventDescriptor(int32: 3), at: 2)
        result.insert(NSAppleEventDescriptor(int32: 12), at: 3)

        #expect(MusicBridge.parseNowPlaying(result) == NowPlaying(
            playlistID: "B965EB2A37B2731C", trackIndex: 2, trackCount: 12
        ))
    }

    @Test func parsesNothingPlaying() {
        #expect(MusicBridge.parseNowPlaying(.list()) == nil)

        let notAnID = NSAppleEventDescriptor.list()
        notAnID.insert(NSAppleEventDescriptor(string: "library"), at: 1)
        notAnID.insert(NSAppleEventDescriptor(int32: 1), at: 2)
        notAnID.insert(NSAppleEventDescriptor(int32: 1), at: 3)
        #expect(MusicBridge.parseNowPlaying(notAnID) == nil)
    }

    @Test func parsesDurationsAndZeroesMissingOnes() {
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(double: 241.5), at: 1)
        result.insert(NSAppleEventDescriptor(typeCode: OSType(cMissingValue)), at: 2)
        result.insert(NSAppleEventDescriptor(double: -1), at: 3)
        result.insert(NSAppleEventDescriptor(int32: 180), at: 4)

        #expect(MusicBridge.parseDurations(result) == [241.5, 0, 0, 180])
    }

    @Test func parsesAnEmptyPlaylist() {
        #expect(MusicBridge.parseDurations(.list()).isEmpty)
    }

    @Test func parsesATrackCountAndAlbums() {
        let missing = NSAppleEventDescriptor(typeCode: OSType(cMissingValue))
        let albums = list(["Blonde", "Blonde"])
        albums.insert(missing, at: 3)
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(int32: 4312), at: 1)
        result.insert(albums, at: 2)

        let parsed = MusicBridge.parseTrackCountAndAlbums(result)
        #expect(parsed.trackCount == 4312)
        #expect(parsed.albums == ["Blonde", "Blonde", ""])
    }

    @Test func parsesTheCountAndAlbumsOfAnEmptyPlaylist() {
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(int32: 0), at: 1)
        result.insert(.list(), at: 2)

        let parsed = MusicBridge.parseTrackCountAndAlbums(result)
        #expect(parsed.trackCount == 0)
        #expect(parsed.albums.isEmpty)
    }

    @Test func parsesTheTracksOfAnEmptyPlaylist() {
        let result = NSAppleEventDescriptor.list()
        for index in 1...4 { result.insert(.list(), at: index) }

        #expect(MusicBridge.parseTracks(result).isEmpty)
    }

    @Test func parsesTracksAndBlanksMissingValues() {
        let missing = NSAppleEventDescriptor(typeCode: OSType(cMissingValue))
        let durations = NSAppleEventDescriptor.list()
        durations.insert(NSAppleEventDescriptor(double: 241.5), at: 1)
        durations.insert(missing, at: 2)
        let result = NSAppleEventDescriptor.list()
        result.insert(list(["Nights", "Untitled"]), at: 1)
        let artists = list(["Frank Ocean"])
        artists.insert(missing, at: 2)
        result.insert(artists, at: 2)
        result.insert(list(["Blonde", ""]), at: 3)
        result.insert(durations, at: 4)

        #expect(MusicBridge.parseTracks(result) == [
            Track(title: "Nights", artist: "Frank Ocean", album: "Blonde", duration: 241.5),
            Track(title: "Untitled", artist: "", album: "", duration: 0),
        ])
    }

    @Test func parsesTracksOnlyAsFarAsEveryListGoes() {
        let durations = NSAppleEventDescriptor.list()
        durations.insert(NSAppleEventDescriptor(double: 200), at: 1)
        let result = NSAppleEventDescriptor.list()
        result.insert(list(["One", "Two"]), at: 1)
        result.insert(list(["A", "B"]), at: 2)
        result.insert(list(["X", "Y"]), at: 3)
        result.insert(durations, at: 4)

        #expect(MusicBridge.parseTracks(result) == [Track(title: "One", artist: "A", album: "X", duration: 200)])
    }

    @Test func playsFilesStreamsAndWhatMusicCanStream() {
        let code = MusicBridge.fourCharCode
        #expect(MusicBridge.isPlayable(kind: code("cFlT"), cloudStatus: code("kUnk"), hasFile: true))
        #expect(MusicBridge.isPlayable(kind: code("cURT"), cloudStatus: code("kUnk"), hasFile: false))
        #expect(MusicBridge.isPlayable(kind: code("cShT"), cloudStatus: code("kSub"), hasFile: false))
        #expect(MusicBridge.isPlayable(kind: code("cFlT"), cloudStatus: code("kUpl"), hasFile: false))
    }

    @Test func skipsTracksMusicCantPlay() {
        let code = MusicBridge.fourCharCode
        // A missing file that isn't in iCloud, as with iCloud Music Library off.
        #expect(!MusicBridge.isPlayable(kind: code("cFlT"), cloudStatus: code("kUnk"), hasFile: false))
        #expect(!MusicBridge.isPlayable(kind: code("cShT"), cloudStatus: code("kRej"), hasFile: false))
        #expect(!MusicBridge.isPlayable(kind: code("cShT"), cloudStatus: code("kRev"), hasFile: false))
        #expect(!MusicBridge.isPlayable(kind: code("cFlT"), cloudStatus: code("kRev"), hasFile: true))
        #expect(!MusicBridge.isPlayable(kind: code("cShT"), cloudStatus: code("kPrR"), hasFile: false))
    }

    /// Track 2 is a file track whose file has gone, and track 3 is no longer
    /// on Apple Music, so the station skips both.
    @Test func zeroesTheDurationsOfTracksMusicCantPlay() {
        let durations = NSAppleEventDescriptor.list()
        for (index, seconds) in [200.0, 180, 240, 210].enumerated() {
            durations.insert(NSAppleEventDescriptor(double: seconds), at: index + 1)
        }
        let result = NSAppleEventDescriptor.list()
        result.insert(durations, at: 1)
        result.insert(playability(
            kinds: ["cFlT", "cFlT", "cShT", "cShT"],
            statuses: ["kUpP", "kUnk", "kRev", "kSub"],
            trackIDs: [11, 12, 13, 14],
            files: [(11, true), (12, false)]
        ), at: 2)

        #expect(MusicBridge.parsePlayableDurations(result) == [200, 0, 0, 210])
    }

    @Test func countsEveryTrackAsPlayableWhenMusicCouldntSay() {
        #expect(MusicBridge.parsePlayability(.list(), count: 2) == [true, true])
        #expect(MusicBridge.parsePlayability(nil, count: 1) == [true])
    }

    @Test func zeroesTracksThatCantPlayForTheCaptionToo() {
        let durations = NSAppleEventDescriptor.list()
        durations.insert(NSAppleEventDescriptor(double: 200), at: 1)
        durations.insert(NSAppleEventDescriptor(double: 180), at: 2)
        let result = NSAppleEventDescriptor.list()
        result.insert(list(["One", "Two"]), at: 1)
        result.insert(list(["A", "B"]), at: 2)
        result.insert(list(["X", "Y"]), at: 3)
        result.insert(durations, at: 4)
        result.insert(playability(kinds: ["cShT", "cShT"], statuses: ["kSub", "kRej"], trackIDs: [1, 2], files: []), at: 5)

        #expect(MusicBridge.parseTracks(result).map(\.duration) == [200, 0])
    }

    @Test func readsShuffleAndRepeatToPutBack() {
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(boolean: false), at: 1)
        result.insert(NSAppleEventDescriptor(enumCode: MusicBridge.fourCharCode("kRp1")), at: 2)

        let order = MusicBridge.parsePlayOrder(result)
        #expect(order == MusicBridge.PlayOrder(shuffle: false, songRepeat: "one"))
        #expect(order?.isOnAir == false)
        #expect(order?.script == "set shuffle enabled to false\nset song repeat to one")
    }

    @Test func putsBackNothingMusicDidntName() {
        let result = NSAppleEventDescriptor.list()
        result.insert(NSAppleEventDescriptor(boolean: true), at: 1)
        result.insert(NSAppleEventDescriptor(string: "all\"; beep"), at: 2)
        #expect(MusicBridge.parsePlayOrder(result) == nil)
        #expect(MusicBridge.parsePlayOrder(.list()) == nil)
    }

    private func playability(
        kinds: [String], statuses: [String], trackIDs: [Int32], files: [(id: Int32, hasFile: Bool)]
    ) -> NSAppleEventDescriptor {
        let code = MusicBridge.fourCharCode
        let kindList = NSAppleEventDescriptor.list()
        for (index, kind) in kinds.enumerated() {
            kindList.insert(NSAppleEventDescriptor(typeCode: code(kind)), at: index + 1)
        }
        let statusList = NSAppleEventDescriptor.list()
        for (index, status) in statuses.enumerated() {
            statusList.insert(NSAppleEventDescriptor(enumCode: code(status)), at: index + 1)
        }
        let idList = NSAppleEventDescriptor.list()
        for (index, id) in trackIDs.enumerated() {
            idList.insert(NSAppleEventDescriptor(int32: id), at: index + 1)
        }
        let fileIDs = NSAppleEventDescriptor.list()
        let locations = NSAppleEventDescriptor.list()
        for (index, file) in files.enumerated() {
            fileIDs.insert(NSAppleEventDescriptor(int32: file.id), at: index + 1)
            let location = file.hasFile
                ? NSAppleEventDescriptor(fileURL: URL(fileURLWithPath: "/tmp/track.m4a"))
                : NSAppleEventDescriptor(typeCode: OSType(cMissingValue))
            locations.insert(location, at: index + 1)
        }
        let playability = NSAppleEventDescriptor.list()
        for (index, part) in [kindList, statusList, idList, fileIDs, locations].enumerated() {
            playability.insert(part, at: index + 1)
        }
        return playability
    }

    @Test(arguments: [
        (errAETimeout, "Music didn't answer in time. (error -1712)"),
        (connectionInvalid, "Music isn't answering yet. (error -609)"),
        (procNotFound, "Music isn't answering yet. (error -600)"),
        (errAENoSuchObject, "Music couldn't find it. (error -1728)"),
    ])
    func describesCommonScriptErrorsPlainly(code: Int, description: String) {
        #expect(MusicBridgeError.describe(code: code, message: "Raw message.", app: "Music") == description)
    }

    @Test func keepsTheMessageOfAnUnknownError() {
        #expect(MusicBridgeError.describe(code: -10004, message: "A privilege violation occurred.", app: "Music")
            == "A privilege violation occurred. (error -10004)")
    }

    private func list(_ strings: [String]) -> NSAppleEventDescriptor {
        let list = NSAppleEventDescriptor.list()
        for (index, string) in strings.enumerated() {
            list.insert(NSAppleEventDescriptor(string: string), at: index + 1)
        }
        return list
    }
}

/// Every script sends its Apple Events to one process, and nowhere else.
/// Chess stands in for Music, which tests mustn't script, and every Mac has
/// it. These run one at a time because AppleScript isn't thread-safe.
@Suite(.serialized) struct ProcessScriptTests {
    static let standIn = "com.apple.Chess"

    static var standInIsRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: standIn).isEmpty
    }

    /// As when Music quits after its turn came: 81 ms after Music quit, a
    /// read that had checked it was running started it again.
    @Test(.enabled(if: !standInIsRunning)) func aScriptForAProcessThatHasGoneStartsNothing() throws {
        let gone = try Self.exitedProcessID()
        #expect(throws: MusicBridgeError.notRunning) {
            try MusicBridge.execute("count windows", terms: Self.standIn, in: gone)
        }
        #expect(!Self.standInIsRunning)
    }

    /// This process has no handler for `count`, so the error shows the event
    /// reached it, and not Chess.
    @Test(.enabled(if: !standInIsRunning)) func aScriptSendsItsEventsToTheProcess() {
        let error = #expect(throws: MusicBridgeError.self) {
            try MusicBridge.execute("count windows", terms: Self.standIn, in: getpid())
        }
        guard case .script(let code, _) = error else {
            Issue.record("Expected an Apple Event error, got \(String(describing: error))")
            return
        }
        #expect(code == errAEEventNotHandled)
        #expect(!Self.standInIsRunning)
    }

    /// Sends no Apple Event, so it needs no permission.
    @Test func aScriptThatSendsNothingRuns() throws {
        let result = try MusicBridge.execute(#"return "ran""#, terms: Self.standIn, in: getpid())
        #expect(result.stringValue == "ran")
    }

    private static func exitedProcessID() throws -> pid_t {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try process.run()
        process.waitUntilExit()
        return process.processIdentifier
    }
}
