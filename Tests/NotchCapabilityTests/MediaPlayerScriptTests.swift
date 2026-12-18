import XCTest
@testable import NotchCapabilities

/// A bare `tell application "Music"` launches Music. The notch polls players
/// about once a second, so every script it sends must check `is running`
/// before its `tell`, or closing the player would only last until the next
/// poll. These tests pin that on every script the controller can build.
final class MediaPlayerScriptTests: XCTestCase {
    private let players: [MediaSource] = [.appleMusic, .spotify]
    private let commands: [MediaCommand] = [.playPause, .next, .previous, .seek(12), .setVolume(0.4)]

    private func allScripts() -> [String] {
        players.flatMap { source in
            [AppleScriptMediaController.playbackScript(for: source),
             AppleScriptMediaController.artworkScript(for: source)]
            + commands.map { AppleScriptMediaController.commandScript(for: source, command: $0) }
        }
    }

    func testEveryScriptChecksThatThePlayerIsRunningBeforeTellingIt() {
        for script in allScripts() {
            let guardRange = script.range(of: #"if application "(Music|Spotify)" is running then"#,
                                          options: .regularExpression)
            let tellRange = script.range(of: "tell application")
            XCTAssertNotNil(guardRange, "missing running check:\n\(script)")
            XCTAssertNotNil(tellRange, "no tell block:\n\(script)")
            if let guardRange, let tellRange {
                XCTAssertLessThan(guardRange.lowerBound, tellRange.lowerBound,
                                  "the running check must come before the tell:\n\(script)")
            }
            XCTAssertEqual(script.components(separatedBy: "tell application").count - 1, 1,
                           "exactly one tell block, inside the guard:\n\(script)")
            XCTAssertTrue(script.contains("end tell"))
            XCTAssertTrue(script.hasSuffix("end if"))
        }
    }

    func testEachScriptTalksOnlyToItsOwnPlayer() {
        XCTAssertFalse(AppleScriptMediaController.playbackScript(for: .appleMusic).contains("Spotify"))
        XCTAssertFalse(AppleScriptMediaController.playbackScript(for: .spotify).contains("\"Music\""))
        XCTAssertTrue(AppleScriptMediaController.playbackScript(for: .spotify).contains("(duration of t) / 1000"),
                      "Spotify reports milliseconds")
    }

    // MARK: - MED-08: a pinned player that was uninstalled

    @MainActor
    func testAPinnedPlayerThatIsNoLongerInstalledFallsBackToAutomatic() {
        XCTAssertNil(MediaCapabilityService.effectivePin(.spotify, isInstalled: { _ in false }))
        XCTAssertEqual(MediaCapabilityService.effectivePin(.spotify, isInstalled: { _ in true }), .spotify)
        XCTAssertNil(MediaCapabilityService.effectivePin(nil, isInstalled: { _ in true }))
    }

    @MainActor
    func testTheSystemNowPlayingPinNeedsNoInstalledApp() {
        XCTAssertEqual(MediaCapabilityService.effectivePin(.nowPlaying, isInstalled: { _ in false }), .nowPlaying)
    }

    // MARK: - MED-07: live streams, fast playback, scrubbing past the end

    func testALiveStreamWithNoDurationHasNoProgress() {
        let live = MediaState(source: .nowPlaying, title: "Radio", isPlaying: true, position: 5_400, duration: 0)
        XCTAssertEqual(live.duration, 0)
        XCTAssertEqual(live.position, 5_400)
        XCTAssertNil(live.progress)
    }

    func testAPositionPastTheEndIsHeldAtTheEnd() {
        let state = MediaState(source: .spotify, title: "Song", position: 250, duration: 200)
        XCTAssertEqual(state.position, 200)
        XCTAssertEqual(state.progress, 1)
    }

    func testNonFiniteAndNegativeTimesBecomeZero() {
        let state = MediaState(source: .nowPlaying, title: "Clip", position: -.infinity, duration: .nan, volume: .nan)
        XCTAssertEqual(state.position, 0)
        XCTAssertEqual(state.duration, 0)
        XCTAssertEqual(state.volume, 0.5)
        let negative = MediaState(source: .nowPlaying, title: "Clip", position: -3, duration: -10, volume: 4)
        XCTAssertEqual(negative.position, 0)
        XCTAssertEqual(negative.duration, 0)
        XCTAssertEqual(negative.volume, 1)
    }

    func testAHugePositionIsCappedSoTheTimeLabelCannotTrap() {
        let state = MediaState(source: .nowPlaying, title: "Clip", position: 1e300, duration: 0)
        XCTAssertEqual(state.position, MediaState.maximumUnboundedPosition)
        XCTAssertNotNil(Int(exactly: state.position.rounded()))
    }

    // MARK: - MED-02: a helper that can never start

    func testAHelperThatDiesAtEveryStartStopsBeingRestarted() {
        var policy = MediaHelperRestartPolicy(minimumHealthyRun: 10, maximumQuickExits: 3)
        XCTAssertTrue(policy.recordExit(afterRunning: 0.2))
        XCTAssertTrue(policy.recordExit(afterRunning: 0.2))
        XCTAssertFalse(policy.recordExit(afterRunning: 0.2), "the third quick exit gives up")
    }

    func testAHelperThatRanForAWhileIsAlwaysRestarted() {
        var policy = MediaHelperRestartPolicy(minimumHealthyRun: 10, maximumQuickExits: 3)
        XCTAssertTrue(policy.recordExit(afterRunning: 0.2))
        XCTAssertTrue(policy.recordExit(afterRunning: 0.2))
        XCTAssertTrue(policy.recordExit(afterRunning: 3_600), "a long run resets the count")
        XCTAssertTrue(policy.recordExit(afterRunning: 0.2))
    }

    // MARK: - MED-03: helpers left by a crashed run

    func testOnlyOrphanedNotchFlowHelpersAreSelected() {
        let marker = "NotchFlow.app/Contents/Resources/mediaremote-adapter.pl"
        let listing = """
          101     1 /usr/bin/perl /Applications/NotchFlow.app/Contents/Resources/mediaremote-adapter.pl /Applications/NotchFlow.app/Contents/Resources/MediaRemoteAdapter.framework stream
          102   900 /usr/bin/perl /Applications/NotchFlow.app/Contents/Resources/mediaremote-adapter.pl /x stream
          103     1 /usr/bin/perl /Applications/Other.app/Contents/Resources/mediaremote-adapter.pl /x stream
          104     1 /bin/zsh -c echo NotchFlow
          105     1 /usr/bin/perl /Users/me/Applications/My Copy/NotchFlow.app/Contents/Resources/mediaremote-adapter.pl /y stream
        """
        XCTAssertEqual(MediaRemoteHelperCleanup.orphanedHelperPIDs(inProcessListing: listing, marker: marker),
                       [101, 105])
    }

    func testVolumeIsClampedIntoTheScript() {
        let script = AppleScriptMediaController.commandScript(for: .appleMusic, command: .setVolume(3))
        XCTAssertTrue(script.contains("set sound volume to 100"))
    }
}
