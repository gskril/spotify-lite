import SwiftUI

struct NowPlayingBar: View {
    @ObservedObject var environment: AppEnvironment
    @State private var showingPlayer = false
    @State private var showingDevices = false
    @State private var showingQueue = false
    @State private var showingVolume = false
    @State private var volume: Double = 100

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                fullBar
                compactBar
            }
            .padding(.horizontal, 18)
            .frame(height: 60)

            PlayerProgressTrack(environment: environment, showsTimes: true)
                .padding(.horizontal, 18)
                .padding(.bottom, 7)
            .background(.regularMaterial)
        }
        .sheet(isPresented: $showingPlayer) {
            ExpandedPlayerView(environment: environment)
        }
    }

    private var fullBar: some View {
        HStack(spacing: 14) {
            trackSummary(width: 260)
            Spacer()
            playbackControls
            Spacer()
            HStack(spacing: 14) {
                queueButton
                volumeButton
                deviceStatus
            }
            .frame(width: 220, alignment: .trailing)
        }
    }

    private var compactBar: some View {
        HStack(spacing: 12) {
            trackSummary(width: nil)
                .layoutPriority(1)
            Spacer(minLength: 4)
            playbackControls
            queueButton
            volumeButton
            devicePickerButton(compact: true)
        }
    }

    /// Artwork opens the full player; the title opens its album and each artist their page.
    private func trackSummary(width: CGFloat?) -> some View {
        HStack(spacing: 11) {
            Button { showingPlayer = true } label: {
                ArtworkView(url: track?.album?.images.artworkURL(forPointSize: 48), size: 48)
            }
            .buttonStyle(.plain)
            .help("Show Now Playing")
            NowPlayingCredits(track: track, placeholderSubtitle: playerSubtitle)
        }
        .frame(width: width, alignment: .leading)
    }

    private var playbackControls: some View {
        HStack(spacing: 17) {
            Button { environment.skipPrevious() } label: { Image(systemName: "backward.fill") }
                .disabled(track == nil || environment.isStartingPlayback)
                .help("Previous")
            Button { environment.togglePlayback() } label: {
                Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                    .font(.system(size: 31))
            }
            .disabled(environment.isStartingPlayback)
            .help(isPlaying ? "Pause (Space)" : "Play (Space)")
            Button { environment.skipNext() } label: { Image(systemName: "forward.fill") }
                .disabled(track == nil || environment.isStartingPlayback)
                .help("Next")
        }
        .buttonStyle(.plain)
    }

    private var queueButton: some View {
        Button { showingQueue.toggle() } label: {
            Image(systemName: "text.line.last.and.arrowtriangle.forward")
        }
        .buttonStyle(.plain)
        .foregroundStyle(showingQueue ? AppTheme.accent : .secondary)
        .disabled(track == nil)
        .help("Show queue")
        .popover(isPresented: $showingQueue, arrowEdge: .bottom) {
            QueueView(environment: environment)
        }
    }

    private var deviceVolume: Int? { environment.playback?.device?.volumePercent }

    private var volumeButton: some View {
        Button { showingVolume.toggle() } label: {
            Image(systemName: (deviceVolume ?? 100) == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
        }
        .buttonStyle(.plain)
        .foregroundStyle(showingVolume ? AppTheme.accent : .secondary)
        .disabled(track == nil || environment.playback?.device?.supportsVolume == false)
        .help(deviceVolume.map { "Volume: \($0)%" } ?? "Volume")
        .accessibilityLabel("Volume")
        .popover(isPresented: $showingVolume, arrowEdge: .bottom) {
            HStack(spacing: 8) {
                Image(systemName: "speaker.fill")
                Slider(value: $volume, in: 0...100) { editing in
                    if !editing { environment.setVolume(Int(volume)) }
                }
                .frame(width: 180)
                .accessibilityLabel("Volume")
                Image(systemName: "speaker.wave.3.fill")
                Text("\(Int(volume))%").monospacedDigit().frame(width: 40, alignment: .trailing)
            }
            .foregroundStyle(.secondary)
            .padding(14)
            .onAppear { volume = Double(deviceVolume ?? 100) }
        }
    }

    @ViewBuilder private var deviceStatus: some View {
        if environment.isStartingPlayback {
            HStack(spacing: 7) {
                ProgressView().controlSize(.small)
                Text("Connecting to this Mac…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        } else {
            devicePickerButton(compact: false)
        }
    }

    private func devicePickerButton(compact: Bool) -> some View {
        Button { showingDevices.toggle() } label: {
            if compact {
                Image(systemName: "airplayaudio")
                    .foregroundStyle(environment.playback?.device?.isActive == true ? AppTheme.accent : .secondary)
            } else {
                HStack(spacing: 6) {
                    Image(systemName: "airplayaudio")
                    Text(environment.playback?.device?.name ?? "Choose device")
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .foregroundStyle(environment.playback?.device?.isActive == true ? AppTheme.accent : .secondary)
            }
        }
        .buttonStyle(.plain)
        .disabled(environment.isStartingPlayback)
        .help("Choose a playback device")
        .popover(isPresented: $showingDevices, arrowEdge: .bottom) {
            DevicePickerView(environment: environment, isPresented: $showingDevices)
        }
    }

    private var track: SpotifyTrack? { environment.playback?.item }
    private var isPlaying: Bool { environment.playback?.isPlaying == true }
    private var receiverReady: Bool { if case .running = environment.receiverState { return true }; return false }
    private var playerSubtitle: String {
        if environment.isStartingPlayback { return "Connecting to this Mac…" }
        return receiverReady ? "Choose something to play" : "Start the local receiver in Settings"
    }
}

private struct QueueView: View {
    @ObservedObject var environment: AppEnvironment
    @State private var queue: PlaybackQueue?
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Queue").font(.headline)
                    Text("What Spotify will play next")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await load(showLoading: false) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(isLoading)
                .help("Refresh queue")
            }
            .padding(16)

            Divider()

            Group {
                if isLoading, queue == nil {
                    LoadingView(message: "Loading queue…")
                } else if let errorMessage, queue == nil {
                    FeatureStateView(
                        title: "Queue unavailable",
                        message: errorMessage,
                        symbol: "text.line.last.and.arrowtriangle.forward",
                        actionTitle: "Try Again"
                    ) { Task { await load() } }
                } else if let queue {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            if let current = queue.currentlyPlaying ?? environment.playback?.item {
                                Text("NOW PLAYING")
                                    .queueSectionLabel()
                                queueRow(current, index: nil)
                            }

                            Text("NEXT UP")
                                .queueSectionLabel()
                                .padding(.top, 8)
                            if queue.upcoming.isEmpty {
                                Text("Nothing else is queued.")
                                    .font(.callout)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(12)
                            } else {
                                ForEach(Array(queue.upcoming.enumerated()), id: \.offset) { index, track in
                                    queueRow(track, index: index + 1)
                                }
                            }
                        }
                        .padding(10)
                    }
                }
            }
            .frame(minHeight: 180, maxHeight: 460)
        }
        .frame(width: 390)
        .task { await load() }
    }

    private func queueRow(_ track: SpotifyTrack, index: Int?) -> some View {
        HStack(spacing: 10) {
            if let index {
                Text("\(index)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: 20, alignment: .trailing)
            } else {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(AppTheme.accent)
                    .frame(width: 20)
            }
            ArtworkView(url: track.album?.images.artworkURL(forPointSize: 40), size: 40)
            VStack(alignment: .leading, spacing: 2) {
                Text(track.name).fontWeight(.medium).lineLimit(1)
                Text(track.artists.displayNames)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
    }

    private func load(showLoading: Bool = true) async {
        if showLoading { isLoading = true }
        errorMessage = nil
        do {
            queue = try await environment.api.playbackQueue()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}

private extension View {
    func queueSectionLabel() -> some View {
        font(.caption2.bold())
            .foregroundStyle(.secondary)
            .tracking(0.6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
    }
}

private struct DevicePickerView: View {
    @ObservedObject var environment: AppEnvironment
    @Binding var isPresented: Bool

    @State private var devices: [SpotifyDevice] = []
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var switchingDeviceID: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Connect to a device")
                        .font(.headline)
                    Text("Continue listening somewhere else")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button { Task { await loadDevices(showLoading: false) } } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .disabled(isLoading || switchingDeviceID != nil)
                .help("Refresh devices")
            }
            .padding(16)

            Divider()

            Group {
                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Finding Spotify devices…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else if let errorMessage {
                    VStack(spacing: 10) {
                        Image(systemName: "wifi.exclamationmark")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity)
                        Button("Try Again") { Task { await loadDevices() } }
                            .buttonStyle(.bordered)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else if devices.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "hifispeaker.2")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("No devices found")
                            .fontWeight(.semibold)
                        Text("Open Spotify on another device, then refresh this list.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(Array(sortedDevices.enumerated()), id: \.offset) { _, device in
                                deviceRow(device)
                            }
                        }
                        .padding(8)
                    }
                    .frame(maxHeight: 300)
                }
            }
        }
        .frame(width: 320)
        .task { await loadDevices() }
    }

    private var sortedDevices: [SpotifyDevice] {
        devices.sorted { lhs, rhs in
            if isCurrent(lhs) != isCurrent(rhs) { return isCurrent(lhs) }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func deviceRow(_ device: SpotifyDevice) -> some View {
        let current = isCurrent(device)
        let unavailable = device.isRestricted || device.id == nil
        return Button {
            switchToDevice(device)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: deviceSymbol(for: device))
                    .font(.title3)
                    .foregroundStyle(current ? AppTheme.accent : .primary)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(device.name)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    Text(unavailable ? "Unavailable for remote control" : (current ? "Currently playing" : deviceTypeLabel(device)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if switchingDeviceID == device.id {
                    ProgressView().controlSize(.small)
                } else if current {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(AppTheme.accent)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(current || unavailable || switchingDeviceID != nil)
        .help(unavailable ? "Spotify reports this device as unavailable for remote control." : "Play on \(device.name)")
    }

    private func isCurrent(_ device: SpotifyDevice) -> Bool {
        if device.isActive { return true }
        guard let id = device.id, let currentID = environment.playback?.device?.id else { return false }
        return id == currentID
    }

    private func switchToDevice(_ device: SpotifyDevice) {
        switchingDeviceID = device.id
        errorMessage = nil
        Task {
            do {
                try await environment.transferPlayback(to: device)
                isPresented = false
            } catch {
                errorMessage = error.localizedDescription
            }
            switchingDeviceID = nil
        }
    }

    private func loadDevices(showLoading: Bool = true) async {
        if showLoading { isLoading = true }
        errorMessage = nil
        do {
            devices = try await environment.availableDevices()
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    private func deviceSymbol(for device: SpotifyDevice) -> String {
        switch device.type.lowercased() {
        case "computer": "desktopcomputer"
        case "smartphone": "iphone"
        case "tablet": "ipad"
        case "tv": "tv"
        case "automobile", "automotive": "car.fill"
        case "game_console": "gamecontroller.fill"
        default: "hifispeaker.fill"
        }
    }

    private func deviceTypeLabel(_ device: SpotifyDevice) -> String {
        device.type.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

/// The playing track's title, linked to its album, over its linked artists.
private struct NowPlayingCredits: View {
    let track: SpotifyTrack?
    let placeholderSubtitle: String
    var titleFont: Font = .body.weight(.semibold)
    var subtitleFont: Font = .caption
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 3) {
            Group {
                if let track, let album = track.album, !album.id.isEmpty {
                    DetailLinks(items: [(track.name, .album(album))], tint: .primary)
                } else {
                    Text(track?.name ?? "Nothing playing")
                }
            }
            .font(titleFont)
            .lineLimit(1)

            Group {
                if let track {
                    DetailLinks(artists: track.artists)
                } else {
                    Text(placeholderSubtitle).foregroundStyle(.secondary)
                }
            }
            .font(subtitleFont)
            .lineLimit(1)
        }
    }
}

struct ExpandedPlayerView: View {
    @ObservedObject var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var volume: Double = 50

    var body: some View {
        VStack(spacing: 22) {
            HStack {
                Text("Now Playing").font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ArtworkView(url: track?.album?.images.artworkURL(forPointSize: 270), size: 270, cornerRadius: 16)
                .shadow(color: .black.opacity(0.25), radius: 20, y: 10)
            NowPlayingCredits(
                track: track,
                placeholderSubtitle: "Choose music from Home, Library, or Search",
                titleFont: .title2.bold(),
                subtitleFont: .body,
                alignment: .center
            )
            // Opening a page from here closes the sheet so the page is visible.
            .environment(\.openDetail, OpenDetailAction(id: "expandedPlayer") { [environment, dismiss] route in
                dismiss()
                environment.open(route)
            })
            VStack(spacing: 6) {
                PlayerProgressTrack(environment: environment, showsTimes: true)
            }
            HStack(spacing: 28) {
                Button { environment.setShuffle(environment.playback?.shuffle != true) } label: { Image(systemName: environment.playback?.shuffle == true ? "shuffle.circle.fill" : "shuffle") }
                    .accessibilityLabel(environment.playback?.shuffle == true ? "Turn shuffle off" : "Turn shuffle on")
                    .help("Shuffle")
                Button { environment.skipPrevious() } label: { Image(systemName: "backward.fill") }
                    .accessibilityLabel("Previous")
                    .help("Previous")
                Button { environment.togglePlayback() } label: { Image(systemName: environment.playback?.isPlaying == true ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 42)) }
                    .accessibilityLabel(environment.playback?.isPlaying == true ? "Pause" : "Play")
                    .help(environment.playback?.isPlaying == true ? "Pause" : "Play")
                Button { environment.skipNext() } label: { Image(systemName: "forward.fill") }
                    .accessibilityLabel("Next")
                    .help("Next")
                Button { environment.cycleRepeat() } label: { Image(systemName: repeatSymbol) }
                    .accessibilityLabel("Repeat")
                    .accessibilityValue((environment.playback?.repeatMode ?? .off).rawValue)
                    .help("Repeat")
            }
            .buttonStyle(.plain)
            .font(.title3)
            HStack {
                Image(systemName: "speaker.fill")
                Slider(value: $volume, in: 0...100) { editing in if !editing { environment.setVolume(Int(volume)) } }
                    .accessibilityLabel("Volume")
                Image(systemName: "speaker.wave.3.fill")
            }
            .foregroundStyle(.secondary)
            .disabled(environment.playback?.device?.supportsVolume == false)
        }
        .padding(26)
        .frame(width: 430, height: 650)
        .onAppear {
            volume = Double(environment.playback?.device?.volumePercent ?? 50)
        }
    }

    private var track: SpotifyTrack? { environment.playback?.item }
    private var repeatSymbol: String {
        switch environment.playback?.repeatMode ?? .off {
        case .off: "repeat"
        case .context: "repeat.circle.fill"
        case .track: "repeat.1.circle.fill"
        }
    }
}

private struct PlayerProgressTrack: View {
    @ObservedObject var environment: AppEnvironment
    let showsTimes: Bool

    @State private var displayedProgress: Double = 0
    @State private var isSeeking = false

    var body: some View {
        HStack(spacing: 9) {
            if showsTimes {
                Text(Int(displayedProgress).durationText)
                    .frame(width: 36, alignment: .trailing)
            }

            Slider(
                value: $displayedProgress,
                in: 0...duration,
                onEditingChanged: editingChanged
            )
            .controlSize(.small)
            .tint(AppTheme.accent)
            .disabled(track == nil)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(Int(displayedProgress).durationText) of \(Int(duration).durationText)")

            if showsTimes {
                Text(Int(duration).durationText)
                    .frame(width: 36, alignment: .leading)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .onAppear { syncToPlayback() }
        .onChange(of: environment.playback?.progressMS) { _, _ in syncToPlayback() }
        .onChange(of: environment.playback?.item?.id) { _, _ in syncToPlayback() }
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard environment.playback?.isPlaying == true, !isSeeking else { continue }
                displayedProgress = min(duration, displayedProgress + 1_000)
            }
        }
    }

    private var track: SpotifyTrack? { environment.playback?.item }
    private var duration: Double { max(Double(track?.durationMS ?? 1), 1) }

    private func syncToPlayback() {
        guard !isSeeking else { return }
        displayedProgress = min(duration, Double(environment.playback?.progressMS ?? 0))
    }

    private func editingChanged(_ editing: Bool) {
        isSeeking = editing
        guard !editing else { return }
        let target = Int(displayedProgress)
        Task {
            await environment.seek(to: target)
            syncToPlayback()
        }
    }
}
