import SwiftUI
import AVKit

/// AVPlayerViewController wrapper: native controls, fullscreen, PiP, AirPlay.
struct PlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.allowsPictureInPicturePlayback = true
        vc.canStartPictureInPictureAutomaticallyFromInline = true
        vc.entersFullScreenWhenPlaybackBegins = false
        vc.exitsFullScreenWhenPlaybackEnds = true
        vc.updatesNowPlayingInfoCenter = false
        vc.videoGravity = .resizeAspect
        vc.view.backgroundColor = .black
        vc.delegate = context.coordinator
        context.coordinator.attach(vc, player: player)
        return vc
    }

    static func dismantleUIViewController(_ vc: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.removeObservers()
    }

    func updateUIViewController(_ vc: AVPlayerViewController, context: Context) {
        if vc.player !== player, !context.coordinator.detachedForBackground {
            vc.player = player
        }
    }

    @MainActor
    final class Coordinator: NSObject, AVPlayerViewControllerDelegate {
        weak var vc: AVPlayerViewController?
        var player: AVPlayer?
        var pipActive = false
        var detachedForBackground = false
        private var observers: [NSObjectProtocol] = []

        func attach(_ vc: AVPlayerViewController, player: AVPlayer) {
            self.vc = vc
            self.player = player
            let nc = NotificationCenter.default
            // Keep audio playing in background: detach the player from the layer
            // (iOS pauses video players whose layer is visible when backgrounded).
            observers.append(nc.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, !self.pipActive, Prefs.backgroundPlay else { return }
                    let wasPlaying = (self.player?.rate ?? 0) != 0
                    self.detachedForBackground = true
                    self.vc?.player = nil
                    if wasPlaying {
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        self.player?.play()
                    }
                }
            })
            observers.append(nc.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.detachedForBackground else { return }
                    self.detachedForBackground = false
                    self.vc?.player = self.player
                }
            })
        }

        func removeObservers() { observers.forEach(NotificationCenter.default.removeObserver); observers = [] }

        func playerViewControllerWillStartPictureInPicture(_ playerViewController: AVPlayerViewController) { pipActive = true }
        func playerViewControllerDidStopPictureInPicture(_ playerViewController: AVPlayerViewController) { pipActive = false }
        func playerViewControllerShouldAutomaticallyDismissAtPictureInPictureStart(_ playerViewController: AVPlayerViewController) -> Bool { false }
    }
}
