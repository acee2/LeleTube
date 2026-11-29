import SwiftUI
import AVKit
import AVFoundation

// MARK: - Video surface (AVPlayerLayer + manual PiP)

final class PiPBridge: ObservableObject {
    weak var controller: AVPictureInPictureController?
    @Published var isActive = false

    func toggle() {
        guard let c = controller else { return }
        if c.isPictureInPictureActive { c.stopPictureInPicture() } else { c.startPictureInPicture() }
    }
}

struct PlayerSurface: UIViewRepresentable {
    let player: AVPlayer
    var gravity: AVLayerVideoGravity = .resizeAspect
    var pip: PiPBridge?

    final class SurfaceView: UIView, AVPictureInPictureControllerDelegate {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var pipController: AVPictureInPictureController?
        weak var bridge: PiPBridge?
        var detachedForBackground = false
        var keptPlayer: AVPlayer?
        private var observers: [NSObjectProtocol] = []

        func setup(player: AVPlayer, bridge: PiPBridge?) {
            keptPlayer = player
            playerLayer.player = player
            backgroundColor = .black
            if let bridge, AVPictureInPictureController.isPictureInPictureSupported(),
               let pc = AVPictureInPictureController(playerLayer: playerLayer) {
                pc.canStartPictureInPictureAutomaticallyFromInline = false   // never pops up by itself
                pc.delegate = self
                pipController = pc
                bridge.controller = pc
                self.bridge = bridge
            }
            let nc = NotificationCenter.default
            // iOS pauses players whose layer is on screen when the app goes to background:
            // detach the layer so audio keeps going.
            observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !(self.pipController?.isPictureInPictureActive ?? false), Prefs.backgroundPlay else { return }
                    let wasPlaying = (self.keptPlayer?.rate ?? 0) != 0
                    self.detachedForBackground = true
                    self.playerLayer.player = nil
                    if wasPlaying {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        self.keptPlayer?.play()
                    }
                }
            })
            observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.detachedForBackground else { return }
                    self.detachedForBackground = false
                    self.playerLayer.player = self.keptPlayer
                }
            })
        }

        func teardown() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
        }

        func pictureInPictureControllerWillStartPictureInPicture(_ c: AVPictureInPictureController) {
            Task { @MainActor in self.bridge?.isActive = true }
        }
        func pictureInPictureControllerDidStopPictureInPicture(_ c: AVPictureInPictureController) {
            Task { @MainActor in self.bridge?.isActive = false }
        }
    }

    func makeUIView(context: Context) -> SurfaceView {
        let v = SurfaceView()
        v.playerLayer.videoGravity = gravity
        v.setup(player: player, bridge: pip)
        return v
    }

    func updateUIView(_ v: SurfaceView, context: Context) {
        if v.keptPlayer !== player {
            v.keptPlayer = player
            if !v.detachedForBackground { v.playerLayer.player = player }
        }
        if v.playerLayer.videoGravity != gravity {
            v.playerLayer.videoGravity = gravity
        }
    }

    static func dismantleUIView(_ v: SurfaceView, coordinator: ()) {
        v.teardown()
    }
}

/// AirPlay button.
struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let v = AVRoutePickerView()
        v.tintColor = .white
        v.activeTintColor = .white
        v.prioritizesVideoDevices = true
        return v
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}

// MARK: - Playback state

@MainActor
final class PlaybackClock: ObservableObject {
    @Published var current: Double = 0
    @Published var duration: Double = 0
    @Published var buffered: Double = 0
    @Published var isPlaying = false
    @Published var isBuffering = false

    private weak var player: AVPlayer?
    private var timeToken: Any?
    private var statusObs: NSKeyValueObservation?

    func attach(_ player: AVPlayer) {
        guard self.player !== player else { return }
        detach()
        self.player = player
        timeToken = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.25, preferredTimescale: 600), queue: .main) { [weak self] t in
            Task { @MainActor in self?.tick(t) }
        }
        statusObs = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
            let status = p.timeControlStatus
            Task { @MainActor in
                self?.isPlaying = status != .paused
                self?.isBuffering = status == .waitingToPlayAtSpecifiedRate
            }
        }
    }

    func detach() {
        if let timeToken, let player { player.removeTimeObserver(timeToken) }
        timeToken = nil
        statusObs = nil
    }

    private func tick(_ t: CMTime) {
        guard let item = player?.currentItem else { return }
        current = t.seconds.isFinite ? t.seconds : 0
        let d = item.duration.seconds
        duration = d.isFinite ? d : 0
        if let r = item.loadedTimeRanges.last?.timeRangeValue {
            let end = (r.start + r.duration).seconds
            buffered = end.isFinite ? end : 0
        }
    }
}

// MARK: - Clean player

struct SeekFlash: Equatable {
    let forward: Bool
    let id: Int
}

struct CleanPlayerView: View {
    let player: AVPlayer
    /// When set, the quality menu and shared playback speed go through the shared controller.
    var controller: PlayerController?
    var isFullscreen = false
    var onToggleFullscreen: (() -> Void)?
    /// Swipe down (in full screen) / up (inline) on the video.
    var onSwipeDown: (() -> Void)?
    var onSwipeUp: (() -> Void)?

    @StateObject private var clock = PlaybackClock()
    @State private var dragY: CGFloat = 0
    @State private var localBoost = false
    @State private var showSpeed = false
    @State private var boostEndedAt = Date.distantPast
    @StateObject private var pip = PiPBridge()
    @State private var showControls = true
    @State private var hideTask: Task<Void, Never>?
    @State private var scrubbing: Double?
    @State private var seekFlash: SeekFlash?
    @State private var fill = false
    @State private var localRate: Float = 1

    var body: some View {
        ZStack {
            Color.black
            PlayerSurface(player: player, gravity: fill ? .resizeAspectFill : .resizeAspect, pip: pip)

            // Gesture layer: tap = controls, double tap = ±10 s, hold = 2x, swipe = full screen in/out.
            HStack(spacing: 0) {
                tapZone(forward: false)
                tapZone(forward: true)
            }
            .simultaneousGesture(holdGesture)
            .simultaneousGesture(swipeGesture)

            if isBoosting {
                HStack(spacing: 6) {
                    Text("2x")
                    Image(systemName: "forward.fill")
                }
                .font(.subheadline.weight(.bold))
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .glassCapsule()
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, isFullscreen ? 24 : 12)
                .transition(.opacity.combined(with: .move(edge: .top)))
                .allowsHitTesting(false)
            }

            if let f = seekFlash {
                SeekBubble(forward: f.forward)
                    .frame(maxWidth: .infinity, alignment: f.forward ? .trailing : .leading)
                    .padding(.horizontal, 40)
                    .id(f.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
                    .allowsHitTesting(false)
            }

            if clock.isBuffering || (controller?.isLoading ?? false) {
                ProgressView().tint(.white).controlSize(.large)
                    .allowsHitTesting(false)
            }

            if let controller, let line = controller.caption(at: clock.current) {
                VStack {
                    Spacer()
                    Text(line)
                        .font(.system(size: isFullscreen ? 20 : 15, weight: .semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .background(Color.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 24)
                        .padding(.bottom, showControls ? (isFullscreen ? 86 : 62) : (isFullscreen ? 28 : 12))
                        .animation(.lele, value: showControls)
                }
                .allowsHitTesting(false)
            }

            if showControls && !isBoosting {
                controls
                    .transition(.opacity)
            }
        }
        .clipped()
        .scaleEffect(isFullscreen ? 1 - min(max(dragY, 0), 300) / 1200 : 1)
        .offset(y: isFullscreen ? max(dragY, 0) * 0.6 : 0)
        .animation(.lele, value: isBoosting)
        .sheet(isPresented: $showSpeed, onDismiss: { scheduleHide() }) {
            SpeedPicker(rate: currentRate) { setRate($0) }
                .presentationDetents([.height(isFullscreen ? 300 : 330)])
                .presentationDragIndicator(.visible)
                .sheetGlass()
        }
        .onAppear {
            clock.attach(player)
            scheduleHide()
        }
        .onChange(of: clock.isPlaying) { playing in
            if playing { scheduleHide() } else { withAnimation(.lele) { showControls = true } }
        }
    }

    // MARK: Controls

    private var controls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)

            VStack {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, isFullscreen ? 28 : 12)
            .padding(.vertical, isFullscreen ? 18 : 10)

            HStack(spacing: isFullscreen ? 64 : 40) {
                if let controller {
                    roundButton("backward.end.fill", size: 46) { controller.playPrevious() }
                    roundButton(clock.isPlaying ? "pause.fill" : "play.fill", size: 64) { togglePlay() }
                    roundButton("forward.end.fill", size: 46) { controller.playNext() }
                        .opacity(controller.hasNext ? 1 : 0.4)
                } else {
                    roundButton("gobackward.10", size: 46) { seek(by: -10) }
                    roundButton(clock.isPlaying ? "pause.fill" : "play.fill", size: 64) { togglePlay() }
                    roundButton("goforward.10", size: 46) { seek(by: 10) }
                }
            }
        }
        .foregroundStyle(.white)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Spacer()
            if let controller, !controller.availableHeights.isEmpty {
                Menu {
                    Button {
                        Task { await controller.setQuality(nil) }
                    } label: {
                        if controller.qualityCap == nil { Label("Auto", systemImage: "checkmark") } else { Text("Auto") }
                    }
                    ForEach(controller.availableHeights, id: \.self) { h in
                        Button {
                            Task { await controller.setQuality(h) }
                        } label: {
                            if controller.qualityCap == h { Label("\(h)p", systemImage: "checkmark") } else { Text("\(h)p") }
                        }
                    }
                } label: {
                    pill(controller.qualityCap.map { "\($0)p" } ?? "Auto", icon: "sparkles.tv")
                }
            }
            if let controller, !(controller.audioChoices.isEmpty && controller.captionTracks.isEmpty) {
                Menu {
                    if !controller.audioChoices.isEmpty {
                        Section("Audio track") {
                            ForEach(controller.audioChoices) { c in
                                Button {
                                    Task { await controller.selectAudio(c) }
                                } label: {
                                    if controller.currentAudioId == c.id { Label(c.name, systemImage: "checkmark") } else { Text(c.name) }
                                }
                            }
                        }
                    }
                    if !controller.captionTracks.isEmpty {
                        Section("Subtitles") {
                            Button {
                                Task { await controller.selectCaption(nil) }
                            } label: {
                                if controller.selectedCaption == nil { Label("Off", systemImage: "checkmark") } else { Text("Off") }
                            }
                            ForEach(controller.captionTracks) { t in
                                Button {
                                    Task { await controller.selectCaption(t) }
                                } label: {
                                    let name = t.languageName + (t.isAutoGenerated ? " (auto)" : "")
                                    if controller.selectedCaption?.id == t.id { Label(name, systemImage: "checkmark") } else { Text(name) }
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: controller.selectedCaption == nil ? "captions.bubble" : "captions.bubble.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .frame(width: 34, height: 34)
                        .glassCircle()
                }
            }
            Button {
                Haptics.tap()
                hideTask?.cancel()
                showSpeed = true
            } label: {
                pill(String(format: "%gx", currentRate), icon: "gauge.with.dots.needle.67percent")
            }
            .buttonStyle(.pressable)
            if pip.controller != nil {
                smallButton(pip.isActive ? "pip.exit" : "pip.enter") { pip.toggle() }
            }
            AirPlayButton()
                .frame(width: 34, height: 34)
                .glassCircle()
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Text(Self.format(scrubbing ?? clock.current))
                Text("/").opacity(0.6)
                Text(Self.format(clock.duration)).opacity(0.75)
                if let ch = currentChapter {
                    Text("·").opacity(0.6)
                    Text(ch.title)
                        .lineLimit(1)
                        .opacity(0.9)
                        .id(ch.start)
                        .transition(.opacity)
                }
                Spacer()
                if isFullscreen {
                    smallButton(fill ? "rectangle.compress.vertical" : "rectangle.expand.vertical") {
                        withAnimation(.lele) { fill.toggle() }
                    }
                }
                if let onToggleFullscreen {
                    smallButton(isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right") {
                        onToggleFullscreen()
                    }
                }
            }
            .font(.caption.weight(.semibold).monospacedDigit())
            Scrubber(value: scrubbing ?? clock.current,
                     buffered: clock.buffered,
                     duration: max(clock.duration, 0.1),
                     chapters: controller?.chapters.map(\.start) ?? [],
                     onChanged: { v in scrubbing = v; keepControls() },
                     onEnded: { v in
                        player.seek(to: CMTime(seconds: v, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
                        clock.current = v
                        scrubbing = nil
                        scheduleHide()
                     })
        }
    }

    // MARK: Gestures

    private var isBoosting: Bool { controller?.boosting ?? localBoost }

    private var holdGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.45)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                if case .second(true, _) = value, !isBoosting, clock.isPlaying {
                    setBoost(true)
                }
            }
            .onEnded { _ in
                if isBoosting {
                    setBoost(false)
                    boostEndedAt = Date()
                }
            }
    }

    private var swipeGesture: some Gesture {
        DragGesture(minimumDistance: 24)
            .onChanged { g in
                guard !isBoosting, abs(g.translation.height) > abs(g.translation.width) else { return }
                if isFullscreen, onSwipeDown != nil { dragY = g.translation.height }
            }
            .onEnded { g in
                defer { withAnimation(.lele) { dragY = 0 } }
                guard !isBoosting, abs(g.translation.height) > abs(g.translation.width) * 1.3 else { return }
                let dy = g.translation.height
                let fling = g.predictedEndTranslation.height
                if isFullscreen, dy > 90 || fling > 260 {
                    Haptics.soft()
                    onSwipeDown?()
                } else if !isFullscreen, dy < -60 || fling < -220 {
                    Haptics.soft()
                    onSwipeUp?()
                }
            }
    }

    private func setBoost(_ on: Bool) {
        if let controller {
            controller.setBoost(on)
        } else {
            localBoost = on
            player.rate = on ? max(2, localRate) : localRate
            if on { Haptics.soft() }
        }
    }

    // MARK: Pieces

    private func tapZone(forward: Bool) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) {
                seek(by: forward ? 10 : -10)
                let next = SeekFlash(forward: forward, id: (seekFlash?.id ?? 0) + 1)
                withAnimation(.leleSnappy) { seekFlash = next }
                Task {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    if seekFlash == next { withAnimation(.lele) { seekFlash = nil } }
                }
            }
            .onTapGesture {
                // A finger lifted after a 2x hold is not a tap.
                guard Date().timeIntervalSince(boostEndedAt) > 0.3 else { return }
                withAnimation(.lele) { showControls.toggle() }
                if showControls { scheduleHide() }
            }
    }

    private func roundButton(_ icon: String, size: CGFloat, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
            keepControls()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size * 0.4, weight: .bold))
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .glassCircle()
    }

    private func smallButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            Haptics.tap()
            action()
            keepControls()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 34, height: 34)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .glassCircle()
    }

    private func pill(_ text: String, icon: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
            Text(text)
        }
        .font(.caption.weight(.bold))
        .padding(.horizontal, 11)
        .frame(height: 34)
        .glassCapsule(interactive: true)
    }

    private var currentChapter: PlayerChapter? {
        guard let chapters = controller?.chapters, !chapters.isEmpty else { return nil }
        let t = scrubbing ?? clock.current
        return chapters.last(where: { $0.start <= t })
    }

    // MARK: Actions

    private var currentRate: Float { controller?.rate ?? localRate }

    private func setRate(_ r: Float) {
        if let controller {
            controller.setRate(r)
        } else {
            localRate = r
            if player.rate != 0 { player.rate = r }
        }
        keepControls()
    }

    private func togglePlay() {
        if clock.isPlaying {
            player.pause()
        } else {
            if clock.duration > 0, clock.current >= clock.duration - 0.5 { player.seek(to: .zero) }
            player.playImmediately(atRate: currentRate)
        }
    }

    private func seek(by delta: Double) {
        var target = max(0, clock.current + delta)
        if clock.duration > 0 { target = min(target, clock.duration - 0.5) }
        player.seek(to: CMTime(seconds: target, preferredTimescale: 600))
        clock.current = target
    }

    private func keepControls() {
        hideTask?.cancel()
        if !showControls { withAnimation(.lele) { showControls = true } }
        scheduleHide()
    }

    private func scheduleHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            guard !Task.isCancelled, clock.isPlaying, scrubbing == nil, !showSpeed else { return }
            withAnimation(.lele) { showControls = false }
        }
    }

    static func format(_ s: Double) -> String {
        guard s.isFinite, s > 0 else { return "0:00" }
        let t = Int(s)
        let h = t / 3600, m = (t % 3600) / 60, sec = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }
}

struct SeekBubble: View {
    let forward: Bool
    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: forward ? "goforward.10" : "gobackward.10")
                .font(.system(size: 26, weight: .bold))
            Text(forward ? "+10s" : "-10s").font(.caption.weight(.bold))
        }
        .foregroundStyle(.white)
        .frame(width: 86, height: 86)
        .glassCircle(interactive: false)
    }
}

/// Thin YouTube-style progress bar: slim track, big touch area, chapter gaps, time bubble while dragging.
struct Scrubber: View {
    let value: Double
    let buffered: Double
    let duration: Double
    var chapters: [Double] = []
    let onChanged: (Double) -> Void
    let onEnded: (Double) -> Void
    @State private var dragging = false

    var body: some View {
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            let p = CGFloat(min(max(value / duration, 0), 1))
            let b = CGFloat(min(max(buffered / duration, 0), 1))
            let trackH: CGFloat = dragging ? 6 : 3
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.4)).frame(width: w * b)
                Capsule().fill(Color.white).frame(width: w * p)
            }
            .frame(height: trackH)
            .mask(chapterMask(width: w, height: trackH))
            .overlay(alignment: .leading) {
                Circle()
                    .fill(.white)
                    .frame(width: dragging ? 20 : 11, height: dragging ? 20 : 11)
                    .shadow(color: .black.opacity(0.35), radius: 4)
                    .offset(x: w * p - (dragging ? 10 : 5.5))
            }
            .overlay(alignment: .topLeading) {
                if dragging {
                    Text(CleanPlayerView.format(value))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .glassCapsule()
                        .fixedSize()
                        .offset(x: min(max(w * p - 30, 0), w - 60), y: -38)
                        .transition(.opacity)
                }
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())          // whole 36 pt tall strip is touchable
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        if !dragging { dragging = true; Haptics.tap() }
                        onChanged(Double(min(max(g.location.x / w, 0), 1)) * duration)
                    }
                    .onEnded { g in
                        dragging = false
                        onEnded(Double(min(max(g.location.x / w, 0), 1)) * duration)
                    }
            )
        }
        .frame(height: 36)
        .animation(.leleSnappy, value: dragging)
    }

    /// Small gaps in the bar at each chapter start, like YouTube.
    private func chapterMask(width w: CGFloat, height h: CGFloat) -> some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
            guard duration > 0 else { return }
            for c in chapters where c > 0.5 && c < duration - 0.5 {
                let x = CGFloat(c / duration) * size.width
                ctx.blendMode = .clear
                ctx.fill(Path(CGRect(x: x - 1.25, y: 0, width: 2.5, height: size.height)), with: .color(.black))
            }
        }
        .frame(width: w, height: h)
    }
}

// MARK: - Orientation helper

enum Orientation {
    @MainActor
    static func set(_ mask: UIInterfaceOrientationMask) {
        AppDelegate.orientationMask = mask
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        scene.windows.forEach { $0.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
    }

    /// Interface orientation that matches how the phone is physically held.
    @MainActor
    static var landscapeMatchingDevice: UIInterfaceOrientationMask {
        UIDevice.current.orientation == .landscapeRight ? .landscapeLeft : .landscapeRight
    }
}

/// Playback speed panel: big readout, all presets as chips, fine slider. Stays open until you close it.
struct SpeedPicker: View {
    let rate: Float
    let onChange: (Float) -> Void
    @State private var value: Double = 1
    @Environment(\.dismiss) private var dismiss

    private let presets: [Double] = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 3, 4, 5]

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Text("Speed").font(.system(.headline, design: .rounded))
                Spacer()
                Button("Done") { dismiss() }.font(.subheadline.weight(.semibold))
            }
            Text(String(format: "%.2gx", value))
                .font(.system(size: 34, weight: .bold, design: .rounded).monospacedDigit())
                .contentTransition(.numericText())
                .animation(.leleSnappy, value: value)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(presets, id: \.self) { p in
                        Button {
                            Haptics.tap()
                            set(p)
                        } label: {
                            Text(p == 1 ? String(localized: "Normal") : String(format: "%gx", p))
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 9)
                                .foregroundStyle(abs(value - p) < 0.01 ? Color.black : Color.white)
                                .background(abs(value - p) < 0.01 ? Color.white : Color.clear, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.pressable)
                        .glassCapsule(interactive: true)
                    }
                }
                .padding(.horizontal, 2)
                .padding(.vertical, 4)
            }
            HStack(spacing: 12) {
                Image(systemName: "tortoise.fill").foregroundStyle(.secondary)
                Slider(value: Binding(get: { value }, set: { set(($0 * 20).rounded() / 20) }), in: 0.25...5)
                Image(systemName: "hare.fill").foregroundStyle(.secondary)
            }
        }
        .padding(20)
        .onAppear { value = Double(rate) }
    }

    private func set(_ v: Double) {
        value = v
        onChange(Float(v))
    }
}
