import OSLog
import SwiftUI

private let log = Logger(subsystem: "com.happys1ngh.freeroam", category: "stations")

/// Which playlists are on the wheel, and in what order. Until you change
/// anything in Settings, the wheel follows the app's library order, as last
/// read. Music and Spotify each keep their own stations, and the list follows
/// whichever one is picked. From then on your choice is saved by persistent ID, which survives
/// renames, with each name. Either way the wheel has its stations before
/// Music has started.
@MainActor @Observable
final class StationList {
    /// A playlist as Settings lists it, on the wheel or switched off.
    struct Entry: Codable, Hashable, Identifiable, Sendable {
        /// The app's persistent ID for the playlist.
        let id: String
        /// The name the app last listed it with.
        var name: String
        var isOn: Bool
        /// Not in Music's latest list, so it's off the wheel and out of
        /// Settings. It keeps its place and whether it's on, because a list
        /// can come back short while iCloud Music Library syncs or another
        /// library is open. A playlist made again gets a new ID, so one that
        /// was really deleted just stays hidden.
        var isMissing = false
    }

    /// The app the list follows.
    private(set) var app: MusicApp
    /// The app's playlists in library order. Nil until they've loaded.
    private(set) var library: [Playlist]?
    /// The library as Music last listed it, saved for the wheel to follow
    /// until Music's playlists load, while you haven't made a choice.
    @ObservationIgnored private var lastLibrary: [Playlist]?
    /// Why the playlists didn't load, for Settings.
    private(set) var loadError: (any Error)?
    /// Your choice in wheel order, with the playlists you switched off, so a
    /// new playlist can be told apart from one you don't want. Nil until you
    /// first change something in Settings.
    private(set) var choice: [Entry]?
    /// Called with the wheel's stations whenever Music's playlists load or
    /// you change them in Settings, so new stations' tracks and logos load.
    @ObservationIgnored var onChange: ([Playlist]) -> Void = { _ in }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let read: @MainActor (MusicApp, _ launching: Bool) async throws -> [Playlist]
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// Counts reads and switches, so only the latest read can change the list
    /// or let go of `loading`. Checking the app alone let a read left behind
    /// by a switch from A to B and back to A clear the new read's handle.
    @ObservationIgnored private var generation = 0

    private var defaultsKey: String { Self.defaultsKey(for: app) }
    private var libraryKey: String { Self.libraryKey(for: app) }

    /// Music keeps the keys it always had, so a setup from before Spotify
    /// carries on as it was.
    nonisolated static func defaultsKey(for app: MusicApp) -> String {
        switch app {
        case .music: "stations"
        case .spotify: "spotify.stations"
        }
    }

    nonisolated static func libraryKey(for app: MusicApp) -> String {
        switch app {
        case .music: "library"
        case .spotify: "spotify.library"
        }
    }

    /// `read` is for tests. It lists an app's playlists, launching it when
    /// asked to.
    init(
        defaults: UserDefaults = .standard,
        app: MusicApp = .current,
        read: @escaping @MainActor (MusicApp, _ launching: Bool) async throws -> [Playlist] = StationList.readPlaylists
    ) {
        self.defaults = defaults
        self.app = app
        self.read = read
        choice = Self.saved([Entry].self, forKey: Self.defaultsKey(for: app), in: defaults)
        lastLibrary = Self.saved([Playlist].self, forKey: Self.libraryKey(for: app), in: defaults)
    }

    /// Follows another app: its saved stations replace the current ones, and
    /// its playlists load again. A read for the app left behind is dropped
    /// when it finishes.
    func switchApp(to newApp: MusicApp) {
        guard newApp != app else { return }
        loading?.cancel()
        loading = nil
        generation += 1
        app = newApp
        library = nil
        loadError = nil
        choice = Self.saved([Entry].self, forKey: defaultsKey, in: defaults)
        lastLibrary = Self.saved([Playlist].self, forKey: libraryKey, in: defaults)
        onChange(onWheel)
        reload()
    }

    /// The stations on the wheel, in order.
    var onWheel: [Playlist] {
        let playlists = library ?? lastLibrary
        let entries = choice ?? playlists.map(Self.libraryOrder) ?? []
        return entries.filter { $0.isOn && !$0.isMissing }.map { Playlist(id: $0.id, name: $0.name) }
    }

    /// Every playlist in the app: the wheel's order, with the ones that are
    /// off where they were when they went off. Empty until Music's playlists
    /// have loaded.
    var entries: [Entry] {
        allEntries.filter { !$0.isMissing }
    }

    /// The entries with the missing ones.
    private var allEntries: [Entry] {
        guard let library else { return [] }
        return choice ?? Self.libraryOrder(library)
    }

    /// Reads the app's playlists again. Does nothing while it isn't running,
    /// or before Free Roam has been allowed or refused, so it never prompts.
    func reload() {
        load(launchingMusic: false)
    }

    /// For Settings, which lists every playlist: launches the app without
    /// bringing it to the front if it isn't running.
    func loadLaunchingMusic() {
        load(launchingMusic: true)
    }

    /// The wheel holds 25 stations, counting ones Music didn't list.
    var isFull: Bool {
        Self.stationCount(allEntries) >= RadioWheelModel.maxStations
    }

    /// Stations Music didn't list last time, which keep their places on the
    /// wheel in case they come back.
    var missingStationCount: Int {
        allEntries.count { $0.isOn && $0.isMissing }
    }

    /// Puts a playlist on the end of the wheel, or takes it off. A 26th
    /// station stays off.
    func setOn(_ isOn: Bool, id: String) {
        guard let changed = Self.setting(isOn, id: id, in: allEntries) else { return }
        save(changed)
        onChange(onWheel)
        let name = changed.first { $0.id == id }?.name ?? id
        log.notice("Switched \(name, privacy: .public) \(isOn ? "on" : "off", privacy: .public)")
    }

    /// Takes the stations Music didn't list off the wheel, for playlists that
    /// were really deleted. They stay off if they come back.
    func removeMissingStations() {
        guard let changed = Self.removingMissingStations(from: allEntries) else { return }
        save(changed)
        onChange(onWheel)
        log.notice("Took the stations missing from \(self.app.name, privacy: .public) off the wheel")
    }

    /// Moves a station to `index` in the wheel's order.
    func moveStation(_ id: String, to index: Int) {
        guard let moved = Self.moving(id, to: index, in: allEntries) else { return }
        save(moved)
        onChange(onWheel)
        log.notice("The wheel's order is now \(self.onWheel.map(\.name).joined(separator: ", "), privacy: .public)")
    }

    /// Takes a fresh list from Music. Once you've made a choice, playlists
    /// missing from the list are hidden, renames are picked up, and new
    /// playlists join the end of the wheel while it has room.
    ///
    /// An empty list is taken as it is. Music used to fail with -1728 for an
    /// empty library, and the bridges wait until the app answers before
    /// reading, so a successful read of nothing means there's nothing.
    /// Ignoring it left deleted playlists on the wheel. Your stations keep
    /// their places as missing, so they come back if the list does.
    func update(library playlists: [Playlist]) {
        if library != playlists { library = playlists }
        if playlists != lastLibrary {
            lastLibrary = playlists
            save(playlists, forKey: libraryKey)
        }
        if let choice {
            let merged = Self.merge(choice, with: playlists)
            if merged != choice {
                logChanges(from: choice, to: merged)
                save(merged)
            }
        }
        onChange(onWheel)
    }

    /// Every station counts toward the 25, including ones Music didn't list
    /// last time. Otherwise a short list made room that their return
    /// overfilled.
    nonisolated static func stationCount(_ entries: [Entry]) -> Int {
        entries.count(where: \.isOn)
    }

    /// Nil when no station is missing.
    nonisolated static func removingMissingStations(from entries: [Entry]) -> [Entry]? {
        guard entries.contains(where: { $0.isOn && $0.isMissing }) else { return nil }
        return entries.map { entry in
            var entry = entry
            if entry.isMissing { entry.isOn = false }
            return entry
        }
    }

    /// A station going off keeps its place among the entries, and one going
    /// on moves to the end, so it joins the end of the wheel. Nil when
    /// nothing changes: the playlist isn't listed, it's already that way, or
    /// the wheel is full.
    nonisolated static func setting(_ isOn: Bool, id: String, in entries: [Entry]) -> [Entry]? {
        guard let index = entries.firstIndex(where: { $0.id == id && !$0.isMissing }), entries[index].isOn != isOn else { return nil }
        var changed = entries
        guard isOn else {
            changed[index].isOn = false
            return changed
        }
        guard stationCount(entries) < RadioWheelModel.maxStations else { return nil }
        var entry = changed.remove(at: index)
        entry.isOn = true
        changed.append(entry)
        return changed
    }

    /// Puts a station at `index` in the wheel's order, before the station
    /// there now, or after the last one. Playlists that are off or missing
    /// keep their places among the entries. Nil when nothing changes.
    nonisolated static func moving(_ id: String, to index: Int, in entries: [Entry]) -> [Entry]? {
        let wheel = entries.filter { $0.isOn && !$0.isMissing }
        guard let current = wheel.firstIndex(where: { $0.id == id }) else { return nil }
        let slot = min(max(index, 0), wheel.count - 1)
        guard slot != current else { return nil }
        var shown = entries.filter { !$0.isMissing }
        guard let from = shown.firstIndex(where: { $0.id == id }) else { return nil }
        let station = shown.remove(at: from)
        let stationIndices = shown.indices.filter { shown[$0].isOn }
        let insertion = slot < stationIndices.count ? stationIndices[slot] : stationIndices.last.map { $0 + 1 } ?? 0
        shown.insert(station, at: insertion)
        var next = shown.makeIterator()
        return entries.map { $0.isMissing ? $0 : next.next() ?? $0 }
    }

    /// The playlists whose names contain every word of the search, ignoring
    /// case and accents, in the order given.
    nonisolated static func matching(_ search: String, in playlists: [Playlist]) -> [Playlist] {
        let words = search.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return playlists }
        return playlists.filter { playlist in words.allSatisfy { playlist.name.localizedStandardContains($0) } }
    }

    /// The first 25 playlists are on, as on the first run.
    nonisolated static func libraryOrder(_ library: [Playlist]) -> [Entry] {
        library.enumerated().map { index, playlist in
            Entry(id: playlist.id, name: playlist.name, isOn: index < RadioWheelModel.maxStations)
        }
    }

    nonisolated static func merge(_ choice: [Entry], with library: [Playlist]) -> [Entry] {
        let names = Dictionary(library.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        var merged = choice.map { entry in
            var entry = entry
            entry.isMissing = names[entry.id] == nil
            entry.name = names[entry.id] ?? entry.name
            return entry
        }
        let known = Set(choice.map(\.id))
        for playlist in library where !known.contains(playlist.id) {
            merged.append(Entry(id: playlist.id, name: playlist.name, isOn: true))
        }
        return capped(merged)
    }

    /// Turns off every station after the 25th, in wheel order. New
    /// playlists come last, so they're the first to stay off, and a choice
    /// saved with too many, as an earlier build could, comes back to 25.
    nonisolated static func capped(_ entries: [Entry]) -> [Entry] {
        var stations = 0
        return entries.map { entry in
            guard entry.isOn else { return entry }
            stations += 1
            var entry = entry
            entry.isOn = stations <= RadioWheelModel.maxStations
            return entry
        }
    }

    private func load(launchingMusic: Bool) {
        let loadingApp = app
        guard loading == nil, launchingMusic || loadingApp.bridge.canReadPlaylistsWithoutAsking else { return }
        generation += 1
        let thisLoad = generation
        loading = Task {
            defer { if generation == thisLoad { loading = nil } }
            do {
                let clock = ContinuousClock()
                let started = clock.now
                let playlists = try await read(loadingApp, launchingMusic)
                // The app was switched, or a newer read started, while this one waited.
                guard generation == thisLoad else { return }
                log.notice("Read \(playlists.count) playlists in \((clock.now - started) / .milliseconds(1), format: .fixed(precision: 0)) ms")
                update(library: playlists)
                loadError = nil
            } catch {
                guard generation == thisLoad else { return }
                loadError = error
                log.error("Couldn't load the playlists: \(String(describing: error), privacy: .public)")
            }
        }
    }

    /// Script errors an app gives while it's still starting: -609 and -600
    /// before it takes Apple Events, -1712 when it's too busy to answer.
    nonisolated static let startingErrorCodes: Set<Int> = [-609, -600, -1712]

    /// Launches the app if it's closed and `launching` is true. An app that's
    /// running may have only just started, as when Settings opens at login,
    /// so the read waits until it answers, and a read that still hits a
    /// starting error gets one more go.
    static func readPlaylists(from app: MusicApp, launching: Bool) async throws -> [Playlist] {
        let bridge = app.bridge
        if launching, !bridge.canReadPlaylists {
            try await bridge.launch()
            log.notice("Launched \(app.name, privacy: .public) to list its playlists")
        } else if bridge.isRunning, bridge.needsPermissionToList {
            try await bridge.waitUntilAnswering()
        }
        do {
            return try await bridge.playlists()
        } catch MusicBridgeError.script(let code, _) where startingErrorCodes.contains(code) {
            log.notice("\(app.name, privacy: .public) gave error \(code) listing its playlists, so trying once more")
            try await Task.sleep(for: .seconds(1))
            if bridge.isRunning, bridge.needsPermissionToList { try await bridge.waitUntilAnswering() }
            return try await bridge.playlists()
        }
    }

    /// The app says a station's playlist is gone, as when a tune finds it
    /// deleted. It's hidden as missing straight away, rather than at the next
    /// read, so the wheel stops offering it.
    func markMissing(_ id: String) {
        let name = allEntries.first { $0.id == id }?.name ?? lastLibrary?.first { $0.id == id }?.name ?? id
        if let library, library.contains(where: { $0.id == id }) {
            self.library = library.filter { $0.id != id }
        }
        if let lastLibrary, lastLibrary.contains(where: { $0.id == id }) {
            let kept = lastLibrary.filter { $0.id != id }
            self.lastLibrary = kept
            save(kept, forKey: libraryKey)
        }
        if let choice, let changed = Self.markingMissing(id, in: choice) { save(changed) }
        onChange(onWheel)
        log.notice("\(name, privacy: .public) isn't in \(self.app.name, privacy: .public) anymore, so it's hidden")
    }

    /// Nil when the playlist isn't in the choice or is already missing.
    nonisolated static func markingMissing(_ id: String, in entries: [Entry]) -> [Entry]? {
        guard let index = entries.firstIndex(where: { $0.id == id && !$0.isMissing }) else { return nil }
        var changed = entries
        changed[index].isMissing = true
        return changed
    }

    private func logChanges(from choice: [Entry], to merged: [Entry]) {
        let before = Dictionary(choice.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in merged {
            guard let old = before[entry.id] else {
                log.notice("""
                    \(entry.name, privacy: .public) is new, \
                    \(entry.isOn ? "so it joins the end of the wheel" : "but the wheel is full, so it's off", privacy: .public)
                    """)
                continue
            }
            if entry.isMissing, !old.isMissing {
                log.notice("\(entry.name, privacy: .public) is missing from \(self.app.name, privacy: .public), so it's hidden")
            } else if !entry.isMissing, old.isMissing {
                log.notice("\(entry.name, privacy: .public) is back in \(self.app.name, privacy: .public), in its old place")
            }
        }
    }

    private func save(_ entries: [Entry]) {
        choice = entries
        save(entries, forKey: defaultsKey)
    }

    private func save(_ value: some Encodable, forKey key: String) {
        do {
            defaults.set(try JSONEncoder().encode(value), forKey: key)
        } catch {
            log.error("Couldn't save the \(key, privacy: .public): \(String(describing: error), privacy: .public)")
        }
    }

    /// Nil when nothing is saved or it can't be read. Unreadable stations
    /// leave the wheel following library order.
    private static func saved<Value: Decodable>(_ type: Value.Type, forKey key: String, in defaults: UserDefaults) -> Value? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            log.error("Couldn't read the saved \(key, privacy: .public): \(String(describing: error), privacy: .public)")
            return nil
        }
    }
}
