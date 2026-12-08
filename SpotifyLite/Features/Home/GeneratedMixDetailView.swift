import SwiftUI

struct GeneratedMixDetailView: View {
    @ObservedObject var environment: AppEnvironment
    let mix: GeneratedMixPresentation

    var body: some View {
        DetailPage(title: mix.title) {
            DetailHeader(kind: "Made for this moment", title: mix.title) {
                MixArtwork(symbol: mix.symbol, size: 192, cornerRadius: 8, symbolSize: 64)
            } details: {
                VStack(alignment: .leading, spacing: 6) {
                    Text(mix.subtitle)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Text(mix.tracks.countAndDurationText)
                        .fontWeight(.medium)
                }
            }
        } actions: {
            PlayCircleButton(isBusy: environment.isStartingPlayback, help: "Play \(mix.title)") { playAll() }
                .disabled(mix.tracks.isEmpty || environment.isStartingPlayback)
        } content: {
            TrackTable(tracks: mix.tracks, currentTrackURI: environment.playback?.item?.uri) { track, index in
                environment.playLocally(.uris(mix.tracks.map(\.uri), offset: index), preview: track)
            }
        }
    }

    private func playAll() {
        guard let first = mix.tracks.first else { return }
        environment.playLocally(
            .uris(mix.tracks.map(\.uri)),
            preview: environment.playback?.shuffle == true ? nil : first
        )
    }
}
