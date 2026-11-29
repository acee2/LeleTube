import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import UIKit
import YouTubeKit

/// Single shared player: streams progressively (starts right away, keeps buffering while you watch),
/// keeps playing in background and shows on the lock screen.
@MainActor
final class PlayerController: ObservableObject {
    static let shared = PlayerController()

    let player = AVPlayer()

    @Published private(set) var currentVideoId: String?
    @Published private(set) var resolved: ResolvedStreams?
    /// nil = Auto. Otherwise the max height (e.g. 720).
    @Published private(set) var qualityCap: Int?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    @Published var rate: Float = 1.0
    /// Video shown in the mini player when no watch screen is visible.
    @Published var currentVideo: YTVideo?
    @Published var watchScreens = 0
    @Published var isPlaying = false

    var title: String = ""
    var author: String = ""
    var artworkURL: URL?
    var onFinished: (() -> Void)?

    private enum Source { case hls(URL), direct }
    private var source: Source = .direct
    private var fallbacks: [() async throws -> AVPlayerItem] = []
    private var statusObs: NSKeyValueObservation?
    private var controlObs: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var firstItemForVideo = true
    private var artwork: MPMediaItemArtwork?
    private var loadToken = UUID()

    /// Heights offered in the quality menu.
    var availableHeights: [Int] {
        let fromStreams = (resolved?.qualities ?? []).map(\.height)
        if case .hls = source {
            let base = fromStreams.isEmpty ? [1080, 720, 480, 360, 240, 144] : fromStreams
            return Array(Set(base)).sorted(by: >)
        }
        return fromStreams
    }

    private init() {
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = true
        if #available(iOS 15.0, *) {
            player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        }
        let saved = UserDefaults.standard.float(forKey: Prefs.playbackSpeedKey)
        rate = saved > 0 ? saved : 1.0
        configureAudioSession()
        configureRemoteCommands()
        controlObs = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in
                self?.isPlaying = playing
                self?.refreshNowPlaying()
            }
        }
    }

    func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    // MARK: Loading

    func load(videoId: String, title: String, author: String, artwork: URL?, startAt: Double = 0) async {
        if currentVideoId == videoId, player.currentItem != nil { return }
        let token = UUID()
        loadToken = token
        currentVideoId = videoId
        self.title = title
        self.author = author
        self.artworkURL = artwork
        self.artwork = nil
        errorMessage = nil
        isLoading = true
        firstItemForVideo = true
        player.replaceCurrentItem(with: nil)
        resolved = nil
        qualityCap = Prefs.defaultQuality == 0 ? nil : Prefs.defaultQuality
        fallbacks = []
        loadArtwork()

        // Both lookups run in parallel; we play as soon as the first usable stream shows up.
        let streamsTask = Task { try await StreamService.shared.resolve(videoId: videoId) }
        let hlsTask = Task { await StreamService.shared.hls(videoId: videoId) }

        if let hls = await hlsTask.value, loadToken == token {
            play(hls: hls, seekTo: startAt)
            fallbacks = [{ [weak self] in
                guard let self else { throw StreamServiceError.noPlayableStream }
                return try await self.directItem(streams: try await streamsTask.value)
            }]
            if let r = try? await streamsTask.value, loadToken == token { resolved = r }
            isLoading = false
            return
        }

        do {
            let r = try await streamsTask.value
            guard loadToken == token else { return }
            resolved = r
            if let hls = r.liveHLS ?? r.autoHLS {
                play(hls: hls, seekTo: startAt)
                fallbacks = [{ [weak self] in
                    guard let self else { throw StreamServiceError.noPlayableStream }
                    return try await self.directItem(streams: r)
                }]
            } else {
                source = .direct
                setItem(try await directItem(streams: r), seekTo: startAt)
            }
        } catch {
            if loadToken == token { errorMessage = error.localizedDescription }
        }
        isLoading = false
    }

    private func play(hls: URL, seekTo: Double) {
        source = .hls(hls)
        let item = AVPlayerItem(url: hls)
        item.preferredForwardBufferDuration = 0          // let AVFoundation buffer just ahead, start ASAP
        applyCap(to: item)
        setItem(item, seekTo: seekTo)
    }

    /// Direct (non-HLS) item: progressive file when possible (plays while downloading),
    /// separate audio+video only as last resort.
    private func directItem(streams r: ResolvedStreams) async throws -> AVPlayerItem {
        let cap = qualityCap ?? 1080
        let best = r.qualities.first(where: { $0.height <= cap }) ?? r.qualities.last
        if let url = best?.progressiveURL { return AVPlayerItem(url: url) }
        // On Auto, a progressive file starts instantly: prefer it over merging separate tracks.
        if qualityCap == nil, let url = r.qualities.first(where: { $0.progressiveURL != nil })?.progressiveURL {
            return AVPlayerItem(url: url)
        }
        guard let q = best, let v = q.videoURL, let a = q.audioURL else { throw StreamServiceError.noPlayableStream }
        return AVPlayerItem(asset: try await Self.makeComposition(videoURL: v, audioURL: a))
    }

    func retry() async {
        guard let id = currentVideoId else { return }
        await StreamService.shared.invalidate(videoId: id)
        currentVideoId = nil
        await load(videoId: id, title: title, author: author, artwork: artworkURL)
    }

    /// Change quality. With HLS this is instant (no reload): AVPlayer just switches variant.
    func setQuality(_ height: Int?) async {
        qualityCap = height
        switch source {
        case .hls:
            if let item = player.currentItem { applyCap(to: item) }
        case .direct:
            guard let r = resolved else { return }
            let time = player.currentTime().seconds
            isLoading = true
            do { setItem(try await directItem(streams: r), seekTo: time.isFinite ? time : 0) }
            catch { errorMessage = error.localizedDescription }
            isLoading = false
        }
    }

    private func applyCap(to item: AVPlayerItem) {
        if let h = qualityCap {
            item.preferredMaximumResolution = CGSize(width: Double(h) * 16 / 9, height: Double(h))
        } else {
            item.preferredMaximumResolution = .zero
        }
    }

    static func makeComposition(videoURL: URL, audioURL: URL) async throws -> AVAsset {
        let vAsset = AVURLAsset(url: videoURL)
        let aAsset = AVURLAsset(url: audioURL)
        async let vTracks = vAsset.loadTracks(withMediaType: .video)
        async let aTracks = aAsset.loadTracks(withMediaType: .audio)
        async let vDur = vAsset.load(.duration)
        async let aDur = aAsset.load(.duration)
        let (vt, at, vd, ad) = try await (vTracks, aTracks, vDur, aDur)
        guard let vTrack = vt.first, let aTrack = at.first else { throw StreamServiceError.noPlayableStream }
        let duration = CMTimeMinimum(vd, ad)
        let range = CMTimeRange(start: .zero, duration: duration)
        let comp = AVMutableComposition()
        let cv = comp.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        let ca = comp.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
        try cv?.insertTimeRange(range, of: vTrack, at: .zero)
        try ca?.insertTimeRange(range, of: aTrack, at: .zero)
        if let transform = try? await vTrack.load(.preferredTransform) {
            cv?.preferredTransform = transform
        }
        return comp
    }

    private func setItem(_ item: AVPlayerItem, seekTo: Double) {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onFinished?() }
        }
        statusObs = item.observe(\.status, options: [.new]) { [weak self] it, _ in
            let status = it.status
            Task { @MainActor in self?.itemStatusChanged(status, item: it) }
        }
        player.replaceCurrentItem(with: item)
        if seekTo > 1 {
            player.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600))
        }
        if Prefs.autoStart || !firstItemForVideo { player.playImmediately(atRate: rate) }
        firstItemForVideo = false
        refreshNowPlaying()
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, item: AVPlayerItem) {
        guard item === player.currentItem else { return }
        switch status {
        case .readyToPlay:
            refreshNowPlaying()
        case .failed:
            // HLS refused (it happens): fall back to the direct stream.
            guard !fallbacks.isEmpty else {
                errorMessage = item.error?.localizedDescription ?? String(localized: "No playable stream was found for this video.")
                return
            }
            let next = fallbacks.removeFirst()
            let time = player.currentTime().seconds
            source = .direct
            isLoading = true
            Task {
                do { setItem(try await next(), seekTo: time.isFinite ? time : 0) }
                catch { errorMessage = error.localizedDescription }
                isLoading = false
            }
        default:
            break
        }
    }

    // MARK: Controls

    func setRate(_ r: Float) {
        rate = r
        UserDefaults.standard.set(r, forKey: Prefs.playbackSpeedKey)
        if player.rate != 0 { player.rate = r }
        refreshNowPlaying()
    }

    func seek(to seconds: Int) {
        seek(toSeconds: Double(seconds))
        if player.rate == 0 { player.playImmediately(atRate: rate) }
    }

    func seek(toSeconds s: Double) {
        player.seek(to: CMTime(seconds: s, preferredTimescale: 600)) { [weak self] _ in
            Task { @MainActor in self?.refreshNowPlaying() }
        }
    }

    func togglePlay() {
        if player.rate == 0 { player.playImmediately(atRate: rate) } else { player.pause() }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoId = nil
        currentVideo = nil
        resolved = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Lock screen / Control Center

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.player.playImmediately(atRate: self.rate); return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.player.pause(); return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.togglePlay(); return .success
        }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.seek(toSeconds: self.player.currentTime().seconds + 10); return .success
        }
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            self.seek(toSeconds: max(0, self.player.currentTime().seconds - 10)); return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(toSeconds: e.positionTime); return .success
        }
    }

    private func loadArtwork() {
        guard let url = artworkURL else { return }
        let id = currentVideoId
        Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url), let image = UIImage(data: data),
                  id == currentVideoId else { return }
            artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            refreshNowPlaying()
        }
    }

    /// Full "Now Playing" info so the iPhone's own player appears on the lock screen and in Control Center.
    func refreshNowPlaying() {
        guard currentVideoId != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyPlaybackRate: player.rate == 0 ? 0.0 : Double(rate),
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(rate)
        ]
        let elapsed = player.currentTime().seconds
        if elapsed.isFinite { info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed }
        if let d = player.currentItem?.duration.seconds, d.isFinite, d > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = d
            info[MPNowPlayingInfoPropertyIsLiveStream] = false
        } else if player.currentItem != nil, player.currentItem?.status == .readyToPlay {
            info[MPNowPlayingInfoPropertyIsLiveStream] = true
        }
        if let artwork { info[MPMediaItemPropertyArtwork] = artwork }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }
}
