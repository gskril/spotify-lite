import SwiftUI

struct PlaylistDetailView: View {
    @ObservedObject var environment: AppEnvironment
    let playlist: SpotifyPlaylistSummary

    @State private var detail: SpotifyPlaylistDetail?
    @State private var isLoading = true
    @State private var errorMessage: String?

    var body: some View {
        DetailPage(title: displayedPlaylist.name) {
            DetailHeader(kind: "Playlist", title: displayedPlaylist.name) {
                ArtworkView(
                    url: displayedPlaylist.images.artworkURL(forPointSize: 192),
                    size: 192,
                    cornerRadius: 8,
                    symbol: "music.note.list"
                )
            } details: {
                VStack(alignment: .leading, spacing: 6) {
                    if let description = displayedPlaylist.description?.nilIfBlank {
                        Text(description)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Text(summaryLine)
                        .fontWeight(.medium)
                }
            }
        } actions: {
            PlayCircleButton(
                isBusy: environment.isStartingPlayback,
                help: "Play \(displayedPlaylist.name)"
            ) {
                environment.playLocally(
                    .context(uri: displayedPlaylist.uri),
                    // With shuffle on Spotify picks the first track itself.
                    preview: environment.playback?.shuffle == true ? nil : tracks.first
                )
            }
            .disabled(environment.isStartingPlayback)
        } content: {
            content
        }
        .task(id: playlist.id) { await load() }
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            DetailPlaceholder { LoadingView(message: "Loading playlist songs…") }
        } else if let errorMessage {
            DetailPlaceholder {
                FeatureStateView(
                    title: "Playlist unavailable",
                    message: errorMessage,
                    symbol: "lock.trianglebadge.exclamationmark",
                    actionTitle: "Try Again"
                ) { Task { await load() } }
            }
        } else if detail?.itemAccess == .restricted {
            DetailPlaceholder {
                FeatureStateView(
                    title: "Songs hidden by Spotify",
                    message: "Development Mode only reveals songs for playlists you own or collaborate on. You can still play this playlist.",
                    symbol: "eye.slash"
                )
            }
        } else if tracks.isEmpty {
            DetailPlaceholder {
                FeatureStateView(
                    title: "This playlist is empty",
                    message: "There aren't any songs in this playlist yet.",
                    symbol: "music.note.list"
                )
            }
        } else {
            TrackTable(tracks: tracks, currentTrackURI: environment.playback?.item?.uri) { track, _ in
                environment.playLocally(
                    .context(uri: displayedPlaylist.uri, offsetURI: track.uri),
                    preview: track
                )
            }
        }
    }

    private var displayedPlaylist: SpotifyPlaylistSummary { detail?.summary ?? playlist }
    private var tracks: [SpotifyTrack] { detail?.tracks ?? [] }

    private var summaryLine: String {
        let owner = displayedPlaylist.owner?.displayName?.nilIfBlank
        guard detail?.itemAccess == .available else { return owner ?? "" }
        return [owner, tracks.countAndDurationText].compactMap { $0 }.joined(separator: " • ")
    }

    private func load() async {
        isLoading = true
        errorMessage = nil
        do {
            detail = try await environment.api.playlistDetail(for: playlist)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }
}
