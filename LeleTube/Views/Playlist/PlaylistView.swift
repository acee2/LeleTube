import SwiftUI
import YouTubeKit

@MainActor
final class PlaylistViewModel: ObservableObject {
    let playlistId: String
    @Published var response: PlaylistInfosResponse?
    @Published var videos: [YTVideo] = []
    @Published var error: String?
    private var loadingMore = false

    init(playlistId: String) { self.playlistId = playlistId }

    func load() async {
        guard response == nil else { return }
        let id = playlistId.hasPrefix("VL") ? playlistId : "VL" + playlistId
        do {
            let r = try await PlaylistInfosResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.browseId: id])
            response = r
            videos = r.results
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadMore(index: Int) async {
        guard !loadingMore, index >= videos.count - 4, var r = response, r.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await r.fetchContinuationThrowing(youtubeModel: AppState.shared.model) {
            r.mergeWithContinuation(c)
            response = r
            videos = r.results
        }
    }
}

struct PlaylistView: View {
    let playlistId: String
    let title: String?
    @StateObject private var vm: PlaylistViewModel

    init(playlistId: String, title: String?) {
        self.playlistId = playlistId
        self.title = title
        _vm = StateObject(wrappedValue: PlaylistViewModel(playlistId: playlistId))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    Thumb(url: vm.response?.thumbnails.best ?? vm.videos.first?.bestThumbnail)
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .shadow(color: .black.opacity(0.4), radius: 18, y: 10)
                    Text(vm.response?.title ?? title ?? "")
                        .font(.title2.weight(.bold))
                    Text([vm.response?.channel.first?.name, vm.response?.videoCount, vm.response?.viewCount].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if let d = vm.response?.playlistDescription, !d.isEmpty {
                        Text(d).font(.footnote).foregroundStyle(.secondary).lineLimit(3)
                    }
                    if let first = vm.videos.first {
                        NavigationLink(value: Route.video(first)) {
                            Label("Play all", systemImage: "play.fill")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.white, in: Capsule())
                                .foregroundStyle(.black)
                        }
                        .buttonStyle(.pressable)
                    }
                }
                .padding(16)

                if vm.response == nil && vm.error == nil { LoadingView() }
                if let e = vm.error { ErrorView(message: e) { vm.error = nil; Task { await vm.load() } } }
                ForEach(Array(vm.videos.enumerated()), id: \.offset) { i, v in
                    NavigationLink(value: Route.video(v)) { VideoRow(video: v) }
                        .buttonStyle(.pressable)
                        .task { await vm.loadMore(index: i) }
                }
            }
        }
        .background(ZStack { LeleBackground(); AmbientGlow(url: vm.response?.thumbnails.best ?? vm.videos.first?.bestThumbnail) })
        .navigationTitle(vm.response?.title ?? title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
    }
}
