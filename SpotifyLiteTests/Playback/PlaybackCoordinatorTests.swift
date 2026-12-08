import Foundation
import XCTest
@testable import SpotifyLite

final class PlaybackCoordinatorTests: XCTestCase {
    func testPauseWhileReceiverDisappearsKeepsPausedState() async throws {
        let device = makeDevice(id: "local", active: true)
        let playing = PlaybackState(item: makeTrack(id: "saved", name: "Saved"),
            progressMS: 23_663, isPlaying: true, device: device,
            shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[]], playbackResponses: [playing])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(),
            receiverName: device.name, configuration: .init(refreshAfterCommands: false))
        _ = try await coordinator.refresh()
        await coordinator.receiverWillRestart()
        try await coordinator.pause()
        let state = await coordinator.currentPlayback()
        XCTAssertEqual(state?.isPlaying, false)
        let calls = await api.calls
        XCTAssertFalse(calls.contains { $0.hasPrefix("play:") })
    }

    func testPause404DuringRestartDoesNotRestorePlayingSnapshot() async throws {
        let device = makeDevice(id: "local", active: true)
        let playing = PlaybackState(item: makeTrack(id: "saved", name: "Saved"),
            progressMS: 23_663, isPlaying: true, device: device,
            shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[device], [device]], playbackResponses: [playing, nil],
            operationDelay: .milliseconds(100), pauseError: .http(status: 404, reason: nil, message: "No active device"))
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(),
            receiverName: device.name, configuration: .init(refreshAfterCommands: false))
        _ = try await coordinator.refresh()
        let pause = Task { try await coordinator.pause() }
        try await waitForAPICall(api, prefix: "pause:")
        await coordinator.receiverWillRestart()
        await coordinator.receiverConnectionInterrupted()
        try await pause.value
        let state = await coordinator.currentPlayback()
        XCTAssertEqual(state?.isPlaying, false)
        let calls = await api.calls
        XCTAssertFalse(calls.contains { $0.hasPrefix("play:") })
    }

    func testConcurrentPlayRequestsStartOnlyOnce() async throws {
        let device = makeDevice(id: "local", active: true)
        let paused = PlaybackState(item: makeTrack(id: "saved", name: "Saved"),
            progressMS: 23_663, isPlaying: false, device: device,
            shuffle: false, repeatMode: .off, contextURI: "spotify:playlist:changed")
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [paused, nil],
            operationDelay: .milliseconds(100))
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(),
            receiverName: device.name, configuration: .init(refreshAfterCommands: false))
        _ = try await coordinator.refresh()
        let first = Task { try await coordinator.play() }
        try await waitForAPICall(api, prefix: "play:")
        try await coordinator.play()
        try await first.value
        let calls = await api.calls
        XCTAssertEqual(calls.filter { $0.hasPrefix("play:") }.count, 1)
    }

    func testPausePreservesElapsedPositionBetweenPolls() async throws {
        let device = makeDevice(id: "local", active: true)
        let initial = PlaybackState(item: makeTrack(id: "playing", name: "Playing"),
                                    progressMS: 20_000, isPlaying: true, device: device,
                                    shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [initial])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(),
            receiverName: device.name, configuration: .init(refreshAfterCommands: false))
        _ = try await coordinator.refresh()
        try await Task.sleep(for: .milliseconds(60))
        let beforePause = await coordinator.currentPlayback()
        try await coordinator.pause()
        let paused = await coordinator.currentPlayback()
        XCTAssertGreaterThan(beforePause?.progressMS ?? 0, initial.progressMS)
        XCTAssertGreaterThanOrEqual(paused?.progressMS ?? 0, beforePause?.progressMS ?? 0)
        XCTAssertEqual(paused?.isPlaying, false)
        try await Task.sleep(for: .milliseconds(20))
        let later = await coordinator.currentPlayback()
        XCTAssertEqual(later?.progressMS, paused?.progressMS)
    }

    func testShuffleDoesNotRewindInterpolatedPlayback() async throws {
        let device = makeDevice(id: "local", active: true)
        let initial = PlaybackState(item: makeTrack(id: "playing", name: "Playing"),
                                    progressMS: 20_000, isPlaying: true, device: device,
                                    shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [initial])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(), receiverName: device.name)
        _ = try await coordinator.refresh()
        try await Task.sleep(for: .milliseconds(60))
        let beforeShuffle = await coordinator.currentPlayback()
        try await coordinator.setShuffle(true)
        let afterShuffle = await coordinator.currentPlayback()
        XCTAssertGreaterThan(beforeShuffle?.progressMS ?? 0, initial.progressMS)
        XCTAssertGreaterThanOrEqual(afterShuffle?.progressMS ?? 0, beforeShuffle?.progressMS ?? 0)
        XCTAssertTrue(afterShuffle?.shuffle == true)
    }

    func testStartupHydratesPausedPlayerFromMostRecentTrackWhenAccountIsIdle() async throws {
        let recent = makeTrack(id: "recent", name: "Last played")
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [nil],
            recentlyPlayedTracks: [recent]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )

        let hydrated = try await coordinator.hydrateFromAccountHistory()
        _ = try await coordinator.refresh()
        let afterEmptyRefresh = await coordinator.currentPlayback()

        XCTAssertEqual(hydrated?.item, recent)
        XCTAssertEqual(hydrated?.isPlaying, false)
        XCTAssertEqual(hydrated?.progressMS, 0)
        XCTAssertNil(hydrated?.device)
        XCTAssertEqual(afterEmptyRefresh?.item, recent)
        XCTAssertEqual(afterEmptyRefresh?.isPlaying, false)
        let calls = await api.calls
        XCTAssertEqual(calls, ["playback", "recently-played", "playback"])
    }

    func testStartupUsesCurrentPlaybackWithoutLoadingHistory() async throws {
        let current = makeTrack(id: "current", name: "Current song")
        let state = PlaybackState(
            item: current,
            progressMS: 12_000,
            isPlaying: false,
            device: nil,
            shuffle: true,
            repeatMode: .context
        )
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [state],
            recentlyPlayedTracks: [makeTrack(id: "older", name: "Older song")]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )

        let hydrated = try await coordinator.hydrateFromAccountHistory()

        XCTAssertEqual(hydrated, state)
        let calls = await api.calls
        XCTAssertEqual(calls, ["playback"])
    }

    func testStartupPrefersLocallyRememberedTrackOverOlderAccountHistory() async throws {
        let local = makeTrack(id: "local", name: "Played before quitting")
        let staleHistory = makeTrack(id: "stale", name: "Older account history")
        let savedAt = Date(timeIntervalSince1970: 2_000)
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [nil],
            recentlyPlayedTracks: [staleHistory],
            mostRecentPlayedAt: savedAt.addingTimeInterval(-60)
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )
        let remembered = PlaybackState(
            item: local,
            progressMS: 42_000,
            isPlaying: true,
            device: makeDevice(id: "old-device", active: true),
            shuffle: true,
            repeatMode: .context
        )

        let hydrated = try await coordinator.hydrateFromAccountHistory(
            remembered: RememberedPlayback(playback: remembered, savedAt: savedAt)
        )

        XCTAssertEqual(hydrated?.item, local)
        XCTAssertEqual(hydrated?.progressMS, 42_000)
        XCTAssertEqual(hydrated?.isPlaying, false)
        XCTAssertNil(hydrated?.device)
        XCTAssertEqual(hydrated?.shuffle, true)
        XCTAssertEqual(hydrated?.repeatMode, .context)
        let calls = await api.calls
        XCTAssertEqual(calls, ["playback", "recently-played"])
    }

    func testStartupPrefersNewerAccountHistoryOverLocallyRememberedTrack() async throws {
        let local = makeTrack(id: "local", name: "Played in Spotify Lite")
        let newer = makeTrack(id: "newer", name: "Played on phone later")
        let savedAt = Date(timeIntervalSince1970: 2_000)
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [nil],
            recentlyPlayedTracks: [newer],
            mostRecentPlayedAt: savedAt.addingTimeInterval(600)
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )
        let remembered = PlaybackState(
            item: local, progressMS: 42_000, isPlaying: false, device: nil,
            shuffle: true, repeatMode: .context
        )

        let hydrated = try await coordinator.hydrateFromAccountHistory(
            remembered: RememberedPlayback(playback: remembered, savedAt: savedAt)
        )

        XCTAssertEqual(hydrated?.item, newer)
        XCTAssertEqual(hydrated?.progressMS, 0)
        XCTAssertEqual(hydrated?.isPlaying, false)
    }

    func testStartupKeepsRememberedTrackWhenHistoryFails() async throws {
        let local = makeTrack(id: "local", name: "Played in Spotify Lite")
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [nil],
            historyError: .http(status: 500, reason: nil, message: "Unavailable")
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )
        let remembered = PlaybackState(
            item: local, progressMS: 42_000, isPlaying: false, device: nil,
            shuffle: false, repeatMode: .off
        )

        let hydrated = try await coordinator.hydrateFromAccountHistory(
            remembered: RememberedPlayback(playback: remembered, savedAt: nil)
        )

        XCTAssertEqual(hydrated?.item, local)
        XCTAssertEqual(hydrated?.progressMS, 42_000)
    }

    func testStartupPlaybackChoosesBetweenRememberedTrackAndHistory() {
        let local = makeTrack(id: "local", name: "Local")
        let other = makeTrack(id: "other", name: "Other")
        let savedAt = Date(timeIntervalSince1970: 2_000)
        let remembered = RememberedPlayback(
            playback: PlaybackState(item: local, progressMS: 30_000, isPlaying: false,
                device: nil, shuffle: true, repeatMode: .track, contextURI: "spotify:playlist:local"),
            savedAt: savedAt
        )
        let laterSameTrack = RecentlyPlayedTrack(track: local, playedAt: savedAt.addingTimeInterval(5))
        let laterOther = RecentlyPlayedTrack(
            track: other,
            playedAt: savedAt.addingTimeInterval(5),
            contextURI: "spotify:album:other"
        )

        // The same track finishing slightly later keeps the local position.
        XCTAssertEqual(
            PlaybackCoordinator.startupPlayback(remembered: remembered, history: laterSameTrack)?.progressMS,
            30_000
        )
        // A newer different track wins and keeps its listening context.
        let fromHistory = PlaybackCoordinator.startupPlayback(remembered: remembered, history: laterOther)
        XCTAssertEqual(fromHistory?.item, other)
        XCTAssertEqual(fromHistory?.contextURI, "spotify:album:other")
        XCTAssertEqual(fromHistory?.shuffle, false)
        // A record saved before timestamps existed defers to history.
        var undated = remembered
        undated.savedAt = nil
        let olderOther = RecentlyPlayedTrack(track: other, playedAt: .distantPast)
        XCTAssertEqual(PlaybackCoordinator.startupPlayback(remembered: undated, history: olderOther)?.item, other)
        // Without history the remembered track is used; without either there is nothing.
        XCTAssertEqual(PlaybackCoordinator.startupPlayback(remembered: remembered, history: nil)?.item, local)
        XCTAssertNil(PlaybackCoordinator.startupPlayback(remembered: nil, history: nil))
    }

    func testReceiverInterruptionRestartsExactTrackAtLastPositionAtomically() async throws {
        let track = makeTrack(
            id: "recover",
            name: "Recover me",
            albumURI: "spotify:album:recover-album"
        )
        let oldDevice = makeDevice(id: "local-old", active: true)
        let reconnectedDevice = makeDevice(id: "local-new", active: false)
        let api = PlaybackAPISpy(
            deviceResponses: [[reconnectedDevice]],
            playbackResponses: [
                PlaybackState(
                    item: track,
                    progressMS: 27_000,
                    isPlaying: true,
                    device: oldDevice,
                    shuffle: false,
                    repeatMode: .off
                ),
                nil
            ]
        )
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: oldDevice.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.refresh()
        await coordinator.receiverConnectionInterrupted(restartReceiver: true)
        try await waitForAPICall(api, prefix: "play:")
        try await Task.sleep(for: .milliseconds(10))

        let calls = await api.calls
        let daemonCalls = await daemon.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(calls.prefix(4), [
            "playback",
            "playback",
            "devices",
            "play:local-new:context(spotify:album:recover-album)@27000"
        ])
        XCTAssertFalse(calls.contains(where: { $0.hasPrefix("seek:") }))
        XCTAssertEqual(daemonCalls, ["stop", "start"])
        XCTAssertEqual(playback?.item, track)
        XCTAssertEqual(playback?.device?.id, "local-new")
        XCTAssertEqual(playback?.isPlaying, true)
        XCTAssertGreaterThanOrEqual(playback?.progressMS ?? 0, 27_000)
    }

    func testRecoveryWaitsForReplacementAndHoldsSnapshotAcrossEmptyPoll() async throws {
        let device = makeDevice(id: "local", active: true)
        let track = makeTrack(id: "held", name: "Held")
        let state = PlaybackState(item: track, progressMS: 20_000, isPlaying: true,
                                  device: device, shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [state, nil, nil])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(), receiverName: device.name)
        _ = try await coordinator.refresh()
        await coordinator.receiverWillRestart()
        _ = try await coordinator.refresh()
        let waiting = await coordinator.currentPlayback()
        let beforeReady = await api.calls
        XCTAssertTrue(waiting?.isPlaying == true)
        XCTAssertEqual(waiting?.item, track)
        XCTAssertFalse(beforeReady.contains { $0.hasPrefix("play:") })
        await coordinator.receiverConnectionInterrupted()
        try await waitForAPICall(api, prefix: "play:")
    }

    func testRestartRecoveryRestoresDespiteStaleActiveReceiverResponse() async throws {
        for restartDirectly in [false, true] {
            let device = makeDevice(id: "local", active: true)
            let state = PlaybackState(item: makeTrack(id: "saved", name: "Saved"),
                progressMS: 27_000, isPlaying: true, device: device,
                shuffle: false, repeatMode: .off)
            let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [state, state])
            let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(),
                receiverName: device.name, configuration: .init(refreshAfterCommands: false))
            _ = try await coordinator.refresh()
            if !restartDirectly { await coordinator.receiverWillRestart() }
            await coordinator.receiverConnectionInterrupted(restartReceiver: restartDirectly)
            try await waitForAPICall(api, prefix: "play:")
            let calls = await api.calls
            XCTAssertEqual(calls.filter { $0.hasPrefix("play:") }.count, 1)
        }
    }

    func testRestartRecoveryRespectsPlaybackOnAnotherDevice() async throws {
        let device = makeDevice(id: "local", active: true)
        let other = SpotifyDevice(id: "remote", isActive: true, isPrivateSession: false,
                                  isRestricted: false, name: "Other speaker", type: "Speaker",
                                  volumePercent: 50, supportsVolume: true)
        let state = PlaybackState(item: makeTrack(id: "saved", name: "Saved"),
            progressMS: 27_000, isPlaying: true, device: device,
            shuffle: false, repeatMode: .off)
        var remote = state
        remote.device = other
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [state, remote])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(), receiverName: device.name)
        _ = try await coordinator.refresh()
        await coordinator.receiverWillRestart()
        await coordinator.receiverConnectionInterrupted()
        try await waitForPlaybackCalls(api, count: 2)
        try await Task.sleep(for: .milliseconds(20))
        let calls = await api.calls
        let result = await coordinator.currentPlayback()
        XCTAssertFalse(calls.contains { $0.hasPrefix("play:") })
        XCTAssertEqual(result?.device?.id, other.id)
    }

    func testRecoveryDoesNotRewindReceiverThatIsAlreadyPlaying() async throws {
        let device = makeDevice(id: "local", active: true)
        let old = PlaybackState(item: makeTrack(id: "old", name: "Old"), progressMS: 20_000,
                                isPlaying: true, device: device, shuffle: false, repeatMode: .off)
        let live = PlaybackState(item: makeTrack(id: "live", name: "Live"), progressMS: 8_000,
                                 isPlaying: true, device: device, shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [[device]], playbackResponses: [old, live])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(), receiverName: device.name)
        _ = try await coordinator.refresh()
        await coordinator.receiverConnectionInterrupted()
        try await waitForPlaybackCalls(api, count: 2)
        try await Task.sleep(for: .milliseconds(20))
        let calls = await api.calls
        let result = await coordinator.currentPlayback()
        XCTAssertFalse(calls.contains { $0.hasPrefix("play:") })
        XCTAssertEqual(result?.item, live.item)
    }

    func testPlayStartsRememberedHistoryTrackOnLocalReceiver() async throws {
        let recent = makeTrack(
            id: "recent",
            name: "Last played",
            albumURI: "spotify:album:recent-album"
        )
        let receiver = makeDevice(id: "local-v1", active: false)
        let api = PlaybackAPISpy(
            deviceResponses: [[receiver]],
            playbackResponses: [nil],
            recentlyPlayedTracks: [recent]
        )
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: receiver.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.hydrateFromAccountHistory()
        try await coordinator.play()

        let daemonCalls = await daemon.calls
        let apiCalls = await api.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(daemonCalls, ["start"])
        XCTAssertEqual(apiCalls, [
            "playback",
            "recently-played",
            "playback",
            "devices",
            "play:local-v1:context(spotify:album:recent-album)@0"
        ])
        XCTAssertEqual(playback?.item, recent)
        XCTAssertEqual(playback?.device?.id, receiver.id)
        XCTAssertEqual(playback?.device?.isActive, true)
        XCTAssertEqual(playback?.isPlaying, true)
    }

    func testPlayResumesExistingStartupSessionOnItsDevice() async throws {
        let current = makeTrack(id: "current", name: "Current song")
        let device = SpotifyDevice(
            id: "remote-v1",
            isActive: true,
            isPrivateSession: false,
            isRestricted: false,
            name: "Phone",
            type: "smartphone",
            volumePercent: 50,
            supportsVolume: true
        )
        let state = PlaybackState(
            item: current,
            progressMS: 12_000,
            isPlaying: false,
            device: device,
            shuffle: false,
            repeatMode: .off
        )
        let api = PlaybackAPISpy(
            deviceResponses: [[device]],
            playbackResponses: [state]
        )
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(refreshAfterCommands: false)
        )

        _ = try await coordinator.hydrateFromAccountHistory()
        try await coordinator.play()

        let daemonCalls = await daemon.calls
        let apiCalls = await api.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(daemonCalls, [])
        XCTAssertEqual(apiCalls, [
            "playback",
            "devices",
            "play:remote-v1:resume"
        ])
        XCTAssertEqual(playback?.item, current)
        XCTAssertEqual(playback?.device, device)
        XCTAssertEqual(playback?.isPlaying, true)
    }

    func testRestoreReplaysFromAlbumWhenTheContextDoesNotStartTheTrack() async throws {
        let track = makeTrack(id: "stray", name: "Stray", albumURI: "spotify:album:home")
        let receiver = makeDevice(id: "local", active: false)
        // Spotify accepts the playlist request but never reports the track playing.
        let api = PlaybackAPISpy(
            deviceResponses: [[receiver]],
            playbackResponses: [PlaybackState(
                item: track,
                progressMS: 61_000,
                isPlaying: false,
                device: nil,
                shuffle: false,
                repeatMode: .off,
                contextURI: "spotify:playlist:elsewhere"
            )]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: receiver.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false,
                restoreVerificationDelay: .milliseconds(1)
            )
        )

        _ = try await coordinator.refresh()
        try await coordinator.play()

        let plays = await api.calls.filter { $0.hasPrefix("play:") }
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(plays, [
            "play:local:context(spotify:playlist:elsewhere)@61000",
            "play:local:context(spotify:album:home)@61000"
        ])
        XCTAssertEqual(playback?.contextURI, "spotify:album:home")
    }

    func testPlayFallsBackToLocalReceiverWhenRememberedRemoteDeviceIsGone() async throws {
        let track = makeTrack(
            id: "idle",
            name: "Idle song",
            albumURI: "spotify:album:idle-album"
        )
        let stalePhone = SpotifyDevice(
            id: "phone-old",
            isActive: true,
            isPrivateSession: false,
            isRestricted: false,
            name: "iPhone",
            type: "smartphone",
            volumePercent: 50,
            supportsVolume: true
        )
        let receiver = makeDevice(id: "local-new", active: false)
        let api = PlaybackAPISpy(
            deviceResponses: [[], [receiver]],
            playbackResponses: [PlaybackState(
                item: track,
                progressMS: 61_000,
                isPlaying: false,
                device: stalePhone,
                shuffle: false,
                repeatMode: .off
            )]
        )
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: receiver.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.refresh()
        try await coordinator.play()

        let calls = await api.calls
        let daemonCalls = await daemon.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(calls, [
            "playback",
            "devices",
            "devices",
            "play:local-new:context(spotify:album:idle-album)@61000"
        ])
        XCTAssertEqual(daemonCalls, ["start"])
        XCTAssertEqual(playback?.device?.id, "local-new")
        XCTAssertTrue(playback?.isPlaying == true)
    }

    func testLocalPlayUsesExplicitDeviceWithoutTransfer() async throws {
        let inactive = makeDevice(id: "local-v1", active: false)
        let api = PlaybackAPISpy(deviceResponses: [[inactive], [inactive]])
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: inactive.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                receiverActivationTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        try await coordinator.playLocally(.context(uri: "spotify:album:1"))

        let daemonCalls = await daemon.calls
        let apiCalls = await api.calls
        XCTAssertEqual(daemonCalls, ["start"])
        XCTAssertEqual(apiCalls, [
            "devices",
            "play:local-v1:context(spotify:album:1)"
        ])
        let selected = makeTrack(id: "selected", name: "Selected")
        try await coordinator.playLocally(.context(uri: "spotify:playlist:test", offsetURI: selected.uri), preview: selected)
        let preview = await coordinator.currentPlayback()
        XCTAssertEqual(preview?.contextURI, "spotify:playlist:test")
    }

    func testKnownTrackUpdatesPlaybackImmediatelyWithoutReadingStaleServerState() async throws {
        let device = makeDevice(id: "local-v1", active: true)
        let oldTrack = makeTrack(id: "old", name: "Old song")
        let selectedTrack = makeTrack(id: "selected", name: "Selected song")
        let api = PlaybackAPISpy(
            deviceResponses: [[device]],
            playbackResponses: [
                PlaybackState(
                    item: oldTrack,
                    progressMS: 30_000,
                    isPlaying: true,
                    device: device,
                    shuffle: true,
                    repeatMode: .context
                ),
                PlaybackState(
                    item: oldTrack,
                    progressMS: 31_000,
                    isPlaying: true,
                    device: device,
                    shuffle: true,
                    repeatMode: .context
                ),
                PlaybackState(
                    item: selectedTrack,
                    progressMS: 500,
                    isPlaying: true,
                    device: device,
                    shuffle: true,
                    repeatMode: .context
                )
            ],
            operationDelay: .milliseconds(80)
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: device.name
        )

        _ = try await coordinator.refresh()
        async let command: Void = coordinator.playLocally(
            .uris([selectedTrack.uri]),
            preview: selectedTrack
        )
        try await waitForAPICall(api, prefix: "play:")

        let playbackWhileCommandIsPending = await coordinator.currentPlayback()
        XCTAssertEqual(playbackWhileCommandIsPending?.item, selectedTrack)
        XCTAssertLessThan(playbackWhileCommandIsPending?.progressMS ?? .max, 1_000)
        XCTAssertEqual(playbackWhileCommandIsPending?.isPlaying, true)
        XCTAssertEqual(playbackWhileCommandIsPending?.shuffle, true)
        XCTAssertEqual(playbackWhileCommandIsPending?.repeatMode, .context)

        try await command
        _ = try await coordinator.refresh()
        let playbackAfterStaleRefresh = await coordinator.currentPlayback()
        XCTAssertEqual(playbackAfterStaleRefresh?.item, selectedTrack)

        _ = try await coordinator.refresh()
        let confirmedPlayback = await coordinator.currentPlayback()
        XCTAssertEqual(confirmedPlayback?.item, selectedTrack)
        XCTAssertGreaterThanOrEqual(confirmedPlayback?.progressMS ?? 0, 500)

        let calls = await api.calls
        XCTAssertEqual(calls, [
            "playback",
            "devices",
            "play:local-v1:uris(spotify:track:selected)",
            "playback",
            "playback"
        ])
    }

    func testResumeTransfersWaitsForActiveThenResumesInOrder() async throws {
        let inactive = makeDevice(id: "local-v1", active: false)
        let active = makeDevice(id: "local-v1", active: true)
        let api = PlaybackAPISpy(deviceResponses: [[inactive], [active]])
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: inactive.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                receiverActivationTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        try await coordinator.resume()

        let daemonCalls = await daemon.calls
        let apiCalls = await api.calls
        XCTAssertEqual(daemonCalls, ["start"])
        XCTAssertEqual(apiCalls, [
            "devices",
            "transfer:local-v1:false",
            "devices",
            "play:local-v1:resume"
        ])
    }

    func testReceiverResolutionReplacesStaleDeviceID() async throws {
        let api = PlaybackAPISpy(deviceResponses: [[makeDevice(id: "fresh", active: true)]])
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(refreshAfterCommands: false)
        )

        try await coordinator.pause()

        let calls = await api.calls
        XCTAssertEqual(calls, ["devices", "pause:fresh"])
    }

    func testPauseDoesNotOverwriteOptimisticStateWithAnEventuallyConsistentRefresh() async throws {
        let api = PlaybackAPISpy(deviceResponses: [[makeDevice(id: "fresh", active: true)]])
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )

        try await coordinator.pause()

        let calls = await api.calls
        XCTAssertEqual(calls, ["devices", "pause:fresh"])
    }

    func testSystemPlayResumesTheCurrentlyActiveDevice() async throws {
        let api = PlaybackAPISpy(deviceResponses: [[makeDevice(id: "active", active: true)]])
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(refreshAfterCommands: false)
        )

        try await coordinator.play()

        let calls = await api.calls
        XCTAssertEqual(calls, ["devices", "play:active:resume"])
    }

    func testPlayRestoresExpiredPausedSessionWithContextAndPosition() async throws {
        let track = makeTrack(id: "paused", name: "Paused song")
        let stale = makeDevice(id: "local-old", active: true)
        let fresh = makeDevice(id: "local-new", active: false)
        let paused = PlaybackState(
            item: track,
            progressMS: 72_000,
            isPlaying: false,
            device: stale,
            shuffle: true,
            repeatMode: .context,
            contextURI: "spotify:playlist:long-session"
        )
        let confirmed = PlaybackState(
            item: track,
            progressMS: 72_500,
            isPlaying: true,
            device: Self.copyDevice(fresh, active: true),
            shuffle: true,
            repeatMode: .context,
            contextURI: "spotify:playlist:long-session"
        )
        let api = PlaybackAPISpy(
            deviceResponses: [[fresh]],
            playbackResponses: [paused, nil, nil, paused, confirmed]
        )
        let daemon = ReceiverManagerSpy()
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: daemon,
            receiverName: stale.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.refresh()
        _ = try await coordinator.refresh()
        let expired = await coordinator.currentPlayback()
        try await coordinator.play()
        _ = try await coordinator.refresh()
        let heldAcrossStaleSameTrackResponse = await coordinator.currentPlayback()
        _ = try await coordinator.refresh()

        let calls = await api.calls
        let daemonCalls = await daemon.calls
        let restored = await coordinator.currentPlayback()
        XCTAssertEqual(expired?.item, track)
        XCTAssertEqual(expired?.progressMS, 72_000)
        XCTAssertEqual(expired?.device?.id, "local-old")
        XCTAssertEqual(expired?.device?.isActive, false)
        XCTAssertEqual(calls, [
            "playback",
            "playback",
            "playback",
            "devices",
            "play:local-new:context(spotify:playlist:long-session)@72000",
            "playback",
            "playback"
        ])
        XCTAssertEqual(daemonCalls, ["start"])
        XCTAssertEqual(restored?.item, track)
        XCTAssertEqual(restored?.device?.id, "local-new")
        XCTAssertTrue(restored?.isPlaying == true)
        XCTAssertGreaterThanOrEqual(restored?.progressMS ?? 0, 72_000)
        XCTAssertEqual(restored?.contextURI, "spotify:playlist:long-session")
        XCTAssertEqual(heldAcrossStaleSameTrackResponse?.device?.id, "local-new")
        XCTAssertTrue(heldAcrossStaleSameTrackResponse?.isPlaying == true)
    }

    func testConcurrentCommandsAreSerialized() async throws {
        let api = PlaybackAPISpy(
            deviceResponses: [
                [makeDevice(id: "local", active: true)],
                [makeDevice(id: "local", active: true)]
            ],
            operationDelay: .milliseconds(40)
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(refreshAfterCommands: false)
        )

        async let first: Void = coordinator.next()
        try await Task.sleep(for: .milliseconds(5))
        async let second: Void = coordinator.previous()
        _ = try await (first, second)

        let calls = await api.calls
        let maximumConcurrentOperations = await api.maximumConcurrentOperations
        XCTAssertEqual(calls, ["devices", "next:local", "devices", "previous:local"])
        XCTAssertEqual(maximumConcurrentOperations, 1)
    }

    func testSeekUsesLatestReceiverDeviceID() async throws {
        let api = PlaybackAPISpy(deviceResponses: [[makeDevice(id: "fresh", active: true)]])
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(refreshAfterCommands: false)
        )

        try await coordinator.seek(to: 42_000)

        let calls = await api.calls
        XCTAssertEqual(calls, ["devices", "seek:42000:fresh"])
    }

    func testBackgroundLocalPlaybackKeepsRecoverySnapshotCurrent() async throws {
        let device = makeDevice(id: "local", active: true)
        let first = PlaybackState(item: makeTrack(id: "first", name: "First"), progressMS: 20_000,
                                  isPlaying: true, device: device, shuffle: false, repeatMode: .off)
        let second = PlaybackState(item: makeTrack(id: "second", name: "Second"), progressMS: 1_000,
                                   isPlaying: true, device: device, shuffle: false, repeatMode: .off)
        let api = PlaybackAPISpy(deviceResponses: [], playbackResponses: [first, second])
        let coordinator = PlaybackCoordinator(api: api, receiverManager: ReceiverManagerSpy(), receiverName: device.name,
            configuration: .init(backgroundRefreshInterval: .milliseconds(25)))
        _ = try await coordinator.refresh()
        await coordinator.setObservationActivity(.hidden)
        try await waitForPlaybackCalls(api, count: 2)
        try await Task.sleep(for: .milliseconds(5))
        let current = await coordinator.currentPlayback()
        XCTAssertEqual(current?.item, second.item)
    }

    func testBackgroundStopsPollingAndRefocusRefreshesImmediately() async throws {
        let api = PlaybackAPISpy(deviceResponses: [])
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac",
            configuration: .init(
                activeRefreshInterval: .milliseconds(25),
                refreshAfterCommands: false
            )
        )

        await coordinator.setObservationActivity(.active)
        try await waitForPlaybackCalls(api, count: 1)
        await coordinator.setObservationActivity(.hidden)
        let backgroundCount = await api.playbackCallCount()
        try await Task.sleep(for: .milliseconds(60))
        let countWhileBackgrounded = await api.playbackCallCount()
        XCTAssertEqual(countWhileBackgrounded, backgroundCount)

        await coordinator.setObservationActivity(.active)
        try await waitForPlaybackCalls(api, count: backgroundCount + 1)
        await coordinator.setObservationActivity(.hidden)

        let countAfterRefocus = await api.playbackCallCount()
        XCTAssertEqual(countAfterRefocus, backgroundCount + 1)
    }

    func testTransferPlaybackPreservesPlayingStateAndUpdatesActiveDeviceOptimistically() async throws {
        let current = makeDevice(id: "local", active: true)
        let target = SpotifyDevice(
            id: "speaker",
            isActive: false,
            isPrivateSession: false,
            isRestricted: false,
            name: "Kitchen",
            type: "speaker",
            volumePercent: 35,
            supportsVolume: true
        )
        let activatedTarget = SpotifyDevice(
            id: target.id,
            isActive: true,
            isPrivateSession: target.isPrivateSession,
            isRestricted: target.isRestricted,
            name: target.name,
            type: target.type,
            volumePercent: target.volumePercent,
            supportsVolume: target.supportsVolume
        )
        let api = PlaybackAPISpy(
            deviceResponses: [[activatedTarget], [activatedTarget]],
            playbackResponses: [PlaybackState(
                item: nil,
                progressMS: 12_000,
                isPlaying: true,
                device: current,
                shuffle: false,
                repeatMode: .off
            )]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: current.name,
            configuration: .init(refreshAfterCommands: false)
        )

        _ = try await coordinator.refresh()
        try await coordinator.transferPlayback(to: target)
        try await coordinator.next()

        let calls = await api.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(calls, [
            "playback",
            "transfer:speaker:true",
            "devices",
            "next:speaker"
        ])
        XCTAssertEqual(playback?.device?.id, "speaker")
        XCTAssertEqual(playback?.device?.isActive, true)
        XCTAssertEqual(playback?.isPlaying, true)
    }

    func testTransferToLocalReceiverResumesAtTheSourceDevicePosition() async throws {
        let phone = SpotifyDevice(
            id: "phone",
            isActive: true,
            isPrivateSession: false,
            isRestricted: false,
            name: "iPhone",
            type: "smartphone",
            volumePercent: 60,
            supportsVolume: true
        )
        let localInactive = makeDevice(id: "local", active: false)
        let localActive = makeDevice(id: "local", active: true)
        let track = makeTrack(id: "song", name: "Song")
        let playingOnPhone = PlaybackState(
            item: track,
            progressMS: 91_000,
            isPlaying: true,
            device: phone,
            shuffle: false,
            repeatMode: .off
        )
        let api = PlaybackAPISpy(
            deviceResponses: [[phone, localActive]],
            playbackResponses: [playingOnPhone, playingOnPhone]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: localInactive.name,
            configuration: .init(refreshAfterCommands: false)
        )

        _ = try await coordinator.refresh()
        try await coordinator.transferPlayback(to: localInactive)

        let calls = await api.calls
        XCTAssertEqual(calls.count, 6)
        XCTAssertEqual(Array(calls.prefix(4)), ["playback", "playback", "transfer:local:false", "devices"])
        let seek = try XCTUnwrap(calls[4].split(separator: ":").dropFirst().first.flatMap { Int($0) })
        XCTAssertTrue(calls[4].hasPrefix("seek:") && calls[4].hasSuffix(":local"))
        XCTAssertGreaterThanOrEqual(seek, 91_000)
        XCTAssertLessThan(seek, 92_000)
        XCTAssertEqual(calls[5], "play:local:resume")
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(playback?.device?.id, "local")
        XCTAssertEqual(playback?.isPlaying, true)
        XCTAssertGreaterThanOrEqual(playback?.progressMS ?? 0, 91_000)
    }

    func testHandOffPositionSkipsUnknownAndEndingTracks() {
        let track = makeTrack(id: "song", name: "Song") // 180 s
        func state(_ progress: Int, playing: Bool = true) -> PlaybackState {
            PlaybackState(item: track, progressMS: progress, isPlaying: playing, device: nil, shuffle: false, repeatMode: .off)
        }
        XCTAssertEqual(PlaybackCoordinator.handOffPosition(of: state(10_000), elapsed: .milliseconds(250)), 10_250)
        XCTAssertEqual(PlaybackCoordinator.handOffPosition(of: state(10_000, playing: false), elapsed: .seconds(1)), 10_000)
        XCTAssertNil(PlaybackCoordinator.handOffPosition(of: state(0, playing: false), elapsed: .zero))
        XCTAssertNil(PlaybackCoordinator.handOffPosition(of: state(179_000), elapsed: .zero))
        XCTAssertNil(PlaybackCoordinator.handOffPosition(of: nil, elapsed: .zero))
    }

    func testRestoreSkipsAnAlbumContextThatIsNotTheTracksAlbum() async throws {
        let track = makeTrack(id: "relinked", name: "Relinked", albumURI: "spotify:album:own")
        let receiver = makeDevice(id: "local", active: false)
        let api = PlaybackAPISpy(
            deviceResponses: [[receiver]],
            playbackResponses: [PlaybackState(
                item: track,
                progressMS: 42_000,
                isPlaying: false,
                device: nil,
                shuffle: false,
                repeatMode: .off,
                contextURI: "spotify:album:other-release"
            )]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: receiver.name,
            configuration: .init(
                receiverDiscoveryTimeout: .seconds(1),
                initialDiscoveryDelay: .milliseconds(1),
                maximumDiscoveryDelay: .milliseconds(5),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.refresh()
        try await coordinator.play()

        let plays = await api.calls.filter { $0.hasPrefix("play:") }
        XCTAssertEqual(plays, ["play:local:context(spotify:album:own)@42000"])
    }

    func testPollInFlightDuringPauseDoesNotResurrectPlaying() async throws {
        let receiver = makeDevice(id: "local", active: true)
        let track = makeTrack(id: "song", name: "Song")
        let playing = PlaybackState(
            item: track, progressMS: 10_000, isPlaying: true, device: receiver, shuffle: false, repeatMode: .off
        )
        let api = PlaybackAPISpy(
            deviceResponses: [],
            playbackResponses: [playing, playing],
            playbackDelay: .milliseconds(100)
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: receiver.name,
            configuration: .init(refreshAfterCommands: false)
        )
        _ = try await coordinator.refresh()

        let staleRefresh = Task { try await coordinator.refresh() }
        try await waitForPlaybackCalls(api, count: 2)
        try await coordinator.pause()
        _ = try await staleRefresh.value

        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(playback?.isPlaying, false)
    }

    func testReceiverReportingPlaybackTheAppMissedTriggersRefresh() async throws {
        let receiver = makeDevice(id: "local", active: true)
        let track = makeTrack(id: "song", name: "Song")
        let paused = PlaybackState(
            item: track, progressMS: 10_000, isPlaying: false, device: receiver, shuffle: false, repeatMode: .off
        )
        var playing = paused
        playing.isPlaying = true
        playing.progressMS = 60_000
        let api = PlaybackAPISpy(deviceResponses: [], playbackResponses: [paused, playing])
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: receiver.name,
            configuration: .init(refreshAfterCommands: false)
        )
        _ = try await coordinator.refresh()

        // Agrees with the held state: no extra request.
        await coordinator.handleReceiverEvent(.log("[stdout] 2026-12-01 10:00:00.000: paused spotify:track:song \"Song\" by \"Artist\" [0:10 / 3:00]"))
        var playbackCalls = await api.playbackCallCount()
        XCTAssertEqual(playbackCalls, 1)

        await coordinator.handleReceiverEvent(.log("[stdout] 2026-12-01 10:00:50.000: playing spotify:track:song \"Song\" by \"Artist\" [1:00 / 3:00]"))
        playbackCalls = await api.playbackCallCount()
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(playbackCalls, 2)
        XCTAssertEqual(playback?.isPlaying, true)
    }

    func testReceiverPlayStateParsesSoloistStatusLines() {
        let playing = PlaybackCoordinator.receiverPlayState(
            in: "[stdout] 2026-12-04 10:12:41.643: playing spotify:track:6Ty8 \"Heaven Sent\" by \"St. Lundi\" [0:00 / 3:36]"
        )
        XCTAssertEqual(playing?.isPlaying, true)
        XCTAssertEqual(playing?.trackURI, "spotify:track:6Ty8")
        let paused = PlaybackCoordinator.receiverPlayState(in: "[stdout] 2026-12-04 10:12:41.643: paused spotify:track:abc \"X\" [1:00 / 2:00]")
        XCTAssertEqual(paused?.isPlaying, false)
        XCTAssertNil(PlaybackCoordinator.receiverPlayState(in: "[stdout] 2026-12-04 10:12:41.643: became active device"))
    }

    func testTransferPlaybackRejectsRestrictedDevice() async {
        let restricted = SpotifyDevice(
            id: "restricted",
            isActive: false,
            isPrivateSession: false,
            isRestricted: true,
            name: "Unavailable speaker",
            type: "speaker",
            volumePercent: nil,
            supportsVolume: false
        )
        let coordinator = PlaybackCoordinator(
            api: PlaybackAPISpy(deviceResponses: []),
            receiverManager: ReceiverManagerSpy(),
            receiverName: "Spotify Lite — Test Mac"
        )

        do {
            try await coordinator.transferPlayback(to: restricted)
            XCTFail("Expected a restricted-device error")
        } catch {
            XCTAssertEqual(
                error as? PlaybackCoordinatorError,
                .deviceRestricted(name: restricted.name)
            )
        }
    }

    func testTransferPlaybackFallsBackToTargetedResumeWhenSpotifyDoesNotActivateDevice() async throws {
        let current = makeDevice(id: "local", active: true)
        let inactiveTarget = SpotifyDevice(
            id: "desktop",
            isActive: false,
            isPrivateSession: false,
            isRestricted: false,
            name: "Desktop Spotify",
            type: "computer",
            volumePercent: 40,
            supportsVolume: true
        )
        let activeTarget = SpotifyDevice(
            id: inactiveTarget.id,
            isActive: true,
            isPrivateSession: false,
            isRestricted: false,
            name: inactiveTarget.name,
            type: inactiveTarget.type,
            volumePercent: inactiveTarget.volumePercent,
            supportsVolume: true
        )
        let api = PlaybackAPISpy(
            deviceResponses: [[inactiveTarget], [activeTarget]],
            playbackResponses: [PlaybackState(
                item: nil,
                progressMS: 20_000,
                isPlaying: true,
                device: current,
                shuffle: false,
                repeatMode: .off
            )]
        )
        let coordinator = PlaybackCoordinator(
            api: api,
            receiverManager: ReceiverManagerSpy(),
            receiverName: current.name,
            configuration: .init(
                receiverActivationTimeout: .milliseconds(10),
                refreshAfterCommands: false
            )
        )

        _ = try await coordinator.refresh()
        try await coordinator.transferPlayback(to: inactiveTarget)

        let calls = await api.calls
        let playback = await coordinator.currentPlayback()
        XCTAssertEqual(calls, [
            "playback",
            "transfer:desktop:true",
            "devices",
            "play:desktop:resume",
            "devices"
        ])
        XCTAssertEqual(playback?.device?.id, "desktop")
        XCTAssertEqual(playback?.device?.isActive, true)
    }

    private func makeDevice(id: String, active: Bool) -> SpotifyDevice {
        SpotifyDevice(
            id: id,
            isActive: active,
            isPrivateSession: false,
            isRestricted: false,
            name: "Spotify Lite — Test Mac",
            type: "computer",
            volumePercent: 50,
            supportsVolume: true
        )
    }

    private func makeTrack(id: String, name: String, albumURI: String? = nil) -> SpotifyTrack {
        SpotifyTrack(
            id: id,
            name: name,
            uri: "spotify:track:\(id)",
            durationMS: 180_000,
            explicit: false,
            artists: [SpotifyArtist(id: "artist", name: "Artist", uri: nil, images: nil)],
            album: albumURI.map { uri in
                SpotifyAlbumSummary(
                    id: "album",
                    name: "Album",
                    uri: uri,
                    artists: [],
                    images: [],
                    releaseDate: nil
                )
            }
        )
    }

    private static func copyDevice(_ device: SpotifyDevice, active: Bool) -> SpotifyDevice {
        SpotifyDevice(
            id: device.id,
            isActive: active,
            isPrivateSession: device.isPrivateSession,
            isRestricted: device.isRestricted,
            name: device.name,
            type: device.type,
            volumePercent: device.volumePercent,
            supportsVolume: device.supportsVolume
        )
    }

    private func waitForPlaybackCalls(_ api: PlaybackAPISpy, count: Int) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while await api.playbackCallCount() < count {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for playback refresh")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func waitForAPICall(_ api: PlaybackAPISpy, prefix: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(1))
        while !(await api.calls).contains(where: { $0.hasPrefix(prefix) }) {
            guard clock.now < deadline else {
                XCTFail("Timed out waiting for API call beginning with \(prefix)")
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

private actor ReceiverManagerSpy: ReceiverManaging {
    nonisolated let events = AsyncStream<ReceiverEvent> { _ in }
    private(set) var calls: [String] = []

    func inspectInstallation() async -> ReceiverInstallation {
        .init(executableURL: URL(fileURLWithPath: "/fixture/spotifyd"), version: "fixture")
    }

    func authenticate() async throws { calls.append("authenticate") }
    func start() async throws { calls.append("start") }
    func stop() async { calls.append("stop") }
}

private actor PlaybackAPISpy: SpotifyAPIProviding {
    private var deviceResponses: [[SpotifyDevice]]
    private var playbackResponses: [PlaybackState?]
    private let operationDelay: Duration
    private let playbackDelay: Duration
    private let pauseError: SpotifyAPIError?
    private let recentlyPlayedTracks: [SpotifyTrack]
    private let mostRecentPlayedAt: Date
    private let historyError: SpotifyAPIError?
    private(set) var calls: [String] = []
    private(set) var activeOperations = 0
    private(set) var maximumConcurrentOperations = 0

    init(
        deviceResponses: [[SpotifyDevice]],
        playbackResponses: [PlaybackState?] = [],
        recentlyPlayedTracks: [SpotifyTrack] = [],
        mostRecentPlayedAt: Date = Date(),
        historyError: SpotifyAPIError? = nil,
        operationDelay: Duration = .zero,
        playbackDelay: Duration = .zero,
        pauseError: SpotifyAPIError? = nil
    ) {
        self.playbackDelay = playbackDelay
        self.mostRecentPlayedAt = mostRecentPlayedAt
        self.historyError = historyError
        self.deviceResponses = deviceResponses
        self.playbackResponses = playbackResponses
        self.recentlyPlayedTracks = recentlyPlayedTracks
        self.operationDelay = operationDelay
        self.pauseError = pauseError
    }

    func currentUser() async throws -> SpotifyUser { throw SpotifyAPIError.invalidResponse }
    func recentlyPlayed() async throws -> [SpotifyTrack] {
        calls.append("recently-played")
        return recentlyPlayedTracks
    }
    func mostRecentlyPlayed() async throws -> RecentlyPlayedTrack? {
        calls.append("recently-played")
        if let historyError { throw historyError }
        return recentlyPlayedTracks.first.map {
            RecentlyPlayedTrack(track: $0, playedAt: mostRecentPlayedAt)
        }
    }
    func currentUserPlaylists() async throws -> [SpotifyPlaylistSummary] { [] }
    func savedTracksPage(after next: URL?) async throws -> Page<SpotifyTrack> { Page(items: [], next: nil) }
    func savedAlbumsPage(after next: URL?) async throws -> Page<SpotifyAlbumSummary> { Page(items: [], next: nil) }
    func currentUserPlaylistsPage(after next: URL?) async throws -> Page<SpotifyPlaylistSummary> { Page(items: [], next: nil) }
    func playlistDetail(for playlist: SpotifyPlaylistSummary) async throws -> SpotifyPlaylistDetail {
        SpotifyPlaylistDetail(summary: playlist, tracks: [], itemAccess: .restricted)
    }
    func playbackState() async throws -> PlaybackState? {
        calls.append("playback")
        guard !playbackResponses.isEmpty else { return nil }
        let response = playbackResponses.removeFirst()
        if playbackDelay != .zero { try await Task.sleep(for: playbackDelay) }
        return response
    }
    func playbackQueue() async throws -> PlaybackQueue { .init(currentlyPlaying: nil, upcoming: []) }

    func playbackCallCount() -> Int {
        calls.count(where: { $0 == "playback" })
    }

    func devices() async throws -> [SpotifyDevice] {
        calls.append("devices")
        guard !deviceResponses.isEmpty else { return [] }
        return deviceResponses.removeFirst()
    }

    func transferPlayback(to deviceID: String, play: Bool) async throws {
        calls.append("transfer:\(deviceID):\(play)")
    }

    func play(_ request: PlayRequest, on deviceID: String?) async throws {
        await recordOperation("play:\(deviceID ?? "nil"):\(describe(request))")
    }

    func pause(on deviceID: String?) async throws {
        await recordOperation("pause:\(deviceID ?? "nil")")
        if let pauseError { throw pauseError }
    }
    func next(on deviceID: String?) async throws { await recordOperation("next:\(deviceID ?? "nil")") }
    func previous(on deviceID: String?) async throws { await recordOperation("previous:\(deviceID ?? "nil")") }
    func seek(to milliseconds: Int, on deviceID: String?) async throws { await recordOperation("seek:\(milliseconds):\(deviceID ?? "nil")") }
    func setVolume(_ percent: Int, on deviceID: String?) async throws { await recordOperation("volume:\(percent):\(deviceID ?? "nil")") }
    func setShuffle(_ enabled: Bool, on deviceID: String?) async throws { await recordOperation("shuffle:\(enabled):\(deviceID ?? "nil")") }
    func setRepeat(_ mode: RepeatMode, on deviceID: String?) async throws { await recordOperation("repeat:\(mode.rawValue):\(deviceID ?? "nil")") }
    func addToQueue(uri: String, on deviceID: String?) async throws { await recordOperation("queue:\(uri):\(deviceID ?? "nil")") }
    func search(_ query: String, types: Set<SearchType>) async throws -> SearchResults { .init() }
    func artistDiscography(artistID: String) async throws -> SpotifyArtistDiscography { .init() }
    func artist(id: String) async throws -> SpotifyArtist { throw CancellationError() }
    func albumDetail(id: String) async throws -> SpotifyAlbumDetail { throw CancellationError() }

    private func recordOperation(_ value: String) async {
        calls.append(value)
        activeOperations += 1
        maximumConcurrentOperations = max(maximumConcurrentOperations, activeOperations)
        if operationDelay != .zero { try? await Task.sleep(for: operationDelay) }
        activeOperations -= 1
    }

    private func describe(_ request: PlayRequest) -> String {
        switch request {
        case .resume: "resume"
        case .uris(let uris, _, let positionMS):
            "uris(\(uris.joined(separator: ",")))\(positionMS.map { "@\($0)" } ?? "")"
        case .context(let uri, _, let positionMS):
            "context(\(uri))\(positionMS.map { "@\($0)" } ?? "")"
        }
    }
}

private extension PlaybackCoordinatorConfiguration {
    init(
        receiverDiscoveryTimeout: Duration = .seconds(20),
        receiverActivationTimeout: Duration = .seconds(8),
        initialDiscoveryDelay: Duration = .milliseconds(250),
        maximumDiscoveryDelay: Duration = .seconds(2),
        activeRefreshInterval: Duration = .seconds(3),
        refreshAfterCommands: Bool = true,
        restoreVerificationDelay: Duration? = nil
    ) {
        self.init()
        self.restoreVerificationDelay = restoreVerificationDelay
        self.receiverDiscoveryTimeout = receiverDiscoveryTimeout
        self.receiverActivationTimeout = receiverActivationTimeout
        self.initialDiscoveryDelay = initialDiscoveryDelay
        self.maximumDiscoveryDelay = maximumDiscoveryDelay
        self.activeRefreshInterval = activeRefreshInterval
        self.refreshAfterCommands = refreshAfterCommands
    }
}
