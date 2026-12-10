import AVKit
import SwiftUI
import UIKit

/// The small player's controls — the same for every source, whether the
/// stream plays in AVPlayer (`InlinePlayerView`) or only inside the site's
/// page (`StreamWebView.takeOverVideo`). Tap to show/hide; they fade after a
/// few seconds (not while paused). Full screen is iOS's own player either way.
struct PlayerControls: View {
  /// How the controls reach the video, per kind of player.
  struct Backend {
    /// Paused / muted, and seconds behind the live point (nil: not live).
    var state: () async -> (paused: Bool, muted: Bool, lag: TimeInterval?)?
    var goLive: () async -> Void
    var togglePlay: () async -> Void
    var toggleMute: () async -> Void
    var pictureInPicture: () async -> Void
    var fullScreen: () async -> Void
  }

  let backend: Backend
  /// The video is on the TV: no Picture in Picture or full screen to offer.
  var isOnTV = false

  @State private var visible = true
  @State private var paused = false
  @State private var muted = false
  @State private var lag: TimeInterval?
  @State private var hideTask: Task<Void, Never>?

  /// Behind by more than this reads as "not live" and is caught up while
  /// playing (a stall or a long pause left it there). Generous: a player at
  /// the live point already sits ~3 segments (often 20–30 s) back.
  static let liveTolerance: TimeInterval = 60
  @State private var lastCatchUp = Date.distantPast
  private var isBehind: Bool { (lag ?? 0) > Self.liveTolerance }

  var body: some View {
    ZStack {
      // Catches taps everywhere, so a site page underneath never gets them.
      Color.black.opacity(visible ? 0.25 : 0.001)
        .contentShape(Rectangle())
        .onTapGesture { visible ? hide() : show() }
      if visible {
        controls.transition(.opacity)
      }
    }
    .animation(.easeInOut(duration: 0.2), value: visible)
    .task {
      show()
      // Keep the buttons in step with the video (it can be paused from PiP,
      // the lock screen, or by the site).
      while !Task.isCancelled {
        if let state = await backend.state() {
          paused = state.paused
          muted = state.muted
          lag = state.lag
          // Always live: playing but drifted behind (after stalls) catches up.
          if !state.paused, let lag = state.lag, lag > Self.liveTolerance,
             Date().timeIntervalSince(lastCatchUp) > 30 {
            lastCatchUp = Date()
            await backend.goLive()
          }
        }
        try? await Task.sleep(nanoseconds: 1_000_000_000)
      }
    }
  }

  private var controls: some View {
    ZStack {
      button(paused ? "play.fill" : "pause.fill", size: 30, label: paused ? "Play" : "Pause") {
        // Resuming a live stream resumes at live, not where it was paused.
        if paused, lag != nil { await backend.goLive() }
        paused.toggle()
        await backend.togglePlay()
      }
      if lag != nil {
        VStack {
          HStack {
            liveBadge
            Spacer()
          }
          Spacer()
        }
        .padding(12)
      }
      VStack {
        Spacer()
        // All on the leading side: the TV stage's channel buttons float over
        // the trailing edge in portrait.
        HStack(spacing: 12) {
          button(muted ? "speaker.slash.fill" : "speaker.wave.2.fill", size: 15,
                 label: muted ? "Unmute" : "Mute") {
            muted.toggle()
            await backend.toggleMute()
          }
          if !isOnTV {
            button("pip.enter", size: 15, label: "Picture in Picture") {
              await backend.pictureInPicture()
            }
          }
          AirPlayButton()
            .frame(width: 36, height: 36)
            .glassBackground(in: Circle())
          if !isOnTV {
            button("arrow.up.left.and.arrow.down.right", size: 15, label: "Full Screen") {
              await backend.fullScreen()
            }
          }
          Spacer()
        }
        .padding(12)
      }
    }
  }

  /// LIVE when at the live point; when behind, a tap jumps back to it.
  private var liveBadge: some View {
    Button {
      show()
      Task { await backend.goLive() }
    } label: {
      HStack(spacing: 5) {
        Circle().fill(isBehind ? Color.gray : Color.red).frame(width: 7, height: 7)
        Text(isBehind ? "GO LIVE" : "LIVE").font(.system(size: 12, weight: .heavy))
      }
      .foregroundStyle(.white)
      .padding(.horizontal, 10).padding(.vertical, 6)
      .glassBackground(in: Capsule())
    }
    .buttonStyle(.plain)
    .disabled(!isBehind)
    .accessibilityLabel(isBehind ? "Go to live" : "Live")
  }

  private func button(_ symbol: String, size: CGFloat, label: String,
                      action: @escaping () async -> Void) -> some View {
    Button {
      show()
      Task { await action() }
    } label: {
      Image(systemName: symbol)
        .font(.system(size: size, weight: .semibold))
        .foregroundStyle(.white)
        .frame(width: size * 2.4, height: size * 2.4)
        .glassBackground(in: Circle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel(label)
  }

  private func show() {
    visible = true
    hideTask?.cancel()
    hideTask = Task {
      try? await Task.sleep(nanoseconds: 4_000_000_000)
      // Like AVKit, controls stay up while paused.
      if !Task.isCancelled, !paused { visible = false }
    }
  }

  private func hide() {
    hideTask?.cancel()
    visible = false
  }
}

extension PlayerControls.Backend {
  /// An AVPlayer stream in the small player.
  @MainActor
  static func avPlayer(_ player: AVPlayer, pip: PictureInPictureHandle) -> Self {
    Self(
      state: { (player.timeControlStatus == .paused, player.isMuted, LiveEdge.lag(player)) },
      goLive: { LiveEdge.seekToLive(player) },
      togglePlay: { player.timeControlStatus == .paused ? player.play() : player.pause() },
      toggleMute: { player.isMuted.toggle() },
      pictureInPicture: { pip.start() },
      fullScreen: { NativeFullScreen.present(player) }
    )
  }

  /// A site's own <video>, taken over by StreamWebView.
  @MainActor
  static func webVideo(_ coordinator: StreamWebView.Coordinator?) -> Self {
    Self(
      state: {
        // Lag behind the end of what's seekable; these pages only carry live
        // streams (non-live captures are rejected before playback).
        let js = "var s = v.seekable, lag = s.length ? s.end(s.length - 1) - v.currentTime : -1;"
          + " return [v.paused ? 1 : 0, v.muted ? 1 : 0, lag];"
        guard let s = await coordinator?.withVideo(js) as? [Double], s.count == 3 else { return nil }
        return (s[0] == 1, s[1] == 1, s[2] >= 0 ? s[2] : nil)
      },
      // A few seconds short of the very end, where hls.js players stall.
      goLive: {
        _ = await coordinator?.withVideo(
          "var s = v.seekable; if (s.length) v.currentTime = Math.max(0, s.end(s.length - 1) - 3); return true;")
      },
      togglePlay: { _ = await coordinator?.withVideo("v.paused ? v.play() : v.pause(); return true;") },
      toggleMute: { _ = await coordinator?.withVideo("v.muted = !v.muted; return true;") },
      pictureInPicture: { await coordinator?.setPictureInPicture(true) },
      // WebKit hands the page's video to iOS's full-screen player while the
      // page keeps decoding (encrypted/DRM streams can't go to AVPlayer).
      // Whatever was playing keeps playing on the way in and out (WebKit can
      // pause the page's video when handing it back).
      fullScreen: {
        _ = await coordinator?.withVideo("""
          if (!v.webkitSupportsFullscreen) return false;
          var wasPlaying = !v.paused;
          v.addEventListener('webkitendfullscreen', function () {
            if (wasPlaying) setTimeout(function () { v.play(); }, 300);
          }, { once: true });
          v.webkitEnterFullscreen();
          if (wasPlaying) setTimeout(function () { if (v.paused) v.play(); }, 600);
          return true;
          """)
      }
    )
  }
}

/// The system AirPlay picker.
private struct AirPlayButton: UIViewRepresentable {
  func makeUIView(context: Context) -> AVRoutePickerView {
    let picker = AVRoutePickerView()
    picker.tintColor = .white
    picker.activeTintColor = .systemBlue
    picker.prioritizesVideoDevices = true
    return picker
  }
  func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
