import SwiftUI
import YouTubeKit

enum ChannelTab: String, CaseIterable, Identifiable {
    case videos, shorts, live, playlists
    var id: String { rawValue }
    var title: LocalizedStringKey {
        switch self {
        case .videos: return "Videos"
        case .shorts: return "Shorts"
        case .live: return "Live"
        case .playlists: return "Playlists"
        }
    }
    var requestType: ChannelInfosResponse.RequestTypes {
        switch self {
        case .videos: return .videos
        case .shorts: return .shorts
        case .live: return .directs
        case .playlists: return .playlists
        }
    }
}

@MainActor
final class ChannelViewModel: ObservableObject {
    let channelId: String
    @Published var response: ChannelInfosResponse?
    @Published var items: [any YTSearchResult] = []
    @Published var tab: ChannelTab = .videos
    @Published var error: String?
    @Published var loadingTab = false
    @Published var subscribed: Bool?
    private var loadingMore = false

    init(channelId: String) { self.channelId = channelId }

    func load() async {
        guard response == nil else { return }
        do {
            let r = try await YTLittleChannelInfos(channelId: channelId).fetchInfosThrowing(youtubeModel: AppState.shared.model)
            response = r
            subscribed = r.subscribeStatus
            await select(tab: .videos)
        } catch {
            self.error = error.localizedDescription
        }
    }

    func select(tab: ChannelTab) async {
        self.tab = tab
        guard var r = response else { return }
        if let cached = r.channelContentStore[tab.requestType] as? (any ListableChannelContent) {
            items = cached.items
            return
        }
        items = []
        guard r.requestParams[tab.requestType] != nil else { return }
        loadingTab = true
        defer { loadingTab = false }
        do {
            let new = try await r.getChannelContentReusingCacheThrowing(forType: tab.requestType, youtubeModel: AppState.shared.model)
            r.channelContentStore.merge(new.channelContentStore, uniquingKeysWith: { _, n in n })
            r.channelContentContinuationStore.merge(new.channelContentContinuationStore, uniquingKeysWith: { _, n in n })
            response = r
            if self.tab == tab, let content = r.channelContentStore[tab.requestType] as? (any ListableChannelContent) {
                items = content.items
            }
        } catch {
            if self.tab == tab { self.error = error.localizedDescription }
        }
    }

    func loadMore(index: Int) async {
        guard !loadingMore, index >= items.count - 4, var r = response,
              let token = r.channelContentContinuationStore[tab.requestType], token != nil else { return }
        loadingMore = true
        defer { loadingMore = false }
        let m = AppState.shared.model
        do {
            switch tab {
            case .videos:
                let c = try await r.getChannelContentContinuationThrowing(ChannelInfosResponse.Videos.self, youtubeModel: m)
                r.mergeListableChannelContentContinuation(c)
            case .shorts:
                let c = try await r.getChannelContentContinuationThrowing(ChannelInfosResponse.Shorts.self, youtubeModel: m)
                r.mergeListableChannelContentContinuation(c)
            case .live:
                let c = try await r.getChannelContentContinuationThrowing(ChannelInfosResponse.Directs.self, youtubeModel: m)
                r.mergeListableChannelContentContinuation(c)
            case .playlists:
                let c = try await r.getChannelContentContinuationThrowing(ChannelInfosResponse.Playlists.self, youtubeModel: m)
                r.mergeListableChannelContentContinuation(c)
            }
            response = r
            if let content = r.channelContentStore[tab.requestType] as? (any ListableChannelContent) {
                items = content.items
            }
        } catch {}
    }

    func toggleSubscribe() async {
        let c = YTLittleChannelInfos(channelId: channelId)
        let m = AppState.shared.model
        if subscribed == true {
            if (try? await c.unsubscribeThrowing(youtubeModel: m)) != nil { subscribed = false }
        } else {
            if (try? await c.subscribeThrowing(youtubeModel: m)) != nil { subscribed = true }
        }
    }
}

struct ChannelView: View {
    let channelId: String
    let name: String?
    @StateObject private var vm: ChannelViewModel
    @EnvironmentObject var app: AppState
    @Namespace private var tabNS

    init(channelId: String, name: String?) {
        self.channelId = channelId
        self.name = name
        _vm = StateObject(wrappedValue: ChannelViewModel(channelId: channelId))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                if let banner = vm.response?.bannerThumbnails.best {
                    Thumb(url: banner)
                        .frame(height: 96)
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .padding(.horizontal, 14)
                }
                header
                Section {
                    if vm.loadingTab { LoadingView() }
                    if vm.tab == .shorts {
                        LazyVGrid(columns: [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)], spacing: 2) {
                            ForEach(Array(vm.items.enumerated()), id: \.offset) { i, item in
                                if let v = item as? YTVideo {
                                    NavigationLink(value: Route.video(v)) {
                                        ShortTile(video: v)
                                    }
                                    .buttonStyle(.pressable)
                                    .task { await vm.loadMore(index: i) }
                                }
                            }
                        }
                    } else {
                        ForEach(Array(vm.items.enumerated()), id: \.offset) { i, item in
                            ResultLink(result: item, big: vm.tab == .videos || vm.tab == .live)
                                .task { await vm.loadMore(index: i) }
                        }
                    }
                    if !vm.loadingTab && vm.items.isEmpty && vm.response != nil {
                        Text("Nothing here yet.")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 120)
                    }
                } header: {
                    tabBar
                }
            }
        }
        .background(ZStack { LeleBackground(); AmbientGlow(url: vm.response?.bannerThumbnails.best ?? vm.response?.avatarThumbnails.best) })
        .navigationTitle(vm.response?.name ?? name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
        .overlay {
            if let e = vm.error, vm.response == nil {
                ErrorView(message: e) { vm.error = nil; Task { await vm.load() } }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                Avatar(url: vm.response?.avatarThumbnails.best, size: 72)
                VStack(alignment: .leading, spacing: 3) {
                    Text(vm.response?.name ?? name ?? "")
                        .font(.title2.weight(.bold))
                    Text([vm.response?.handle, vm.response?.subscriberCount, vm.response?.videoCount].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            if let d = vm.response?.shortDescription, !d.isEmpty {
                Text(d).font(.footnote).foregroundStyle(.secondary).lineLimit(2)
            }
            if app.isLoggedIn {
                SubscribeButton(subscribed: vm.subscribed == true) {
                    Task { await vm.toggleSubscribe() }
                }
            }
        }
        .padding(16)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(ChannelTab.allCases) { t in
                    Button {
                        Haptics.tap()
                        Task { await vm.select(tab: t) }
                    } label: {
                        Text(t.title)
                            .font(.system(.subheadline, design: .rounded).weight(.semibold))
                            .padding(.horizontal, 16).padding(.vertical, 9)
                            .foregroundStyle(vm.tab == t ? Color.black : Color.white)
                            .background {
                                if vm.tab == t { Capsule().fill(Color.white).matchedGeometryEffect(id: "ctab", in: tabNS) }
                            }
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.pressable)
                }
            }
            .padding(5)
            .glassCapsule()
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .animation(.lele, value: vm.tab)
        }
    }
}

struct ShortTile: View {
    let video: YTVideo
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Thumb(url: video.bestThumbnail)
                .aspectRatio(9 / 16, contentMode: .fill)
                .frame(minWidth: 0, maxWidth: .infinity)
                .clipped()
            LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .center, endPoint: .bottom)
            VStack(alignment: .leading, spacing: 2) {
                Text(video.title ?? "").font(.caption.weight(.semibold)).lineLimit(2)
                if let v = video.viewCount { Text(v).font(.caption2) }
            }
            .foregroundStyle(.white)
            .padding(6)
        }
        .aspectRatio(9 / 16, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}
