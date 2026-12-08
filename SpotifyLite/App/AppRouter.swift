import Foundation

enum AppDestination: String, CaseIterable, Identifiable {
    case home
    case library
    case search
    case settings

    var id: Self { self }
    var title: String { rawValue.capitalized }
    var systemImage: String {
        switch self {
        case .home: "house"
        case .library: "music.note.list"
        case .search: "magnifyingglass"
        case .settings: "gear"
        }
    }
}


/// A page pushed over the current sidebar destination, like Spotify's playlist, album, and
/// artist pages. Identity is the item's kind and ID, so pushing the same page twice is a no-op.
enum DetailRoute: Hashable {
    case playlist(SpotifyPlaylistSummary)
    case album(SpotifyAlbumSummary)
    case artist(SpotifyArtist)
    case generatedMix(GeneratedMixPresentation)

    private var key: String {
        switch self {
        case .playlist(let playlist): "playlist:\(playlist.id)"
        case .album(let album): "album:\(album.id)"
        case .artist(let artist): "artist:\(artist.id)"
        case .generatedMix(let mix): "mix:\(mix.id)"
        }
    }

    static func == (lhs: DetailRoute, rhs: DetailRoute) -> Bool { lhs.key == rhs.key }
    func hash(into hasher: inout Hasher) { hasher.combine(key) }
}
