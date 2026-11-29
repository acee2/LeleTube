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
    /// e.g. "Italian", "English (original)". nil for single-language videos.
    var languageName: String? = nil
    /// e.g. "it", "en-US".
    var languageCode: String? = nil
    var isDefault: Bool = false
    var id: URL { url }
    var label: String {
        let kbps = "\(max(1, bitrate / 1000)) kbps"
        return [languageName, kbps, fileExtension].compactMap { $0 }.joined(separator: " · ")
    }
}

/// What the fast player lookup returns.
struct FastPlayback {
    var hls: URL?
    var captions: [YTCaption] = []
}

enum AudioLanguage {
    /// Preferred audio language: user setting, otherwise the iPhone's language.
    static var preferred: String {
        if let s = UserDefaults.standard.string(forKey: Prefs.audioLanguageKey), !s.isEmpty { return s }
        return Locale.current.language.languageCode?.identifier ?? "en"
    }
    static func matches(_ code: String?, _ lang: String) -> Bool {
        guard let code else { return false }
        return code.lowercased().hasPrefix(lang.lowercased())
    }
}

struct ResolvedStreams {
    let qualities: [QualityOption]      // sorted high → low, max 1080p, natively playable (H.264)
    let audio: [AudioOption]            // m4a, best first
    let liveHLS: URL?
    /// HLS manifest for regular videos (when YouTube provides one): starts fastest, adapts up to 1080p.
    var autoHLS: URL? = nil
    /// Adaptive tracks to stream in small chunks, YouTube-style (all audio languages included).
    var dash: DashManifest? = nil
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
            .map { AudioOption(url: $0.url, bitrate: $0.bitrate ?? 0, fileExtension: "m4a",
                               languageName: $0.audioTrackName,
                               languageCode: $0.audioTrackId.map { String($0.split(separator: ".").first ?? "") },
                               isDefault: $0.audioTrackIsDefault) }

        var byHeight: [Int: QualityOption] = [:]

        // Progressive (360p usually).
        for s in streams where s.includesVideoAndAudioTrack && s.isNativelyPlayable && s.fileExtension == .mp4 {
            guard let h = s.videoResolution, h <= 1080 else { continue }
            byHeight[h] = QualityOption(height: h, fps: nil, progressiveURL: s.url, videoURL: nil, audioURL: nil, approxBytes: nil)
        }

        // Adaptive H.264 video-only, paired with best m4a audio.
        // Dubbed videos: pick the track in the user's language, else the original/default one.
        let lang = AudioLanguage.preferred
        let bestAudio = (audio.first(where: { AudioLanguage.matches($0.languageCode, lang) })
            ?? audio.first(where: { $0.isDefault })
            ?? audio.first)?.url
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

        // DASH tracks (byte-range streaming like the YouTube app).
        var dashVideos: [DashTrack] = []
        var seenVideo = Set<String>()
        for s in streams.sorted(by: { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) })
        where s.includesVideoTrack && !s.includesAudioTrack && s.fileExtension == .mp4 && s.isNativelyPlayable {
            guard let ir = s.initRange, let xr = s.indexRange, let h = s.height ?? s.videoResolution, h <= 1080,
                  let codecs = s.codecsString, codecs.hasPrefix("avc1") else { continue }
            let key = "\(h)-\(s.fps ?? 30)"
            guard seenVideo.insert(key).inserted else { continue }
            dashVideos.append(DashTrack(url: s.url, initRange: ir, indexRange: xr, bandwidth: s.bitrate ?? 1_000_000,
                                        codecs: codecs, width: s.width, height: h, fps: s.fps,
                                        language: nil, languageName: nil, isDefault: false))
        }
        var dashAudios: [DashTrack] = []
        var seenLang = Set<String>()
        for s in streams.sorted(by: { ($0.bitrate ?? 0) > ($1.bitrate ?? 0) })
        where s.includesAudioTrack && !s.includesVideoTrack && s.fileExtension == .m4a {
            guard let ir = s.initRange, let xr = s.indexRange else { continue }
            let lang = s.audioTrackId.map { String($0.split(separator: ".").first ?? "") }
            guard seenLang.insert(lang ?? "_").inserted else { continue }
            dashAudios.append(DashTrack(url: s.url, initRange: ir, indexRange: xr, bandwidth: s.bitrate ?? 128_000,
                                        codecs: s.codecsString ?? "mp4a.40.2", width: nil, height: nil, fps: nil,
                                        language: lang, languageName: s.audioTrackName, isDefault: s.audioTrackIsDefault))
        }
        let durationMs = streams.compactMap(\.durationMs).max() ?? 0
        let dash: DashManifest? = (!dashVideos.isEmpty && !dashAudios.isEmpty)
            ? DashManifest(videos: dashVideos.sorted { ($0.height ?? 0) > ($1.height ?? 0) }, audios: dashAudios, duration: Double(durationMs) / 1000)
            : nil
        guard !qualities.isEmpty || hls != nil else { throw StreamServiceError.noPlayableStream }
        let resolved = ResolvedStreams(qualities: qualities, audio: audio, liveHLS: qualities.isEmpty ? hls : nil, autoHLS: hls, dash: dash)
        cache[videoId] = (Date(), resolved)
        return resolved
    }

    private var fastCache: [String: (Date, FastPlayback)] = [:]
    private var fastInFlight: [String: Task<FastPlayback, Never>] = [:]

    /// Quickest way to start: ask YouTube's iOS app API for the HLS manifest (one small request),
    /// racing the library lookup. HLS starts immediately and keeps buffering while you watch.
    func fast(videoId: String) async -> FastPlayback {
        if let e = fastCache[videoId], Date().timeIntervalSince(e.0) < 60 * 60 * 2 { return e.1 }
        if let running = fastInFlight[videoId] { return await running.value }
        let task = Task<FastPlayback, Never> {
            await withTaskGroup(of: FastPlayback?.self) { group -> FastPlayback in
                group.addTask { await Self.iosPlayer(videoId: videoId) }
                group.addTask {
                    let model = await MainActor.run { AppState.shared.model }
                    guard let infos = try? await YTVideo(videoId: videoId).fetchStreamingInfosThrowing(youtubeModel: model) else { return nil }
                    return FastPlayback(hls: infos.streamingURL, captions: infos.captions)
                }
                var merged = FastPlayback()
                for await r in group {
                    guard let r else { continue }
                    if merged.captions.isEmpty { merged.captions = r.captions }
                    if merged.hls == nil, let h = r.hls {
                        merged.hls = h
                        if !merged.captions.isEmpty { group.cancelAll(); break }
                    }
                }
                return merged
            }
        }
        fastInFlight[videoId] = task
        let r = await task.value
        fastInFlight[videoId] = nil
        if r.hls != nil { fastCache[videoId] = (Date(), r) }
        return r
    }

    func hls(videoId: String) async -> URL? { await fast(videoId: videoId).hls }

    private static func iosPlayer(videoId: String) async -> FastPlayback? {
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        let region = Locale.current.region?.identifier ?? "US"
        let version = "20.10.4"
        let body: [String: Any] = [
            "context": ["client": [
                "clientName": "IOS", "clientVersion": version,
                "deviceMake": "Apple", "deviceModel": "iPhone16,2",
                "osName": "iPhone", "osVersion": "18.3.2.22D82",
                "hl": lang, "gl": region
            ]],
            "videoId": videoId, "contentCheckOk": true, "racyCheckOk": true
        ]
        var req = URLRequest(url: URL(string: "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("com.google.ios.youtube/\(version) (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)", forHTTPHeaderField: "User-Agent")
        req.setValue("5", forHTTPHeaderField: "X-YouTube-Client-Name")
        req.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
        guard let (data, _) = try? await URLSession.shared.data(for: req),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let streaming = json["streamingData"] as? [String: Any]
        let hls = (streaming?["hlsManifestUrl"] as? String).flatMap(URL.init(string:))
        var caps: [YTCaption] = []
        if let tracks = ((json["captions"] as? [String: Any])?["playerCaptionsTracklistRenderer"] as? [String: Any])?["captionTracks"] as? [[String: Any]] {
            for t in tracks {
                guard let base = t["baseUrl"] as? String, let url = URL(string: base),
                      let code = t["languageCode"] as? String else { continue }
                let nameObj = t["name"] as? [String: Any]
                let name = (nameObj?["simpleText"] as? String)
                    ?? ((nameObj?["runs"] as? [[String: Any]])?.compactMap { $0["text"] as? String }.joined())
                    ?? code
                caps.append(YTCaption(languageCode: code, languageName: name, url: url, isTranslated: false,
                                      isAutoGenerated: (t["kind"] as? String) == "asr"))
            }
        }
        if hls == nil && caps.isEmpty { return nil }
        return FastPlayback(hls: hls, captions: caps)
    }

    /// Fire-and-forget warm-up, called when the user taps a video.
    nonisolated static func prefetch(_ videoId: String) {
        Task.detached(priority: .userInitiated) { _ = await shared.fast(videoId: videoId) }
    }

    func invalidate(videoId: String) {
        cache[videoId] = nil
        fastCache[videoId] = nil
    }
}
