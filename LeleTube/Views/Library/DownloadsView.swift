import SwiftUI
import AVKit

struct DownloadsView: View {
    @EnvironmentObject var downloads: DownloadManager
    @State private var playing: DownloadedItem?
    @State private var saveError: String?

    var body: some View {
        List {
            if !downloads.active.isEmpty {
                Section("In progress") {
                    ForEach(downloads.active) { d in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(d.title).lineLimit(1)
                            ProgressView(value: d.progress) {
                                Text("\(d.qualityLabel) · \(d.status) · \(Int(d.progress * 100))%").font(.caption)
                            }
                        }
                    }
                }
            }
            Section {
                if downloads.items.isEmpty {
                    Text("Videos you download appear here. Tap “Download” under any video.")
                        .foregroundStyle(.secondary)
                }
                ForEach(downloads.items) { item in
                    Button { playing = item } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                Thumb(url: item.thumbnail)
                                if item.isAudioOnly {
                                    Image(systemName: "music.note").font(.title3).foregroundStyle(.white).shadow(radius: 3)
                                }
                            }
                            .frame(width: 112, height: 63)
                            .clipShape(RoundedRectangle(cornerRadius: 6))
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.subheadline).lineLimit(2)
                                Text("\(item.qualityLabel) · \(ByteCountFormatter.string(fromByteCount: item.bytes, countStyle: .file))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                    .contextMenu {
                        ShareLink(item: item.fileURL) { Label("Share / Save to Files", systemImage: "square.and.arrow.up") }
                        if !item.isAudioOnly {
                            Button {
                                Task {
                                    do { try await DownloadManager.saveToPhotos(item.fileURL); downloads.lastMessage = String(localized: "Saved to Photos: \(item.title)") }
                                    catch { downloads.lastMessage = error.localizedDescription }
                                }
                            } label: { Label("Save to Photos", systemImage: "photo.on.rectangle") }
                        }
                        Button(role: .destructive) { downloads.delete(item) } label: { Label("Delete", systemImage: "trash") }
                    }
                    .swipeActions {
                        Button(role: .destructive) { downloads.delete(item) } label: { Label("Delete", systemImage: "trash") }
                        ShareLink(item: item.fileURL) { Label("Share", systemImage: "square.and.arrow.up") }
                    }
                }
            } footer: {
                if !downloads.items.isEmpty {
                    Text("Files are also visible in the Files app › On My iPhone › LeleTube.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(LeleBackground())
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .fullScreenCover(item: $playing) { item in
            LocalPlayer(url: item.fileURL)
        }
        .onAppear { PlayerController.shared.player.pause() }
    }
}

struct LocalPlayer: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var player = AVPlayer()

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()
            CleanPlayerView(player: player, isFullscreen: true).ignoresSafeArea()
            GlassIconButton(systemName: "xmark") { dismiss() }
                .padding()
        }
        .onAppear {
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            player.play()
        }
        .onDisappear { player.pause() }
    }
}
