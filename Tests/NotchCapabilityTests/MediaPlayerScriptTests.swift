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

    // MARK: - MED-05: short system sessions do not flicker the ear

    func testAShortSystemSessionNeverReachesTheEar() {
        var gate = MediaEarGate(onsetDelay: 3, releaseDelay: 2)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let ad = MediaState(source: .nowPlaying, title: "Ad", isPlaying: true)
        XCTAssertFalse(gate.observe(ad, at: t0))
        XCTAssertFalse(gate.observe(ad, at: t0.addingTimeInterval(1)))
        XCTAssertFalse(gate.observe(.inactive, at: t0.addingTimeInterval(2)))
    }

    func testASustainedSystemSessionShowsAndSurvivesABriefGap() {
        var gate = MediaEarGate(onsetDelay: 3, releaseDelay: 2)
        let t0 = Date(timeIntervalSince1970: 1_000)
        let video = MediaState(source: .nowPlaying, title: "Video", isPlaying: true)
        let paused = MediaState(source: .nowPlaying, title: "Video", isPlaying: false)
        XCTAssertFalse(gate.observe(video, at: t0))
        XCTAssertTrue(gate.observe(video, at: t0.addingTimeInterval(3)))
        XCTAssertTrue(gate.observe(paused, at: t0.addingTimeInterval(4)), "a one-second gap keeps the ear")
        XCTAssertTrue(gate.observe(video, at: t0.addingTimeInterval(5)))
        XCTAssertTrue(gate.observe(paused, at: t0.addingTimeInterval(6)))
        XCTAssertFalse(gate.observe(paused, at: t0.addingTimeInterval(8)), "a real stop releases it")
    }

    func testDedicatedPlayersShowAndHideAtOnce() {
        var gate = MediaEarGate(onsetDelay: 3, releaseDelay: 2)
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(gate.observe(MediaState(source: .spotify, title: "Song", isPlaying: true), at: t0))
        XCTAssertFalse(gate.observe(MediaState(source: .spotify, title: "Song", isPlaying: false),
                                    at: t0.addingTimeInterval(1)))
    }

    // MARK: - MED-09: AirPods hopping between devices

    func testAirPodsHoppingAwayAndBackIsAnnouncedOnce() {
        let airpods = ConnectedAudioDevice(name: "AirPods Pro")
        var settler = AccessoryConnectionSettler()
        let t0 = Date(timeIntervalSince1970: 1_000)

        XCTAssertEqual(settler.observe(airpods, at: t0), .connected(airpods))
        // Hop to the iPhone: the removal settles, but is not announced again so soon.
        XCTAssertNil(settler.observe(nil, at: t0.addingTimeInterval(5)))
        XCTAssertNil(settler.observe(nil, at: t0.addingTimeInterval(6)))
        XCTAssertNil(settler.device, "the state still follows the hop")
        // And back.
        XCTAssertNil(settler.observe(airpods, at: t0.addingTimeInterval(10)))
        XCTAssertEqual(settler.device, airpods)
        // Much later, a real removal is announced.
        XCTAssertNil(settler.observe(nil, at: t0.addingTimeInterval(100)))
        XCTAssertEqual(settler.observe(nil, at: t0.addingTimeInterval(101)), .disconnected(airpods))
    }

    func testOtherHeadphonesAreNotAnnouncedAsAirPods() {
        XCTAssertFalse(ConnectedAudioDevice.isAirPodsName("WH-1000XM5"))
        XCTAssertFalse(ConnectedAudioDevice.isAirPodsName("Beats Studio Pro"))
        XCTAssertTrue(ConnectedAudioDevice.isAirPodsName("Sid’s AirPods Max"))
    }

    func testVolumeIsClampedIntoTheScript() {
        let script = AppleScriptMediaController.commandScript(for: .appleMusic, command: .setVolume(3))
        XCTAssertTrue(script.contains("set sound volume to 100"))
    }

    // MARK: - First launch raises no Automation prompt (UTL-04)

    private let wouldAsk = OSStatus(-1744)   // errAEEventWouldRequireUserConsent
    private let refused = OSStatus(-1743)    // errAEEventNotPermitted
    private let quit = OSStatus(-600)        // procNotFound

    func testAnUndecidedPlayerIsNotPolledUntilTheUserReachesForMedia() {
        XCTAssertFalse(AppleScriptMediaController.mayPoll(permission: wouldAsk, mayAsk: false),
                       "polling would raise the Automation dialog at launch")
        XCTAssertTrue(AppleScriptMediaController.mayPoll(permission: wouldAsk, mayAsk: true))
    }

    func testADecidedPlayerPollsAsBefore() {
        for permission in [OSStatus(noErr), refused, quit] {
            XCTAssertTrue(AppleScriptMediaController.mayPoll(permission: permission, mayAsk: false),
                          "\(permission) asks nothing, so the poll runs")
        }
    }

    func testOnlyAGrantOrARefusalIsOnRecord() {
        XCTAssertTrue(AppleScriptMediaController.isAutomationDecided(OSStatus(noErr)))
        XCTAssertTrue(AppleScriptMediaController.isAutomationDecided(refused))
        XCTAssertFalse(AppleScriptMediaController.isAutomationDecided(wouldAsk))
        XCTAssertFalse(AppleScriptMediaController.isAutomationDecided(quit),
                       "a player that quit says nothing about the permission")
    }
}
