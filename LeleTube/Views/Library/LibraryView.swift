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
    @EnvironmentObject var queue: QueueStore
    @StateObject private var vm = LibraryViewModel()
    @State private var showLogin = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    profileCard
                    VStack(spacing: 0) {
                        NavigationLink { DownloadsView() } label: {
                            LibraryRow(icon: "arrow.down.circle.fill", title: "Downloads",
                                       trailing: downloads.items.isEmpty ? nil : "\(downloads.items.count)",
                                       busy: !downloads.active.isEmpty)
                        }
                        if app.isLoggedIn {
                            Divider().padding(.leading, 56)
                            NavigationLink { MyVideosView() } label: {
                                LibraryRow(icon: "play.rectangle.on.rectangle.fill", title: "Your videos")
                            }
                            Divider().padding(.leading, 56)
                            NavigationLink { QueueView() } label: {
                                LibraryRow(icon: "text.line.first.and.arrowtriangle.forward", title: "Queue",
                                           trailing: queue.videos.isEmpty ? nil : "\(queue.videos.count)")
                            }
                            Divider().padding(.leading, 56)
                            NavigationLink { HistoryView() } label: { LibraryRow(icon: "clock.arrow.circlepath", title: "History") }
                            Divider().padding(.leading, 56)
                            NavigationLink(value: Route.playlist(id: "VLWL", title: String(localized: "Watch later"))) {
                                LibraryRow(icon: "clock.fill", title: "Watch later")
                            }
                            Divider().padding(.leading, 56)
                            NavigationLink(value: Route.playlist(id: "VLLL", title: String(localized: "Liked videos"))) {
                                LibraryRow(icon: "hand.thumbsup.fill", title: "Liked videos")
                            }
                        }
                    }
                    .buttonStyle(.pressable)
                    .glassCard()

                    if app.isLoggedIn && !vm.playlists.isEmpty {
                        Text("Playlists")
                            .font(.system(.title3, design: .rounded).weight(.bold))
                            .padding(.horizontal, 4)
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(vm.playlists, id: \.playlistId) { p in
                                    NavigationLink(value: Route.playlist(id: p.playlistId, title: p.title)) {
                                        VStack(alignment: .leading, spacing: 6) {
                                            Thumb(url: p.thumbnails.best)
                                                .frame(width: 168, height: 94)
                                                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                            Text(p.title ?? "").font(.footnote.weight(.semibold)).lineLimit(1)
                                            Text(p.videoCount ?? "").font(.caption2).foregroundStyle(.secondary)
                                        }
                                        .frame(width: 168, alignment: .leading)
                                    }
                                    .buttonStyle(.pressable)
                                }
                            }
                            .padding(.horizontal, 4)
                        }
                    }

                    VStack(spacing: 0) {
                        NavigationLink { SettingsView() } label: { LibraryRow(icon: "gearshape.fill", title: "Settings") }
                            .buttonStyle(.pressable)
                        if app.isLoggedIn {
                            Divider().padding(.leading, 56)
                            Button(role: .destructive) {
                                Haptics.tap()
                                app.logout()
                            } label: {
                                LibraryRow(icon: "rectangle.portrait.and.arrow.right", title: "Sign out", tint: .red)
                            }
                            .buttonStyle(.pressable)
                        }
                    }
                    .glassCard()
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 100)
            }
            .background(LeleBackground())
            .refreshable { await vm.load(force: true); await app.refreshAccount() }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { LeleTopBar() }
            .leleRoutes()
            .sheet(isPresented: $showLogin) { LoginView() }
        }
        .task { await vm.load() }
        .onChange(of: app.isLoggedIn) { _ in Task { await vm.load(force: true) } }
    }

    @ViewBuilder private var profileCard: some View {
        if app.isLoggedIn {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    Avatar(url: app.accountAvatar, size: 68)
                        .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(app.accountName ?? String(localized: "Signed in"))
                            .font(.system(.title2, design: .rounded).weight(.bold))
                        if let h = app.accountHandle { Text(h).font(.subheadline).foregroundStyle(.secondary) }
                    }
                    Spacer(minLength: 0)
                }
                if let id = app.accountChannelId {
                    NavigationLink(value: Route.channel(id: id, name: app.accountName)) {
                        Label("Your channel", systemImage: "person.crop.square.fill")
                            .font(.subheadline.weight(.bold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .foregroundStyle(.black)
                            .background(Color.white, in: Capsule())
                    }
                    .buttonStyle(.pressable)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Looking for your channel…").font(.caption).foregroundStyle(.secondary)
                    }
                    .task { await app.refreshAccount() }
                }
            }
            .padding(16)
            .glassCard(radius: 26)
        } else {
            Button {
                Haptics.tap()
                showLogin = true
            } label: {
                HStack(spacing: 14) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 54))
                        .foregroundStyle(.white.opacity(0.7))
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Sign in").font(.system(.title2, design: .rounded).weight(.bold))
                        Text("Subscriptions, history, likes and playlists").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").foregroundStyle(.secondary)
                }
                .padding(16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .foregroundStyle(.primary)
            .glassCard(radius: 26)
        }
    }
}

struct LibraryRow: View {
    let icon: String
    let title: LocalizedStringKey
    var trailing: String? = nil
    var busy = false
    var tint: Color = .white

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .frame(width: 26)
                .foregroundStyle(tint)
            Text(title).font(.body.weight(.medium)).foregroundStyle(tint)
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            if let trailing { Text(trailing).foregroundStyle(.secondary) }
            Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 15)
        .contentShape(Rectangle())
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
                            .buttonStyle(.pressable)
                    }
                    if bi == vm.blocks.count - 1 {
                        Color.clear.frame(height: 1).task { await vm.loadMore() }
                    }
                }
            }
        }
        .background(LeleBackground())
        .navigationTitle("History")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
    }
}
