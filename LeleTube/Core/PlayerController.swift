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
    @Published private(set) var captionCues: [CaptionCue] = []

    // Queue
    /// Videos that "next" plays (filled by the watch screen with the recommendations).
    var upNext: [YTVideo] = []
    private var history: [YTVideo] = []
    private var hlsAudioGroup: AVMediaSelectionGroup?
    private var hlsAudioOptions: [AVMediaSelectionOption] = []
    private var userPickedAudio = false
    private var pendingAudioLanguage: String?
    private var dashLoader: DashHLSLoader?
    private var resumeToken: Any?
    /// Chapters of the current video (for the progress bar).
    @Published var chapters: [PlayerChapter] = []
    /// True while the screen is held down (temporary 2x).
    @Published private(set) var boosting = false
    private var isDash = false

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
                if !playing { self?.saveResume() }
            }
        }
        // Remember the position every few seconds ("continue where you left off").
        resumeToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 5, preferredTimescale: 1), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.saveResume() }
        }
    }

    func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    // MARK: Loading

    private enum FirstPlayable {
        case hls(URL)
        case streams(ResolvedStreams)
    }

    func saveResume() {
        guard let id = currentVideoId, let item = player.currentItem, item.status == .readyToPlay else { return }
        ResumeStore.save(videoId: id, time: player.currentTime().seconds, duration: item.duration.seconds)
    }

    func load(videoId: String, title: String, author: String, artwork: URL?, startAt requestedStart: Double = 0) async {
        if currentVideoId == videoId, player.currentItem != nil { return }
        saveResume()
        let startAt = requestedStart > 0 ? requestedStart : (ResumeStore.position(videoId: videoId) ?? 0)
        chapters = []
        boosting = false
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
        dashLoader = nil
        isDash = false
        audioChoices = []
        currentAudioId = nil
        captionTracks = []
        selectedCaption = nil
        captionCues = []
        hlsAudioGroup = nil
        hlsAudioOptions = []
        userPickedAudio = false
        pendingAudioLanguage = nil
        loadArtwork()

        // Two lookups in parallel; play with whichever is ready first.
        let fastTask = Task { await StreamService.shared.fast(videoId: videoId) }
        let streamsTask = Task { try? await StreamService.shared.resolve(videoId: videoId) }
        Task {
            let captions = await fastTask.value.captions
            if loadToken == token { setCaptionTracks(captions) }
        }

        let first: FirstPlayable? = await withTaskGroup(of: FirstPlayable?.self) { group in
            group.addTask { await fastTask.value.hls.map { FirstPlayable.hls($0) } }
            group.addTask { await streamsTask.value.map { FirstPlayable.streams($0) } }
            for await x in group {
                if let x { group.cancelAll(); return x }
            }
            return nil
        }
        guard loadToken == token else { return }

        switch first {
        case .hls(let url):
            play(hls: url, seekTo: startAt)
            fallbacks = [{
                guard let r = await streamsTask.value else { throw StreamServiceError.noPlayableStream }
                return try await PlayerController.shared.bestItem(for: r, videoId: videoId)
            }]
            isLoading = false
            Task {
                guard let r = await streamsTask.value, loadToken == token else { return }
                resolved = r
                await reconcileAudioLanguages(videoId: videoId)
            }
        case .streams(let r):
            resolved = r
            do {
                setItem(try await bestItem(for: r, videoId: videoId), seekTo: startAt)
                if !isDash, let hls = await fastTask.value.hls, loadToken == token {
                    fallbacks = [{ AVPlayerItem(url: hls) }]
                }
            } catch {
                errorMessage = error.localizedDescription
            }
            isLoading = false
        case nil:
            errorMessage = String(localized: "No playable stream was found for this video.")
            isLoading = false
        }
    }

    /// Best way to play resolved streams: YouTube-style chunked DASH, then HLS, then a progressive file.
    fileprivate func bestItem(for r: ResolvedStreams, videoId: String) async throws -> AVPlayerItem {
        if let live = r.liveHLS {
            source = .hls(live)
            isDash = false
            return configuredHLSItem(AVPlayerItem(url: live))
        }
        if let dash = r.dash {
            let loader = DashHLSLoader(manifest: dash, preferredLanguage: pendingAudioLanguage ?? AudioLanguage.preferred)
            dashLoader = loader
            isDash = true
            let asset = loader.makeAsset(videoId: videoId)
            source = .hls(asset.url)
            return configuredHLSItem(AVPlayerItem(asset: asset))
        }
        if let hls = r.autoHLS {
            source = .hls(hls)
            isDash = false
            return configuredHLSItem(AVPlayerItem(url: hls))
        }
        source = .direct
        isDash = false
        let cap = qualityCap ?? 1080
        // Progressive files play while they download (no merging needed).
        if let url = (r.qualities.first(where: { $0.height <= cap && $0.progressiveURL != nil }) ?? r.qualities.first(where: { $0.progressiveURL != nil }))?.progressiveURL {
            return AVPlayerItem(url: url)
        }
        guard let q = r.qualities.first(where: { $0.height <= cap }) ?? r.qualities.last,
              let v = q.videoURL, let a = q.audioURL else { throw StreamServiceError.noPlayableStream }
        return AVPlayerItem(asset: try await Self.makeComposition(videoURL: v, audioURL: a))
    }

    private func configuredHLSItem(_ item: AVPlayerItem) -> AVPlayerItem {
        item.preferredForwardBufferDuration = 0           // buffer just ahead, start ASAP
        item.startsOnFirstEligibleVariant = true           // start light, then climb
        applyCap(to: item)
        return item
    }

    private func play(hls: URL, seekTo: Double) {
        source = .hls(hls)
        isDash = false
        setItem(configuredHLSItem(AVPlayerItem(url: hls)), seekTo: seekTo)
    }

    func retry() async {
        guard let id = currentVideoId else { return }
        await StreamService.shared.invalidate(videoId: id)
        currentVideoId = nil
        await load(videoId: id, title: title, author: author, artwork: artworkURL)
    }

    /// Change quality. With HLS/DASH this is instant (no reload): AVPlayer just switches variant.
    func setQuality(_ height: Int?) async {
        qualityCap = height
        switch source {
        case .hls:
            if let item = player.currentItem { applyCap(to: item) }
        case .direct:
            guard let r = resolved, let id = currentVideoId else { return }
            let time = player.currentTime().seconds
            isLoading = true
            do { setItem(try await bestItem(for: r, videoId: id), seekTo: time.isFinite ? time : 0) }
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
                if let id = self.currentVideoId { ResumeStore.clear(videoId: id) }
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
            guard !fallbacks.isEmpty else {
                errorMessage = item.error?.localizedDescription ?? String(localized: "No playable stream was found for this video.")
                return
            }
            let next = fallbacks.removeFirst()
            let time = player.currentTime().seconds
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

    /// Hold-to-speed-up (2x while the finger is down).
    func setBoost(_ on: Bool) {
        guard on != boosting else { return }
        boosting = on
        if on {
            player.rate = max(2, rate)
            Haptics.soft()
        } else {
            player.rate = rate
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
        dashLoader = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: Queue

    var hasNext: Bool { !upNext.isEmpty || !QueueStore.shared.videos.isEmpty }

    func playNext() {
        saveResume()
        if let queued = QueueStore.shared.popFirst() {
            if let cur = currentVideo { history.append(cur) }
            start(queued)
            return
        }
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

    // MARK: Audio languages (like YouTube: every dub is a track of the same stream)

    private func loadHLSAudioOptions(_ item: AVPlayerItem) async {
        guard let group = try? await item.asset.loadMediaSelectionGroup(for: .audible), item === player.currentItem else { return }
        hlsAudioGroup = group
        hlsAudioOptions = group.options
        let lang = pendingAudioLanguage ?? AudioLanguage.preferred
        if group.options.count > 1 {
            audioChoices = group.options.enumerated().map { i, o in
                AudioChoice(id: "hls:\(i)", name: o.displayName, languageCode: o.extendedLanguageTag ?? o.locale?.identifier)
            }
            if !userPickedAudio || pendingAudioLanguage != nil,
               let i = group.options.firstIndex(where: { AudioLanguage.matches($0.extendedLanguageTag ?? $0.locale?.identifier, lang) }) {
                item.select(group.options[i], in: group)
                currentAudioId = "hls:\(i)"
            } else if let sel = item.currentMediaSelection.selectedMediaOption(in: group), let i = group.options.firstIndex(of: sel) {
                currentAudioId = "hls:\(i)"
            }
        } else {
            audioChoices = []
        }
        pendingAudioLanguage = nil
        if let id = currentVideoId { await reconcileAudioLanguages(videoId: id) }
    }

    /// Started on YouTube's own HLS but it lacks the user's language (or other dubs)? Move to DASH, which has them all.
    private func reconcileAudioLanguages(videoId: String) async {
        guard !isDash, let r = resolved, let dash = r.dash, dash.audios.count > 1 else { return }
        let lang = AudioLanguage.preferred
        let hlsHasLang = hlsAudioOptions.contains { AudioLanguage.matches($0.extendedLanguageTag ?? $0.locale?.identifier, lang) }
        let dashHasLang = dash.audios.contains { AudioLanguage.matches($0.language, lang) }
        guard (dashHasLang && !hlsHasLang) || dash.audios.count > max(1, hlsAudioOptions.count) else { return }
        await switchToDash(videoId: videoId, language: nil)
    }

    private func switchToDash(videoId: String, language: String?) async {
        guard let r = resolved, r.dash != nil else { return }
        let time = player.currentTime().seconds
        let wasPlaying = player.rate != 0 || Prefs.autoStart
        pendingAudioLanguage = language
        do {
            let item = try await bestItem(for: r, videoId: videoId)
            firstItemForVideo = !wasPlaying
            setItem(item, seekTo: time.isFinite ? time : 0)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func selectAudio(_ choice: AudioChoice) async {
        userPickedAudio = true
        if choice.id.hasPrefix("hls:"), let i = Int(choice.id.dropFirst(4)), let group = hlsAudioGroup, i < hlsAudioOptions.count {
            player.currentItem?.select(hlsAudioOptions[i], in: group)
            currentAudioId = choice.id
        }
    }

    // MARK: Subtitles (YouTube's own timed text, json3)

    private func setCaptionTracks(_ tracks: [YTCaption]) {
        var list = tracks.filter { !$0.isTranslated }
        // Real captions first, auto-generated after.
        list.sort { ($0.isAutoGenerated ? 1 : 0) < ($1.isAutoGenerated ? 1 : 0) }
        let lang = Locale.current.language.languageCode?.identifier ?? "en"
        if !list.contains(where: { AudioLanguage.matches($0.languageCode, lang) }),
           let base = list.first, let u = CaptionLoader.translatedURL(base.url, to: lang) {
            let name = (Locale.current.localizedString(forLanguageCode: lang) ?? lang).capitalized + " (" + String(localized: "auto-translated") + ")"
            list.append(YTCaption(languageCode: lang, languageName: name, url: u, isTranslated: true))
        }
        captionTracks = list
        let pref = UserDefaults.standard.string(forKey: Prefs.subtitlesKey) ?? ""
        if !pref.isEmpty, let t = list.first(where: { AudioLanguage.matches($0.languageCode, pref) }) {
            Task { await selectCaption(t, remember: false) }
        }
    }

    func selectCaption(_ track: YTCaption?, remember: Bool = true) async {
        selectedCaption = track
        captionCues = []
        if remember { UserDefaults.standard.set(track?.languageCode ?? "", forKey: Prefs.subtitlesKey) }
        guard let track else { return }
        var cues = (try? await CaptionLoader.load(track.url)) ?? []
        // Timed text blocked/empty: use the youtube.com transcript for the same language instead.
        if cues.isEmpty, let id = currentVideoId, let r = try? await TranscriptService.fetch(videoId: id) {
            let wanted = track.languageName.lowercased()
            if let lang = r.languages.first(where: { $0.title.lowercased().hasPrefix(String(wanted.prefix(4))) }), !lang.selected,
               let other = try? await TranscriptService.fetch(videoId: id, params: lang.params) {
                cues = other.cues
            } else {
                cues = r.cues
            }
        }
        if selectedCaption?.id == track.id { captionCues = cues }
    }

    func caption(at t: Double) -> String? {
        CaptionLoader.cue(in: captionCues, at: t)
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
            guard let self, self.hasNext else { return .noSuchContent }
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

struct PlayerChapter: Hashable {
    let start: Double
    let title: String
}
