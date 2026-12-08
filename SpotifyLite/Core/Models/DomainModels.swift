import Foundation

struct SpotifyUser: Codable, Sendable, Equatable {
    let id: String
    let displayName: String?
    let product: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
        case product
    }
}

struct SpotifyImage: Codable, Sendable, Equatable, Identifiable {
    let url: URL
    let width: Int?
    let height: Int?
    var id: URL { url }
}

extension Collection where Element == SpotifyImage {
    /// Selects the smallest Spotify-provided image that still fills the rendered artwork.
    /// Falling back to the largest image preserves quality when dimensions are unavailable.
    func artworkURL(forPointSize pointSize: CGFloat, displayScale: CGFloat = 2) -> URL? {
        // Spotify commonly jumps from 300 px to 640 px. A tiny undersize tolerance avoids
        // downloading and retaining more than 4x the pixels for 148–154 pt Retina tiles.
        let requiredPixels = Int(ceil(pointSize * displayScale * 0.95))
        let sizedImages = compactMap { image -> (image: SpotifyImage, edge: Int)? in
            guard let width = image.width, let height = image.height else { return nil }
            return (image, Swift.min(width, height))
        }

        if let match = sizedImages
            .filter({ $0.edge >= requiredPixels })
            .min(by: { $0.edge < $1.edge }) {
            return match.image.url
        }
        return sizedImages.max(by: { $0.edge < $1.edge })?.image.url ?? first?.url
    }
}

struct SpotifyArtist: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let uri: String?
    let images: [SpotifyImage]?
}

extension Collection where Element == SpotifyArtist {
    /// How every screen credits a track or album: "Artist One, Artist Two".
    var displayNames: String { map(\.name).joined(separator: ", ") }
}

struct SpotifyAlbumSummary: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let uri: String
    let artists: [SpotifyArtist]
    let images: [SpotifyImage]
    let releaseDate: String?
    /// `album`, `single`, or `compilation`.
    var albumType: String? = nil

    enum CodingKeys: String, CodingKey {
        case id, name, uri, artists, images
        case releaseDate = "release_date"
        case albumType = "album_type"
    }

    /// The release year for subtitles, from Spotify's `YYYY`, `YYYY-MM`, or `YYYY-MM-DD` date.
    var releaseYear: String? { releaseDate.map { String($0.prefix(4)) } }
}

struct SpotifyAlbumDetail: Sendable, Equatable {
    let album: SpotifyAlbumSummary
    /// Each track carries `album`, which Spotify omits inside an album response.
    let tracks: [SpotifyTrack]
}

/// An artist's own releases, newest first as Spotify orders them.
struct SpotifyArtistDiscography: Sendable, Equatable {
    var albums: [SpotifyAlbumSummary] = []
    var singles: [SpotifyAlbumSummary] = []
}

struct SpotifyTrack: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let uri: String
    let durationMS: Int
    let explicit: Bool
    let artists: [SpotifyArtist]
    let album: SpotifyAlbumSummary?

    enum CodingKeys: String, CodingKey {
        case id, name, uri, explicit, artists, album
        case durationMS = "duration_ms"
    }

    func withAlbum(_ album: SpotifyAlbumSummary) -> SpotifyTrack {
        SpotifyTrack(id: id, name: name, uri: uri, durationMS: durationMS, explicit: explicit, artists: artists, album: album)
    }
}

struct SpotifyPlaylistOwner: Codable, Sendable, Equatable {
    let id: String
    let displayName: String?

    enum CodingKeys: String, CodingKey {
        case id
        case displayName = "display_name"
    }
}

struct SpotifyPlaylistSummary: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let name: String
    let uri: String
    let description: String?
    let images: [SpotifyImage]
    let owner: SpotifyPlaylistOwner?
}

enum SpotifyPlaylistItemAccess: Sendable, Equatable {
    /// Spotify returned the playlist's items. An empty track list is a genuine empty playlist.
    case available
    /// Development Mode only exposes items for playlists the user owns or collaborates on.
    case restricted
}

struct SpotifyPlaylistDetail: Sendable, Equatable, Identifiable {
    let summary: SpotifyPlaylistSummary
    let tracks: [SpotifyTrack]
    let itemAccess: SpotifyPlaylistItemAccess

    var id: String { summary.id }
}

struct SpotifyDevice: Codable, Sendable, Equatable, Identifiable {
    let id: String?
    var isActive: Bool
    let isPrivateSession: Bool
    let isRestricted: Bool
    let name: String
    let type: String
    var volumePercent: Int?
    let supportsVolume: Bool?

    enum CodingKeys: String, CodingKey {
        case id, name, type
        case isActive = "is_active"
        case isPrivateSession = "is_private_session"
        case isRestricted = "is_restricted"
        case volumePercent = "volume_percent"
        case supportsVolume = "supports_volume"
    }
}

enum RepeatMode: String, Codable, Sendable, CaseIterable {
    case off
    case context
    case track

    /// The mode the repeat button cycles to: off → context → track → off.
    var next: RepeatMode {
        switch self {
        case .off: .context
        case .context: .track
        case .track: .off
        }
    }
}

struct PlaybackState: Sendable, Equatable {
    var item: SpotifyTrack?
    var progressMS: Int
    var isPlaying: Bool
    var device: SpotifyDevice?
    var shuffle: Bool
    var repeatMode: RepeatMode
    var contextURI: String? = nil

    /// What the player shows the instant a track is chosen, before Spotify confirms it:
    /// the track from the start, playing, on the previous device with its shuffle and repeat.
    static func preview(
        _ track: SpotifyTrack,
        preserving previous: PlaybackState?,
        contextURI: String? = nil
    ) -> PlaybackState {
        PlaybackState(
            item: track,
            progressMS: 0,
            isPlaying: true,
            device: previous?.device,
            shuffle: previous?.shuffle ?? false,
            repeatMode: previous?.repeatMode ?? .off,
            contextURI: contextURI
        )
    }
}

/// The newest entry in the account's listening history. Spotify records a track there only
/// after it has played for at least 30 seconds, so a track paused partway through may be
/// missing.
struct RecentlyPlayedTrack: Sendable, Equatable {
    let track: SpotifyTrack
    let playedAt: Date
    var contextURI: String? = nil
}

struct PlaybackQueue: Sendable, Equatable {
    let currentlyPlaying: SpotifyTrack?
    let upcoming: [SpotifyTrack]
}

enum SearchType: String, Sendable, CaseIterable, Hashable {
    case album, artist, playlist, track
}

struct SearchResults: Sendable, Equatable {
    var tracks: [SpotifyTrack] = []
    var albums: [SpotifyAlbumSummary] = []
    var artists: [SpotifyArtist] = []
    var playlists: [SpotifyPlaylistSummary] = []
}

enum PlayRequest: Sendable, Equatable {
    case uris([String], offset: Int? = nil, positionMS: Int? = nil)
    case context(uri: String, offsetURI: String? = nil, positionMS: Int? = nil)
    case resume
}

struct Page<Element: Sendable>: Sendable {
    let items: [Element]
    let next: URL?
}
