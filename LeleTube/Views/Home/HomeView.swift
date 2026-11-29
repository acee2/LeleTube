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
    @Published var category: HomeCategory = .all

    func select(_ c: HomeCategory) async {
        guard c != category else { return }
        category = c
        withAnimation(.lele) { videos = [] }
        if c == .all { fallbackSearch = nil; await load(force: true); return }
        loading = true
        defer { loading = false }
        do {
            let s = try await SearchResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.query: c.query])
            guard category == c else { return }
            fallbackSearch = s
            withAnimation(.lele) { videos = Self.dedupe(s.results.compactMap { $0 as? YTVideo }) }
        } catch { self.error = error.localizedDescription }
    }

    func load(force: Bool = false) async {
        if !force && !videos.isEmpty { return }
        category = .all
        fallbackSearch = nil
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
            if category == .all, var r = response, r.continuationToken != nil, fallbackSearch == nil {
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

enum HomeCategory: String, CaseIterable, Identifiable {
    case all, music, gaming, news, sport, podcast, live, cooking, tech
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .all: return "All"
        case .music: return "Music"
        case .gaming: return "Gaming"
        case .news: return "News"
        case .sport: return "Sport"
        case .podcast: return "Podcasts"
        case .live: return "Live"
        case .cooking: return "Cooking"
        case .tech: return "Tech"
        }
    }
    var query: String {
        let it = Locale.current.language.languageCode?.identifier == "it"
        switch self {
        case .all: return ""
        case .music: return it ? "musica nuove uscite" : "new music"
        case .gaming: return "gaming"
        case .news: return it ? "notizie oggi" : "news today"
        case .sport: return it ? "sport highlights" : "sports highlights"
        case .podcast: return "podcast"
        case .live: return it ? "diretta live ora" : "live now"
        case .cooking: return it ? "ricette cucina" : "cooking recipes"
        case .tech: return it ? "tecnologia recensioni" : "tech reviews"
        }
    }
}

struct CategoryChips: View {
    let selected: HomeCategory
    let onSelect: (HomeCategory) -> Void
    @Namespace private var ns

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(HomeCategory.allCases) { c in
                    Button {
                        Haptics.tap()
                        onSelect(c)
                    } label: {
                        Text(c.title)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 16)
                            .padding(.vertical, 9)
                            .foregroundStyle(selected == c ? Color.black : Color.white)
                            .background {
                                if selected == c {
                                    Capsule().fill(Color.white).matchedGeometryEffect(id: "chip", in: ns)
                                }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.pressable)
                    .glassCapsule(interactive: true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .animation(.lele, value: selected)
        }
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
                LazyVStack(spacing: 0, pinnedViews: []) {
                    CategoryChips(selected: vm.category) { c in Task { await vm.select(c) } }
                        .padding(.bottom, 8)
                    if vm.loading && vm.videos.isEmpty {
                        SkeletonFeed()
                    } else if let err = vm.error, vm.videos.isEmpty {
                        ErrorView(message: err) { Task { await vm.load(force: true) } }
                    }
                    ForEach(vm.videos, id: \.videoId) { v in
                        NavigationLink(value: Route.video(v)) {
                            VideoCard(video: v)
                        }
                        .buttonStyle(.pressable)
                        .simultaneousGesture(TapGesture().onEnded { StreamService.prefetch(v.videoId) })
                        .transition(.opacity.combined(with: .offset(y: 12)))
                        .task { await vm.loadMoreIfNeeded(current: v) }
                    }
                }
                .animation(.lele, value: vm.videos.count)
            }
            .background(LeleBackground())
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
