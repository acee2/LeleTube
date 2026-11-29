import Foundation
import StreamKit
import YouTubeKit

/// One selectable quality (video height) with the URLs needed to play / download it.
struct QualityOption: Identifiable, Hashable {
    let height: Int
    let fps: Int?
    /// Progressive stream (video + audio in one file). Preferred when present.
    let progressiveURL: URL?
    /// Video-only stream, to be combined with `audioURL`.
    let videoURL: URL?
    let audioURL: URL?
    let approxBytes: Int64?

    var id: Int { height }
    var label: String { "\(height)p" }
}

struct AudioOption: Identifiable, Hashable {
    let url: URL
    let bitrate: Int
    let fileExtension: String
    var id: URL { url }
    var label: String { "\(max(1, bitrate / 1000)) kbps · \(fileExtension)" }
}

struct ResolvedStreams {
    let qualities: [QualityOption]      // sorted high → low, max 1080p, natively playable (H.264)
    let audio: [AudioOption]            // m4a, best first
    let liveHLS: URL?
    /// HLS manifest for regular videos (when YouTube provides one): starts fastest, adapts up to 1080p.
    var autoHLS: URL? = nil
}

enum StreamServiceError: LocalizedError {
    case noPlayableStream
    var errorDescription: String? {
        String(localized: "No playable stream was found for this video.")
    }
}

actor StreamService {
    static let shared = StreamService()

    private var cache: [String: (Date, ResolvedStreams)] = [:]

    private var inFlight: [String: Task<ResolvedStreams, Error>] = [:]

    func resolve(videoId: String, forceRefresh: Bool = false) async throws -> ResolvedStreams {
        if !forceRefresh, let entry = cache[videoId], Date().timeIntervalSince(entry.0) < 60 * 60 * 3 {
            return entry.1
        }
        if !forceRefresh, let running = inFlight[videoId] {
            return try await running.value
        }
        let task = Task { try await self.fetch(videoId: videoId) }
        inFlight[videoId] = task
        defer { inFlight[videoId] = nil }
        return try await task.value
    }

    private func fetch(videoId: String) async throws -> ResolvedStreams {
        let yt = YouTube(videoID: videoId, methods: [.local, .remote])

        var streams: [StreamKit.Stream] = []
        var streamError: Error?
        do {
            streams = try await yt.streams
        } catch {
            streamError = error
        }
        // Private videos of the signed-in owner: retry with the account cookies.
        if streams.isEmpty, let cookies = await MainActor.run(body: { AppState.shared.isLoggedIn ? AppState.shared.model.cookies : nil }) {
            let authed = YouTube(videoID: videoId, methods: [.local])
            authed.authCookies = cookies
            if let s = try? await authed.streams, !s.isEmpty {
                streams = s
                streamError = nil
            }
        }
        let hls = try? await yt.livestreams.first(where: { $0.streamType == .hls })?.url

        // Livestreams (or videos with only HLS): use HLS.
        if streams.isEmpty {
            if let hls {
                let resolved = ResolvedStreams(qualities: [], audio: [], liveHLS: hls)
                cache[videoId] = (Date(), resolved)
                return resolved
            }
            throw streamError ?? StreamServiceError.noPlayableStream
        }
        let audio: [AudioOption] = streams
            .filter { $0.includesAudioTrack && !$0.includesVideoTrack && $0.fileExtension == .m4a }
            .sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }
            .map { AudioOption(url: $0.url, bitrate: $0.bitrate ?? 0, fileExtension: "m4a") }

        var byHeight: [Int: QualityOption] = [:]

        // Progressive (360p usually).
        for s in streams where s.includesVideoAndAudioTrack && s.isNativelyPlayable && s.fileExtension == .mp4 {
            guard let h = s.videoResolution, h <= 1080 else { continue }
            byHeight[h] = QualityOption(height: h, fps: nil, progressiveURL: s.url, videoURL: nil, audioURL: nil, approxBytes: nil)
        }

        // Adaptive H.264 video-only, paired with best m4a audio.
        let bestAudio = audio.first?.url
        let videoOnly = streams
            .filter { $0.includesVideoTrack && !$0.includesAudioTrack && $0.fileExtension == .mp4 && $0.isNativelyPlayable }
            .sorted { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) }
        for s in videoOnly {
            guard let h = s.videoResolution, h <= 1080, let bestAudio else { continue }
            if let existing = byHeight[h], existing.progressiveURL != nil { continue }
            if byHeight[h] == nil {
                byHeight[h] = QualityOption(height: h, fps: nil, progressiveURL: nil, videoURL: s.url, audioURL: bestAudio, approxBytes: nil)
            }
        }

        let qualities = byHeight.values.sorted { $0.height > $1.height }
        guard !qualities.isEmpty || hls != nil else { throw StreamServiceError.noPlayableStream }
        let resolved = ResolvedStreams(qualities: qualities, audio: audio, liveHLS: qualities.isEmpty ? hls : nil, autoHLS: hls)
        cache[videoId] = (Date(), resolved)
        return resolved
    }

    private var hlsCache: [String: (Date, URL)] = [:]
    private var hlsInFlight: [String: Task<URL?, Never>] = [:]

    /// HLS manifest from YouTube's iOS client: starts in a moment and keeps buffering while you watch.
    func hls(videoId: String) async -> URL? {
        if let e = hlsCache[videoId], Date().timeIntervalSince(e.0) < 60 * 60 * 3 { return e.1 }
        if let running = hlsInFlight[videoId] { return await running.value }
        let task = Task<URL?, Never> {
            let model = await MainActor.run { AppState.shared.model }
            let infos = try? await YTVideo(videoId: videoId).fetchStreamingInfosThrowing(youtubeModel: model)
            return infos?.streamingURL
        }
        hlsInFlight[videoId] = task
        let url = await task.value
        hlsInFlight[videoId] = nil
        if let url { hlsCache[videoId] = (Date(), url) }
        return url
    }

    /// Fire-and-forget warm-up, called when the user taps a video.
    nonisolated static func prefetch(_ videoId: String) {
        Task.detached(priority: .userInitiated) { _ = await shared.hls(videoId: videoId) }
        Task.detached(priority: .utility) { _ = try? await shared.resolve(videoId: videoId) }
    }

    func invalidate(videoId: String) {
        cache[videoId] = nil
        hlsCache[videoId] = nil
    }
}
