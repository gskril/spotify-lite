import SwiftUI

/// An artist's albums and singles. Spotify no longer offers an artist's top tracks to
/// Development Mode apps, so the page has no "Popular" section.
struct ArtistDetailView: View {
    @ObservedObject var environment: AppEnvironment
    let artist: SpotifyArtist

    /// Track credits omit the artist's photo, so the full artist is fetched separately.
    @State private var loadedArtist: SpotifyArtist?
    @State private var discography: SpotifyArtistDiscography?
    @State private var errorMessage: String?

    private let tileSize: CGFloat = 160

    var body: some View {
        DetailPage(title: displayedArtist.name) {
            DetailHeader(kind: "Artist", title: displayedArtist.name) {
                ArtworkView(
                    url: displayedArtist.images?.artworkURL(forPointSize: 192),
                    size: 192,
                    cornerRadius: 96,
                    symbol: "person.fill"
                )
            } details: {
                EmptyView()
            }
        } actions: {
            if let uri = displayedArtist.uri ?? (artist.id.isEmpty ? nil : "spotify:artist:\(artist.id)") {
                PlayCircleButton(isBusy: environment.isStartingPlayback, help: "Play \(displayedArtist.name)") {
                    environment.playLocally(.context(uri: uri))
                }
                .disabled(environment.isStartingPlayback)
            }
        } content: {
            content
        }
        .task(id: artist.id) { await load() }
    }

    private var displayedArtist: SpotifyArtist { loadedArtist ?? artist }

    @ViewBuilder
    private var content: some View {
        if let errorMessage {
            DetailPlaceholder {
                FeatureStateView(
                    title: "Artist unavailable",
                    message: errorMessage,
                    symbol: "wifi.exclamationmark",
                    actionTitle: "Try Again"
                ) { Task { await load() } }
            }
        } else if let discography {
            if discography.albums.isEmpty && discography.singles.isEmpty {
                DetailPlaceholder {
                    FeatureStateView(
                        title: "No releases",
                        message: "Spotify didn't return any albums or singles for \(displayedArtist.name).",
                        symbol: "square.stack"
                    )
                }
            } else {
                VStack(alignment: .leading, spacing: 32) {
                    releaseSection("Albums", releases: discography.albums)
                    releaseSection("Singles & EPs", releases: discography.singles)
                }
                .padding(.horizontal, 28)
            }
        } else {
            DetailPlaceholder { LoadingView(message: "Loading releases…") }
        }
    }

    @ViewBuilder
    private func releaseSection(_ title: String, releases: [SpotifyAlbumSummary]) -> some View {
        if !releases.isEmpty {
            VStack(alignment: .leading, spacing: 14) {
                Text(title).font(.title2.bold())
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: tileSize, maximum: tileSize + 24), spacing: 18, alignment: .top)],
                    alignment: .leading,
                    spacing: 24
                ) {
                    ForEach(releases) { release in
                        MediaCard(
                            title: release.name,
                            subtitle: release.releaseYear ?? " ",
                            artworkURL: release.images.artworkURL(forPointSize: tileSize),
                            symbol: "square.stack",
                            size: tileSize,
                            onOpen: { environment.open(.album(release)) },
                            onPlay: { environment.playLocally(.context(uri: release.uri)) }
                        )
                    }
                }
            }
        }
    }

    private func load() async {
        errorMessage = nil
        async let fullArtist = try? environment.api.artist(id: artist.id)
        do {
            discography = try await environment.api.artistDiscography(artistID: artist.id)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.localizedDescription
        }
        if let fullArtist = await fullArtist { loadedArtist = fullArtist }
    }
}
