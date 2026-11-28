import SwiftUI
import YouTubeKit

struct DownloadSheet: View {
    let video: YTVideo
    let title: String
    let channel: String
    @EnvironmentObject var downloads: DownloadManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage(Prefs.downloadDestinationKey) private var savedDestination: String = DownloadDestination.ask.rawValue

    @State private var resolved: ResolvedStreams?
    @State private var error: String?
    @State private var destination: DownloadDestination = .photos

    var body: some View {
        NavigationStack {
            List {
                if resolved == nil && error == nil {
                    LoadingView()
                }
                if let error {
                    Text(error).foregroundStyle(.secondary)
                }
                if let r = resolved {
                    if DownloadDestination(rawValue: savedDestination) == .ask || DownloadDestination(rawValue: savedDestination) == nil {
                        Section("Save to") {
                            Picker("Save to", selection: $destination) {
                                Text("Photos").tag(DownloadDestination.photos)
                                Text("Files app").tag(DownloadDestination.files)
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                    Section("Video") {
                        if r.qualities.isEmpty {
                            Text("Live streams can't be downloaded.").foregroundStyle(.secondary)
                        }
                        ForEach(r.qualities) { q in
                            Button {
                                downloads.downloadVideo(videoId: video.videoId, title: title, channel: channel, thumbnail: video.bestThumbnail, quality: q, destination: effectiveDestination)
                                dismiss()
                            } label: {
                                HStack {
                                    Image(systemName: "film")
                                    Text(q.label).fontWeight(.semibold)
                                    Text(qualityName(q.height)).foregroundStyle(.secondary)
                                    Spacer()
                                    Image(systemName: "arrow.down.circle")
                                }
                            }
                            .foregroundStyle(.primary)
                        }
                    }
                    if let best = r.audio.first {
                        Section("Audio only") {
                            ForEach(r.audio.prefix(3)) { a in
                                Button {
                                    downloads.downloadAudio(videoId: video.videoId, title: title, channel: channel, thumbnail: video.bestThumbnail, audio: a)
                                    dismiss()
                                } label: {
                                    HStack {
                                        Image(systemName: "music.note")
                                        Text(a.label)
                                        if a == best { Text("Best").font(.caption).foregroundStyle(Color.accentColor) }
                                        Spacer()
                                        Image(systemName: "arrow.down.circle")
                                    }
                                }
                                .foregroundStyle(.primary)
                            }
                        }
                    }
                }
                if !downloads.active.isEmpty {
                    Section("In progress") {
                        ForEach(downloads.active) { d in
                            VStack(alignment: .leading) {
                                Text("\(d.title) · \(d.qualityLabel)").lineLimit(1)
                                ProgressView(value: d.progress) { Text(d.status).font(.caption) }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Download")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Close") { dismiss() } } }
        }
        .task {
            do { resolved = try await StreamService.shared.resolve(videoId: video.videoId) }
            catch { self.error = error.localizedDescription }
        }
    }

    private var effectiveDestination: DownloadDestination {
        let saved = DownloadDestination(rawValue: savedDestination) ?? .ask
        return saved == .ask ? destination : saved
    }

    private func qualityName(_ h: Int) -> String {
        switch h {
        case 1080...: return "Full HD"
        case 720..<1080: return "HD"
        case 480..<720: return "SD"
        default: return String(localized: "Data saver")
        }
    }
}
