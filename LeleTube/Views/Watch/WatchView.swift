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
    @Published var dislikes: Int?
    @Published var infoError: String?
    private var loadingMoreRelated = false

    init(video: YTVideo) { self.video = video }

    func load() async {
        guard info == nil else { return }
        Task {
            if let v = await DislikeService.votes(videoId: video.videoId), let d = v.dislikes {
                withAnimation(.lele) { dislikes = d }
            }
        }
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
    @State private var showTranscript = false
    @State private var showLoginAlert = false
    @State private var fullscreen = false
    @State private var showQueue = false
    @Namespace private var playerNS
    @EnvironmentObject var queue: QueueStore
    @State private var isVisible = false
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
                    channelBar
                    actionsBar
                    commentsTeaser
                    if !queue.videos.isEmpty {
                        HStack {
                            Text("Your queue").font(.system(.headline, design: .rounded))
                            Text("\(queue.videos.count)").foregroundStyle(.secondary)
                            Spacer()
                            Button("Edit") { showQueue = true }.font(.subheadline.weight(.semibold))
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 18)
                        ForEach(queue.videos.prefix(3), id: \.videoId) { v in
                            NavigationLink(value: Route.video(v)) { VideoRow(video: v) }
                                .buttonStyle(.pressable)
                        }
                    }
                    if !vm.related.isEmpty {
                        Text("Up next")
                            .font(.system(.headline, design: .rounded))
                            .padding(.horizontal, 16)
                            .padding(.top, 18)
                            .padding(.bottom, 4)
                    }
                    ForEach(Array(vm.related.enumerated()), id: \.offset) { i, r in
                        ResultLink(result: r)
                            .task { await vm.loadMoreRelated(index: i) }
                    }
                    if vm.info == nil && vm.infoError == nil { LoadingView() }
                }
                .animation(.lele, value: vm.info == nil)
            }
            .background(AmbientGlow(url: video.bestThumbnail))
        }
        .background(Color.black.ignoresSafeArea())
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .task {
            await player.load(videoId: video.videoId, title: video.title ?? "", author: video.channel?.name ?? "", artwork: video.bestThumbnail, startAt: Double(video.startTime ?? 0))
        }
        .task { await vm.load() }
        .onDisappear {
            player.watchScreens -= 1
            isVisible = false
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            // Rotate the phone → full screen; back to portrait → normal view.
            guard isVisible || fullscreen, player.currentVideoId == video.videoId else { return }
            let o = UIDevice.current.orientation
            if o.isLandscape, !fullscreen {
                enterFullscreen()
            } else if o == .portrait, fullscreen {
                exitFullscreen()
            }
        }
        .onAppear {
            isVisible = true
            player.watchScreens += 1
            player.currentVideo = video
            player.upNext = vm.related.compactMap { $0 as? YTVideo }
        }
        .onChange(of: vm.info == nil) { _ in
            guard player.currentVideoId == video.videoId else { return }
            player.chapters = (vm.info?.chapters ?? []).compactMap { c in
                guard let s = c.startTimeSeconds else { return nil }
                return PlayerChapter(start: Double(s), title: c.title ?? "")
            }
        }
        .onChange(of: vm.related.count) { _ in
            if isVisible, player.currentVideo?.videoId == video.videoId {
                player.upNext = vm.related.compactMap { $0 as? YTVideo }
            }
        }
        .onChange(of: player.currentVideo?.videoId) { newId in
            // "Next" from the player / lock screen / autoplay → show the new video's page.
            guard isVisible, let newId, newId != video.videoId, let v = player.currentVideo else { return }
            autoNext = v
        }
        .navigationDestination(isPresented: Binding(get: { autoNext != nil }, set: { if !$0 { autoNext = nil } })) {
            if let next = autoNext { WatchView(video: next) }
        }
        .overlay {
            if fullscreen {
                CleanPlayerView(player: player.player, controller: player, isFullscreen: true,
                                onToggleFullscreen: { exitFullscreen() },
                                onSwipeDown: { exitFullscreen() })
                    .matchedGeometryEffect(id: "player", in: playerNS)
                    .ignoresSafeArea()
                    .zIndex(10)
                    .transition(.identity)
            }
        }
        .toolbar(fullscreen ? .hidden : .visible, for: .navigationBar)
        .statusBarHidden(fullscreen)
        .persistentSystemOverlays(fullscreen ? .hidden : .automatic)
        .sheet(isPresented: $showDescription) {
            DescriptionSheet(info: vm.info, title: title)
                .presentationDetents([.medium, .large])
                .sheetGlass()
        }
        .sheet(isPresented: $showComments) {
            CommentsSheet(token: vm.info?.commentsContinuationToken, count: vm.info?.commentsCount)
                .presentationDetents([.medium, .large])
                .sheetGlass()
        }
        .sheet(isPresented: $showDownload) {
            DownloadSheet(video: video, title: title, channel: channelName)
                .presentationDetents([.medium, .large])
                .sheetGlass()
        }
        .sheet(isPresented: $showSave) {
            SaveToPlaylistSheet(video: video)
                .presentationDetents([.medium, .large])
                .sheetGlass()
        }
        .sheet(isPresented: $showQueue) {
            NavigationStack { QueueView() }
                .presentationDetents([.medium, .large])
                .sheetGlass()
        }
        .sheet(isPresented: $showTranscript) {
            TranscriptSheet(video: video, title: title)
                .presentationDetents([.medium, .large])
                .sheetGlass()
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
            if player.currentVideoId == video.videoId, !fullscreen {
                CleanPlayerView(player: player.player, controller: player,
                                onToggleFullscreen: { enterFullscreen() },
                                onSwipeUp: { enterFullscreen() })
                    .matchedGeometryEffect(id: "player", in: playerNS)
            } else {
                Thumb(url: video.bestThumbnail).opacity(0.6)
            }
            if let err = player.errorMessage {
                VStack(spacing: 10) {
                    Text(err).font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white)
                    Button {
                        Task { await player.retry() }
                    } label: {
                        Label("Retry", systemImage: "arrow.clockwise")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                    }
                    .buttonStyle(.pressable)
                    .glassCapsule(interactive: true)
                }
                .padding()
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
        .frame(maxWidth: .infinity)
    }

    // MARK: Full screen (animated: the player grows while the screen rotates)

    private func enterFullscreen() {
        guard !fullscreen else { return }
        Haptics.soft()
        withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) { fullscreen = true }
        Orientation.set(Orientation.landscapeMatchingDevice)
    }

    private func exitFullscreen() {
        guard fullscreen else { return }
        withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) { fullscreen = false }
        Orientation.set(.portrait)
    }

    // MARK: Info

    private var header: some View {
        Button {
            Haptics.tap()
            showDescription = true
        } label: {
            VStack(alignment: .leading, spacing: 7) {
                Text(title)
                    .font(.system(.title3, design: .rounded).weight(.bold))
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
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 6)
        }
        .buttonStyle(.pressable)
    }

    private var channelBar: some View {
        HStack(spacing: 10) {
            if let id = channelId {
                NavigationLink(value: Route.channel(id: id, name: channelName)) {
                    HStack(spacing: 10) {
                        Avatar(url: vm.info?.channel?.thumbnails.smallest ?? video.channel?.thumbnails.smallest, size: 40)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(channelName).font(.subheadline.weight(.semibold)).lineLimit(1)
                            if let subs = vm.info?.channel?.subscriberCount {
                                Text(subs).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.pressable)
            }
            Spacer()
            SubscribeButton(subscribed: vm.subscribed == true) {
                guard app.isLoggedIn else { showLoginAlert = true; return }
                Task { await vm.toggleSubscribe() }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private var actionsBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    Button {
                        guard app.isLoggedIn else { showLoginAlert = true; return }
                        Haptics.soft()
                        Task { await vm.toggleLike() }
                    } label: {
                        Label(vm.info?.likesCount.defaultState ?? "", systemImage: vm.likeStatus == .liked ? "hand.thumbsup.fill" : "hand.thumbsup")
                            .padding(.leading, 15).padding(.trailing, 11).padding(.vertical, 10)
                    }
                    Rectangle().fill(.white.opacity(0.2)).frame(width: 0.7, height: 18)
                    Button {
                        guard app.isLoggedIn else { showLoginAlert = true; return }
                        Haptics.soft()
                        Task { await vm.toggleDislike() }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: vm.likeStatus == .disliked ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                            if let d = vm.dislikes { Text(DislikeService.short(d)).transition(.opacity) }
                        }
                        .padding(.leading, 11).padding(.trailing, 15).padding(.vertical, 10)
                    }
                }
                .buttonStyle(.pressable)
                .glassCapsule(interactive: true)

                Chip(title: "Download", icon: "arrow.down.circle.fill", highlighted: true) { showDownload = true }
                Chip(title: "Transcript", icon: "text.quote") { showTranscript = true }
                Chip(title: queue.contains(video) ? "In queue" : "Add to queue",
                     icon: queue.contains(video) ? "text.badge.checkmark" : "text.badge.plus") {
                    if queue.contains(video) { showQueue = true } else { queue.add(video) }
                }
                ShareLink(item: URL(string: "https://youtu.be/\(video.videoId)")!) {
                    Label("Share", systemImage: "arrowshape.turn.up.right")
                        .padding(.horizontal, 15).padding(.vertical, 10)
                }
                .buttonStyle(.pressable)
                .glassCapsule(interactive: true)
                Chip(title: "Save", icon: "bookmark") {
                    guard app.isLoggedIn else { showLoginAlert = true; return }
                    showSave = true
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private var commentsTeaser: some View {
        Button {
            Haptics.tap()
            showComments = true
        } label: {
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
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCard(radius: 20)
            .padding(.horizontal, 16)
            .padding(.top, 8)
        }
        .buttonStyle(.pressable)
    }
}

struct SubscribeButton: View {
    let subscribed: Bool
    let action: () -> Void
    var body: some View {
        Button {
            Haptics.soft()
            action()
        } label: {
            HStack(spacing: 6) {
                if subscribed { Image(systemName: "bell.fill").transition(.scale.combined(with: .opacity)) }
                Text(subscribed ? "Subscribed" : "Subscribe")
            }
            .font(.subheadline.weight(.bold))
            .padding(.horizontal, 18).padding(.vertical, 10)
            .foregroundStyle(subscribed ? Color.white : Color.black)
            .background(subscribed ? Color.clear : Color.white, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .glassCapsule(interactive: true)
        .animation(.lele, value: subscribed)
    }
}

struct Chip: View {
    let title: LocalizedStringKey
    let icon: String
    var highlighted = false
    let action: () -> Void
    var body: some View {
        Button {
            Haptics.tap()
            action()
        } label: {
            Label(title, systemImage: icon)
                .padding(.horizontal, 15).padding(.vertical, 10)
                .foregroundStyle(highlighted ? Color.black : Color.white)
                .background(highlighted ? Color.white : Color.clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.pressable)
        .glassCapsule(interactive: true)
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
