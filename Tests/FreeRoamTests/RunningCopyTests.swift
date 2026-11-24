import Testing
@testable import FreeRoam

/// Which copy quits when two Free Roams run at once.
struct RunningCopyTests {
    @Test func theNewerBuildStays() {
        #expect(RunningCopy.outcome(thisBuild: "212", otherBuild: "40", samePlace: false) == .quitOther)
        #expect(RunningCopy.outcome(thisBuild: "40", otherBuild: "212", samePlace: false) == .quitThis)
    }

    /// Build numbers compare as numbers, not text.
    @Test func comparesBuildsAsNumbers() {
        #expect(RunningCopy.outcome(thisBuild: "100", otherBuild: "99", samePlace: false) == .quitOther)
    }

    /// Elsewhere, the same build or an unreadable one is left alone.
    @Test func leavesARunningCopyAloneWhenUnsure() {
        #expect(RunningCopy.outcome(thisBuild: "212", otherBuild: "212", samePlace: false) == .quitThis)
        #expect(RunningCopy.outcome(thisBuild: "212", otherBuild: nil, samePlace: false) == .quitThis)
    }

    /// A copy from the same place was replaced on disk while it ran, so its
    /// bundle reads as this build but it's the old one.
    @Test func aCopyReplacedOnDiskQuits() {
        #expect(RunningCopy.outcome(thisBuild: "212", otherBuild: "212", samePlace: true) == .quitOther)
    }
}
