import AppKit
import OSLog

private let log = Logger(subsystem: "com.happys1ngh.freeroam", category: "app")

/// Another Free Roam running beside this one, as when 0.1.0, which had no
/// updater, was replaced on disk while it ran. Two copies would both answer
/// ⌥Q and both play, so the older build quits. Only copies with Free Roam's
/// bundle ID are ever touched.
enum RunningCopy {
    enum Outcome: Equatable {
        case quitOther
        case quitThis
    }

    /// The newer build stays. A copy launched from the same place as this
    /// one is older, because macOS brings a running copy forward rather than
    /// start another unless the app was replaced since, and the replacement
    /// is what its bundle now reads as. A copy elsewhere with the same build,
    /// or one whose build can't be read, is left running.
    nonisolated static func outcome(thisBuild: String, otherBuild: String?, samePlace: Bool) -> Outcome {
        if samePlace { return .quitOther }
        guard let otherBuild else { return .quitThis }
        return thisBuild.compare(otherBuild, options: .numeric) == .orderedDescending ? .quitOther : .quitThis
    }

    /// Quits older copies, waiting a moment for them to let go of ⌥Q, or
    /// hands over to a newer one and quits this one. Returns whether this
    /// copy carries on.
    @MainActor static func settle() async -> Bool {
        guard let bundleID = Bundle.main.bundleIdentifier,
              let thisBuild = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        else { return true }
        let this = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != this && !$0.isTerminated }
        var quitting: [NSRunningApplication] = []
        for other in others {
            let otherBuild = other.bundleURL.flatMap(Bundle.init(url:))?.object(forInfoDictionaryKey: "CFBundleVersion") as? String
            let samePlace = other.bundleURL?.standardizedFileURL == Bundle.main.bundleURL.standardizedFileURL
            switch outcome(thisBuild: thisBuild, otherBuild: otherBuild, samePlace: samePlace) {
            case .quitOther:
                log.notice("Quitting an older Free Roam that was still running (pid \(other.processIdentifier))")
                other.terminate()
                quitting.append(other)
            case .quitThis:
                log.notice("""
                    Free Roam build \(otherBuild ?? "unknown", privacy: .public) is already running, \
                    so this copy, build \(thisBuild, privacy: .public), quits
                    """)
                // Opening the running copy, rather than only activating it,
                // makes it show Settings, since it has no Dock icon or window.
                if let url = other.bundleURL {
                    NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                } else {
                    other.activate()
                }
                NSApp.terminate(nil)
                return false
            }
        }
        for _ in 0..<30 where quitting.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if quitting.contains(where: { !$0.isTerminated }) {
            log.error("An older Free Roam didn't quit within 3 s, so ⌥Q may still go to it")
        }
        return true
    }
}
