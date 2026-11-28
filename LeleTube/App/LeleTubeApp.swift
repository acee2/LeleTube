import SwiftUI
import YouTubeKit

@main
struct LeleTubeApp: App {
    @StateObject private var app = AppState.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var player = PlayerController.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .environmentObject(downloads)
                .environmentObject(player)
                .preferredColorScheme(.dark)
                .tint(Color.accentColor)
        }
    }
}

enum AppTab: Hashable { case home, shorts, subscriptions, you }

struct RootView: View {
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var player: PlayerController
    @State private var tab: AppTab = .home
    @State private var reopen: YTVideoBox?

    var body: some View {
        TabView(selection: $tab) {
            HomeView()
                .tabItem { Label("Home", systemImage: "house.fill") }
                .tag(AppTab.home)
            ShortsView(isActive: tab == .shorts)
                .tabItem { Label("Shorts", systemImage: "play.rectangle.on.rectangle") }
                .tag(AppTab.shorts)
            SubscriptionsView()
                .tabItem { Label("Subscriptions", systemImage: "rectangle.stack.badge.play") }
                .tag(AppTab.subscriptions)
            LibraryView()
                .tabItem { Label("You", systemImage: "person.crop.circle") }
                .tag(AppTab.you)
        }
        .overlay(alignment: .bottom) {
            if player.watchScreens <= 0, tab != .shorts, let v = player.currentVideo, player.currentVideoId != nil {
                MiniPlayer(video: v) { reopen = YTVideoBox(video: v) }
                    .padding(.bottom, 54)
                    .transition(.move(edge: .bottom))
            }
        }
        .sheet(item: $reopen) { box in
            NavigationStack {
                WatchView(video: box.video).leleRoutes()
            }
        }
        .overlay(alignment: .top) {
            if let msg = downloads.lastMessage {
                Toast(text: msg)
                    .onTapGesture { downloads.lastMessage = nil }
                    .task(id: msg) {
                        try? await Task.sleep(nanoseconds: 3_500_000_000)
                        if downloads.lastMessage == msg { downloads.lastMessage = nil }
                    }
            }
        }
    }
}

struct Toast: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 6)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

struct YTVideoBox: Identifiable {
    let video: YTVideo
    var id: String { video.videoId }
}

struct MiniPlayer: View {
    let video: YTVideo
    let open: () -> Void
    @EnvironmentObject var player: PlayerController

    var body: some View {
        HStack(spacing: 10) {
            Thumb(url: video.bestThumbnail)
                .frame(width: 96, height: 54)
                .clipped()
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title ?? "").font(.footnote.weight(.medium)).lineLimit(1)
                Text(video.channel?.name ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                if player.isPlaying { player.player.pause() } else { player.player.playImmediately(atRate: player.rate) }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.title3).frame(width: 36, height: 36)
            }
            Button { player.stop() } label: {
                Image(systemName: "xmark").font(.title3).frame(width: 36, height: 36)
            }
            .padding(.trailing, 6)
        }
        .foregroundStyle(.primary)
        .background(Color(white: 0.13))
        .contentShape(Rectangle())
        .onTapGesture(perform: open)
    }
}
