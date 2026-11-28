import SwiftUI
import AVKit
import YouTubeKit

@MainActor
final class ShortsViewModel: ObservableObject {
    @Published var shorts: [YTVideo] = []
    @Published var error: String?
    private var response: SearchResponse?
    private var loadingMore = false
    private var seen = Set<String>()

    func load() async {
        guard shorts.isEmpty else { return }
        let q = Locale.current.language.languageCode?.identifier == "it" ? "#shorts italia" : "#shorts"
        do {
            let r = try await SearchResponse.sendThrowingRequest(youtubeModel: AppState.shared.model, data: [.query: q])
            response = r
            append(r.results)
            if shorts.count < 5 { await loadMore(force: true) }
        } catch {
            self.error = error.localizedDescription
        }
    }

    func loadMore(force: Bool = false, index: Int = 0) async {
        guard !loadingMore, force || index >= shorts.count - 3, var r = response, r.continuationToken != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let c = try? await r.fetchContinuationThrowing(youtubeModel: AppState.shared.model) {
            r.mergeContinuation(c)
            response = r
            append(c.results)
        }
    }

    private func append(_ results: [any YTSearchResult]) {
        for case let v as YTVideo in results {
            if let s = v.timeLengthSeconds, s > 180 { continue }
            if seen.insert(v.videoId).inserted { shorts.append(v) }
        }
    }
}

struct ShortsView: View {
    let isActive: Bool
    @StateObject private var vm = ShortsViewModel()
    @State private var index = 0
    @State private var drag: CGFloat = 0
    @State private var path = NavigationPath()

    var body: some View {
        NavigationStack(path: $path) {
            GeometryReader { geo in
                let h = geo.size.height
                ZStack {
                    Color.black.ignoresSafeArea()
                    if vm.shorts.isEmpty {
                        if let e = vm.error { ErrorView(message: e) { Task { await vm.load() } } } else { ProgressView().tint(.white) }
                    }
                    ForEach(Array(vm.shorts.enumerated()), id: \.element.videoId) { i, v in
                        if abs(i - index) <= 1 {
                            ShortPage(video: v, isCurrent: i == index && isActive && path.isEmpty)
                                .frame(width: geo.size.width, height: h)
                                .offset(y: CGFloat(i - index) * h + drag)
                        }
                    }
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 15)
                        .onChanged { g in
                            if abs(g.translation.height) > abs(g.translation.width) { drag = g.translation.height }
                        }
                        .onEnded { g in
                            let threshold = h * 0.18
                            withAnimation(.spring(response: 0.3, dampingFraction: 0.9)) {
                                if g.translation.height < -threshold || g.predictedEndTranslation.height < -h * 0.5 {
                                    index = min(index + 1, max(0, vm.shorts.count - 1))
                                } else if g.translation.height > threshold || g.predictedEndTranslation.height > h * 0.5 {
                                    index = max(index - 1, 0)
                                }
                                drag = 0
                            }
                            Task { await vm.loadMore(index: index) }
                        }
                )
            }
            .ignoresSafeArea(edges: .top)
            .toolbar(.hidden, for: .navigationBar)
            .leleRoutes()
        }
        .task { await vm.load() }
        .onChange(of: isActive) { active in
            if active { PlayerController.shared.player.pause() }
        }
    }
}

/// One full-screen short with its own lightweight player.
struct ShortPage: View {
    let video: YTVideo
    let isCurrent: Bool
    @State private var player = AVPlayer()
    @State private var loaded = false
    @State private var failed = false
    @State private var paused = false
    @State private var showDownload = false
    @State private var looper: NSObjectProtocol?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            Thumb(url: video.bestThumbnail)
                .scaledToFit()
                .opacity(loaded ? 0 : 1)
            VideoLayerView(player: player)
                .onTapGesture {
                    paused.toggle()
                    if paused { player.pause() } else { player.play() }
                }
            if paused {
                Image(systemName: "play.fill")
                    .font(.system(size: 54))
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
            if failed {
                Text("Couldn't load this short.")
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            LinearGradient(colors: [.clear, .black.opacity(0.6)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 8) {
                    if let c = video.channel {
                        NavigationLink(value: Route.channel(id: c.channelId, name: c.name)) {
                            HStack(spacing: 8) {
                                Avatar(url: c.thumbnails.smallest, size: 30)
                                Text(c.name ?? "").font(.subheadline.weight(.semibold))
                            }
                        }
                    }
                    Text(video.title ?? "")
                        .font(.subheadline)
                        .lineLimit(2)
                }
                .foregroundStyle(.white)
                Spacer()
                VStack(spacing: 22) {
                    sideButton("arrow.down.circle.fill", "Download") { showDownload = true }
                    NavigationLink(value: Route.video(video)) {
                        sideLabel("text.bubble.fill", "Comments")
                    }
                    ShareLink(item: URL(string: "https://youtube.com/shorts/\(video.videoId)")!) {
                        sideLabel("arrowshape.turn.up.right.fill", "Share")
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 24)
        }
        .clipped()
        .sheet(isPresented: $showDownload) {
            DownloadSheet(video: video, title: video.title ?? "", channel: video.channel?.name ?? "")
                .presentationDetents([.medium, .large])
        }
        .task(id: isCurrent) {
            if isCurrent {
                await prepare()
                paused = false
                player.play()
            } else {
                player.pause()
                await player.seek(to: .zero)
            }
        }
        .onDisappear { player.pause() }
    }

    private func prepare() async {
        guard !loaded else { return }
        do {
            let r = try await StreamService.shared.resolve(videoId: video.videoId)
            let item: AVPlayerItem
            if let hls = r.liveHLS {
                item = AVPlayerItem(url: hls)
            } else if let q = r.qualities.first(where: { $0.height <= 1080 && $0.progressiveURL != nil }) ?? r.qualities.first(where: { $0.height <= 1080 }) {
                if let p = q.progressiveURL {
                    item = AVPlayerItem(url: p)
                } else {
                    item = AVPlayerItem(asset: try await PlayerController.makeComposition(videoURL: q.videoURL!, audioURL: q.audioURL!))
                }
            } else { throw StreamServiceError.noPlayableStream }
            player.replaceCurrentItem(with: item)
            let p = player
            looper = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
                p.seek(to: .zero)
                p.play()
            }
            loaded = true
        } catch {
            failed = true
        }
    }

    private func sideButton(_ icon: String, _ label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { sideLabel(icon, label) }
    }

    private func sideLabel(_ icon: String, _ label: LocalizedStringKey) -> some View {
        VStack(spacing: 4) {
            Image(systemName: icon).font(.system(size: 28))
            Text(label).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(.white)
        .shadow(radius: 3)
    }
}

/// Bare AVPlayerLayer (no controls) for shorts.
struct VideoLayerView: UIViewRepresentable {
    let player: AVPlayer

    final class PlayerUIView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.player = player
        v.playerLayer.videoGravity = .resizeAspectFill
        v.backgroundColor = .clear
        return v
    }

    func updateUIView(_ uiView: PlayerUIView, context: Context) {
        uiView.playerLayer.player = player
    }
}
