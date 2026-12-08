import SwiftUI

struct AlbumDetailView: View {
    @ObservedObject var environment: AppEnvironment
    let album: SpotifyAlbumSummary

    @State private var detail: SpotifyAlbumDetail?
    @State private var errorMessage: String?

    var body: some View {
        DetailPage(title: displayedAlbum.name) {
            DetailHeader(kind: kindLabel, title: displayedAlbum.name) {
                ArtworkView(
                    url: displayedAlbum.images.artworkURL(forPointSize: 192),
                    size: 192,
                    cornerRadius: 6,
                    symbol: "square.stack"
                )
            } details: {
                HStack(spacing: 5) {
                    DetailLinks(artists: displayedAlbum.artists, tint: .primary)
                        .fontWeight(.semibold)
                        .lineLimit(1)
                    ForEach(metadata, id: \.self) { item in
                        Text("•")
                        Text(item)
                    }
                }
                .lineLimit(1)
            }
        } actions: {
            PlayCircleButton(isBusy: environment.isStartingPlayback, help: "Play \(displayedAlbum.name)") {
                environment.playLocally(
                    .context(uri: displayedAlbum.uri),
                    preview: environment.playback?.shuffle == true ? nil : detail?.tracks.first
                )
            }
            .disabled(environment.isStartingPlayback)
        } content: {
            content
        }
        .task(id: album.id) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if let errorMessage {
            DetailPlaceholder {
                FeatureStateView(
                    title: "Album unavailable",
                    message: errorMessage,
                    symbol: "wifi.exclamationmark",
                    actionTitle: "Try Again"
                ) { Task { await load() } }
            }
        } else if let detail {
            TrackTable(
                tracks: detail.tracks,
                showsArtwork: false,
                showsAlbum: false,
                currentTrackURI: environment.playback?.item?.uri
            ) { track, _ in
                environment.playLocally(.context(uri: displayedAlbum.uri, offsetURI: track.uri), preview: track)
            }
            if let released = releaseDateText {
                Text(released)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 28)
                    .padding(.top, 22)
            }
        } else {
            DetailPlaceholder { LoadingView(message: "Loading album…") }
        }
    }

    private var displayedAlbum: SpotifyAlbumSummary { detail?.album ?? album }

    private var kindLabel: String {
        switch displayedAlbum.albumType {
        case "single": "Single"
        case "compilation": "Compilation"
        default: "Album"
        }
    }

    private var metadata: [String] {
        [displayedAlbum.releaseYear, detail?.tracks.countAndDurationText].compactMap { $0 }
    }

    /// "November 20, 2015" when Spotify gives a full date.
    private var releaseDateText: String? {
        guard let value = displayedAlbum.releaseDate, value.count == 10,
              let date = try? Date(value, strategy: .iso8601.year().month().day()) else { return nil }
        return date.formatted(date: .long, time: .omitted)
    }

    private func load() async {
        errorMessage = nil
        do {
            detail = try await environment.api.albumDetail(id: album.id)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
