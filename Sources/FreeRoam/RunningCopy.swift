import AppKit
import OSLog

private let log = Logger(subsystem: "com.happys1ngh.freeroam", category: "app")

/// Another Free Roam running beside this one, as when 0.1.0, which had no
/// updater, was replaced on disk while it ran. Two copies would both answer
/// ⌥Q and both play. macOS brings a running copy forward rather than start
/// another, so this one is the copy you just opened, and the others quit.
enum RunningCopy {
    /// Quits every other Free Roam, and waits up to 3 s for them to let go
    /// of ⌥Q. Returns at once when there are none, as almost always.
    @MainActor static func quitOthers() async {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let this = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != this && !$0.isTerminated }
        guard !others.isEmpty else { return }
        for other in others {
            log.notice("Quitting another Free Roam that was still running (pid \(other.processIdentifier))")
            other.terminate()
        }
        for _ in 0..<30 where others.contains(where: { !$0.isTerminated }) {
            try? await Task.sleep(for: .milliseconds(100))
        }
    }
}
