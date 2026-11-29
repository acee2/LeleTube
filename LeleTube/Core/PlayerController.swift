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

    // Audio languages (dubs) and subtitles
    @Published private(set) var audioChoices: [AudioChoice] = []
    @Published private(set) var currentAudioId: String?
    @Published private(set) var captionTracks: [YTCaption] = []
    @Published private(set) var selectedCaption: YTCaption?
    @Published private(set) var captionParts: [VideoCaptionsResponse.CaptionPart] = []

    // Queue
    /// Videos that "next" plays (filled by the watch screen with the recommendations).
    var upNext: [YTVideo] = []
    private var history: [YTVideo] = []
    private var hlsAudioGroup: AVMediaSelectionGroup?
    private var hlsAudioOptions: [AVMediaSelectionOption] = []
    private var userPickedAudio = false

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
        UIApplication.shared.beginReceivingRemoteControlEvents()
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
        directAudioOverride = nil
        loadArtwork()

        audioChoices = []
        currentAudioId = nil
        captionTracks = []
        selectedCaption = nil
        captionParts = []
        hlsAudioGroup = nil
        hlsAudioOptions = []
        userPickedAudio = false

        // 1) One small request for the HLS manifest → playback starts right away and buffers as you watch.
        let fast = await StreamService.shared.fast(videoId: videoId)
        guard loadToken == token else { return }
        setCaptionTracks(fast.captions)

        if let hls = fast.hls {
            play(hls: hls, seekTo: startAt)
            fallbacks = [{
                let r = try await StreamService.shared.resolve(videoId: videoId)
                return try await PlayerController.shared.directItem(streams: r)
            }]
            isLoading = false
            // 2) In the background: full stream list (downloads, quality list, dubbed audio).
            Task {
                guard let r = try? await StreamService.shared.resolve(videoId: videoId), loadToken == token else { return }
                resolved = r
                await reconcileAudioLanguages()
            }
            return
        }

        do {
            let r = try await StreamService.shared.resolve(videoId: videoId)
            guard loadToken == token else { return }
            resolved = r
            if let hls = r.liveHLS ?? r.autoHLS {
                play(hls: hls, seekTo: startAt)
                fallbacks = [{ try await PlayerController.shared.directItem(streams: r) }]
            } else {
                source = .direct
                setItem(try await directItem(streams: r), seekTo: startAt)
                rebuildDirectAudioChoices()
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
        item.startsOnFirstEligibleVariant = true          // start on a light variant, then climb
        applyCap(to: item)
        setItem(item, seekTo: seekTo)
    }

    /// Direct (non-HLS) item: progressive file when possible (plays while downloading),
    /// separate audio+video only as last resort.
    private var directAudioOverride: URL?

    fileprivate func directItem(streams r: ResolvedStreams) async throws -> AVPlayerItem {
        let cap = qualityCap ?? 1080
        let best = r.qualities.first(where: { $0.height <= cap }) ?? r.qualities.last
        // A chosen dub needs separate audio: skip progressive (it only has the original audio).
        if let override = directAudioOverride,
           let q = r.qualities.first(where: { $0.height <= cap && $0.videoURL != nil }) ?? r.qualities.first(where: { $0.videoURL != nil }),
           let v = q.videoURL {
            return AVPlayerItem(asset: try await Self.makeComposition(videoURL: v, audioURL: override))
        }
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
            Task { @MainActor in
                guard let self else { return }
                self.onFinished?()
                if Prefs.autoplay { self.playNext() }
            }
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
            if case .hls = source { Task { await loadHLSAudioOptions(item) } }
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

    // MARK: Queue

    var hasNext: Bool { !upNext.isEmpty }

    func playNext() {
        guard let next = upNext.first else { return }
        if let cur = currentVideo { history.append(cur) }
        start(next)
    }

    func playPrevious() {
        let t = player.currentTime().seconds
        if t.isFinite, t > 3 || history.isEmpty {
            seek(toSeconds: 0)
            return
        }
        guard let prev = history.popLast() else { return }
        start(prev)
    }

    private func start(_ v: YTVideo) {
        upNext = []
        currentVideo = v
        Task {
            await load(videoId: v.videoId, title: v.title ?? "", author: v.channel?.name ?? "", artwork: v.bestThumbnail)
            if upNext.isEmpty, let more = try? await v.fetchMoreInfosThrowing(youtubeModel: AppState.shared.model),
               currentVideo?.videoId == v.videoId {
                upNext = more.recommendedVideos.compactMap { $0 as? YTVideo }
            }
        }
    }

    // MARK: Audio languages

    private func loadHLSAudioOptions(_ item: AVPlayerItem) async {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible), item === player.currentItem else { return }
        hlsAudioGroup = group
        hlsAudioOptions = group.options
        if group.options.count > 1 {
            audioChoices = group.options.enumerated().map { i, o in
                AudioChoice(id: "hls:\(i)", name: o.displayName, languageCode: o.extendedLanguageTag ?? o.locale?.identifier)
            }
            let lang = AudioLanguage.preferred
            if !userPickedAudio, let i = group.options.firstIndex(where: { AudioLanguage.matches($0.extendedLanguageTag ?? $0.locale?.identifier, lang) }) {
                item.select(group.options[i], in: group)
                currentAudioId = "hls:\(i)"
            } else if let sel = item.currentMediaSelection.selectedMediaOption(in: group), let i = group.options.firstIndex(of: sel) {
                currentAudioId = "hls:\(i)"
            }
        }
        await reconcileAudioLanguages()
    }

    /// If the HLS stream has no track in the user's language but YouTube has a dub, switch to it.
    private func reconcileAudioLanguages() async {
        guard let r = resolved else { return }
        let dubs = Dictionary(grouping: r.audio.filter { $0.languageCode != nil }, by: { $0.languageCode! })
        guard dubs.count > 1 else { return }
        if hlsAudioOptions.count > 1 { return }          // HLS already offers languages
        rebuildDirectAudioChoices()
        let lang = AudioLanguage.preferred
        guard !userPickedAudio, currentAudioId == nil,
              let match = r.audio.first(where: { AudioLanguage.matches($0.languageCode, lang) }), !match.isDefault else {
            if currentAudioId == nil, let def = r.audio.first(where: { $0.isDefault }), let code = def.languageCode { currentAudioId = "dir:\(code)" }
            return
        }
        await switchToDirect(audio: match)
    }

    private func rebuildDirectAudioChoices() {
        guard let r = resolved else { return }
        var seen = Set<String>()
        let choices = r.audio.compactMap { a -> AudioChoice? in
            guard let code = a.languageCode, seen.insert(code).inserted else { return nil }
            return AudioChoice(id: "dir:\(code)", name: a.languageName ?? code, languageCode: code)
        }
        if choices.count > 1 { audioChoices = choices }
    }

    private func switchToDirect(audio: AudioOption) async {
        guard let r = resolved else { return }
        let time = player.currentTime().seconds
        let wasPlaying = player.rate != 0 || Prefs.autoStart
        directAudioOverride = audio.url
        source = .direct
        isLoading = true
        do {
            let item = try await directItem(streams: r)
            firstItemForVideo = !wasPlaying
            setItem(item, seekTo: time.isFinite ? time : 0)
            if let code = audio.languageCode { currentAudioId = "dir:\(code)" }
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func selectAudio(_ choice: AudioChoice) async {
        userPickedAudio = true
        if choice.id.hasPrefix("hls:"), let i = Int(choice.id.dropFirst(4)), let group = hlsAudioGroup, i < hlsAudioOptions.count {
            player.currentItem?.select(hlsAudioOptions[i], in: group)
            currentAudioId = choice.id
            return
        }
        guard let r = resolved, let code = choice.languageCode,
              let a = r.audio.first(where: { $0.languageCode == code }) else { return }
        await switchToDirect(audio: a)
        currentAudioId = choice.id
    }

    // MARK: Subtitles

    private func setCaptionTracks(_ tracks: [YTCaption]) {
        var list = tracks.filter { !$0.isTranslated }
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        // Auto-translated subtitles in the iPhone language, when no native track exists.
        if !list.contains(where: { AudioLanguage.matches($0.languageCode, lang) }), let base = list.first(where: { !$0.isAutoGenerated }) ?? list.first,
           var comps = URLComponents(url: base.url, resolvingAgainstBaseURL: false) {
            comps.queryItems = (comps.queryItems ?? []).filter { $0.name != "tlang" } + [URLQueryItem(name: "tlang", value: lang)]
            if let u = comps.url {
                let name = (Locale.current.localizedString(forLanguageCode: lang) ?? lang).capitalized + " (" + String(localized: "auto-translated") + ")"
                list.append(YTCaption(languageCode: lang, languageName: name, url: u, isTranslated: true))
            }
        }
        captionTracks = list
        let pref = UserDefaults.standard.string(forKey: Prefs.subtitlesKey) ?? ""
        if !pref.isEmpty, let t = list.first(where: { AudioLanguage.matches($0.languageCode, pref) && !$0.isAutoGenerated }) ?? list.first(where: { AudioLanguage.matches($0.languageCode, pref) }) {
            Task { await selectCaption(t, remember: false) }
        }
    }

    func selectCaption(_ track: YTCaption?, remember: Bool = true) async {
        selectedCaption = track
        captionParts = []
        if remember { UserDefaults.standard.set(track?.languageCode ?? "", forKey: Prefs.subtitlesKey) }
        guard let track else { return }
        if let r = try? await YTVideo.getCaptionsThrowing(youtubeModel: AppState.shared.model, captionType: track),
           selectedCaption?.id == track.id {
            captionParts = r.captionParts
        }
    }

    func caption(at t: Double) -> String? {
        guard !captionParts.isEmpty else { return nil }
        // Parts are sorted by start time: binary search the last part that started before t.
        var lo = 0, hi = captionParts.count - 1, found = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if captionParts[mid].startTime <= t { found = mid; lo = mid + 1 } else { hi = mid - 1 }
        }
        guard found >= 0 else { return nil }
        let p = captionParts[found]
        guard t <= p.startTime + max(p.duration, 0.8) else { return nil }
        let text = TranscriptViewModel.clean(p.text)
        return text.isEmpty ? nil : text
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
        // Lock screen shows ⏮ ⏯ ⏭ (previous / next video) instead of ±10 s.
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = true
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, !self.upNext.isEmpty else { return .noSuchContent }
            self.playNext(); return .success
        }
        center.previousTrackCommand.isEnabled = true
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.playPrevious(); return .success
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

struct AudioChoice: Identifiable, Hashable {
    let id: String
    let name: String
    let languageCode: String?
}
