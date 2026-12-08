import SwiftUI

/// Opens a playlist, album, or artist page from anywhere in the main window. Compared by
/// `id`, so re-rendering the view that installs it doesn't invalidate every link below.
struct OpenDetailAction: Equatable, Sendable {
    let id: String
    let handler: @MainActor @Sendable (DetailRoute) -> Void

    @MainActor func callAsFunction(_ route: DetailRoute) { handler(route) }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

extension EnvironmentValues {
    @Entry var openDetail = OpenDetailAction(id: "none") { _ in }
}

/// Comma-separated names where each name with a route is a clickable link, like the artist
/// credits under a Spotify track. Uses text links so long credits truncate cleanly.
struct DetailLinks: View {
    let items: [(name: String, route: DetailRoute?)]
    var tint: Color = .secondary

    @Environment(\.openDetail) private var openDetail

    var body: some View {
        Text(attributedText)
            .tint(tint)
            .environment(\.openURL, OpenURLAction { url in
                guard url.scheme == "spotifylite-detail",
                      let index = Int(url.lastPathComponent),
                      items.indices.contains(index),
                      let route = items[index].route else { return .discarded }
                openDetail(route)
                return .handled
            })
    }

    private var attributedText: AttributedString {
        var text = AttributedString()
        for (index, item) in items.enumerated() {
            if index > 0 { text += AttributedString(", ") }
            var part = AttributedString(item.name)
            if item.route != nil {
                part.link = URL(string: "spotifylite-detail://item/\(index)")
            }
            text += part
        }
        return text
    }
}

extension DetailLinks {
    /// Local files have artists without Spotify IDs; those stay plain text.
    init(artists: [SpotifyArtist], tint: Color = .secondary) {
        self.init(
            items: artists.map { ($0.name, $0.id.isEmpty ? nil : DetailRoute.artist($0)) },
            tint: tint
        )
    }

    init(album: SpotifyAlbumSummary, tint: Color = .secondary) {
        self.init(items: [(album.name, album.id.isEmpty ? nil : DetailRoute.album(album))], tint: tint)
    }
}

/// Artwork tile that opens its item, with a play button that appears on hover.
struct MediaCard: View {
    let title: String
    let subtitle: String
    let artworkURL: URL?
    let symbol: String
    let size: CGFloat
    var isCircular = false
    let onOpen: () -> Void
    let onPlay: () -> Void

    @State private var isHovering = false

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 8) {
                ArtworkView(
                    url: artworkURL,
                    size: size,
                    cornerRadius: isCircular ? size / 2 : 10,
                    symbol: symbol
                )
                Text(title)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .frame(width: size, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open \(title)")
        .overlay(alignment: .topLeading) {
            PlayCircleButton(diameter: 38, help: "Play \(title)", action: onPlay)
                .shadow(color: .black.opacity(0.3), radius: 7, y: 3)
                .offset(x: size - 46, y: size - 46)
                .opacity(isHovering ? 1 : 0)
                .offset(y: isHovering ? 0 : 6)
                .animation(.easeOut(duration: 0.14), value: isHovering)
        }
        .onHover { isHovering = $0 }
    }
}

struct PlaylistCard: View {
    let playlist: SpotifyPlaylistSummary
    let artworkSize: CGFloat
    let onOpen: () -> Void
    let onPlay: () -> Void

    var body: some View {
        MediaCard(
            title: playlist.name,
            subtitle: playlist.description?.nilIfBlank ?? "Playlist",
            artworkURL: playlist.images.artworkURL(forPointSize: artworkSize),
            symbol: "music.note.list",
            size: artworkSize,
            onOpen: onOpen,
            onPlay: onPlay
        )
    }
}

struct PlayCircleButton: View {
    var diameter: CGFloat = 52
    var isBusy = false
    let help: String
    let action: () -> Void

    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().fill(AppTheme.accent.opacity(isEnabled ? 1 : 0.4))
                if isBusy {
                    ProgressView().controlSize(.small).tint(.black)
                } else {
                    Image(systemName: "play.fill")
                        .font(.system(size: diameter * 0.36, weight: .bold))
                        .foregroundStyle(.black)
                        .offset(x: diameter * 0.03)
                }
            }
            .frame(width: diameter, height: diameter)
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// The top of a playlist, album, artist, or mix page.
struct DetailHeader<Artwork: View, Details: View>: View {
    let kind: String
    let title: String
    @ViewBuilder let artwork: Artwork
    @ViewBuilder let details: Details

    var body: some View {
        HStack(alignment: .bottom, spacing: 24) {
            artwork
                .shadow(color: .black.opacity(0.3), radius: 18, y: 8)
            VStack(alignment: .leading, spacing: 8) {
                Text(kind)
                    .font(.caption.weight(.semibold))
                Text(title)
                    .font(.system(size: 44, weight: .heavy, design: .rounded))
                    .lineLimit(2)
                    .minimumScaleFactor(0.5)
                details
                    .font(.callout)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 28)
        .padding(.top, 32)
        .padding(.bottom, 24)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            LinearGradient(
                colors: [AppTheme.accent.opacity(0.2), AppTheme.accent.opacity(0.04)],
                startPoint: .top,
                endPoint: .bottom
            )
        }
    }
}

/// The scrolling shell shared by detail pages: header, play row, then content.
struct DetailPage<Header: View, Actions: View, Content: View>: View {
    let title: String
    @ViewBuilder let header: Header
    @ViewBuilder let actions: Actions
    @ViewBuilder let content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                HStack(spacing: 18) { actions }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 18)
                content
                    .padding(.bottom, 28)
            }
        }
        .navigationTitle(title)
    }
}

/// Loading, error, and empty states sized to sit inside a scrolling detail page.
struct DetailPlaceholder<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content.frame(maxWidth: .infinity, minHeight: 260)
    }
}

/// Spotify's track table: hover a row to reveal its play button, double-click to play.
struct TrackTable: View {
    let tracks: [SpotifyTrack]
    var showsArtwork = true
    var showsAlbum = true
    var currentTrackURI: String?
    let onPlay: (SpotifyTrack, Int) -> Void

    var body: some View {
        LazyVStack(spacing: 2) {
            // Playlists may repeat a track, so rows are identified by position.
            ForEach(Array(tracks.enumerated()), id: \.offset) { index, track in
                TrackTableRow(
                    number: index + 1,
                    track: track,
                    showsArtwork: showsArtwork,
                    showsAlbum: showsAlbum,
                    isCurrent: track.uri == currentTrackURI
                ) { onPlay(track, index) }
            }
        }
        .padding(.horizontal, 18)
    }
}

private struct TrackTableRow: View {
    let number: Int
    let track: SpotifyTrack
    let showsArtwork: Bool
    let showsAlbum: Bool
    let isCurrent: Bool
    let onPlay: () -> Void

    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                if isHovering {
                    Button(action: onPlay) {
                        Image(systemName: "play.fill")
                    }
                    .buttonStyle(.plain)
                    .help("Play \(track.name)")
                } else {
                    Text("\(number)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(isCurrent ? AppTheme.accent : .secondary)
                }
            }
            .frame(width: 26, alignment: .trailing)

            if showsArtwork {
                ArtworkView(url: track.album?.images.artworkURL(forPointSize: 40), size: 40, cornerRadius: 4)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(track.name)
                    .fontWeight(.medium)
                    .foregroundStyle(isCurrent ? AppTheme.accent : .primary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    if track.explicit { ExplicitBadge() }
                    DetailLinks(artists: track.artists)
                        .font(.caption)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if showsAlbum {
                Group {
                    if let album = track.album {
                        DetailLinks(album: album)
                    } else {
                        Text("")
                    }
                }
                .font(.callout)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Text(track.durationMS.durationText)
                .font(.callout.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .trailing)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(
            isHovering ? Color.primary.opacity(0.07) : .clear,
            in: RoundedRectangle(cornerRadius: 6)
        )
        .contentShape(Rectangle())
        .onHover { isHovering = $0 }
        .simultaneousGesture(TapGesture(count: 2).onEnded(onPlay))
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Play", onPlay)
    }
}

struct ExplicitBadge: View {
    var body: some View {
        Text("E")
            .font(.caption2.bold())
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 3))
            .accessibilityLabel("Explicit")
    }
}

extension String {
    var nilIfBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension Array where Element == SpotifyTrack {
    /// "12 songs, 48 min" as on Spotify's album and playlist headers.
    var countAndDurationText: String {
        let songs = count == 1 ? "1 song" : "\(count) songs"
        let minutes = reduce(0) { $0 + $1.durationMS } / 60_000
        guard minutes > 0 else { return songs }
        let duration = minutes >= 60 ? "\(minutes / 60) hr \(minutes % 60) min" : "\(minutes) min"
        return "\(songs), \(duration)"
    }
}
