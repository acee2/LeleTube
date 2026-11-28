import SwiftUI
import AVKit
import YouTubeKit

@MainActor
final class WatchViewModel: ObservableObject {
    let video: YTVideo
    @Published var info: MoreVideoInfosResponse?
    @Published var related: [any YTSearchResult] = []
    @Published var likeStatus: YTLikeStatus?
    @Published var subscribed: Bool?
    @Published var infoError: String?
    private var loadingMoreRelated = false

    init(video: YTVideo) { self.video = video }

    func load() async {
        guard info == nil else { return }
        do {
            let i = try await video.fetchMoreInfosThrowing(youtubeModel: AppState.shared.model)
            info = i
            related = i.recommendedVideos
            likeStatus = i.authenticatedInfos?.likeStatus
            subscribed = i.authenticatedInfos?.subscriptionStatus
        } catch {
            infoError = error.localizedDescription
        }
    }

    func loadMoreRelated(index: Int) async {
        guard !loadingMoreRelated, index >= related.count - 3, var i = info, i.recommendedVideosContinuationToken != nil else { return }
        loadingMoreRelated = true
        defer { loadingMoreRelated = false }
        if let c = try? await i.getRecommendedVideosContinationThrowing(youtubeModel: AppState.shared.model) {
            i.mergeRecommendedVideosContination(c)
            info = i
            related.append(contentsOf: c.results)
        }
    }

    var nextVideo: YTVideo? { related.compactMap { $0 as? YTVideo }.first }

    func toggleLike() async {
        let m = AppState.shared.model
        if likeStatus == .liked {
            if (try? await video.removeLikeFromVideoThrowing(youtubeModel: m)) != nil { likeStatus = .nothing }
        } else {
            if (try? await video.likeVideoThrowing(youtubeModel: m)) != nil { likeStatus = .liked }
        }
    }

    func toggleDislike() async {
        let m = AppState.shared.model
        if likeStatus == .disliked {
            if (try? await video.removeLikeFromVideoThrowing(youtubeModel: m)) != nil { likeStatus = .nothing }
        } else {
            if (try? await video.dislikeVideoThrowing(youtubeModel: m)) != nil { likeStatus = .disliked }
        }
    }

    func toggleSubscribe() async {
        guard let channel = info?.channel ?? video.channel.map({ YTChannel(name: $0.name, channelId: $0.channelId) }) else { return }
        let m = AppState.shared.model
        if subscribed == true {
            if (try? await channel.unsubscribeThrowing(youtubeModel: m)) != nil { subscribed = false }
        } else {
            if (try? await channel.subscribeThrowing(youtubeModel: m)) != nil { subscribed = true }
        }
    }
}

struct WatchView: View {
    let video: YTVideo
    @StateObject private var vm: WatchViewModel
    @EnvironmentObject var app: AppState
    @EnvironmentObject var player: PlayerController
    @State private var showDescription = false
    @State private var showComments = false
    @State private var showDownload = false
    @State private var showSave = false
    @State private var showQuality = false
    @State private var showLoginAlert = false
    @State private var autoNext: YTVideo?

    init(video: YTVideo) {
        self.video = video
        _vm = StateObject(wrappedValue: WatchViewModel(video: video))
    }

    private var title: String { vm.info?.videoTitle ?? video.title ?? "" }
    private var channelName: String { vm.info?.channel?.name ?? video.channel?.name ?? "" }
    private var channelId: String? { vm.info?.channel?.channelId ?? video.channel?.channelId }

    var body: some View {
        VStack(spacing: 0) {
            playerArea
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    header
                    actionsBar
                    channelBar
                    commentsTeaser
                    Divider().padding(.vertical, 6)
                    ForEach(Array(vm.related.enumerated()), id: \.offset) { i, r in
                        ResultLink(result: r)
                            .task { await vm.loadMoreRelated(index: i) }
                    }
                    if vm.info == nil && vm.infoError == nil { LoadingView() }
                }
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task {
            await player.load(videoId: video.videoId, title: video.title ?? "", author: video.channel?.name ?? "", artwork: video.bestThumbnail, startAt: Double(video.startTime ?? 0))
        }
        .task { await vm.load() }
        .onDisappear { player.watchScreens -= 1 }
        .onAppear {
            player.watchScreens += 1
            player.currentVideo = video
            player.onFinished = {
                if Prefs.autoplay, let next = vm.nextVideo { autoNext = next }
            }
        }
        .navigationDestination(isPresented: Binding(get: { autoNext != nil }, set: { if !$0 { autoNext = nil } })) {
            if let next = autoNext { WatchView(video: next) }
        }
        .sheet(isPresented: $showDescription) {
            DescriptionSheet(info: vm.info, title: title)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showComments) {
            CommentsSheet(token: vm.info?.commentsContinuationToken, count: vm.info?.commentsCount)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showDownload) {
            DownloadSheet(video: video, title: title, channel: channelName)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showSave) {
            SaveToPlaylistSheet(video: video)
                .presentationDetents([.medium, .large])
        }
        .confirmationDialog("Quality", isPresented: $showQuality, titleVisibility: .visible) {
            ForEach(player.resolved?.qualities ?? []) { q in
                Button(q.label + (q.id == player.currentQuality?.id ? " ✓" : "")) {
                    Task { await player.select(quality: q) }
                }
            }
        }
        .alert("Sign in required", isPresented: $showLoginAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Sign in from the “You” tab to like, subscribe, comment and save.")
        }
    }

    // MARK: Player

    private var playerArea: some View {
        ZStack {
            Color.black
            if player.currentVideoId == video.videoId {
                PlayerView(player: player.player)
            }
            if player.isLoading {
                ProgressView().tint(.white)
            }
            if let err = player.errorMessage {
                VStack(spacing: 8) {
                    Text(err).font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white)
                    Button("Retry") { Task { await player.retry() } }
                        .buttonStyle(.borderedProminent)
                }
                .padding()
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    // MARK: Info

    private var header: some View {
        Button { showDescription = true } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.title3.weight(.bold))
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)
                HStack(spacing: 6) {
                    Text(vm.info?.viewsCount.shortViewsCount ?? video.viewCount ?? "")
                    Text(vm.info?.timePosted.relativePostedDate ?? video.timePosted ?? "")
                    Text("...more").fontWeight(.semibold).foregroundStyle(.primary)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
        }
        .buttonStyle(.plain)
    }

    private var channelBar: some View {
        HStack(spacing: 10) {
            if let id = channelId {
                NavigationLink(value: Route.channel(id: id, name: channelName)) {
                    HStack(spacing: 10) {
                        Avatar(url: vm.info?.channel?.thumbnails.smallest ?? video.channel?.thumbnails.smallest, size: 38)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channelName).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if let subs = vm.info?.channel?.subscriberCount {
                                Text(subs).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
            }
            Spacer()
            Button {
                guard app.isLoggedIn else { showLoginAlert = true; return }
                Task { await vm.toggleSubscribe() }
            } label: {
                Text(vm.subscribed == true ? "Subscribed" : "Subscribe")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 16).padding(.vertical, 8)
                    .background(vm.subscribed == true ? Color.white.opacity(0.12) : Color.white, in: Capsule())
                    .foregroundStyle(vm.subscribed == true ? Color.white : Color.black)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var actionsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    Button {
                        guard app.isLoggedIn else { showLoginAlert = true; return }
                        Task { await vm.toggleLike() }
                    } label: {
                        Label(vm.info?.likesCount.defaultState ?? "", systemImage: vm.likeStatus == .liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .padding(.leading, 14).padding(.trailing, 10).padding(.vertical, 8)
                    }
                    Divider().frame(height: 20)
                    Button {
                        guard app.isLoggedIn else { showLoginAlert = true; return }
                        Task { await vm.toggleDislike() }
                    } label: {
                        Image(systemName: vm.likeStatus == .disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                            .padding(.leading, 10).padding(.trailing, 14).padding(.vertical, 8)
                    }
                }
                .background(Color.white.opacity(0.12), in: Capsule())

                Chip(title: "Download", icon: "arrow.down.circle.fill", highlighted: true) { showDownload = true }
                ShareLink(item: URL(string: "https://youtu.be/\(video.videoId)")!) {
                    Label("Share", systemImage: "arrowshape.turn.up.right")
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                Chip(title: "Save", icon: "bookmark") {
                    guard app.isLoggedIn else { showLoginAlert = true; return }
                    showSave = true
                }
                if !(player.resolved?.qualities.isEmpty ?? true) {
                    Chip(title: LocalizedStringKey(player.currentQuality?.label ?? "Quality"), icon: "slider.horizontal.3") { showQuality = true }
                }
                Menu {
                    ForEach([0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0], id: \.self) { r in
                        Button(String(format: "%gx", r) + (Float(r) == player.rate ? " ✓" : "")) { player.setRate(Float(r)) }
                    }
                } label: {
                    Label(String(format: "%gx", player.rate), systemImage: "speedometer")
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
            }
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
        }
    }

    private var commentsTeaser: some View {
        Button { showComments = true } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Comments").font(.subheadline.weight(.semibold))
                    Text(vm.info?.commentsCount ?? "").font(.subheadline).foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(.secondary)
                }
                if let teaser = vm.info?.teaserComment.teaserText {
                    HStack(alignment: .top, spacing: 8) {
                        Avatar(url: vm.info?.teaserComment.avatar?.smallest, size: 24)
                        Text(teaser).font(.footnote).lineLimit(2).multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(12)
            .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12)
            .padding(.top, 4)
        }
        .buttonStyle(.plain)
    }
}

struct Chip: View {
    let title: LocalizedStringKey
    let icon: String
    var highlighted = false
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(highlighted ? Color.accentColor : Color.white.opacity(0.12), in: Capsule())
                .foregroundStyle(.white)
        }
    }
}

// MARK: - Description

struct DescriptionSheet: View {
    let info: MoreVideoInfosResponse?
    let title: String
    @EnvironmentObject var player: PlayerController
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(title).font(.headline)
                    HStack(spacing: 24) {
                        stat(info?.likesCount.defaultState, "Likes")
                        stat(info?.viewsCount.fullViewsCount ?? info?.viewsCount.shortViewsCount, "Views")
                        stat(info?.timePosted.postedDate, "Date")
                    }
                    if let chapters = info?.chapters, !chapters.isEmpty {
                        Text("Chapters").font(.subheadline.weight(.semibold))
                        ForEach(Array(chapters.enumerated()), id: \.offset) { _, c in
                            Button {
                                if let s = c.startTimeSeconds { player.seek(to: s); dismiss() }
                            } label: {
                                HStack {
                                    Text(c.timeDescriptions.shortTimeDescription ?? "").monospacedDigit().foregroundStyle(Color.accentColor)
                                    Text(c.title ?? "").foregroundStyle(.primary)
                                    Spacer()
                                }
                            }
                        }
                    }
                    descriptionText
                }
                .padding()
            }
            .navigationTitle("Description")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
    }

    private func stat(_ value: String?, _ label: LocalizedStringKey) -> some View {
        VStack(alignment: .leading) {
            Text(value ?? "–").font(.subheadline.weight(.bold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var descriptionText: some View {
        if let parts = info?.videoDescription {
            parts.reduce(Text("")) { acc, part in
                let t = Text(part.text ?? "")
                switch part.role {
                case .link, .chapter, .channel, .video, .playlist: return acc + t.foregroundColor(.accentColor)
                default: return acc + t
                }
            }
            .font(.subheadline)
            .textSelection(.enabled)
        }
    }
}

// MARK: - Save to playlist

struct SaveToPlaylistSheet: View {
    let video: YTVideo
    @Environment(\.dismiss) private var dismiss
    @State private var items: [(playlist: YTPlaylist, inside: Bool)] = []
    @State private var loading = true
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                if loading { LoadingView() }
                if let error { Text(error).foregroundStyle(.secondary) }
                ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                    Button {
                        Task { await toggle(i) }
                    } label: {
                        HStack {
                            Image(systemName: item.inside ? "checkmark.square.fill" : "square")
                                .foregroundStyle(item.inside ? Color.accentColor : .secondary)
                            Text(item.playlist.title ?? "")
                            Spacer()
                        }
                    }
                    .foregroundStyle(.primary)
                }
            }
            .navigationTitle("Save to…")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
        .task {
            do {
                let r = try await video.fetchAllPossibleHostPlaylistsThrowing(youtubeModel: AppState.shared.model)
                items = r.playlistsAndStatus.map { ($0.playlist, $0.isVideoPresentInside) }
            } catch { self.error = error.localizedDescription }
            loading = false
        }
    }

    private func toggle(_ i: Int) async {
        let item = items[i]
        var id = item.playlist.playlistId
        if id.hasPrefix("VL") { id.removeFirst(2) }
        let m = AppState.shared.model
        do {
            if item.inside {
                _ = try await RemoveVideoByIdFromPlaylistResponse.sendThrowingRequest(youtubeModel: m, data: [.movingVideoId: video.videoId, .browseId: id])
            } else {
                _ = try await AddVideoToPlaylistResponse.sendThrowingRequest(youtubeModel: m, data: [.movingVideoId: video.videoId, .browseId: id])
            }
            items[i].inside.toggle()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
