import SwiftUI
import AVKit

/// Tracks whether playback is currently routed to an external screen (AirPlay
/// or HDMI) and owns the app's audio-session configuration. Configuring the
/// session for `.playback` / `.moviePlayback` is what lets AVPlayer send *video*
/// to an Apple TV instead of only mirroring audio. Observed by the home-screen
/// TV so it can flip into "remote" mode while the game plays on the big screen.
@MainActor
@Observable
final class AirPlayController {
  static let shared = AirPlayController()

  /// True while the audio route is AirPlay or HDMI — picked from the app's
  /// AirPlay button or by Screen Mirroring, which end up the same: what's
  /// loaded now goes to the TV as a stream.
  private(set) var isExternalActive = false
  /// True while the player's video is actually on the TV (AirPlay video) —
  /// the phone becomes a remote. A site's own player only sends audio.
  private(set) var isVideoOnTV = false
  /// True while the phone's screen is mirrored (or recorded). The player's
  /// video still goes to the TV full screen as AirPlay video
  /// (`usesExternalPlaybackWhileExternalScreenIsActive`); only a site's own
  /// player shows on the TV as a copy of the phone's screen.
  private(set) var isMirroring = false
  /// Friendly name of the external destination (e.g. "Living Room"), for the
  /// "Playing on …" label. Falls back to a generic name.
  private(set) var routeName = "AirPlay"

  private var observer: NSObjectProtocol?
  private var captureObserver: NSObjectProtocol?
  private var externalPlaybackObservation: NSKeyValueObservation?

  private init() {
    configureAudioSession()
    refresh()
    observer = NotificationCenter.default.addObserver(
      forName: AVAudioSession.routeChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
    // Mirroring routes audio to the TV too; telling it apart from AirPlay
    // video takes the screen's capture state.
    captureObserver = NotificationCenter.default.addObserver(
      forName: UIScreen.capturedDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      Task { @MainActor in self?.refresh() }
    }
    externalPlaybackObservation = PlaybackEngine.shared.player.observe(
      \.isExternalPlaybackActive, options: [.initial, .new]
    ) { [weak self] player, _ in
      let active = player.isExternalPlaybackActive
      Task { @MainActor in self?.isVideoOnTV = active }
    }
  }

  /// Sets the playback category so AVPlayer external playback (AirPlay video)
  /// works and audio keeps playing when the app is backgrounded. Safe to call
  /// repeatedly; cheap no-op once configured.
  func configureAudioSession() {
    let session = AVAudioSession.sharedInstance()
    do {
      try session.setCategory(.playback, mode: .moviePlayback)
      try session.setActive(true)
    } catch {
      // Non-fatal: playback still works locally; AirPlay video may be limited.
    }
  }

  private func refresh() {
    isMirroring = UIApplication.shared.connectedScenes
      .compactMap { ($0 as? UIWindowScene)?.screen }.contains { $0.isCaptured }
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    if let external = outputs.first(where: {
      $0.portType == .airPlay || $0.portType == .HDMI
    }) {
      routeName = external.portName.isEmpty ? "AirPlay" : external.portName
      isExternalActive = true
    } else {
      isExternalActive = false
    }
    // The TV fetches the stream itself: let it reach the stream proxy.
    LocalHLSProxy.shared.sharesOnLAN = isExternalActive
  }
}
