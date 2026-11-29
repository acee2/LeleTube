import SwiftUI
import YouTubeKit

@MainActor
final class MyVideosViewModel: ObservableObject {
    @Published var videos: [CreatorVideo] = []
    @Published var loading = false
    @Published var error: String?
    @Published var filter: CreatorVideo.Privacy?
    private var next: String?
    private var loadingMore = false

    var shown: [CreatorVideo] {
        guard let filter else { return videos }
        return videos.filter { $0.privacy == filter }
    }

    func load(force: Bool = false) async {
        if !force && !videos.isEmpty { return }
        loading = true
        error = nil
        do {
            let r = try await CreatorService.listVideos()
            withAnimation(.lele) { videos = r.videos }
            next = r.next
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    func loadMore(_ v: CreatorVideo) async {
        guard !loadingMore, let next, videos.suffix(4).contains(v) else { return }
        loadingMore = true
        defer { loadingMore = false }
        if let r = try? await CreatorService.listVideos(pageToken: next) {
            videos.append(contentsOf: r.videos)
            self.next = r.next
        }
    }
}

struct MyVideosView: View {
    @StateObject private var vm = MyVideosViewModel()
    @Namespace private var ns

    private let filters: [(CreatorVideo.Privacy?, LocalizedStringKey)] = [
        (nil, "All"), (.public, "Public"), (.unlisted, "Unlisted"), (.private, "Private")
    ]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Array(filters.enumerated()), id: \.offset) { _, f in
                            Button {
                                Haptics.tap()
                                withAnimation(.lele) { vm.filter = f.0 }
                            } label: {
                                Text(f.1)
                                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                                    .padding(.horizontal, 16).padding(.vertical, 9)
                                    .foregroundStyle(vm.filter == f.0 ? Color.black : Color.white)
                                    .background {
                                        if vm.filter == f.0 { Capsule().fill(Color.white).matchedGeometryEffect(id: "mv", in: ns) }
                                    }
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(.pressable)
                            .glassCapsule(interactive: true)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                }

                if vm.loading && vm.videos.isEmpty { SkeletonFeed(count: 2) }
                if let e = vm.error, vm.videos.isEmpty {
                    ErrorView(message: e) { Task { await vm.load(force: true) } }
                }
                if !vm.loading && vm.error == nil && vm.shown.isEmpty {
                    Text("No videos here.")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 160)
                }
                ForEach(vm.shown) { v in
                    NavigationLink(value: Route.video(v.asYTVideo)) {
                        MyVideoRow(video: v)
                    }
                    .buttonStyle(.pressable)
                    .simultaneousGesture(TapGesture().onEnded { StreamService.prefetch(v.id) })
                    .task { await vm.loadMore(v) }
                }
            }
            .padding(.bottom, 90)
        }
        .background(LeleBackground())
        .refreshable { await vm.load(force: true) }
        .navigationTitle("Your videos")
        .navigationBarTitleDisplayMode(.inline)
        .task { await vm.load() }
    }
}

struct MyVideoRow: View {
    let video: CreatorVideo
    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Thumb(url: video.thumbnail)
                .frame(width: 164, height: 92)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if let s = video.lengthSeconds, s > 0 {
                        DurationBadge(text: CleanPlayerView.format(Double(s))).padding(5)
                    }
                }
            VStack(alignment: .leading, spacing: 6) {
                Text(video.title)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .lineLimit(2)
                PrivacyBadge(privacy: video.privacy)
                Text([video.views, video.published.map { $0.formatted(date: .abbreviated, time: .omitted) }].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .contentShape(Rectangle())
    }
}

struct PrivacyBadge: View {
    let privacy: CreatorVideo.Privacy
    var body: some View {
        let (icon, text): (String, LocalizedStringKey) = {
            switch privacy {
            case .public: return ("globe", "Public")
            case .unlisted: return ("link", "Unlisted")
            case .private: return ("lock.fill", "Private")
            case .scheduled: return ("calendar", "Scheduled")
            case .unknown: return ("questionmark", "Unknown")
            }
        }()
        Label(text, systemImage: icon)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .glassCapsule()
    }
}
