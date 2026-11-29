import SwiftUI
import YouTubeKit

enum Route: Hashable {
    case video(YTVideo)
    case channel(id: String, name: String?)
    case playlist(id: String, title: String?)
    case search
}

extension YTVideo {
    var bestThumbnail: URL? {
        thumbnails.max(by: { ($0.width ?? 0) < ($1.width ?? 0) })?.url
            ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }
    var metaLine: String {
        [channel?.name, viewCount, timePosted].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

extension Array where Element == YTThumbnail {
    var best: URL? { self.max(by: { ($0.width ?? 0) < ($1.width ?? 0) })?.url }
    var smallest: URL? { self.min(by: { ($0.width ?? 0) < ($1.width ?? 0) })?.url }
}

extension URL {
    /// YouTube avatar URLs sometimes come scheme-less ("//yt3...").
    var fixedScheme: URL {
        if scheme == nil, let u = URL(string: "https:" + absoluteString) { return u }
        return self
    }
}

struct Thumb: View {
    let url: URL?
    var body: some View {
        AsyncImage(url: url?.fixedScheme, transaction: Transaction(animation: .easeIn(duration: 0.15))) { phase in
            switch phase {
            case .success(let image): image.resizable().scaledToFill()
            default: Rectangle().fill(Color.white.opacity(0.08))
            }
        }
    }
}

struct Avatar: View {
    let url: URL?
    var size: CGFloat = 36
    var body: some View {
        Thumb(url: url)
            .frame(width: size, height: size)
            .clipShape(Circle())
    }
}

/// Big home-feed style card.
struct VideoCard: View {
    let video: YTVideo
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Thumb(url: video.bestThumbnail)
                .aspectRatio(16 / 9, contentMode: .fill)
                .frame(maxWidth: .infinity)
                .overlay(alignment: .bottom) { WatchedBar(videoId: video.videoId) }
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if let len = video.timeLength, !len.isEmpty {
                        DurationBadge(text: len).padding(10)
                    }
                }
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).stroke(.white.opacity(0.07), lineWidth: 0.7))
                .shadow(color: .black.opacity(0.35), radius: 14, y: 8)
            HStack(alignment: .top, spacing: 12) {
                Avatar(url: video.channel?.thumbnails.smallest, size: 38)
                VStack(alignment: .leading, spacing: 4) {
                    Text(video.title ?? "")
                        .font(.system(.subheadline, design: .rounded).weight(.semibold))
                        .lineLimit(2)
                        .foregroundStyle(.primary)
                    Text(video.metaLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 4)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 22)
        .contentShape(Rectangle())
    }
}

/// Compact row (search, related, playlists).
struct VideoRow: View {
    let video: YTVideo
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Thumb(url: video.bestThumbnail)
                .frame(width: 164, height: 92)
                .overlay(alignment: .bottom) { WatchedBar(videoId: video.videoId) }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if let len = video.timeLength, !len.isEmpty {
                        DurationBadge(text: len).padding(5)
                    }
                }
            VStack(alignment: .leading, spacing: 5) {
                Text(video.title ?? "")
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .lineLimit(3)
                Text(video.metaLine)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

struct DurationBadge: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.caption2.weight(.bold).monospacedDigit())
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .foregroundStyle(.white)
            .background(Color.black.opacity(0.55), in: Capsule())
            .background(.ultraThinMaterial, in: Capsule())
    }
}

struct ChannelRow: View {
    let channel: YTChannel
    var body: some View {
        HStack(spacing: 14) {
            Avatar(url: channel.thumbnails.best, size: 72)
                .frame(width: 168)
            VStack(alignment: .leading, spacing: 4) {
                Text(channel.name ?? "")
                    .font(.subheadline.weight(.semibold))
                Text([channel.handle, channel.subscriberCount].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

struct PlaylistRow: View {
    let playlist: YTPlaylist
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Thumb(url: playlist.thumbnails.best ?? playlist.frontVideos.first?.bestThumbnail)
                    .frame(width: 168, height: 94.5)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                HStack(spacing: 3) {
                    Image(systemName: "list.bullet")
                    Text(playlist.videoCount ?? "")
                }
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                .padding(4)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(playlist.title ?? "")
                    .font(.subheadline.weight(.medium))
                    .lineLimit(2)
                Text(playlist.channel?.name ?? String(localized: "Playlist"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
}

/// Renders any search result and links to the right screen.
struct ResultLink: View {
    let result: any YTSearchResult
    var big: Bool = false

    var body: some View {
        if let v = result as? YTVideo {
            NavigationLink(value: Route.video(v)) {
                if big { VideoCard(video: v) } else { VideoRow(video: v) }
            }
            .buttonStyle(.pressable)
            .videoContextMenu(v)
            .simultaneousGesture(TapGesture().onEnded { StreamService.prefetch(v.videoId) })
        } else if let c = result as? YTChannel {
            NavigationLink(value: Route.channel(id: c.channelId, name: c.name)) {
                ChannelRow(channel: c)
            }
            .buttonStyle(.pressable)
        } else if let p = result as? YTPlaylist {
            NavigationLink(value: Route.playlist(id: p.playlistId, title: p.title)) {
                PlaylistRow(playlist: p)
            }
            .buttonStyle(.pressable)
        }
    }
}

struct LoadingView: View {
    var body: some View {
        ProgressView()
            .frame(maxWidth: .infinity, minHeight: 200)
    }
}

struct ErrorView: View {
    let message: String
    var retry: (() -> Void)?
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            if let retry {
                Button("Retry", action: retry)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, minHeight: 240)
    }
}

/// Top bar with logo + glass search button.
struct LeleTopBar: ToolbarContent {
    var body: some ToolbarContent {
        ToolbarItem(placement: .navigationBarLeading) {
            LeleWordmark()
        }
        ToolbarItem(placement: .navigationBarTrailing) {
            NavigationLink(value: Route.search) {
                Image(systemName: "magnifyingglass")
                    .font(.body.weight(.semibold))
            }
            .simultaneousGesture(TapGesture().onEnded { Haptics.tap() })
        }
    }
}

struct LeleWordmark: View {
    var body: some View {
        HStack(spacing: 7) {
            Image("LeleLogo")
                .resizable()
                .frame(width: 26, height: 26)
                .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            Text("LeleTube")
                .font(.system(size: 20, weight: .heavy, design: .rounded))
                .tracking(-0.6)
        }
        .fixedSize()
    }
}

/// Destination resolver used by every NavigationStack.
struct RouteDestinations: ViewModifier {
    func body(content: Content) -> some View {
        content.navigationDestination(for: Route.self) { route in
            switch route {
            case .video(let v): WatchView(video: v)
            case .channel(let id, let name): ChannelView(channelId: id, name: name)
            case .playlist(let id, let title): PlaylistView(playlistId: id, title: title)
            case .search: SearchView()
            }
        }
    }
}

extension View {
    func leleRoutes() -> some View { modifier(RouteDestinations()) }
}

// MARK: - Skeletons

struct Shimmer: ViewModifier {
    @State private var phase: CGFloat = -1
    func body(content: Content) -> some View {
        content
            .overlay(
                GeometryReader { geo in
                    LinearGradient(colors: [.clear, .white.opacity(0.10), .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: geo.size.width * 0.6)
                        .offset(x: phase * geo.size.width * 1.6)
                }
                .mask(content)
            )
            .onAppear {
                withAnimation(.linear(duration: 1.3).repeatForever(autoreverses: false)) { phase = 1 }
            }
    }
}

struct SkeletonFeed: View {
    var count = 3
    var body: some View {
        VStack(spacing: 22) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 12) {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.white.opacity(0.06))
                        .aspectRatio(16 / 9, contentMode: .fit)
                    HStack(spacing: 12) {
                        Circle().fill(Color.white.opacity(0.06)).frame(width: 38, height: 38)
                        VStack(alignment: .leading, spacing: 6) {
                            Capsule().fill(Color.white.opacity(0.06)).frame(height: 12)
                            Capsule().fill(Color.white.opacity(0.06)).frame(width: 150, height: 10)
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
        }
        .modifier(Shimmer())
        .transition(.opacity)
    }
}
