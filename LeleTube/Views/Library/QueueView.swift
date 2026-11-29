import SwiftUI
import YouTubeKit

/// Local "play next" list.
struct QueueView: View {
    @EnvironmentObject var queue: QueueStore
    @EnvironmentObject var player: PlayerController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            if queue.videos.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "text.badge.plus").font(.system(size: 40)).foregroundStyle(.secondary)
                    Text("Your queue is empty").font(.headline)
                    Text("Tap “Add to queue” under a video, or long-press any thumbnail.")
                        .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .listRowBackground(Color.clear)
            }
            ForEach(queue.videos, id: \.videoId) { v in
                HStack(spacing: 12) {
                    Thumb(url: v.bestThumbnail)
                        .frame(width: 112, height: 63)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(v.title ?? "").font(.subheadline.weight(.semibold)).lineLimit(2)
                        Text(v.channel?.name ?? "").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .listRowBackground(Color.clear)
            }
            .onDelete { queue.remove(atOffsets: $0) }
            .onMove { queue.move(fromOffsets: $0, toOffset: $1) }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(LeleBackground())
        .navigationTitle("Queue")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                if !queue.videos.isEmpty { EditButton() }
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                if !queue.videos.isEmpty {
                    Button {
                        Haptics.tap()
                        player.playNext()
                    } label: { Image(systemName: "play.fill") }
                    Menu {
                        Button(role: .destructive) { queue.clear() } label: { Label("Clear queue", systemImage: "trash") }
                    } label: { Image(systemName: "ellipsis.circle") }
                }
            }
        }
    }
}

/// Long-press menu for any video thumbnail.
struct VideoContextMenu: ViewModifier {
    let video: YTVideo
    @EnvironmentObject var queue: QueueStore

    func body(content: Content) -> some View {
        content.contextMenu {
            Button { queue.addNext(video) } label: { Label("Play next", systemImage: "text.line.first.and.arrowtriangle.forward") }
            if queue.contains(video) {
                Button(role: .destructive) { queue.remove(video) } label: { Label("Remove from queue", systemImage: "minus.circle") }
            } else {
                Button { queue.add(video) } label: { Label("Add to queue", systemImage: "text.badge.plus") }
            }
            ShareLink(item: URL(string: "https://youtu.be/\(video.videoId)")!) { Label("Share", systemImage: "square.and.arrow.up") }
        }
    }
}

extension View {
    func videoContextMenu(_ v: YTVideo) -> some View { modifier(VideoContextMenu(video: v)) }
}

/// Thin red line under a thumbnail showing how much you've watched.
struct WatchedBar: View {
    let videoId: String
    var body: some View {
        if let p = ResumeStore.progress(videoId: videoId), p > 0.02 {
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Rectangle().fill(.white.opacity(0.35))
                    Rectangle().fill(Color.red).frame(width: geo.size.width * p)
                }
            }
            .frame(height: 3)
        }
    }
}
