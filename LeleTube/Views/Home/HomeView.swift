import SwiftUI
import YouTubeKit

@MainActor
final class HomeViewModel: ObservableObject {
    @Published var videos: [YTVideo] = []
    @Published var error: String?
    @Published var loading = false
    private var response: HomeScreenResponse?
    private var loadingMore = false
    private var fallbackSearch: SearchResponse?

    func load(force: Bool = false) async {
        if !force && !videos.isEmpty { return }
        loading = true
        error = nil
        let model = AppState.shared.model
        do {
            let r = try await HomeScreenResponse.sendThrowingRequest(youtubeModel: model, data: [:])
            response = r
            if let vd = r.visitorData, model.visitorData.isEmpty { model.visitorData = vd }
            videos = Self.dedupe(r.results)
            if videos.isEmpty {
                // Logged out (or history paused): YouTube serves an empty home. Fall back to popular videos.
                let q = Locale.current.language.languageCode?.identifier == "it" ? "video di tendenza oggi" : "trending videos today"
                let s = try await SearchResponse.sendThrowingRequest(youtubeModel: model, data: [.query: q])
                fallbackSearch = s
                videos = Self.dedupe(s.results.compactMap { $0 as? YTVideo })
            }
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func loadMoreIfNeeded(current: YTVideo) async {
        guard !loadingMore, videos.suffix(4).contains(where: { $0.videoId == current.videoId }) else { return }
        loadingMore = true
        defer { loadingMore = false }
        let model = AppState.shared.model
        do {
            if var r = response, r.continuationToken != nil, fallbackSearch == nil {
                let c = try await r.fetchContinuationThrowing(youtubeModel: model)
                r.mergeContinuation(c)
                response = r
                videos = Self.dedupe(videos + c.results)
            } else if var s = fallbackSearch, s.continuationToken != nil {
                let c = try await s.fetchContinuationThrowing(youtubeModel: model)
                s.mergeContinuation(c)
                fallbackSearch = s
                videos = Self.dedupe(videos + c.results.compactMap { $0 as? YTVideo })
            }
        } catch {}
    }

    static func dedupe(_ list: [YTVideo]) -> [YTVideo] {
        var seen = Set<String>()
        return list.filter { seen.insert($0.videoId).inserted }
    }
}

struct HomeView: View {
    @StateObject private var vm = HomeViewModel()
    @EnvironmentObject var app: AppState
    @State private var path = NavigationPath()
    @State private var showSearch = false

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVStack(spacing: 0) {
                    if vm.loading && vm.videos.isEmpty {
                        LoadingView()
                    } else if let err = vm.error, vm.videos.isEmpty {
                        ErrorView(message: err) { Task { await vm.load(force: true) } }
                    }
                    ForEach(vm.videos, id: \.videoId) { v in
                        NavigationLink(value: Route.video(v)) {
                            VideoCard(video: v)
                        }
                        .buttonStyle(.plain)
                        .task { await vm.loadMoreIfNeeded(current: v) }
                    }
                }
            }
            .refreshable { await vm.load(force: true) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { LeleTopBar(showSearch: $showSearch) }
            .navigationDestination(isPresented: $showSearch) { SearchView() }
            .leleRoutes()
        }
        .task { await vm.load() }
        .onChange(of: app.isLoggedIn) { _ in Task { await vm.load(force: true) } }
    }
}
