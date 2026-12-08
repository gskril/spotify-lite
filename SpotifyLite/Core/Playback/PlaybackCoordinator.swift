import Foundation

enum PlaybackCoordinatorError: LocalizedError, Sendable, Equatable {
    case receiverNotFound(name: String)
    case receiverHasNoDeviceID(name: String)
    case receiverDidNotBecomeActive(name: String)
    case deviceRestricted(name: String)
    case activeDeviceNotFound
    case deviceDidNotBecomeActive(name: String)
    case deviceCommandRejected(name: String)

    var errorDescription: String? {
        switch self {
        case .receiverNotFound(let name):
            "Spotify Connect did not discover \(name). Check receiver pairing and network access."
        case .receiverHasNoDeviceID(let name):
            "Spotify reported \(name), but did not provide a controllable device ID."
        case .receiverDidNotBecomeActive(let name):
            "Spotify did not finish transferring playback to \(name)."
        case .deviceRestricted(let name):
            "Spotify does not allow remote control of \(name)."
        case .activeDeviceNotFound:
            "Spotify did not report an available playback device. Open Spotify on a device and try again."
        case .deviceDidNotBecomeActive(let name):
            "Spotify did not finish switching playback to \(name). Refresh the device list and try again."
        case .deviceCommandRejected(let name):
            "Spotify could not start playback on \(name). Open Spotify on that device, play something once, then refresh and try again."
        }
    }
}

enum PlaybackCoordinatorEvent: Sendable, Equatable {
    case stateChanged(PlaybackState?)
    case commandFailed(String)
    case receiverChanged(SpotifyDevice?)
}

struct PlaybackCoordinatorConfiguration: Sendable {
    var receiverDiscoveryTimeout: Duration = .seconds(20)
    var receiverActivationTimeout: Duration = .seconds(8)
    var initialDiscoveryDelay: Duration = .milliseconds(250)
    var maximumDiscoveryDelay: Duration = .seconds(2)
    var activeRefreshInterval: Duration = .seconds(5)
    var backgroundRefreshInterval: Duration = .seconds(15)
    var receiverRediscoveryTimeoutBeforeRestart: Duration = .seconds(3)
    /// How often recovery looks for a receiver that was just relaunched. The listener hears
    /// silence until it is found, so this stays short instead of backing off.
    var restartedReceiverPollInterval: Duration = .milliseconds(100)
    var pendingTrackConfirmationTimeout: Duration = .seconds(12)
    var refreshAfterCommands: Bool = true
    /// How long to wait before checking that a restored context actually started. `nil`
    /// skips the check.
    var restoreVerificationDelay: Duration? = .milliseconds(700)
    /// Polling pause after a 429 without a usable Retry-After, and after quota exhaustion.
    var rateLimitedRefreshDelay: Duration = .seconds(60)
    var quotaExceededRefreshDelay: Duration = .seconds(900)
}

private actor PlaybackCommandGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if !isHeld {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty {
            isHeld = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

actor PlaybackCoordinator {
    /// A track the user chose that Spotify's eventually consistent playback state has not
    /// confirmed yet. Until the deadline, polls that disagree with it are held back.
    struct PendingTrack: Sendable, Equatable {
        let uri: String
        let deadline: ContinuousClock.Instant
    }

    private let api: any SpotifyAPIProviding
    private let receiverManager: any ReceiverManaging
    private let receiverName: String
    private let configuration: PlaybackCoordinatorConfiguration
    private let eventBus = BroadcastStream<PlaybackCoordinatorEvent>(bufferSize: 128)
    private let commandGate = PlaybackCommandGate()
    private let clock = ContinuousClock()

    private var serverPlayback: PlaybackState?
    private var serverPlaybackTimestamp: ContinuousClock.Instant?
    private var receiver: SpotifyDevice?
    private var observationActivity: PlaybackObservationActivity = .hidden
    private var reconciliationTask: Task<Void, Never>?
    private var recovery: ReceiverRecovery = .idle
    private var isPlayRequestInFlight = false
    private var pendingSelectedTrack: PendingTrack?
    /// Bumped whenever a command changes the held state locally. A poll that was already in
    /// flight then describes the account from before the command and is discarded.
    private var localChangeGeneration = 0
    private var lastReceiverReportRefresh: ContinuousClock.Instant?

    nonisolated var events: AsyncStream<PlaybackCoordinatorEvent> { eventBus.stream() }

    init(
        api: any SpotifyAPIProviding,
        receiverManager: any ReceiverManaging,
        receiverName: String,
        configuration: PlaybackCoordinatorConfiguration = .init()
    ) {
        self.api = api
        self.receiverManager = receiverManager
        self.receiverName = receiverName
        self.configuration = configuration
    }

    deinit {
        reconciliationTask?.cancel()
        recovery.task?.cancel()
    }

    func currentPlayback() -> PlaybackState? {
        guard var playback = serverPlayback,
              playback.isPlaying,
              let timestamp = serverPlaybackTimestamp else {
            return serverPlayback
        }
        let elapsed = timestamp.duration(to: clock.now)
        let components = elapsed.components
        let milliseconds = components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000
        let upperBound = Int64(playback.item?.durationMS ?? Int.max)
        let interpolated = min(Int64(playback.progressMS) + milliseconds, upperBound)
        playback.progressMS = Int(max(0, min(interpolated, Int64(Int.max))))
        return playback
    }

    /// Hydrates the player when an authenticated session becomes ready. Spotify returns no
    /// playback object when every device is idle. Then the newer of the app's last known track
    /// and the account's listening history wins, so a track played in another Spotify app
    /// since Spotify Lite was last used is not hidden by an older local one.
    @discardableResult
    func hydrateFromAccountHistory(
        remembered: RememberedPlayback? = nil
    ) async throws -> PlaybackState? {
        if let state = try await api.playbackState() {
            setPlayback(state)
            if let device = state.device, device.name == receiverName {
                updateReceiver(device)
            }
            return state
        }

        if serverPlayback?.item != nil { return currentPlayback() }
        let usableRemembered = remembered?.playback.item == nil ? nil : remembered
        let history: RecentlyPlayedTrack?
        do {
            history = try await api.mostRecentlyPlayed()
        } catch {
            // History only refines a remembered track; without one it is the only source.
            guard usableRemembered != nil else { throw error }
            history = nil
        }
        guard let startup = Self.startupPlayback(remembered: usableRemembered, history: history) else {
            return nil
        }
        setPlayback(startup)
        return startup
    }

    /// Chooses the paused player shown at launch when no device is active. Pure, so the
    /// ordering rules can be tested without timing.
    nonisolated static func startupPlayback(
        remembered: RememberedPlayback?,
        history: RecentlyPlayedTrack?
    ) -> PlaybackState? {
        var local = remembered?.playback
        local?.isPlaying = false
        local?.device = nil
        if local?.item == nil { local = nil }

        guard let history else { return local }
        if let local {
            // The same track: keep the local copy, which knows the position and settings.
            if local.item?.uri == history.track.uri { return local }
            if let savedAt = remembered?.savedAt, savedAt >= history.playedAt { return local }
        }
        return PlaybackState(
            item: history.track,
            progressMS: 0,
            isPlaying: false,
            device: nil,
            shuffle: false,
            repeatMode: .off,
            contextURI: history.contextURI
        )
    }

    @discardableResult
    func refresh() async throws -> PlaybackState? {
        let generation = localChangeGeneration
        let state = try await api.playbackState()
        guard generation == localChangeGeneration else {
            DiagnosticLog.shared.record("playback.stale_poll_discarded", DiagnosticLog.playback(state))
            return currentPlayback()
        }
        let decision = Self.reconcile(
            observed: state,
            held: serverPlayback,
            restartDeadline: recovery.restartDeadline,
            pending: pendingSelectedTrack,
            recovering: recovery.isRecovering,
            now: clock.now
        )
        if decision.restartTimedOut {
            DiagnosticLog.shared.record("recovery.restart_timeout")
            recovery = .idle
        }
        if decision.clearsPendingTrack {
            pendingSelectedTrack = nil
        }
        // An applied observation is logged by setPlayback; record only the ones held back.
        if case .apply = decision.outcome {} else {
            DiagnosticLog.shared.record("playback.observed", DiagnosticLog.playback(state))
        }
        switch decision.outcome {
        case .hold:
            return currentPlayback()
        case .holdPlaying:
            let heldPlayback = currentPlayback()
            setPlayback(heldPlayback)
            return heldPlayback
        case .markPaused(let paused):
            setPlayback(paused)
            return paused
        case .apply(let observed):
            setPlayback(observed)
            if let device = observed?.device, device.name == receiverName {
                updateReceiver(device)
            }
            return observed
        }
    }

    /// Decides how an observed Spotify playback state is reconciled with the state the
    /// coordinator is holding. Pure, so every branch can be tested without timing.
    ///
    /// - Parameters:
    ///   - observed: the state Spotify just reported (`nil` for a 204 response).
    ///   - held: the coordinator's last applied state, without interpolation.
    ///   - restartDeadline: when the coordinator is waiting for a receiver restart, the
    ///     time until which the held state is kept regardless of what Spotify reports.
    ///   - pending: a selected track that Spotify has not yet confirmed as playing.
    ///   - recovering: whether receiver recovery is running.
    nonisolated static func reconcile(
        observed: PlaybackState?,
        held: PlaybackState?,
        restartDeadline: ContinuousClock.Instant?,
        pending: PendingTrack?,
        recovering: Bool,
        now: ContinuousClock.Instant
    ) -> ReconcileDecision {
        var decision = ReconcileDecision(outcome: .apply(observed))
        if let restartDeadline {
            if now < restartDeadline {
                decision.outcome = .hold
                return decision
            }
            decision.restartTimedOut = true
        }
        if let pending {
            let confirmed = observed?.item?.uri == pending.uri && observed?.isPlaying == true
            if !confirmed, now < pending.deadline {
                decision.outcome = .hold
                return decision
            }
            decision.clearsPendingTrack = true
        }
        guard observed == nil else { return decision }
        // spotifyd briefly disappears from Spotify Connect while its session reconnects. Keep
        // the last authoritative playing state during recovery instead of converting one 204
        // response into a paused, device-less player.
        if recovering, held?.isPlaying == true {
            decision.outcome = .holdPlaying
        } else if var remembered = held, remembered.item != nil {
            remembered.isPlaying = false
            remembered.device?.isActive = false
            decision.outcome = .markPaused(remembered)
        }
        return decision
    }

    /// Applies a receiver supervisor event to playback. See `ReceiverEvent` for the ordering
    /// the supervisor guarantees around restarts.
    func handleReceiverEvent(_ event: ReceiverEvent) async {
        switch event {
        case .connectionWillRestart:
            receiverWillRestart()
        case .connectionInterrupted(let restartReceiver):
            receiverConnectionInterrupted(restartReceiver: restartReceiver)
        case .log(let line):
            await receiverReported(line)
        case .stateChanged, .exited:
            break
        }
    }

    /// Soloist prints its own state ("playing spotify:track:… [1:02 / 3:30]", "paused …").
    /// When that contradicts the held state, for example because playback was resumed from
    /// another app while the window was hidden and not polling, re-read Spotify. Otherwise a
    /// play/pause media key acts on the stale state and Spotify rejects it.
    private func receiverReported(_ line: String) async {
        guard let reported = Self.receiverPlayState(in: line),
              serverPlayback?.isPlaying != reported.isPlaying || serverPlayback?.item?.uri != reported.trackURI,
              pendingSelectedTrack == nil,
              !recovery.isRecovering,
              recovery.restartDeadline == nil else {
            return
        }
        if let last = lastReceiverReportRefresh, last.duration(to: clock.now) < .seconds(3) { return }
        lastReceiverReportRefresh = clock.now
        DiagnosticLog.shared.record("playback.receiver_disagrees", ["playing": String(reported.isPlaying)])
        _ = try? await refresh()
    }

    nonisolated static func receiverPlayState(in line: String) -> (isPlaying: Bool, trackURI: String)? {
        for (marker, isPlaying) in [(": playing ", true), (": paused ", false)] {
            guard let range = line.range(of: marker) else { continue }
            let uri = line[range.upperBound...].prefix { !$0.isWhitespace }
            guard uri.hasPrefix("spotify:") else { return nil }
            return (isPlaying, String(uri))
        }
        return nil
    }

    /// spotifyd can keep running after its Spotify transport closes, or exit without preserving
    /// its playing context. Refresh the receiver session and retain the exact track and position
    /// that were authoritative immediately before the interruption.
    func receiverWillRestart() {
        if case .awaitingRestart = recovery { return }
        let snapshot = currentPlayback()
        recovery.task?.cancel()
        // Without a snapshot there is nothing to hold, so the restart wait is a no-op.
        if let snapshot {
            recovery = .awaitingRestart(
                snapshot: snapshot,
                deadline: clock.now.advanced(by: configuration.receiverDiscoveryTimeout)
            )
        } else {
            recovery = .idle
        }
        DiagnosticLog.shared.record("recovery.waiting_for_restart", DiagnosticLog.playback(snapshot))
    }

    func receiverConnectionInterrupted(restartReceiver: Bool = false) {
        var saved: PlaybackState?
        if case .awaitingRestart(let snapshot, _) = recovery {
            saved = snapshot
            recovery = .idle
        }
        DiagnosticLog.shared.record("recovery.interrupted", ["restart": String(restartReceiver)])
        guard !recovery.isRecovering,
              let snapshot = saved ?? currentPlayback(),
              snapshot.device?.name == receiverName,
              snapshot.item != nil else {
            return
        }

        let identifier = UUID()
        let task: Task<Void, Never> = Task { [weak self] in
            await self?.runReceiverRecovery(
                snapshot: snapshot,
                identifier: identifier,
                restartReceiver: restartReceiver,
                receiverWasRestarted: saved != nil || restartReceiver
            )
        }
        recovery = .recovering(id: identifier, task: task)
    }

    func setObservationActivity(_ activity: PlaybackObservationActivity) {
        guard observationActivity != activity || reconciliationTask == nil else { return }
        DiagnosticLog.shared.record("app.observation", ["activity": String(describing: activity)])
        observationActivity = activity
        reconciliationTask?.cancel()
        reconciliationTask = nil
        reconciliationTask = Task { [weak self] in
            await self?.runReconciliationLoop()
        }
    }

    func availableDevices() async throws -> [SpotifyDevice] {
        try await api.devices()
    }

    func transferPlayback(to device: SpotifyDevice) async throws {
        DiagnosticLog.shared.record("command.transferPlayback", ["target_device": device.id ?? "none"])
        cancelReceiverRecovery()
        guard !device.isRestricted else {
            throw PlaybackCoordinatorError.deviceRestricted(name: device.name)
        }
        let deviceID = try Self.controllableID(of: device, name: device.name)

        try await serialized {
            let shouldPlay = self.serverPlayback?.isPlaying == true
            var activeDevice = device
            activeDevice.isActive = true
            var confirmedDevice = activeDevice
            if shouldPlay, device.name == self.receiverName {
                try await self.handOffToLocalReceiver(activeDevice, deviceID: deviceID)
                return
            }
            try await self.optimistically(updating: { playback in
                playback?.device = activeDevice
            }) {
                try await self.api.transferPlayback(to: deviceID, play: shouldPlay)
                do {
                    confirmedDevice = try await self.waitUntilDeviceIsActive(
                        expectedID: deviceID,
                        name: device.name,
                        timeout: shouldPlay
                            ? min(self.configuration.receiverActivationTimeout, .seconds(2))
                            : self.configuration.receiverActivationTimeout
                    )
                } catch {
                    guard shouldPlay,
                          let coordinatorError = error as? PlaybackCoordinatorError,
                          case .deviceDidNotBecomeActive = coordinatorError else {
                        throw error
                    }

                    // Some Spotify clients acknowledge Transfer Playback without becoming active.
                    // A targeted resume is the documented single-device playback route and makes
                    // the selected Connect device authoritative without restarting the context.
                    do {
                        try await self.api.play(.resume, on: deviceID)
                    } catch SpotifyAPIError.forbidden {
                        throw PlaybackCoordinatorError.deviceCommandRejected(name: device.name)
                    }
                    confirmedDevice = try await self.waitUntilDeviceIsActive(
                        expectedID: deviceID,
                        name: device.name
                    )
                }
            }
            self.serverPlayback?.device = confirmedDevice
            self.eventBus.send(.stateChanged(self.serverPlayback))
            if device.name == self.receiverName {
                self.updateReceiver(confirmedDevice)
            }
        }
    }

    /// Moves playing audio from another device onto the local receiver without losing its place.
    /// Soloist starts a `play: true` transfer from 0:00, but keeps its position when it is
    /// activated paused. So arrive paused, seek to where the previous device stopped, and resume.
    private func handOffToLocalReceiver(_ device: SpotifyDevice, deviceID: String) async throws {
        // The last poll can be several seconds old; read the source device's exact position.
        let live = try await api.playbackState()
        if let live { setPlayback(live) }
        let readAt = clock.now
        try await optimistically(updating: { playback in
            playback?.device = device
        }) {
            try await api.transferPlayback(to: deviceID, play: false)
            let stoppedAt = Self.handOffPosition(of: live, elapsed: readAt.duration(to: clock.now))
            let confirmed = try await waitUntilDeviceIsActive(
                expectedID: deviceID,
                name: device.name,
                failure: .receiverDidNotBecomeActive(name: device.name)
            )
            if let stoppedAt {
                try await api.seek(to: stoppedAt, on: deviceID)
            }
            try await api.play(.resume, on: deviceID)
            DiagnosticLog.shared.record("command.handoff", ["position_ms": stoppedAt.map(String.init) ?? "none"])
            serverPlayback?.device = confirmed
            if let stoppedAt { serverPlayback?.progressMS = stoppedAt }
            serverPlayback?.isPlaying = true
            serverPlaybackTimestamp = clock.now
            eventBus.send(.stateChanged(serverPlayback))
            updateReceiver(confirmed)
        }
    }

    /// Where the source device was when Transfer Playback stopped it, or `nil` when the position
    /// is unknown or the track has (nearly) ended, so a seek would skip into the next track.
    nonisolated static func handOffPosition(of playback: PlaybackState?, elapsed: Duration) -> Int? {
        guard let playback, let duration = playback.item?.durationMS else { return nil }
        var position = playback.progressMS
        if playback.isPlaying {
            let components = elapsed.components
            position += Int(components.seconds * 1_000 + components.attoseconds / 1_000_000_000_000_000)
        }
        guard position > 0, position < duration - 2_000 else { return nil }
        return position
    }

    func playLocally(_ request: PlayRequest, preview: SpotifyTrack? = nil) async throws {
        DiagnosticLog.shared.record("command.playLocally", ["request": String(describing: request), "preview": preview?.uri ?? "none"])
        cancelReceiverRecovery()
        let playbackRequest = Self.contextualized(request, preview: preview)
        let originalPlayback = serverPlayback
        let originalPlaybackTimestamp = serverPlaybackTimestamp
        let previousPendingTrack = pendingSelectedTrack
        if let preview {
            installPendingPreview(preview, request: playbackRequest)
        }
        do {
            try await serialized {
                try await self.optimistically(updating: { playback in
                    if let preview {
                        playback = .preview(
                            preview,
                            preserving: playback,
                            contextURI: Self.contextURI(from: playbackRequest)
                        )
                    } else {
                        playback?.isPlaying = true
                    }
                }) {
                    let device = try await self.prepareLocalReceiver()
                    let deviceID = try Self.controllableID(of: device, name: self.receiverName)
                    self.updateReceiver(device)
                    self.serverPlayback?.device = device
                    self.serverPlaybackTimestamp = self.clock.now
                    self.eventBus.send(.stateChanged(self.serverPlayback))
                    try await self.api.play(playbackRequest, on: deviceID)
                }
                // The Web API playback state is eventually consistent after starting a new item.
                // Keep a known clicked track visible until the regular reconciliation poll confirms it,
                // rather than immediately replacing it with the previous server response.
                if preview == nil {
                    try await self.refreshAfterCommandIfNeeded()
                }
            }
        } catch {
            pendingSelectedTrack = previousPendingTrack
            serverPlayback = originalPlayback
            serverPlaybackTimestamp = originalPlaybackTimestamp
            eventBus.send(.stateChanged(originalPlayback))
            throw error
        }
    }

    private func installPendingPreview(_ preview: SpotifyTrack, request: PlayRequest) {
        localChangeGeneration += 1
        pendingSelectedTrack = PendingTrack(
            uri: preview.uri,
            deadline: clock.now.advanced(by: configuration.pendingTrackConfirmationTimeout)
        )
        serverPlayback = .preview(
            preview,
            preserving: serverPlayback,
            // A request without a context must not inherit the previous one: restoring that
            // track "in" a playlist that does not contain it makes the receiver stop.
            contextURI: Self.contextURI(from: request)
        )
        serverPlaybackTimestamp = clock.now
        eventBus.send(.stateChanged(serverPlayback))
    }

    private static func contextualized(
        _ request: PlayRequest,
        preview: SpotifyTrack?
    ) -> PlayRequest {
        guard case .uris(let uris, _, let positionMS) = request,
              uris.count == 1,
              let preview,
              uris[0] == preview.uri,
              let albumURI = preview.album?.uri else {
            return request
        }
        // spotifyd needs a real context to establish its queue. A one-item URI list can
        // be acknowledged by the Web API but then rejected by the receiver.
        return .context(uri: albumURI, offsetURI: preview.uri, positionMS: positionMS)
    }

    private static func contextURI(from request: PlayRequest) -> String? {
        guard case .context(let uri, _, _) = request else { return nil }
        return uri
    }

    func resume() async throws {
        DiagnosticLog.shared.record("command.resume", DiagnosticLog.playback(currentPlayback()))
        cancelReceiverRecovery()
        try await serialized {
            let device = try await self.activateLocalReceiver()
            let deviceID = try Self.controllableID(of: device, name: self.receiverName)
            try await self.optimistically(updating: { $0?.isPlaying = true }) {
                try await self.api.play(.resume, on: deviceID)
            }
            try await self.refreshAfterCommandIfNeeded()
        }
    }

    func pause() async throws {
        DiagnosticLog.shared.record("command.pause", DiagnosticLog.playback(currentPlayback()))
        let isLocal = currentPlayback()?.device?.name == receiverName
        // Captured before the optimistic pause below clears the playing flag.
        let playingDevice = serverPlayback?.isPlaying == true ? serverPlayback?.device : nil
        // Record local pause intent before waiting for an in-flight Play. A receiver
        // restart during that wait must not capture a playing recovery snapshot.
        if isLocal {
            var paused = currentPlayback()
            paused?.isPlaying = false
            localChangeGeneration += 1
            setPlayback(paused)
        }
        cancelReceiverRecovery()
        try await serialized {
            self.cancelReceiverRecovery()
            do {
                let device: SpotifyDevice
                if let playingDevice, playingDevice.isActive, playingDevice.id != nil {
                    device = playingDevice
                } else {
                    device = try await self.resolveCommandDevice()
                }
                let deviceID = try Self.controllableID(of: device, name: self.receiverName)
                try await self.optimistically(updating: { $0?.isPlaying = false }) {
                    try await self.api.pause(on: deviceID)
                }
            } catch {
                // A restarted local receiver has no active session left to pause.
                // Keep the user's paused state instead of rolling back to Playing.
                let receiverUnavailable: Bool
                if case PlaybackCoordinatorError.activeDeviceNotFound = error {
                    receiverUnavailable = true
                } else if case SpotifyAPIError.http(status: 404, reason: _, message: _) = error {
                    receiverUnavailable = true
                } else {
                    receiverUnavailable = false
                }
                guard isLocal && receiverUnavailable else { throw error }
                self.cancelReceiverRecovery()
                var paused = self.currentPlayback()
                paused?.isPlaying = false
                self.setPlayback(paused)
                DiagnosticLog.shared.record("command.pause_receiver_unavailable")
            }
        }
    }

    func play() async throws {
        guard !isPlayRequestInFlight else {
            DiagnosticLog.shared.record("command.play_coalesced")
            return
        }
        isPlayRequestInFlight = true
        defer { isPlayRequestInFlight = false }
        DiagnosticLog.shared.record("command.play", DiagnosticLog.playback(currentPlayback()))
        cancelReceiverRecovery()
        let fallback = currentPlayback()
        try await serialized {
            if fallback?.item == nil || (
                fallback?.device?.isActive == true && fallback?.device?.name != self.receiverName
            ) {
                let device: SpotifyDevice
                do {
                    device = try await self.resolveCommandDevice()
                } catch let error as PlaybackCoordinatorError {
                    guard case .activeDeviceNotFound = error,
                          let fallback,
                          fallback.item != nil else {
                        throw error
                    }
                    let receiver = try await self.prepareLocalReceiver()
                    try await self.restore(fallback, on: receiver)
                    return
                }
                if let fallback,
                   fallback.item != nil,
                   fallback.device?.name != self.receiverName,
                   device.name == self.receiverName {
                    try await self.restore(fallback, on: device)
                    return
                }
                let deviceID = try Self.controllableID(of: device, name: device.name)
                try await self.confirmingPlay(for: fallback?.item?.uri) {
                    try await self.optimistically(updating: { $0?.isPlaying = true }) {
                        try await self.api.play(.resume, on: deviceID)
                    }
                }
                return
            }

            // Re-read the account before resuming. A long-idle Connect session may have either
            // moved to another device or expired completely while the UI still has a useful
            // paused snapshot.
            if let live = try await self.api.playbackState() {
                self.setPlayback(live)
                let device = try await self.commandDevice(for: live)
                let deviceID = try Self.controllableID(of: device, name: device.name)
                try await self.confirmingPlay(for: live.item?.uri) {
                    try await self.optimistically(updating: { playback in
                        playback?.isPlaying = true
                        playback?.device = device
                        playback?.device?.isActive = true
                    }) {
                        try await self.api.play(.resume, on: deviceID)
                    }
                }
                return
            }

            // Spotify returns 204 after an idle session ages out. Recreate the last confirmed
            // context atomically at its saved position instead of issuing a context-less resume.
            if let fallback, fallback.item != nil {
                let device = try await self.prepareLocalReceiver()
                try await self.restore(fallback, on: device)
                return
            }

        }
    }

    func next() async throws {
        DiagnosticLog.shared.record("command.next", DiagnosticLog.playback(currentPlayback()))
        try await withReceiverCommand { deviceID in try await self.api.next(on: deviceID) }
    }

    func previous() async throws {
        DiagnosticLog.shared.record("command.previous", DiagnosticLog.playback(currentPlayback()))
        try await withReceiverCommand { deviceID in try await self.api.previous(on: deviceID) }
    }

    func setShuffle(_ enabled: Bool) async throws {
        DiagnosticLog.shared.record("command.setShuffle", ["enabled": String(enabled)])
        try await withReceiverCommand(optimistic: { $0?.shuffle = enabled }, refreshAfter: false) { deviceID in
            try await self.api.setShuffle(enabled, on: deviceID)
        }
    }

    func setRepeat(_ mode: RepeatMode) async throws {
        DiagnosticLog.shared.record("command.setRepeat", ["mode": mode.rawValue])
        try await withReceiverCommand(optimistic: { $0?.repeatMode = mode }, refreshAfter: false) { deviceID in
            try await self.api.setRepeat(mode, on: deviceID)
        }
    }

    func addToQueue(uri: String) async throws {
        DiagnosticLog.shared.record("command.addToQueue", ["uri": uri])
        try await withReceiverCommand(refreshAfter: false) { deviceID in
            try await self.api.addToQueue(uri: uri, on: deviceID)
        }
    }

    func seek(to milliseconds: Int) async throws {
        DiagnosticLog.shared.record("command.seek", ["position_ms": String(milliseconds)])
        let value = max(0, milliseconds)
        try await withReceiverCommand(optimistic: { $0?.progressMS = value }, refreshAfter: false) { deviceID in
            try await self.api.seek(to: value, on: deviceID)
        }
    }

    func setVolume(_ percent: Int) async throws {
        DiagnosticLog.shared.record("command.setVolume", ["percent": String(percent)])
        let value = min(100, max(0, percent))
        try await withReceiverCommand(optimistic: { $0?.device?.volumePercent = value }, refreshAfter: false) { deviceID in
            try await self.api.setVolume(value, on: deviceID)
        }
    }

    private func withReceiverCommand(
        optimistic: @escaping (inout PlaybackState?) -> Void = { _ in },
        refreshAfter: Bool = true,
        operation: @escaping (String) async throws -> Void
    ) async throws {
        cancelReceiverRecovery()
        try await serialized {
            let device = try await self.transportDevice()
            let deviceID = try Self.controllableID(of: device, name: self.receiverName)
            try await self.optimistically(updating: optimistic) {
                try await operation(deviceID)
            }
            if refreshAfter { try await self.refreshAfterCommandIfNeeded() }
        }
    }

    private func serialized(_ operation: () async throws -> Void) async throws {
        await commandGate.acquire()
        do {
            try await operation()
            await commandGate.release()
        } catch {
            await commandGate.release()
            reportFailure(error)
            throw error
        }
    }

    private func optimistically(
        updating mutation: (inout PlaybackState?) -> Void,
        operation: () async throws -> Void
    ) async throws {
        let original = serverPlayback
        let originalTimestamp = serverPlaybackTimestamp
        localChangeGeneration += 1
        // Materialize elapsed playback before resetting the interpolation clock. Otherwise
        // pause, shuffle, volume, or transfer rewinds to the last poll's position.
        serverPlayback = currentPlayback()
        mutation(&serverPlayback)
        serverPlaybackTimestamp = clock.now
        eventBus.send(.stateChanged(serverPlayback))
        do {
            try await operation()
        } catch {
            serverPlayback = original
            serverPlaybackTimestamp = originalTimestamp
            eventBus.send(.stateChanged(currentPlayback()))
            throw error
        }
    }

    /// The device for a transport control. While playing, the last poll (at most one refresh
    /// interval old) already names it, which saves a device-list round trip per button press.
    private func transportDevice() async throws -> SpotifyDevice {
        if serverPlayback?.isPlaying == true,
           let device = serverPlayback?.device, device.isActive, device.id != nil {
            return device
        }
        return try await resolveCommandDevice()
    }

    private func resolveCommandDevice() async throws -> SpotifyDevice {
        let devices = try await api.devices()
        let currentDeviceID = serverPlayback?.device?.id
        let matching = devices.first(where: { device in
            guard let currentDeviceID else { return false }
            return device.id == currentDeviceID
        }) ?? devices.first(where: \.isActive)
            ?? devices.first(where: { $0.name == receiverName })

        guard let matching else {
            throw PlaybackCoordinatorError.activeDeviceNotFound
        }
        if matching.name == receiverName {
            updateReceiver(matching)
        }
        return matching
    }

    private func commandDevice(for playback: PlaybackState) async throws -> SpotifyDevice {
        guard playback.device?.name == receiverName else {
            return try await resolveCommandDevice()
        }

        return try await activateLocalReceiver()
    }

    /// Starts and discovers the local receiver, then makes it the active Connect device
    /// without starting playback.
    private func activateLocalReceiver() async throws -> SpotifyDevice {
        var device = try await prepareLocalReceiver()
        let deviceID = try Self.controllableID(of: device, name: receiverName)
        if !device.isActive {
            try await api.transferPlayback(to: deviceID, play: false)
            device = try await waitUntilDeviceIsActive(
                expectedID: deviceID,
                name: receiverName,
                failure: .receiverDidNotBecomeActive(name: receiverName)
            ) { $0.name == self.receiverName }
        }
        updateReceiver(device)
        return device
    }

    private func prepareLocalReceiver() async throws -> SpotifyDevice {
        try await receiverManager.start()
        do {
            return try await discoverReceiver(
                timeout: min(
                    configuration.receiverDiscoveryTimeout,
                    configuration.receiverRediscoveryTimeoutBeforeRestart
                )
            )
        } catch let error as PlaybackCoordinatorError {
            guard case .receiverNotFound = error else { throw error }
            // A spotifyd process can survive while its Connect session no longer advertises a
            // device. One bounded restart gives it a clean session and a freshly discovered ID.
            await receiverManager.stop()
            try await receiverManager.start()
            return try await discoverReceiver(timeout: configuration.receiverDiscoveryTimeout)
        }
    }

    private func discoverReceiver(timeout: Duration? = nil) async throws -> SpotifyDevice {
        let matching = try await pollDevices(
            timeout: timeout ?? configuration.receiverDiscoveryTimeout,
            backoff: true,
            failure: .receiverNotFound(name: receiverName)
        ) { $0.name == self.receiverName }
        updateReceiver(matching)
        return matching
    }

    private func waitUntilDeviceIsActive(
        expectedID: String,
        name: String,
        timeout: Duration? = nil,
        failure: PlaybackCoordinatorError? = nil,
        where extraCondition: (SpotifyDevice) -> Bool = { _ in true }
    ) async throws -> SpotifyDevice {
        try await pollDevices(
            timeout: timeout ?? configuration.receiverActivationTimeout,
            backoff: false,
            failure: failure ?? .deviceDidNotBecomeActive(name: name)
        ) { $0.id == expectedID && $0.isActive && extraCondition($0) }
    }

    /// Polls Spotify's device list until one matches, sleeping 250 ms between attempts, or
    /// with exponential backoff up to `maximumDiscoveryDelay` when `backoff` is set.
    private func pollDevices(
        timeout: Duration,
        backoff: Bool,
        failure: PlaybackCoordinatorError,
        until match: (SpotifyDevice) -> Bool
    ) async throws -> SpotifyDevice {
        let deadline = clock.now.advanced(by: timeout)
        var delay = backoff ? configuration.initialDiscoveryDelay : .milliseconds(250)
        repeat {
            try Task.checkCancellation()
            let devices = try await api.devices()
            if let matching = devices.first(where: match) {
                return matching
            }
            try await Task.sleep(for: delay)
            if backoff {
                delay = min(delay * 2, configuration.maximumDiscoveryDelay)
            }
        } while clock.now < deadline
        throw failure
    }

    private static func controllableID(of device: SpotifyDevice, name: String) throws -> String {
        guard let deviceID = device.id else {
            throw PlaybackCoordinatorError.receiverHasNoDeviceID(name: name)
        }
        return deviceID
    }

    private func refreshAfterCommandIfNeeded() async throws {
        guard configuration.refreshAfterCommands else { return }
        _ = try await refresh()
    }

    private func setPlayback(_ state: PlaybackState?) {
        // Identical paused or idle polls add nothing to the timeline.
        if state != serverPlayback {
            DiagnosticLog.shared.record("playback.applied", DiagnosticLog.playback(state))
        }
        serverPlayback = state
        serverPlaybackTimestamp = clock.now
        eventBus.send(.stateChanged(state))
    }

    private func restore(_ snapshot: PlaybackState, on device: SpotifyDevice) async throws {
        guard let track = snapshot.item,
              let deviceID = device.id else {
            throw PlaybackCoordinatorError.receiverHasNoDeviceID(name: receiverName)
        }

        let position = Self.restorePosition(for: snapshot)
        DiagnosticLog.shared.record("recovery.restore", DiagnosticLog.playback(snapshot))
        let request = Self.restorationRequest(for: snapshot, positionMS: position)
        try await confirmingPlay(for: track.uri) {
            try await optimistically(updating: { playback in
                var restored = snapshot
                restored.progressMS = position
                restored.isPlaying = true
                restored.device = device
                restored.device?.isActive = true
                playback = restored
            }) {
                try await api.play(request, on: deviceID)
            }
            if let activeDevice = serverPlayback?.device {
                updateReceiver(activeDevice)
            }
        }
        if case .context(let contextURI, _, _) = request {
            try await replayOutsideContextIfRejected(
                track, contextURI: contextURI, positionMS: position, snapshot: snapshot, device: device
            )
        }
    }

    /// Spotify accepts a play request whose offset track is not in the context, and the
    /// receiver then stops without an error. Confirm the track started; otherwise play it
    /// from its album, or alone.
    private func replayOutsideContextIfRejected(
        _ track: SpotifyTrack,
        contextURI: String,
        positionMS: Int,
        snapshot: PlaybackState,
        device: SpotifyDevice
    ) async throws {
        guard let delay = configuration.restoreVerificationDelay, let deviceID = device.id else { return }
        for _ in 0..<2 {
            try await Task.sleep(for: delay)
            if try await api.playbackState()?.item?.uri == track.uri { return }
        }
        let albumURI = track.album?.uri
        let fallbackContext = albumURI != contextURI ? albumURI : nil
        let request: PlayRequest = fallbackContext.map {
            .context(uri: $0, offsetURI: track.uri, positionMS: positionMS)
        } ?? .uris([track.uri], positionMS: positionMS)
        DiagnosticLog.shared.record("recovery.context_offset_fallback", ["track": track.uri])
        try await confirmingPlay(for: track.uri) {
            try await optimistically(updating: { playback in
                var restored = snapshot
                restored.contextURI = fallbackContext
                restored.progressMS = positionMS
                restored.isPlaying = true
                restored.device = device
                restored.device?.isActive = true
                playback = restored
            }) {
                try await api.play(request, on: deviceID)
            }
        }
    }

    private func confirmingPlay(
        for trackURI: String?,
        operation: () async throws -> Void
    ) async throws {
        let previousPendingTrack = pendingSelectedTrack
        if let trackURI {
            pendingSelectedTrack = PendingTrack(
                uri: trackURI,
                deadline: clock.now.advanced(by: configuration.pendingTrackConfirmationTimeout)
            )
        }
        do {
            try await operation()
        } catch {
            pendingSelectedTrack = previousPendingTrack
            throw error
        }
    }

    private static func restorePosition(for snapshot: PlaybackState) -> Int {
        min(max(0, snapshot.progressMS), snapshot.item?.durationMS ?? 0)
    }

    private static func restorationRequest(
        for snapshot: PlaybackState,
        positionMS: Int
    ) -> PlayRequest {
        guard let track = snapshot.item else { return .resume }
        // Spotify can report a relinked track (the same song from another release) inside an
        // album that does not contain that URI. The receiver then stops, so an album context
        // that is not the track's own album is skipped instead of tried first.
        let albumContextHoldsTrack: (String) -> Bool = { uri in
            track.album?.uri == nil || track.album?.uri == uri
        }
        if let contextURI = snapshot.contextURI,
           contextURI.hasPrefix("spotify:playlist:") ||
            (contextURI.hasPrefix("spotify:album:") && albumContextHoldsTrack(contextURI)) {
            return .context(uri: contextURI, offsetURI: track.uri, positionMS: positionMS)
        }
        if let albumURI = track.album?.uri {
            return .context(uri: albumURI, offsetURI: track.uri, positionMS: positionMS)
        }
        return .uris([track.uri], positionMS: positionMS)
    }

    private func runReceiverRecovery(
        snapshot: PlaybackState,
        identifier: UUID,
        restartReceiver: Bool,
        receiverWasRestarted: Bool
    ) async {
        defer {
            if recovery.isCurrentRun(identifier) {
                recovery = .idle
            }
        }

        DiagnosticLog.shared.record("recovery.started", DiagnosticLog.playback(snapshot))
        guard let track = snapshot.item else { return }
        let deadline = clock.now.advanced(by: configuration.receiverDiscoveryTimeout)
        // A relaunched receiver normally registers within about a second. Poll quickly for
        // that window; back off only once it is clearly taking longer.
        let fastPollingDeadline = clock.now.advanced(by: configuration.receiverRediscoveryTimeoutBeforeRestart)
        var delay = configuration.initialDiscoveryDelay

        do {
            if restartReceiver {
                await receiverManager.stop()
            }
            try await receiverManager.start()
        } catch {
            reportFailure(error)
            return
        }

        while clock.now < deadline {
            guard !Task.isCancelled,
                  recovery.isCurrentRun(identifier),
                  serverPlayback?.isPlaying == snapshot.isPlaying,
                  serverPlayback?.item?.uri == track.uri else {
                return
            }

            do {
                let observed = try await api.playbackState()
                try Task.checkCancellation()
                if let active = observed,
                   active.device?.name != receiverName ||
                    (!receiverWasRestarted && active.isPlaying && active.device?.isActive == true) {
                    // A reconnect may preserve playback only when the process survives. After
                    // replacement, Spotify can still report the dead process as playing.
                    // Always respect playback on another device, even after a restart.
                    DiagnosticLog.shared.record("recovery.already_active", DiagnosticLog.playback(active))
                    setPlayback(active)
                    return
                }

                try Task.checkCancellation()
                let devices = try await api.devices()
                if let device = devices.first(where: { $0.name == receiverName }),
                   device.id != nil {
                    try Task.checkCancellation()
                    var restored = snapshot
                    var recoveredDevice = device
                    recoveredDevice.isActive = snapshot.isPlaying
                    restored.device = recoveredDevice
                    if snapshot.isPlaying {
                        try await serialized {
                            try Task.checkCancellation()
                            guard self.recovery.isCurrentRun(identifier) else { throw CancellationError() }
                            try await self.restore(snapshot, on: device)
                        }
                        DiagnosticLog.shared.record("recovery.restored", DiagnosticLog.playback(currentPlayback()))
                        return
                    }
                    DiagnosticLog.shared.record("recovery.restored", DiagnosticLog.playback(restored))
                    setPlayback(restored)
                    updateReceiver(recoveredDevice)
                    return
                }
            } catch is CancellationError {
                return
            } catch {
                DiagnosticLog.shared.record("recovery.retry", ["error_type": String(describing: type(of: error))])
                // The reconnecting receiver can be advertised before it accepts commands.
                // Retry within the bounded recovery window.
            }

            let fastPolling = receiverWasRestarted && snapshot.isPlaying && clock.now < fastPollingDeadline
            do {
                try await Task.sleep(for: fastPolling ? configuration.restartedReceiverPollInterval : delay)
            } catch {
                return
            }
            if !fastPolling {
                delay = min(delay * 2, configuration.maximumDiscoveryDelay)
            }
        }
    }

    private func cancelReceiverRecovery() {
        recovery.task?.cancel()
        recovery = .idle
    }

    private func updateReceiver(_ device: SpotifyDevice) {
        if receiver != device {
            receiver = device
            eventBus.send(.receiverChanged(device))
        }
    }

    private func runReconciliationLoop() async {
        while !Task.isCancelled {
            var interval = observationActivity == .active
                ? configuration.activeRefreshInterval : configuration.backgroundRefreshInterval
            do {
                // Track changes continue while the window is hidden. Without these samples,
                // reconnect recovery can replay a track from many songs ago.
                if observationActivity == .active ||
                    (serverPlayback?.isPlaying == true && serverPlayback?.device?.name == receiverName) {
                    _ = try await refresh()
                }
            } catch is CancellationError {
                return
            } catch SpotifyAPIError.rateLimited(let retryAfter, _) {
                // Honor Spotify's back-off instead of polling into the limit again.
                interval = max(interval, retryAfter.map { Duration.seconds($0) } ?? configuration.rateLimitedRefreshDelay)
                DiagnosticLog.shared.record("playback.rate_limited", ["retry_after": String(describing: interval)])
            } catch SpotifyAPIError.quotaExceeded {
                interval = max(interval, configuration.quotaExceededRefreshDelay)
                DiagnosticLog.shared.record("playback.quota_exceeded")
            } catch {
                reportFailure(error)
            }
            do {
                try await Task.sleep(for: interval)
            } catch {
                return
            }
        }
    }

    private func reportFailure(_ error: Error) {
        DiagnosticLog.shared.record("playback.error", ["error_type": String(describing: type(of: error)), "code": String((error as NSError).code)])
        eventBus.send(.commandFailed(Self.safeMessage(error)))
    }

    private static func safeMessage(_ error: Error) -> String {
        String((error as NSError).localizedDescription.prefix(512))
    }
}

extension PlaybackCoordinator {
    struct ReconcileDecision: Sendable, Equatable {
        enum Outcome: Sendable, Equatable {
            /// Keep the held state untouched and ignore the observation.
            case hold
            /// Spotify reported nothing while recovery runs: re-apply the held playing state.
            case holdPlaying
            /// Spotify reported nothing: keep the held track, but paused on an inactive device.
            case markPaused(PlaybackState)
            /// Accept the observed state.
            case apply(PlaybackState?)
        }

        var outcome: Outcome
        /// The receiver restart wait expired and should be cleared.
        var restartTimedOut = false
        /// The pending selected track was confirmed or expired and should be cleared,
        /// along with any pending restoration.
        var clearsPendingTrack = false
    }

    /// Receiver recovery progresses from waiting for a requested restart to actively
    /// rediscovering the receiver and restoring its snapshot.
    fileprivate enum ReceiverRecovery: Sendable {
        case idle
        case awaitingRestart(snapshot: PlaybackState, deadline: ContinuousClock.Instant)
        case recovering(id: UUID, task: Task<Void, Never>)

        var restartDeadline: ContinuousClock.Instant? {
            guard case .awaitingRestart(_, let deadline) = self else { return nil }
            return deadline
        }

        var task: Task<Void, Never>? {
            guard case .recovering(_, let task) = self else { return nil }
            return task
        }

        var isRecovering: Bool { task != nil }

        func isCurrentRun(_ identifier: UUID) -> Bool {
            guard case .recovering(let id, _) = self else { return false }
            return id == identifier
        }
    }
}

enum PlaybackObservationActivity: Sendable, Equatable {
    case active
    case hidden
}
