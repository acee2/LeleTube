import SwiftUI
import YouTubeKit

@MainActor
final class LibraryViewModel: ObservableObject {
    @Published var library: AccountLibraryResponse?
    @Published var playlists: [YTPlaylist] = []
    @Published var error: String?

    func load(force: Bool = false) async {
        guard AppState.shared.isLoggedIn else { library = nil; playlists = []; return }
        if !force && library != nil { return }
        let m = AppState.shared.model
        do {
            library = try await AccountLibraryResponse.sendThrowingRequest(youtubeModel: m, data: [:])
        } catch { self.error = error.localizedDescription }
        if let p = try? await AccountPlaylistsResponse.sendThrowingRequest(youtubeModel: m, data: [:]) {
            playlists = p.results
        }
    }
}

struct LibraryView: View {
    @EnvironmentObject var app: AppState
    @EnvironmentObject var downloads: DownloadManager
    @StateObject private var vm = LibraryViewModel()
    @State private var showLogin = false
    @State private var showSearch = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if app.isLoggedIn {
                        HStack(spacing: 14) {
                            Avatar(url: app.accountAvatar, size: 64)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.accountName ?? String(localized: "Signed in")).font(.title3.weight(.bold))
                                if let h = app.accountHandle { Text(h).font(.caption).foregroundStyle(.secondary) }
                            }
                        }
                        .padding(.vertical, 4)
                    } else {
                        Button {
                            showLogin = true
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "person.crop.circle.fill").font(.system(size: 52)).foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("Sign in").font(.title3.weight(.bold))
                                    Text("Subscriptions, history, likes and playlists").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }

                Section {
                    NavigationLink {
                        DownloadsView()
                    } label: {
                        Label {
                            HStack {
                                Text("Downloads")
                                Spacer()
                                if !downloads.active.isEmpty {
                                    ProgressView().controlSize(.small)
                                }
                                Text("\(downloads.items.count)").foregroundStyle(.secondary)
                            }
                        } icon: { Image(systemName: "arrow.down.circle.fill") }
                    }
                    if app.isLoggedIn {
                        NavigationLink { HistoryView() } label: { Label("History", systemImage: "clock.arrow.circlepath") }
                        NavigationLink(value: Route.playlist(id: "VLWL", title: String(localized: "Watch later"))) {
                            Label("Watch later", systemImage: "clock")
                        }
                        NavigationLink(value: Route.playlist(id: "VLLL", title: String(localized: "Liked videos"))) {
                            Label("Liked videos", systemImage: "hand.thumbsup")
                        }
                    }
                }

                if app.isLoggedIn && !vm.playlists.isEmpty {
                    Section("Playlists") {
                        ForEach(vm.playlists, id: \.playlistId) { p in
                            NavigationLink(value: Route.playlist(id: p.playlistId, title: p.title)) {
                                HStack(spacing: 12) {
                                    Thumb(url: p.thumbnails.best)
                                        .frame(width: 90, height: 50)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                    VStack(alignment: .leading) {
                                        Text(p.title ?? "").lineLimit(1)
                                        Text(p.videoCount ?? "").font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }

                Section {
                    NavigationLink { SettingsView() } label: { Label("Settings", systemImage: "gearshape") }
                    if app.isLoggedIn {
                        Button(role: .destructive) { app.logout() } label: {
                            Label("Sign out", systemImage: "rectangle.portrait.and.arrow.right")
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .refreshable { await vm.load(force: true); await app.refreshAccount() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { LeleTopBar(showSearch: $showSearch) }
            .navigationDestination(isPresented: $showSearch) { SearchView() }
            .leleRoutes()
            .sheet(isPresented: $showLogin) { LoginView() }
        }
        .task { await vm.load() }
        .onChange(of: app.isLoggedIn) { _ in Task { await vm.load(force: true) } }
    }
}

@MainActor
final class HistoryViewModel: ObservableObject {
    @Published var blocks: [HistoryResponse.HistoryBlock] = []
    @Published var error: String?
    @Published var loading = true
    private var response: HistoryResponse?
    private var loadingMore = false

    func load() async {
        do {
            let r = try await HistoryResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [:])
            response = r
            blocks = r.results
        } catch { self.error = error.localizedDescription }
        loading = false
    }

    func loadMore() async {
        guard !loadingMore, var r = response, r.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await r.fetchContinuationThrowing(youtubeModel: AppState.shared.model, useCookies: true) {
            r.mergeContinuation(c)
            response = r
            blocks = r.results
        }
    }
}

struct HistoryView: View {
    @StateObject private var vm = HistoryViewModel()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if vm.loading { LoadingView() }
                if let e = vm.error { ErrorView(message: e) }
                ForEach(Array(vm.blocks.enumerated()), id: \.offset) { bi, block in
                    Text(block.groupTitle)
                        .font(.headline)
                        .padding(.horizontal, 12)
                        .padding(.top, 14)
                        .padding(.bottom, 4)
                    ForEach(Array(block.videosArray.enumerated()), id: \.offset) { _, item in
                        NavigationLink(value: Route.video(item.video)) { VideoRow(video: item.video) }
                            .buttonStyle(.plain)
                    }
                    if bi == vm.blocks.count - 1 {
                        Color.clear.frame(height: 1).task { await vm.loadMore() }
                    }
                }
            }
        }
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
    }
}
