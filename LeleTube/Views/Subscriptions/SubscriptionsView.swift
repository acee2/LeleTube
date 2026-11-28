import SwiftUI
import YouTubeKit

@MainActor
final class SubscriptionsViewModel: ObservableObject {
    @Published var channels: [YTChannel] = []
    @Published var videos: [YTVideo] = []
    @Published var error: String?
    @Published var loading = false
    private var feed: AccountSubscriptionsFeedResponse?
    private var loadingMore = false

    func load(force: Bool = false) async {
        guard AppState.shared.isLoggedIn else { return }
        if !force && !videos.isEmpty { return }
        loading = true
        error = nil
        let m = AppState.shared.model
        async let feedReq = AccountSubscriptionsFeedResponse.sendThrowingRequest(youtubeModel: m, data: [:])
        async let subsReq = AccountSubscriptionsResponse.sendThrowingRequest(youtubeModel: m, data: [:])
        do {
            let f = try await feedReq
            feed = f
            videos = f.results
        } catch {
            self.error = error.localizedDescription
        }
        if let s = try? await subsReq { channels = s.results }
        loading = false
    }

    func loadMore(index: Int) async {
        guard !loadingMore, index >= videos.count - 4, var f = feed, f.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await f.fetchContinuationThrowing(youtubeModel: AppState.shared.model, useCookies: true) {
            f.mergeContinuation(c)
            feed = f
            videos.append(contentsOf: c.results)
        }
    }
}

struct SubscriptionsView: View {
    @StateObject private var vm = SubscriptionsViewModel()
    @EnvironmentObject var app: AppState
    @State private var showSearch = false

    var body: some View {
        NavigationStack {
            Group {
                if !app.isLoggedIn {
                    SignInPrompt(text: "Sign in to see the latest videos from the channels you follow.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            if !vm.channels.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 14) {
                                        ForEach(vm.channels, id: \.channelId) { c in
                                            NavigationLink(value: Route.channel(id: c.channelId, name: c.name)) {
                                                VStack(spacing: 4) {
                                                    Avatar(url: c.thumbnails.best, size: 58)
                                                    Text(c.name ?? "")
                                                        .font(.caption2)
                                                        .lineLimit(1)
                                                        .frame(width: 64)
                                                }
                                            }
                                            .buttonStyle(.plain)
                                        }
                                    }
                                    .padding(12)
                                }
                                Divider()
                            }
                            if vm.loading && vm.videos.isEmpty { LoadingView() }
                            if let e = vm.error, vm.videos.isEmpty { ErrorView(message: e) { Task { await vm.load(force: true) } } }
                            ForEach(Array(vm.videos.enumerated()), id: \.offset) { i, v in
                                NavigationLink(value: Route.video(v)) { VideoCard(video: v) }
                                    .buttonStyle(.plain)
                                    .task { await vm.loadMore(index: i) }
                            }
                        }
                    }
                    .refreshable { await vm.load(force: true) }
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { LeleTopBar(showSearch: $showSearch) }
            .navigationDestination(isPresented: $showSearch) { SearchView() }
            .leleRoutes()
        }
        .task { await vm.load() }
        .onChange(of: app.isLoggedIn) { _ in Task { await vm.load(force: true) } }
    }
}

struct SignInPrompt: View {
    let text: LocalizedStringKey
    @State private var showLogin = false
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 56))
                .foregroundStyle(.secondary)
            Text(text)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("Sign in") { showLogin = true }
                .buttonStyle(.borderedProminent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showLogin) { LoginView() }
    }
}
