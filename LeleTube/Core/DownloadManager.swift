import Foundation
import AVFoundation
import Photos
import UIKit

struct DownloadedItem: Codable, Identifiable, Hashable {
    var id: String { fileName }
    let videoId: String
    let title: String
    let channel: String
    let thumbnail: URL?
    let fileName: String
    let qualityLabel: String
    let isAudioOnly: Bool
    let date: Date
    let bytes: Int64

    var fileURL: URL { DownloadManager.downloadsFolder.appendingPathComponent(fileName) }
}

struct ActiveDownload: Identifiable, Equatable {
    let id: String              // videoId + quality
    let title: String
    let qualityLabel: String
    var progress: Double
    var status: String
}

enum DownloadError: LocalizedError {
    case http(Int)
    case exportFailed(String)
    case photosDenied

    var errorDescription: String? {
        switch self {
        case .http(let code): return String(localized: "Download failed (HTTP \(code)).")
        case .exportFailed(let msg): return String(localized: "Could not merge audio and video: \(msg)")
        case .photosDenied: return String(localized: "LeleTube can't save to Photos. Allow it in Settings › Privacy › Photos.")
        }
    }
}

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var items: [DownloadedItem] = []
    @Published private(set) var active: [ActiveDownload] = []
    @Published var lastMessage: String?

    nonisolated static var downloadsFolder: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let folder = docs.appendingPathComponent("LeleTube Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    nonisolated private static var indexURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("downloads.json")
    }

    private init() {
        try? FileManager.default.createDirectory(at: Self.indexURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: Self.indexURL),
           let decoded = try? JSONDecoder().decode([DownloadedItem].self, from: data) {
            items = decoded.filter { FileManager.default.fileExists(atPath: $0.fileURL.path) }
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            try? data.write(to: Self.indexURL, options: .atomic)
        }
    }

    func delete(_ item: DownloadedItem) {
        try? FileManager.default.removeItem(at: item.fileURL)
        items.removeAll { $0 == item }
        persist()
    }

    // MARK: Public API

    func downloadVideo(videoId: String, title: String, channel: String, thumbnail: URL?, quality: QualityOption, destination: DownloadDestination) {
        let key = "\(videoId)-\(quality.height)"
        guard !active.contains(where: { $0.id == key }) else { return }
        active.append(ActiveDownload(id: key, title: title, qualityLabel: quality.label, progress: 0, status: String(localized: "Starting…")))
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: key, expirationHandler: nil)

        Task {
            defer { UIApplication.shared.endBackgroundTask(bgTask) }
            do {
                let tmp = FileManager.default.temporaryDirectory
                let outName = Self.safeFileName("\(title) [\(quality.label)].mp4")
                let outURL = Self.downloadsFolder.appendingPathComponent(outName)
                try? FileManager.default.removeItem(at: outURL)

                if let url = quality.progressiveURL {
                    try await fetch(url: url, to: outURL, key: key, from: 0, to: 1)
                } else if let v = quality.videoURL, let a = quality.audioURL {
                    let vFile = tmp.appendingPathComponent("\(key)-v.mp4")
                    let aFile = tmp.appendingPathComponent("\(key)-a.m4a")
                    try await fetch(url: v, to: vFile, key: key, from: 0, to: 0.8)
                    try await fetch(url: a, to: aFile, key: key, from: 0.8, to: 0.95)
                    update(key, progress: 0.96, status: String(localized: "Merging…"))
                    try await Self.merge(video: vFile, audio: aFile, output: outURL)
                    try? FileManager.default.removeItem(at: vFile)
                    try? FileManager.default.removeItem(at: aFile)
                } else {
                    throw StreamServiceError.noPlayableStream
                }

                let size = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0
                let item = DownloadedItem(videoId: videoId, title: title, channel: channel, thumbnail: thumbnail, fileName: outName, qualityLabel: quality.label, isAudioOnly: false, date: Date(), bytes: size)
                items.insert(item, at: 0)
                persist()

                if destination == .photos {
                    update(key, progress: 0.99, status: String(localized: "Saving to Photos…"))
                    try await Self.saveToPhotos(outURL)
                    lastMessage = String(localized: "Saved to Photos: \(title)")
                } else {
                    lastMessage = String(localized: "Downloaded: \(title)")
                }
                active.removeAll { $0.id == key }
            } catch {
                active.removeAll { $0.id == key }
                lastMessage = error.localizedDescription
            }
        }
    }

    func downloadAudio(videoId: String, title: String, channel: String, thumbnail: URL?, audio: AudioOption) {
        let key = "\(videoId)-audio"
        guard !active.contains(where: { $0.id == key }) else { return }
        active.append(ActiveDownload(id: key, title: title, qualityLabel: String(localized: "Audio"), progress: 0, status: String(localized: "Starting…")))
        let bgTask = UIApplication.shared.beginBackgroundTask(withName: key, expirationHandler: nil)
        Task {
            defer { UIApplication.shared.endBackgroundTask(bgTask) }
            do {
                let outName = Self.safeFileName("\(title).m4a")
                let outURL = Self.downloadsFolder.appendingPathComponent(outName)
                try? FileManager.default.removeItem(at: outURL)
                try await fetch(url: audio.url, to: outURL, key: key, from: 0, to: 1)
                let size = (try? FileManager.default.attributesOfItem(atPath: outURL.path)[.size] as? Int64) ?? 0
                items.insert(DownloadedItem(videoId: videoId, title: title, channel: channel, thumbnail: thumbnail, fileName: outName, qualityLabel: audio.label, isAudioOnly: true, date: Date(), bytes: size), at: 0)
                persist()
                lastMessage = String(localized: "Downloaded: \(title)")
                active.removeAll { $0.id == key }
            } catch {
                active.removeAll { $0.id == key }
                lastMessage = error.localizedDescription
            }
        }
    }

    // MARK: Helpers

    private func update(_ key: String, progress: Double, status: String? = nil) {
        guard let i = active.firstIndex(where: { $0.id == key }) else { return }
        active[i].progress = progress
        if let status { active[i].status = status }
    }

    /// YouTube throttles single long requests, so fetch in 8 MB ranges.
    private func fetch(url: URL, to file: URL, key: String, from p0: Double, to p1: Double) async throws {
        let chunk: Int64 = 8 * 1024 * 1024
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }

        var offset: Int64 = 0
        var total: Int64? = Self.contentLength(from: url)
        update(key, progress: p0, status: String(localized: "Downloading…"))

        while true {
            var req = URLRequest(url: url)
            req.setValue("bytes=\(offset)-\(offset + chunk - 1)", forHTTPHeaderField: "Range")
            var attempt = 0
            var result: (Data, URLResponse)?
            while result == nil {
                do {
                    result = try await URLSession.shared.data(for: req)
                } catch {
                    attempt += 1
                    if attempt >= 3 { throw error }
                    try await Task.sleep(nanoseconds: 800_000_000)
                }
            }
            let (data, response) = result!
            guard let http = response as? HTTPURLResponse else { throw DownloadError.http(-1) }
            if http.statusCode == 416 { break }               // past the end
            guard (200...299).contains(http.statusCode) else { throw DownloadError.http(http.statusCode) }
            if total == nil, let range = http.value(forHTTPHeaderField: "Content-Range"),
               let last = range.split(separator: "/").last, let t = Int64(last) {
                total = t
            }
            try handle.write(contentsOf: data)
            offset += Int64(data.count)
            if let total, total > 0 {
                update(key, progress: p0 + (p1 - p0) * min(1, Double(offset) / Double(total)))
                if offset >= total { break }
            }
            if http.statusCode == 200 || data.count < chunk { break }  // server ignored Range or last chunk
        }
    }

    private static func contentLength(from url: URL) -> Int64? {
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let clen = comps.queryItems?.first(where: { $0.name == "clen" })?.value else { return nil }
        return Int64(clen)
    }

    static func merge(video: URL, audio: URL, output: URL) async throws {
        let comp = try await PlayerController.makeComposition(videoURL: video, audioURL: audio)
        guard let export = AVAssetExportSession(asset: comp, presetName: AVAssetExportPresetPassthrough) else {
            throw DownloadError.exportFailed("no export session")
        }
        export.outputURL = output
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        await export.export()
        if export.status != .completed {
            throw DownloadError.exportFailed(export.error?.localizedDescription ?? "unknown")
        }
    }

    static func saveToPhotos(_ url: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else { throw DownloadError.photosDenied }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
        }
    }

    static func safeFileName(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\?%*|\"<>:")
        let cleaned = name.components(separatedBy: bad).joined(separator: "-")
        return String(cleaned.prefix(180))
    }
}
