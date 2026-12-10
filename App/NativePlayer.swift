import AVKit
import SwiftUI
import UIKit

/// The small player's video surface for AVPlayer streams: just the picture,
/// with Picture in Picture (incl. automatically on swiping home). Its controls
/// are `PlayerControls`, the same ones a site's own player gets, so every
/// source looks and works alike; full screen is iOS's player
/// (`NativeFullScreen`).
struct InlinePlayerView: UIViewRepresentable {
  let player: AVPlayer
  /// Receives the PiP controller, for the controls' PiP button (nil: no PiP).
  let pip: PictureInPictureHandle?

  func makeUIView(context: Context) -> PlayerLayerView {
    let view = PlayerLayerView()
    view.playerLayer.player = player
    view.playerLayer.videoGravity = .resizeAspect
    view.backgroundColor = .black
    if let pip, AVPictureInPictureController.isPictureInPictureSupported(),
       let controller = AVPictureInPictureController(playerLayer: view.playerLayer) {
      controller.canStartPictureInPictureAutomaticallyFromInline = true
      pip.controller = controller
    }
    return view
  }

  func updateUIView(_ view: PlayerLayerView, context: Context) {
    if view.playerLayer.player !== player { view.playerLayer.player = player }
  }

  final class PlayerLayerView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  }
}

/// Holds the inline player's PiP controller (it lives as long as the view).
@MainActor
final class PictureInPictureHandle {
  var controller: AVPictureInPictureController?

  func start() {
    guard let controller, controller.isPictureInPicturePossible else { return }
    controller.startPictureInPicture()
  }
}

/// iOS's own full-screen player for an AVPlayer already playing inline — the
/// same player, so there's never a second stream.
@MainActor
enum NativeFullScreen {
  static func present(_ player: AVPlayer) {
    guard let presenter = topViewController() else { return }
    let vc = DismissAwarePlayerViewController()
    vc.player = player
    vc.allowsPictureInPicturePlayback = true
    vc.modalPresentationStyle = .fullScreen
    // Presenting removes the stage from the hierarchy; PlayerView.onDisappear
    // must not take that as leaving the channel.
    PlaybackEngine.shared.isFullScreenPresented = true
    // AVKit can pause while moving the player to the new layer: whatever was
    // playing keeps playing.
    let wasPlaying = player.timeControlStatus != .paused
    presenter.present(vc, animated: true) {
      if wasPlaying { player.play() }
    }
  }

  private static func topViewController() -> UIViewController? {
    let scene = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .first { $0.activationState == .foregroundActive }
    var top = scene?.keyWindow?.rootViewController
    while let presented = top?.presentedViewController { top = presented }
    return top
  }

  /// Clears the full-screen flag once dismissed, and keeps the stream going:
  /// AVKit pauses while handing the player back to the inline view.
  private final class DismissAwarePlayerViewController: AVPlayerViewController {
    private var wasPlaying = false

    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      wasPlaying = (player?.timeControlStatus ?? .paused) != .paused
    }

    override func viewDidDisappear(_ animated: Bool) {
      super.viewDidDisappear(animated)
      guard isBeingDismissed else { return }
      PlaybackEngine.shared.isFullScreenPresented = false
      if wasPlaying { player?.play() }
    }
  }
}

/// Keeping a live stream live: resuming after a pause, or drifting behind
/// after stalls, shouldn't leave the game minutes behind.
@MainActor
enum LiveEdge {
  /// Seconds behind the live point; nil for a non-live (finite) item.
  static func lag(_ player: AVPlayer) -> TimeInterval? {
    guard let item = player.currentItem, item.duration.isIndefinite,
          let range = item.seekableTimeRanges.last?.timeRangeValue else { return nil }
    let lag = range.end.seconds - item.currentTime().seconds
    return lag.isFinite ? max(0, lag) : nil
  }

  /// Jumps to the live point (AVPlayer keeps its own safe distance back).
  static func seekToLive(_ player: AVPlayer) {
    guard let item = player.currentItem,
          let range = item.seekableTimeRanges.last?.timeRangeValue else { return }
    item.seek(to: range.end, completionHandler: nil)
  }
}
