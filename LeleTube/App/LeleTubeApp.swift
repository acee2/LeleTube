import SwiftUI
import YouTubeKit

@main
struct LeleTubeApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var app = AppState.shared
    @StateObject private var downloads = DownloadManager.shared
    @StateObject private var player = PlayerController.shared
    @StateObject private var queue = QueueStore.shared

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .environmentObject(downloads)
                .environmentObject(player)
                .environmentObject(queue)
                .preferredColorScheme(.dark)
                .tint(Color.accentColor)
        }
    }
}

/// The UI is portrait-only; only the full-screen player rotates.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationMask: UIInterfaceOrientationMask = .portrait

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.orientationMask
    }
}

enum AppTab: Hashable { case home, subscriptions, you }

struct RootView: View {
    @EnvironmentObject var downloads: DownloadManager
    @EnvironmentObject var player: PlayerController
    @State private var tab: AppTab = .home
    @State private var reopen: YTVideoBox?

    private var showMini: Bool {
        player.watchScreens <= 0 && player.currentVideo != nil && player.currentVideoId != nil
    }

    var body: some View {
        TabView(selection: $tab) {
            HomeView()
                .tabItem { Label("Home", systemImage: "house.fill") }
                .tag(AppTab.home)
            SubscriptionsView()
                .tabItem { Label("Subscriptions", systemImage: "play.square.stack.fill") }
                .tag(AppTab.subscriptions)
            LibraryView()
                .tabItem { Label("You", systemImage: "person.crop.circle.fill") }
                .tag(AppTab.you)
        }
        .onChange(of: tab) { _ in Haptics.tap() }
        .overlay(alignment: .bottom) {
            if showMini, let v = player.currentVideo {
                MiniPlayer(video: v) { reopen = YTVideoBox(video: v) }
                    .padding(.horizontal, 14)
                    .padding(.bottom, Self.tabBarClearance)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.lele, value: showMini)
        .sheet(item: $reopen) { box in
            NavigationStack {
                WatchView(video: box.video).leleRoutes()
            }
            .presentationDragIndicator(.visible)
        }
        .overlay(alignment: .top) {
            if let msg = downloads.lastMessage {
                Toast(text: msg)
                    .onTapGesture { downloads.lastMessage = nil }
                    .task(id: msg) {
                        try? await Task.sleep(nanoseconds: 3_500_000_000)
                        if downloads.lastMessage == msg { withAnimation(.lele) { downloads.lastMessage = nil } }
                    }
            }
        }
        .animation(.lele, value: downloads.lastMessage)
    }

    static var tabBarClearance: CGFloat {
        if #available(iOS 26.0, *) { return 70 }
        return 56
    }
}

struct Toast: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14).padding(.vertical, 10)
            .glassCapsule()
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
        HStack(spacing: 12) {
            Thumb(url: video.bestThumbnail)
                .frame(width: 84, height: 47)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title ?? "").font(.footnote.weight(.semibold)).lineLimit(1)
                Text(video.channel?.name ?? "").font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            Button {
                Haptics.tap()
                if player.isPlaying { player.player.pause() } else { player.player.playImmediately(atRate: player.rate) }
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.title3)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
            Button {
                Haptics.tap()
                player.stop()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .frame(width: 40, height: 40)
                    .contentShape(Circle())
            }
            .buttonStyle(.pressable)
        }
        .padding(7)
        .foregroundStyle(.primary)
        .glass(in: RoundedRectangle(cornerRadius: 22, style: .continuous), interactive: true)
        .contentShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onTapGesture(perform: open)
    }
}
