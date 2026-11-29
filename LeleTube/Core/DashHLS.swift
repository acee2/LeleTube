import Foundation
import AVFoundation

/// One adaptive (DASH) track: a fragmented MP4 that YouTube serves in byte ranges.
struct DashTrack: Hashable {
    let url: URL
    let initRange: ClosedRange<Int>
    let indexRange: ClosedRange<Int>
    let bandwidth: Int
    let codecs: String
    let width: Int?
    let height: Int?
    let fps: Int?
    let language: String?
    let languageName: String?
    let isDefault: Bool
}

struct DashManifest {
    let videos: [DashTrack]   // H.264, high → low
    let audios: [DashTrack]   // one per language (best bitrate), AAC
    let duration: Double
}

/// Plays YouTube's DASH streams the way the YouTube app does: small byte-range segments
/// fetched on demand, every audio language as a selectable track, adaptive quality.
/// It builds HLS playlists on the fly (served through a custom URL scheme) that point
/// straight at YouTube's servers, so AVPlayer starts after the first few hundred KB.
final class DashHLSLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let scheme = "lelehls"
    let manifest: DashManifest
    let preferredLanguage: String
    let queue = DispatchQueue(label: "lele.dashhls")
    private var playlistCache: [String: Data] = [:]
    private let lock = NSLock()

    init(manifest: DashManifest, preferredLanguage: String) {
        self.manifest = manifest
        self.preferredLanguage = preferredLanguage
    }

    /// Builds the asset; keep a strong reference to the loader for as long as the asset is used.
    func makeAsset(videoId: String) -> AVURLAsset {
        let asset = AVURLAsset(url: URL(string: "\(Self.scheme)://\(videoId)/master.m3u8")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    // MARK: Playlists

    private var defaultAudioIndex: Int? {
        if let i = manifest.audios.firstIndex(where: { AudioLanguage.matches($0.language, preferredLanguage) }) { return i }
        if let i = manifest.audios.firstIndex(where: { $0.isDefault }) { return i }
        return manifest.audios.isEmpty ? nil : 0
    }

    private func masterPlaylist(host: String) -> Data {
        var m = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        let def = defaultAudioIndex
        var seenNames = Set<String>()
        for (i, a) in manifest.audios.enumerated() {
            var name = a.languageName ?? (a.language.flatMap { Locale.current.localizedString(forLanguageCode: $0)?.capitalized } ?? "Audio")
            if !seenNames.insert(name).inserted { name += " \(i + 1)" }
            name = name.replacingOccurrences(of: "\"", with: "'")
            var line = "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"\(name)\""
            if let lang = a.language, !lang.isEmpty { line += ",LANGUAGE=\"\(lang)\"" }
            line += ",DEFAULT=\(i == def ? "YES" : "NO"),AUTOSELECT=YES,URI=\"\(Self.scheme)://\(host)/a/\(i).m3u8\"\n"
            m += line
        }
        let audioBW = manifest.audios.map(\.bandwidth).max() ?? 128_000
        let audioCodec = manifest.audios.first?.codecs ?? "mp4a.40.2"
        // AVPlayer starts with the FIRST variant listed: put a light one (≤480p) first so playback begins
        // after a few hundred KB, then it climbs to the best quality the connection allows.
        let startIndex = manifest.videos.firstIndex(where: { ($0.height ?? 0) <= 480 }) ?? max(0, manifest.videos.count - 1)
        let order = [startIndex] + manifest.videos.indices.filter { $0 != startIndex }
        for i in order {
            let v = manifest.videos[i]
            var inf = "#EXT-X-STREAM-INF:BANDWIDTH=\(v.bandwidth + audioBW),CODECS=\"\(v.codecs),\(audioCodec)\""
            if let w = v.width, let h = v.height { inf += ",RESOLUTION=\(w)x\(h)" }
            if let f = v.fps { inf += ",FRAME-RATE=\(f)" }
            if !manifest.audios.isEmpty { inf += ",AUDIO=\"aud\"" }
            m += inf + "\n\(Self.scheme)://\(host)/v/\(i).m3u8\n"
        }
        return Data(m.utf8)
    }

    private func mediaPlaylist(for track: DashTrack) async throws -> Data {
        // The sidx box lists every segment's size and duration: one tiny request.
        var req = URLRequest(url: track.url)
        req.setValue("bytes=\(track.indexRange.lowerBound)-\(track.indexRange.upperBound)", forHTTPHeaderField: "Range")
        let (data, _) = try await URLSession.shared.data(for: req)
        guard let sidx = SidxParser.parse(data) else { throw StreamServiceError.noPlayableStream }

        var offset = track.indexRange.upperBound + 1 + Int(sidx.firstOffset)
        var lines: [String] = []
        var maxDur = 1.0
        for ref in sidx.references {
            let dur = Double(ref.duration) / Double(sidx.timescale)
            maxDur = max(maxDur, dur)
            lines.append("#EXTINF:\(String(format: "%.3f", dur)),")
            lines.append("#EXT-X-BYTERANGE:\(ref.size)@\(offset)")
            lines.append(track.url.absoluteString)
            offset += Int(ref.size)
        }
        let initLen = track.initRange.upperBound - track.initRange.lowerBound + 1
        var p = "#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:\(Int(maxDur.rounded(.up)))\n#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n"
        p += "#EXT-X-MAP:URI=\"\(track.url.absoluteString)\",BYTERANGE=\"\(initLen)@\(track.initRange.lowerBound)\"\n"
        p += lines.joined(separator: "\n") + "\n#EXT-X-ENDLIST\n"
        return Data(p.utf8)
    }

    // MARK: AVAssetResourceLoaderDelegate

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest) -> Bool {
        guard let url = loadingRequest.request.url, url.scheme == Self.scheme, let host = url.host else { return false }
        let path = url.path
        if path.hasSuffix("master.m3u8") {
            finish(loadingRequest, with: masterPlaylist(host: host))
            return true
        }
        let parts = path.split(separator: "/")
        guard parts.count == 2, let idx = Int(parts[1].replacingOccurrences(of: ".m3u8", with: "")) else { return false }
        let kind = String(parts[0])
        let track: DashTrack? = kind == "v" ? manifest.videos[safe: idx] : manifest.audios[safe: idx]
        guard let track else { return false }
        let key = "\(kind)\(idx)"
        lock.lock(); let cached = playlistCache[key]; lock.unlock()
        if let cached {
            finish(loadingRequest, with: cached)
            return true
        }
        Task {
            do {
                let data = try await mediaPlaylist(for: track)
                lock.lock(); playlistCache[key] = data; lock.unlock()
                queue.async { self.finish(loadingRequest, with: data) }
            } catch {
                queue.async { loadingRequest.finishLoading(with: error) }
            }
        }
        return true
    }

    private func finish(_ request: AVAssetResourceLoadingRequest, with data: Data) {
        guard !request.isCancelled, !request.isFinished else { return }
        request.contentInformationRequest?.contentType = "public.m3u-playlist"
        request.contentInformationRequest?.contentLength = Int64(data.count)
        request.contentInformationRequest?.isByteRangeAccessSupported = false
        request.dataRequest?.respond(with: data)
        request.finishLoading()
    }
}

/// Minimal ISO-BMFF "sidx" reader.
enum SidxParser {
    struct Reference { let size: UInt32; let duration: UInt32 }
    struct Sidx { let timescale: UInt32; let firstOffset: UInt64; let references: [Reference] }

    static func parse(_ data: Data) -> Sidx? {
        let b = [UInt8](data)
        var pos = 0
        // Find the sidx box (normally at offset 0 of the index range).
        while pos + 8 <= b.count {
            let size = Int(u32(b, pos))
            let type = String(bytes: b[(pos + 4)..<(pos + 8)], encoding: .ascii)
            if type == "sidx" { break }
            guard size >= 8 else { return nil }
            pos += size
        }
        guard pos + 12 <= b.count else { return nil }
        var p = pos + 8
        let version = b[p]; p += 4            // version + flags
        p += 4                                // reference_ID
        let timescale = u32(b, p); p += 4
        let firstOffset: UInt64
        if version == 0 {
            p += 4                            // earliest_presentation_time
            firstOffset = UInt64(u32(b, p)); p += 4
        } else {
            p += 8
            guard p + 8 <= b.count else { return nil }
            firstOffset = (UInt64(u32(b, p)) << 32) | UInt64(u32(b, p + 4)); p += 8
        }
        p += 2                                // reserved
        guard p + 2 <= b.count else { return nil }
        let count = Int(UInt16(b[p]) << 8 | UInt16(b[p + 1])); p += 2
        var refs: [Reference] = []
        refs.reserveCapacity(count)
        for _ in 0..<count {
            guard p + 12 <= b.count else { break }
            let size = u32(b, p) & 0x7FFF_FFFF
            let dur = u32(b, p + 4)
            refs.append(Reference(size: size, duration: dur))
            p += 12
        }
        guard timescale > 0, !refs.isEmpty else { return nil }
        return Sidx(timescale: timescale, firstOffset: firstOffset, references: refs)
    }

    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        guard i + 4 <= b.count else { return 0 }
        return UInt32(b[i]) << 24 | UInt32(b[i + 1]) << 16 | UInt32(b[i + 2]) << 8 | UInt32(b[i + 3])
    }
}

extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
