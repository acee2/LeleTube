import Foundation
import AVFoundation
import AVKit
import MediaPlayer
import UIKit
import YouTubeKit

/// Single shared player so audio keeps going in background / PiP.
@MainActor
final class PlayerController: ObservableObject {
    static let shared = PlayerController()

    let player = AVPlayer()

    @Published private(set) var currentVideoId: String?
    @Published private(set) var resolved: ResolvedStreams?
    @Published private(set) var currentQuality: QualityOption?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    @Published var rate: Float = 1.0
    /// Video shown in the mini player when no watch screen is visible.
    @Published var currentVideo: YTVideo?
    @Published var watchScreens = 0
    @Published var isPlaying = false
    private var rateObservation: NSKeyValueObservation?

    var title: String = ""
    var author: String = ""
    var artworkURL: URL?

    private var endObserver: NSObjectProtocol?
    private var firstItemForVideo = true
    var onFinished: (() -> Void)?

    private init() {
        player.allowsExternalPlayback = true
        let saved = UserDefaults.standard.float(forKey: Prefs.playbackSpeedKey)
        rate = saved > 0 ? saved : 1.0
        configureAudioSession()
        configureRemoteCommands()
        rateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            let playing = p.timeControlStatus != .paused
            Task { @MainActor in self?.isPlaying = playing }
        }
    }

    func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    // MARK: Loading

    func load(videoId: String, title: String, author: String, artwork: URL?, startAt: Double = 0) async {
        if currentVideoId == videoId, player.currentItem != nil { return }
        currentVideoId = videoId
        self.title = title
        self.author = author
        self.artworkURL = artwork
        errorMessage = nil
        isLoading = true
        firstItemForVideo = true
        player.replaceCurrentItem(with: nil)
        resolved = nil
        currentQuality = nil

        do {
            let r = try await StreamService.shared.resolve(videoId: videoId)
            guard currentVideoId == videoId else { return }
            resolved = r
            if let hls = r.liveHLS {
                setItem(AVPlayerItem(url: hls), seekTo: 0)
            } else if Prefs.defaultQuality == 0, let hls = r.autoHLS {
                // Fastest start: native adaptive HLS.
                currentQuality = nil
                setItem(AVPlayerItem(url: hls), seekTo: startAt)
            } else {
                let preferred = Prefs.defaultQuality
                let q = r.qualities.first(where: { preferred == 0 || $0.height <= preferred }) ?? r.qualities.last!
                try await apply(quality: q, seekTo: startAt)
            }
        } catch {
            if currentVideoId == videoId {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
    }

    func retry() async {
        guard let id = currentVideoId else { return }
        await StreamService.shared.invalidate(videoId: id)
        currentVideoId = nil
        await load(videoId: id, title: title, author: author, artwork: artworkURL)
    }

    func select(quality: QualityOption) async {
        let time = player.currentTime().seconds
        isLoading = true
        do {
            try await apply(quality: quality, seekTo: time.isFinite ? time : 0)
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func selectAuto() async {
        guard let hls = resolved?.autoHLS else { return }
        let time = player.currentTime().seconds
        currentQuality = nil
        setItem(AVPlayerItem(url: hls), seekTo: time.isFinite ? time : 0)
    }

    private func apply(quality: QualityOption, seekTo: Double) async throws {
        let item: AVPlayerItem
        if let url = quality.progressiveURL {
            item = AVPlayerItem(url: url)
        } else if let v = quality.videoURL, let a = quality.audioURL {
            item = AVPlayerItem(asset: try await Self.makeComposition(videoURL: v, audioURL: a))
        } else {
            throw StreamServiceError.noPlayableStream
        }
        currentQuality = quality
        setItem(item, seekTo: seekTo)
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
        player.replaceCurrentItem(with: item)
        if seekTo > 1 {
            player.seek(to: CMTime(seconds: seekTo, preferredTimescale: 600))
        }
        if Prefs.autoStart || !firstItemForVideo { player.playImmediately(atRate: rate) }
        firstItemForVideo = false
        updateNowPlaying()
    }

    // MARK: Controls

    func setRate(_ r: Float) {
        rate = r
        UserDefaults.standard.set(r, forKey: Prefs.playbackSpeedKey)
        if player.rate != 0 { player.rate = r }
    }

    func seek(to seconds: Int) {
        player.seek(to: CMTime(seconds: Double(seconds), preferredTimescale: 600))
        if player.rate == 0 { player.playImmediately(atRate: rate) }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        currentVideoId = nil
        currentVideo = nil
        resolved = nil
        currentQuality = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Lock screen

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
            guard let self else { return .commandFailed }
            if self.player.rate == 0 { self.player.playImmediately(atRate: self.rate) } else { self.player.pause() }
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [10]
        center.skipForwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            let t = self.player.currentTime().seconds + 10
            self.player.seek(to: CMTime(seconds: t, preferredTimescale: 600)); return .success
        }
        center.skipBackwardCommand.preferredIntervals = [10]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            guard let self else { return .commandFailed }
            let t = max(0, self.player.currentTime().seconds - 10)
            self.player.seek(to: CMTime(seconds: t, preferredTimescale: 600)); return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.player.seek(to: CMTime(seconds: e.positionTime, preferredTimescale: 600)); return .success
        }
    }

    private func updateNowPlaying() {
        let info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: author,
            MPNowPlayingInfoPropertyPlaybackRate: rate
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        guard let artworkURL else { return }
        Task {
            var info = info
            if let (data, _) = try? await URLSession.shared.data(from: artworkURL), let image = UIImage(data: data) {
                let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                info[MPMediaItemPropertyArtwork] = art
                if let d = try? await self.player.currentItem?.asset.load(.duration), d.isNumeric {
                    info[MPMediaItemPropertyPlaybackDuration] = d.seconds
                }
                MPNowPlayingInfoCenter.default().nowPlayingInfo = info
            }
        }
    }
}
