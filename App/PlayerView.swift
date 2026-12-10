import SwiftUI
import WebKit
import AVKit

/// Plays one game. Each enabled source is tried in turn (Stremio add-ons
/// first, then websites). A website attempt loads the site in a WebView whose
/// injected walk (WalkShim.js) navigates to the game; the first captured
/// stream that verifies as live is auto-committed to AVPlayer, and when
/// AVPlayer can't play it the site's own embed player is revealed instead
/// (WebView-player mode). Debug Mode shows the WebView, the walk's progress
/// and every captured stream for manual verification.
struct PlayerView: View {
  let game: Game
  /// When true the player is hosted inside the home-screen TV box and plays
  /// inline instead of auto-entering full screen.
  var embedded: Bool = false
  @Environment(SourceRegistry.self) private var registry
  @Environment(\.scenePhase) private var scenePhase
  private let airplay = AirPlayController.shared
  /// Whether the AVPlayer stream can be handed to an AirPlay receiver as is:
  /// no headers it needs, and not on 127.0.0.1 (both proxied for the TV).
  @State private var streamReachesTV = true
  @State private var ruleList: WKContentRuleList? = nil
  @State private var avPlayer: AVPlayer? = nil
  @State private var rulesReady = false
  @State private var attempts: [SourceAttempt] = []
  @State private var currentAttemptIdx: Int = 0
  /// Per-attempt watchdog: if a source neither produces a playable stream nor
  /// trips an abort condition within `perSourceBudget`, it auto-advances to the
  /// next source (or surfaces the retry UI) so the loading screen can never hang
  /// forever. Cancelled the moment playback starts or the attempt changes.
  @State private var budgetTask: Task<Void, Never>? = nil
  /// When on, shows the live scraping WebView + diagnostics. When off
  /// (default), the user sees only a loading screen until playback starts.
  @AppStorage("debugScrapingView") private var debugScraping = false
  /// v2.64: true while we're reading the source site to find the exact
  /// game-page URL before loading it. Shows the loading overlay so the
  /// WebView never briefly loads (and walks) the homepage first.
  @State private var resolving = false
  @State private var allFailed: Bool = false
  /// Per-source budget. The walk + iframe drill-down get this long to reach a
  /// playable stream on slow sites (Cloudflare interstitials, lazy aggregators)
  /// before the attempt is abandoned. v2.57: this is now an enforced watchdog
  /// (`startBudgetTimer`) that auto-advances to the next source — previously it
  /// was advisory only, so a silently-stuck source could load forever.
  private static let perSourceBudget: TimeInterval = 30
  /// Set when the probe explicitly rejects the first stream URL — the
  /// stream is playing inside the WebView's embedded player but AVPlayer
  /// can't fetch it (e.g. session-gated CDN). We lift the loading overlay
  /// so the WebView IS the player.
  @State private var webViewFallbackActivated = false
  /// v2.72: one-shot timer (per attempt) that reveals a play-button-gated embed
  /// for the user's real tap if nothing has started playing within the window.
  @State private var revealTask: Task<Void, Never>? = nil
  /// Reloads / server switches after the site's own player shows its error
  /// screen, and the check that video came back after one.
  @State private var playerRecovery = PlayerRecovery()
  /// The page decrypts its stream with a browser DRM key (`page_drm`): its
  /// captured URLs can't play natively, so playback stays in the page.
  @State private var pageUsesDRM = false
  /// The site's playing video fills the player and the app's controls drive
  /// it (`WebVideoControls`) instead of the site's page.
  @State private var videoTakenOver = false
  /// The site's video plays but couldn't be taken over: show its page
  /// rather than a loading screen over running audio.
  @State private var takeoverFailed = false
  /// The inline AVPlayer's Picture in Picture controller.
  @State private var pip = PictureInPictureHandle()
  /// Sources changed while this channel was off screen; reload on return.
  @State private var sourcesChanged = false
  @State private var recoveryWatchdog: Task<Void, Never>? = nil
  /// Watches the committed AVPlayer stream: confirms sustained playback, and on
  /// a stall moves to the next viable stream (add-on/embed) or hands playback
  /// to the WebView (walk-captured).
  @State private var playbackWatchdog: Task<Void, Never>? = nil
  /// Confirms WebView-player playback once it has been sustained.
  @State private var webSuccessTask: Task<Void, Never>? = nil
  /// The running `startCurrentAttempt()` — the one handle cancelled on
  /// advance, retry and leaving the screen.
  @State private var attemptTask: Task<Void, Never>? = nil
  /// EmbedResolver lookups racing the walk; cancelled with the attempt.
  @State private var embedTasks: [Task<Void, Never>] = []
  /// Game pages already handed to EmbedResolver this attempt.
  @State private var directTriedPages: Set<String> = []
  /// Attempt whose success was already recorded, so re-fired signals
  /// (video_playing fires on every buffer resume) count once.
  @State private var successRecordedAttempt: UUID? = nil
  /// False while another screen (Settings) covers this one. Gates every
  /// WebView callback so a walk still running underneath can't commit a
  /// stream or advance attempts off-screen. AVKit full screen keeps it true.
  @State private var isOnScreen = false
  /// We paused the committed stream on leaving; resume it on return.
  @State private var pausedOffscreen = false

  struct SourceAttempt: Identifiable {
    let id = UUID()
    let sourceID: String
    var pageURL: URL
  }

  /// v2.38: a stream URL the JS-shim detected. User taps "Play" in the
  /// bottom strip to commit one to AVPlayer.
  struct StreamCandidate: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let cookies: [HTTPCookie]
    let referer: URL
    static func == (lhs: StreamCandidate, rhs: StreamCandidate) -> Bool {
      lhs.url == rhs.url
    }
  }
  /// Stream URLs the shim caught on the current attempt, for Debug Mode's
  /// strip (only filled in Debug Mode). Reset per attempt.
  @State private var capturedStreams: [StreamCandidate] = []
  /// v2.38: every URL the WebView has navigated to during this attempt,
  /// in order. Surfaced as a "via X → Y → Z" breadcrumb. Coordinator
  /// appends here on each `webView(_:didCommit:)`.
  @State private var navigationHistory: [URL] = []
  /// v2.68: per-URL visit counts for the current source attempt. If the walk
  /// oscillates between the same pages (a redirect ping-pong), this lets us
  /// bail out instead of hanging. Reset on each new attempt.
  @State private var navVisitCounts: [String: Int] = [:]
  private static let maxRevisits = 4
  /// v2.39: most-recent walk activity event from the JS-shim. Shown
  /// in navStrip so the user can see whether the walk fired, what it
  /// clicked, or that it gave up. Debug Mode only.
  @State private var lastWalkEvent: StreamWebView.WalkEvent? = nil
  /// v2.39: load-failure surfaced when WebView's provisional navigation
  /// fails AND host-fallback couldn't recover.
  @State private var loadFailure: String? = nil
  /// v2.40: latest game-shaped cards the shim spotted on the page.
  /// Lets the user see whether their target IS on this source. Tap
  /// to dispatch a click via evaluateJavaScript.
  @State private var detectedCards: [StreamWebView.DetectedCard] = []
  /// v2.40: set when the shim recognized an auth/login wall on the
  /// current page.
  @State private var authWallReason: String? = nil
  /// True when we already retried the current attempt from the source root
  /// after hitting an auth wall on a deep-link game URL. Prevents looping.
  @State private var authWallRootRetried: Bool = false
  /// v2.40: small bridge that holds a weak ref to the WKWebView so the
  /// detected-cards UI can dispatch a `click()` via evaluateJavaScript
  /// when the user taps an alternative game.
  @StateObject private var webBridge = StreamWebViewBridge()
  /// v2.46: per-tap session id in the traversal log. Updated when the
  /// user advances to a different attempt. Used by all callbacks to
  /// route their events into the right TraversalSession.
  @State private var traversalSessionID: UUID? = nil
  /// v2.74: every attempt's session for this tap, in order, so the failure
  /// screen can say why EACH source didn't play (traversalSessionID is
  /// cleared as attempts advance).
  @State private var attemptSessionIDs: [UUID] = []
  /// v2.74: brief checkmark after "Save page" writes a fixture.
  @State private var fixtureSavedFlash = false
  /// v2.61: pairs we've already auto-followed (via the gesture-carrying
  /// clickFirstMatching path) on the current page. Reset on navigation so
  /// each page gets one auto-follow attempt per matched pair.
  @State private var autoFollowedPairs: Set<String> = []
  /// v2.66: consecutive "found the card but clicking it goes nowhere"
  /// (CLICKED-BUT-NO-NAV) reports on the current page. When the walk keeps
  /// re-identifying the target but can never open it — a dead-end link, or a
  /// game with no stream on this source — we stop after a few strikes and
  /// move on instead of looping forever. Reset on any real navigation, stream
  /// capture, or page change.
  @State private var noNavStrikes = 0
  private static let maxNoNavStrikes = 4

  var body: some View {
    ZStack {
      Color.black.ignoresSafeArea()
      if rulesReady {
        if avPlayer == nil {
          if allFailed {
            retryUI
          } else if resolving {
            StreamLoadingOverlay(
              attemptIndex: currentAttemptIdx,
              totalAttempts: attempts.count,
              sourceName: currentAttemptIdx < attempts.count
                ? sourceName(for: attempts[currentAttemptIdx].sourceID) : ""
            )
          } else if let current = currentAttempt, stremioAddon(for: current) != nil {
            // Stremio add-ons hand us stream URLs directly — there's no page
            // to walk, so the loading slate stays up until AVPlayer starts.
            StreamLoadingOverlay(
              attemptIndex: currentAttemptIdx,
              totalAttempts: attempts.count,
              sourceName: sourceName(for: current.sourceID)
            )
          } else if !attempts.isEmpty, currentAttemptIdx < attempts.count {
            let current = attempts[currentAttemptIdx]
            // v2.72: the WebView the user can tap (reveal-on-arrival /
            // video_playing) — or the verification layout in Debug Mode.
            // The site's page shows only in Debug Mode, or as a fallback when
            // its playing video couldn't be taken over; otherwise the loading
            // screen stays up until the video itself is on screen.
            let showsPage = debugScraping || videoTakenOver || takeoverFailed
            if debugScraping {
              // Debug Mode: verification layout — top URL strip, visible
              // WebView in the middle, captured-streams strip at bottom.
              VStack(spacing: 0) {
                navStrip(sourceName: sourceName(for: current.sourceID))
                scrapeWebView(current)
                if !capturedStreams.isEmpty {
                  capturedStreamsStrip()
                }
              }
              .ignoresSafeArea(edges: .bottom)
            } else {
              // v2.72: keep the WebView in ONE stable tree position and toggle
              // interactivity + the cover overlay via state. Previously we
              // branch-swapped the WebView between an occluded layout (hit-
              // testing OFF) and a revealed one; SwiftUI carried the non-
              // interactive state across the swap, so the revealed player
              // couldn't be tapped. Now `interactive` flips true the moment we
              // reveal (play-button-gated embed) or detect the embed playing,
              // and the opaque loading cover is removed in the same pass.
              // v2.67: the WebView stays laid out at full opacity (not
              // `.opacity(0)`, which WebKit treats as not-visible and throttles)
              // even while occluded, so the embed player can initialize.
              ZStack {
                scrapeWebView(current)
                  .allowsHitTesting(showsPage && !videoTakenOver)
                if videoTakenOver {
                  PlayerControls(backend: .webVideo(webBridge.coordinator))
                }
                if !showsPage {
                  Color.black.ignoresSafeArea()
                  StreamLoadingOverlay(
                    attemptIndex: currentAttemptIdx,
                    totalAttempts: attempts.count,
                    sourceName: sourceName(for: current.sourceID)
                  )
                }
              }
            }
          } else {
            StreamLoadingOverlay(attemptIndex: 0, totalAttempts: 0, sourceName: "")
          }
        }
        if let avPlayer {
          ZStack {
            InlinePlayerView(player: avPlayer, pip: pip)
            // The game is on the TV (AirPlay button or Screen Mirroring):
            // the phone shows where it's playing, with the controls on top
            // as the remote.
            if airplay.isVideoOnTV {
              playingOnTVPanel
            }
            PlayerControls(backend: .avPlayer(avPlayer, pip: pip), isOnTV: airplay.isVideoOnTV)
          }
          .ignoresSafeArea()
          .animation(.smooth, value: airplay.isVideoOnTV)
        } else if airplay.isExternalActive, !airplay.isMirroring, videoTakenOver {
          // The site's own player: AirPlay carries only its sound.
          audioOnlyAirPlayHint
        }
      } else {
        StreamLoadingOverlay(attemptIndex: 0, totalAttempts: 0, sourceName: "")
      }
    }
    .navigationBarTitleDisplayMode(.inline)
    .toolbarColorScheme(.dark, for: .navigationBar)
    .toolbar(.hidden, for: .tabBar)
    .task {
      // Sources were added, removed or toggled while we were away (Settings):
      // load the game fresh against the new set instead of resuming.
      let reload = sourcesChanged
      sourcesChanged = false
      if reload {
        PlaybackEngine.shared.stop()
        avPlayer = nil
        pausedOffscreen = false
        allFailed = false
        resetAttemptState()
      }
      // Back from full screen (still playing) or from Settings (we paused it
      // on the way out): keep the stream instead of searching again — at the
      // live point, not where it was paused.
      if !reload, avPlayer != nil, PlaybackEngine.shared.activeID == game.id,
         PlaybackEngine.shared.player.currentItem != nil {
        isOnScreen = true
        if pausedOffscreen {
          pausedOffscreen = false
          LiveEdge.seekToLive(PlaybackEngine.shared.player)
          PlaybackEngine.shared.player.play()
        }
        return
      }
      // Coming back to a channel whose sources all failed: leave the error up
      // instead of silently re-walking the site — repeat walks are what push
      // sources into Cloudflare rate limits. The user can still hit Try Again.
      // Same when the site's own player (WebView-player mode) has the game up.
      if allFailed || webViewFallbackActivated, !attempts.isEmpty {
        isOnScreen = true
        if webViewFallbackActivated {
          webBridge.webView?.setAllMediaPlaybackSuspended(false, completionHandler: nil)
          // The site's player can fall over while suspended (seen on
          // StreamEast after a trip to Settings); its error event was dropped
          // off-screen, so look for the error screen now.
          if let text = try? await webBridge.webView?.evaluateJavaScript(
               "window.__sc_playerErrorText ? window.__sc_playerErrorText() : ''") as? String,
             !text.isEmpty {
            handlePlayerError(text)
          }
        }
        return
      }
      // Configure the audio session so AVPlayer can AirPlay video (not just
      // audio) to an Apple TV, and start tracking the external route.
      AirPlayController.shared.configureAudioSession()
      // Claim the shared player for this channel so a previous channel's
      // late-finishing scrape can't load the wrong game over the top of ours.
      // The previous channel paused its stream on leaving; release it unless
      // it's still playing to the TV (hot-swapped once our stream is found).
      if PlaybackEngine.shared.activeID != game.id, !AirPlayController.shared.isExternalActive {
        PlaybackEngine.shared.stop()
      }
      PlaybackEngine.shared.activate(game.id)
      // While casting, show the retro color-bars test pattern on the TV until
      // this channel's stream is found (the previous game would otherwise hang
      // on screen, or — worse — the TV would go blank).
      if AirPlayController.shared.isExternalActive {
        PlaybackEngine.shared.showFiller(for: game.id)
      }
      // The guide's listing can be stale (it sat in the background, or the
      // game just finished): don't search the sources for a game that's over.
      if await gameHasEnded() {
        allFailed = true
        NotificationCenter.default.post(name: .gameEnded, object: game.id)
        return
      }
      ruleList = await AdBlockRules.compile()
      rulesReady = true
      // Only now: the previous search's WebView (if any) must not feed
      // callbacks into the fresh attempt state.
      isOnScreen = true
      restartAttempts()
    }
    .onChange(of: airplay.isExternalActive) { _, casting in
      // AirPlay just started under a stream the TV can't fetch (proxied on
      // 127.0.0.1, or needing headers): load it again, now shared on the
      // Wi-Fi, so the TV gets the picture and not only the sound.
      guard casting, isOnScreen, avPlayer != nil, !streamReachesTV else { return }
      logEvent("airplay_reload", "reloading so the TV can fetch the stream")
      PlaybackEngine.shared.showFiller(for: game.id)
      avPlayer = nil
      allFailed = false
      restartAttempts()
    }
    .onChange(of: registry.enabledSourceIDs) { _, _ in sourcesDidChange() }
    .onChange(of: registry.sources) { _, _ in sourcesDidChange() }
    .onChange(of: scenePhase) { _, phase in
      // The site's own player (WebView): AVPlayer moves to Picture in Picture
      // by itself on leaving the app; web video has to be asked.
      guard isOnScreen, avPlayer == nil, webViewFallbackActivated else { return }
      guard phase == .inactive || phase == .active else { return }
      let entering = phase == .inactive
      Task { @MainActor in
        let took = await webBridge.coordinator?.setPictureInPicture(entering)
        if entering {
          logEvent("pip", took == true ? "site's video moved to Picture in Picture"
                        : took == false ? "site's video refused Picture in Picture" : "no playing video frame")
        }
      }
    }
    .onDisappear {
      // Entering AVKit full screen hides this view without ending playback.
      if PlaybackEngine.shared.isFullScreenPresented { return }
      isOnScreen = false
      attemptTask?.cancel(); attemptTask = nil
      embedTasks.forEach { $0.cancel() }; embedTasks = []
      cancelBudgetTimer()
      revealTask?.cancel(); revealTask = nil
      endTraversalSession()
      // While casting, keep the current game playing on the TV — the next
      // channel's PlayerView hot-swaps its item in.
      if AirPlayController.shared.isExternalActive { return }
      if avPlayer != nil {
        // Pause rather than tear down: returning from Settings resumes it
        // (.task above). A channel change releases it when the next channel
        // claims the player.
        PlaybackEngine.shared.player.pause()
        pausedOffscreen = true
      } else {
        PlaybackEngine.shared.stop()
        if webViewFallbackActivated {
          webBridge.webView?.setAllMediaPlaybackSuspended(true, completionHandler: nil)
        } else {
          // Mid-search: stop the walk; .task restarts the search on return.
          haltWalk()
          webBridge.webView?.stopLoading()
        }
      }
    }
  }

  private func endTraversalSession() {
    if let sid = traversalSessionID {
      TraversalLog.shared.endSession(sid)
      traversalSessionID = nil
    }
  }

  /// v2.46: open a TraversalSession for the current attempt. Sessions
  /// hold the full event timeline for the tap — used by
  /// Settings → Traversal Log to evaluate how reliably we navigate.
  private func startTraversalSession() {
    guard currentAttemptIdx < attempts.count else { return }
    let current = attempts[currentAttemptIdx]
    let sourceName = self.sourceName(for: current.sourceID)
    let sid = TraversalLog.shared.startSession(
      sourceID: current.sourceID,
      sourceName: sourceName,
      sourceURL: current.pageURL,
      gameHome: game.homeTeam,
      gameAway: game.awayTeam,
      gameLeague: game.league.rawValue
    )
    traversalSessionID = sid
    attemptSessionIDs.append(sid)
  }

  /// Builds the sequential attempt list. Pre-matched per-source URLs
  /// first (from `Game.streamURLs`, populated at listing time), then each
  /// remaining enabled source's homepage as a fallback. Health and
  /// preference ordering applied to keep snappy.
  private func buildAttempts() {
    let health = SourceHealth.shared
    let preference = SourcePreference.shared

    // v2.33 fix: respect the user's source toggles at tap time. The
    // game's `streamURLs` may carry URLs from sources that were
    // enabled at listing-scrape time but have since been toggled off.
    // Filter both the pre-matched list and the `preResolvedIDs` set
    // by the CURRENT enabled set so disabled sources are never tried.
    let enabledIDs = Set(registry.enabledSources.map(\.id))

    var built: [SourceAttempt] = []
    for c in game.streamURLs {
      if !enabledIDs.contains(c.sourceID) { continue }
      built.append(SourceAttempt(sourceID: c.sourceID, pageURL: c.pageURL))
    }
    let preResolvedIDs = Set(built.map(\.sourceID))
    let fallbackSources = registry.enabledSources
      .filter { !preResolvedIDs.contains($0.id) }
    let fallbackIDs = fallbackSources.map(\.id)
    let demotedIDs = Set(fallbackIDs.filter { health.isDemoted($0) })
    let healthyIDs = fallbackIDs.filter { !demotedIDs.contains($0) }
    var orderedHealthy = health.orderedByHealth(healthyIDs)
    if let preferred = preference.lastSuccessfulSource(for: game.league),
       let idx = orderedHealthy.firstIndex(of: preferred), idx > 0 {
      orderedHealthy.remove(at: idx)
      orderedHealthy.insert(preferred, at: 0)
    }
    let orderedDemoted = health.orderedByHealth(Array(demotedIDs))
    for sourceID in orderedHealthy + orderedDemoted {
      guard let source = fallbackSources.first(where: { $0.id == sourceID }) else { continue }
      built.append(SourceAttempt(sourceID: source.id, pageURL: source.baseURL))
    }
    // Stremio add-ons answer from their own API in seconds, so try them
    // before any website — a website attempt is a WebView walk that can take
    // the full per-source budget. Order is otherwise preserved (pre-matched
    // first, then health/preference order) within each kind.
    let isAddon = { (a: SourceAttempt) in
      registry.sources.first(where: { $0.id == a.sourceID })?.kind == .stremioAddon
    }
    built = built.filter(isAddon) + built.filter { !isAddon($0) }
    attempts = built
    currentAttemptIdx = 0
    allFailed = false
  }

  // MARK: v2.38 verification UI

  /// The scraping WebView for an attempt, wired to all of PlayerView's
  /// callbacks. Shown directly in Debug Mode; rendered hidden (still
  /// scraping) in normal mode behind the loading overlay.
  @ViewBuilder
  private func scrapeWebView(_ current: SourceAttempt) -> some View {
    StreamWebView(
      url: current.pageURL,
      ruleList: ruleList,
      sourceID: current.sourceID,
      onStreamURLFound: { streamURL, cookies, frameReferer in
        Task { @MainActor in
          guard isOnScreen else { return }
          // v2.71: the captured stream's request context should reflect the
          // page that actually requested it (the embed we drilled into), not
          // the initial attempt URL — these CDNs gate the manifest AND segments
          // on Referer/Origin, so the referer must be the real embed page.
          // v2.73: best context of all is the iframe that captured the URL
          // (mybuffstreams.plus page → gooz.aapmains.net embed: only the
          // embed's URL passes the playlist host's Referer gate).
          let candidate = StreamCandidate(
            url: streamURL, cookies: cookies,
            referer: frameReferer ?? navigationHistory.last ?? current.pageURL
          )
          appendCandidate(candidate)
          if let sid = traversalSessionID {
            TraversalLog.shared.recordStream(sid, url: streamURL)
          }
          // The coordinator only hands over a stream it verified LIVE and
          // preferred by host (known-good / team-token URLs first, unknown
          // hosts held back briefly), so normal mode commits it as-is — that
          // also covers flat sites (crackstreams) whose stream surfaces before
          // Hop 2. Debug Mode keeps the original guard: auto-commit only once
          // navigation got past the homepage (Hop ≥ 2) or the attempt started
          // on a deep link, so a homepage ad-iframe stream stays inspectable
          // in the strip instead of taking over.
          let hops = URLNormalization.meaningfulHopCount(
            navigationHistory.map { $0.absoluteString }
          )
          let p0 = current.pageURL.path
          let startedDeep = !(p0.isEmpty || p0 == "/")
          if !debugScraping || hops >= 2 || startedDeep {
            commit(candidate, kind: "auto_play")
          }
        }
      },
      onStreamProbed: { url, playable, live in
        Task { @MainActor in
          logEvent(
            "stream_probed",
            "\(playable ? (live ? "live" : "ok-not-live") : "fail"): \(url.absoluteString)"
          )
        }
      },
      onProbeRejected: {
        Task { @MainActor in
          guard isOnScreen else { return }
          // The WebView's embedded player can serve this stream but
          // AVPlayer can't. Activate WebView-player mode so the user
          // sees the live video instead of a loading screen.
          cancelBudgetTimer()
          webViewFallbackActivated = true
        }
      },
      onNavigation: { navURL in
        Task { @MainActor in
          guard isOnScreen else { return }
          appendNavigation(navURL)
          if let sid = traversalSessionID {
            TraversalLog.shared.recordNavigation(sid, url: navURL)
          }
        }
      },
      onWalkEvent: { event in
        Task { @MainActor in
          guard isOnScreen else { return }
          // Record first: terminal events (rate_limited, auth_wall, dead_page)
          // end the session while being handled, and were lost from the log —
          // a Cloudflare 1015 block then read as a generic "dead end".
          logEvent(event.kind, event.info)
          handleWalkEvent(event)
        }
      },
      onLoadFailed: { url, message in
        Task { @MainActor in
          guard isOnScreen else { return }
          loadFailure = message
          logEvent("load_failure", "\(url.absoluteString): \(message)")
        }
      },
      onPageChanged: { _ in
        Task { @MainActor in
          guard isOnScreen else { return }
          resetPerPageState()
        }
      },
      bridge: webBridge,
      targetGame: game,
      debugWalk: debugScraping
    )
    .id(current.id)
  }

  /// Top strip: source name, current page URL, "via" breadcrumb of the
  /// path our walk/drill-down navigated through, and a "Try next source"
  /// button when more attempts exist.
  private func navStrip(sourceName: String) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Image(systemName: "antenna.radiowaves.left.and.right")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.white.opacity(0.55))
        Text(sourceName)
          .font(.caption.weight(.semibold))
          .foregroundStyle(.white.opacity(0.85))
        // v2.45 + v2.47: meaningful hop counter — TLD/trailing-slash
        // redirects collapse into a single hop so the chip matches
        // user perception of "different page."
        let hopCount = URLNormalization.meaningfulHopCount(
          navigationHistory.map { $0.absoluteString }
        )
        if hopCount >= 1 {
          Text("Hop \(hopCount)")
            .font(.system(size: 9, weight: .semibold).monospacedDigit())
            .foregroundStyle(.cyan.opacity(0.95))
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(Color.cyan.opacity(0.18), in: Capsule())
        }
        Spacer()
        // v2.74: record this exact page as a regression fixture.
        Button {
          Task { await savePageFixture() }
        } label: {
          Image(systemName: fixtureSavedFlash ? "checkmark" : "tray.and.arrow.down")
            .font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.white.opacity(0.12), in: Capsule())
            .foregroundStyle(fixtureSavedFlash ? .green : .white.opacity(0.85))
        }
        .accessibilityLabel("Save page as test fixture")
        if currentAttemptIdx + 1 < attempts.count {
          Button {
            advanceAttempt()
          } label: {
            HStack(spacing: 4) {
              Text("Try next").font(.caption2)
              Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
            }
            .padding(.horizontal, 8).padding(.vertical, 4)
            .background(Color.white.opacity(0.12), in: Capsule())
            .foregroundStyle(.white.opacity(0.85))
          }
        }
      }
      if let last = navigationHistory.last {
        Text(displayURL(last))
          .font(.caption2.monospaced())
          .lineLimit(1)
          .truncationMode(.middle)
          .foregroundStyle(.white)
      }
      if navigationHistory.count > 1 {
        Text(breadcrumbText)
          .font(.system(size: 9))
          .lineLimit(1)
          .truncationMode(.middle)
          .foregroundStyle(.white.opacity(0.5))
      }
      // v2.39: walk activity + load failure surfaced inline.
      if let event = lastWalkEvent {
        HStack(spacing: 4) {
          Image(systemName: walkIcon(for: event.kind))
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(walkColor(for: event.kind))
          Text(walkLabel(for: event))
            .font(.system(size: 10))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.white.opacity(0.85))
        }
      }
      if let failure = loadFailure {
        HStack(spacing: 4) {
          Image(systemName: "exclamationmark.triangle.fill")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.red)
          Text("Load failed: \(failure)")
            .font(.system(size: 10))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.red.opacity(0.9))
        }
      }
      // v2.40: auth-wall warning (streameast SSO, etc.)
      if let auth = authWallReason {
        HStack(spacing: 4) {
          Image(systemName: "lock.fill")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(.orange)
          Text("This source requires login (\(auth))")
            .font(.system(size: 10))
            .lineLimit(1)
            .truncationMode(.middle)
            .foregroundStyle(.orange.opacity(0.9))
        }
      }
      // v2.40: detected cards — what's actually on the page. Tappable
      // so user can navigate to an alternative if our target matcher
      // missed (or if their game just isn't on this source).
      if !detectedCards.isEmpty {
        Text("Found on this page (\(detectedCards.count))")
          .font(.system(size: 9, weight: .semibold))
          .foregroundStyle(.white.opacity(0.6))
          .padding(.top, 2)
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(detectedCards) { card in
              Button {
                webBridge.clickFirstMatching(card.text)
              } label: {
                Text(card.text)
                  .font(.system(size: 11, weight: .medium))
                  .lineLimit(1)
                  .padding(.horizontal, 8).padding(.vertical, 4)
                  .background(Color.white.opacity(0.12), in: Capsule())
                  .foregroundStyle(.white)
              }
            }
          }
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.vertical, 8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.black.opacity(0.85))
  }

  private func walkIcon(for kind: String) -> String {
    switch kind {
    case "clicked": return "hand.tap.fill"
    case "category_click": return "folder.fill"
    case "auto_nav": return "arrow.uturn.right.circle.fill"
    case "popup_blocked": return "hand.raised.fill"
    case "click_failed": return "xmark.octagon.fill"
    case "dead_end": return "nosign"
    case "scan", "no_match", "cat_scan": return "magnifyingglass"
    default: return "circle"
    }
  }
  private func walkColor(for kind: String) -> Color {
    switch kind {
    case "clicked", "category_click", "auto_nav": return .green
    case "popup_blocked": return .orange
    case "click_failed", "dead_end": return .red
    case "scan", "no_match", "cat_scan": return .yellow
    default: return .white.opacity(0.6)
    }
  }
  private func walkLabel(for event: StreamWebView.WalkEvent) -> String {
    switch event.kind {
    case "clicked": return "Walk clicked: \(event.info.replacingOccurrences(of: "card: ", with: ""))"
    case "category_click": return "Walk → category: \(event.info)"
    case "auto_nav": return "Auto-tap: \(event.info)"
    case "popup_blocked": return "Blocked pop-up: \(event.info)"
    case "webcontent_crashed": return "Page process crashed — reloading (\(event.info))"
    case "webcontent_dead": return "Page process keeps crashing — moving on"
    case "click_failed": return "Walk click error: \(event.info)"
    case "scan": return "Walk: \(event.info)"
    case "cat_scan": return "CategoryLink: \(event.info)"
    case "dead_end": return "Couldn't open on this source — moving on"
    case "no_match": return "Walk: no matching card yet (\(event.info))"
    default: return "Walk: \(event.kind) — \(event.info)"
    }
  }

  /// Bottom strip: every stream URL the shim has caught on this
  /// attempt, with a Play button each.
  private func capturedStreamsStrip() -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 6) {
        Image(systemName: "waveform")
          .font(.system(size: 11, weight: .semibold))
          .foregroundStyle(.green.opacity(0.9))
        Text("Detected streams (\(capturedStreams.count))")
          .font(.caption.weight(.semibold))
          .foregroundStyle(.white.opacity(0.85))
      }
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          ForEach(capturedStreams) { cand in
            Button {
              commit(cand, kind: "user_play")
            } label: {
              HStack(spacing: 6) {
                Image(systemName: "play.fill").font(.system(size: 10, weight: .bold))
                Text(displayURL(cand.url))
                  .font(.system(size: 11, weight: .medium).monospaced())
                  .lineLimit(1)
                  .truncationMode(.middle)
              }
              .padding(.horizontal, 10).padding(.vertical, 6)
              .background(Color.green.opacity(0.18), in: Capsule())
              .foregroundStyle(.white)
            }
          }
        }
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 8)
    .padding(.bottom, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(Color.black.opacity(0.92))
  }

  /// Compact URL for display: host + last path segment.
  private func displayURL(_ url: URL) -> String {
    let host = url.host ?? ""
    let lastPath = url.pathComponents.last(where: { $0 != "/" }) ?? ""
    if lastPath.isEmpty { return host }
    return "\(host)/…/\(lastPath)"
  }

  private var breadcrumbText: String {
    let hops = navigationHistory.dropLast().suffix(4)
    if hops.isEmpty { return "" }
    let parts = hops.map { $0.host ?? "?" }
    return "via " + parts.joined(separator: " → ")
  }

  private func appendCandidate(_ cand: StreamCandidate) {
    noNavStrikes = 0  // we're capturing streams — making progress
    // The list only feeds Debug Mode's captured-streams strip.
    guard debugScraping, !capturedStreams.contains(cand) else { return }
    capturedStreams.append(cand)
  }

  /// v2.40: dispatch incoming walk events. Debug Mode also mirrors them into
  /// the navStrip (latest event, detected cards); normal mode only acts on
  /// the ones that change what we do.
  private func handleWalkEvent(_ event: StreamWebView.WalkEvent) {
    if debugScraping {
      switch event.kind {
      case "detected_cards": detectedCards = event.detectedCards
      case "video_playing": break
      default: lastWalkEvent = event
      }
    }
    switch event.kind {
    case "auth_wall" where Self.isPremiumWall(event.info) && recoveryWatchdog != nil:
      // A recovery's server switch landed on a paid server: step back to the
      // page that was playing; the watchdog counts it as a failed recovery.
      logEvent("player_recover", "back from paywall")
      webBridge.webView?.goBack()
    case "auth_wall" where Self.isPremiumWall(event.info):
      // Only the paid tier has this game: say so, instead of leaving the
      // site's premium page in the player (even when the page was already
      // revealed) — unless a free stream is actually playing.
      guard avPlayer == nil, webSuccessTask == nil else { return }
      authWallReason = event.info
      failCurrentAttempt()
    case "auth_wall":
      // If we loaded a deep-link game URL directly and hit an auth wall,
      // fall back to the source root and let the walk navigate there via
      // client-side routing (e.g. Vue Router). Client-side navigation
      // doesn't go through the server's auth check, so the game page may
      // be reachable without credentials this way. Only try once per attempt.
      if !authWallRootRetried,
         let url = currentAttempt?.pageURL,
         url.path != "/" && !url.path.isEmpty,
         let rootURL = URL(string: "/", relativeTo: url)?.absoluteURL {
        authWallRootRetried = true
        webBridge.webView?.load(URLRequest(url: rootURL))
        return
      }
      authWallReason = event.info
      abortTerminal()
    case "dead_page", "webcontent_dead":
      // v2.69: the page explicitly says the game/page is gone
      // (crackstreams.ms "…doesn't exist or the event has ended."), or
      // v2.74: its web process keeps crashing even after reloads. Nothing
      // will load here — move on instead of idling to budget.
      abortTerminal()
    case "rate_limited":
      // v2.71: Cloudflare error 1015 — the source is rate-limiting our IP
      // (aggravated by rapid re-tests / SSO popups). Surface it honestly and
      // stop; retrying immediately just deepens the block.
      loadFailure = "Source is rate-limiting (Cloudflare 1015) — wait a bit, then retry"
      abortTerminal()
    case "player_error":
      handlePlayerError(event.info)
    case "page_drm":
      pageUsesDRM = true
      // Committed just before the signal arrived: give playback back.
      if avPlayer != nil { fallBackToWebPlayer(reason: "page_drm") }
    case "video_playing":
      // v2.72: the embed's own <video> is actually playing — the WebView IS the
      // working player. This is the primary success signal now (vs extracting a
      // URL). Reveal the player and stop the budget clock; no reload (it's
      // playing). AVPlayer stays opportunistic; WKWebView AirPlays natively.
      handleWebViewPlaybackStarted()
    case "page_state":
      // v2.72: on a game/embed page (`game=1`) with a player — an iframe, a
      // <video>, or a single play button — arm the reveal: if it doesn't
      // auto-start (play-button-gated), the user's real tap can mint the
      // token instead of the attempt dying at the 30 s budget. Never on a
      // listing page: arming cancels the budget clock and would strand the
      // user there.
      let state = TraversalDiagnosis.PageState(event.info)
      if event.info.hasPrefix("game=1"), state.hasPlayerSignal || state.playButtons == 1 {
        armRevealOnArrival()
      }
    case "target":
      autoFollow(event.info, field: "pair")
      trackTargetProgress(event.info)
    case "cat_scan":
      autoFollow(event.info, field: "clk")
    default:
      break
    }
  }

  /// v2.61: the in-page walk reliably *identifies* the target card but its
  /// synthetic click frequently fails to navigate (CLICKED-BUT-NO-NAV) —
  /// the site's onclick needs WebKit user activation, which timer-driven
  /// page script doesn't carry. `clickFirstMatching` runs through
  /// `evaluateJavaScript`, which DOES carry activation, so when the shim names
  /// what it matched we re-fire that click ourselves: a `target` event's
  /// `pair="…"` (the game card) or a `cat_scan` event's `clk="…"` (v2.62: the
  /// league category card, when the game isn't on the landing page).
  /// Debounced to once per label per page (reset on navigation) so we never
  /// click-loop.
  private func autoFollow(_ info: String, field: String) {
    guard let open = info.range(of: field + "=\"") else { return }
    let rest = info[open.upperBound...]
    guard let close = rest.range(of: "\"") else { return }
    let label = String(rest[..<close.lowerBound])
    guard !label.isEmpty, autoFollowedPairs.insert(label).inserted else { return }
    webBridge.clickFirstMatching(label)
    logEvent("auto_follow", label)
  }

  /// v2.66: watch the shim's `target` verdicts to break the dead-end loop.
  /// `CLICKED-BUT-NO-NAV` means we found the right card but clicking it didn't
  /// move the page — a non-navigable card (e.g. a game with no stream on this
  /// source). After a few in a row with no progress, give up on this source.
  private func trackTargetProgress(_ info: String) {
    if info.hasPrefix("CLICKED-BUT-NO-NAV") {
      noNavStrikes += 1
      if noNavStrikes >= Self.maxNoNavStrikes { handleDeadEnd() }
    } else if info.hasPrefix("MATCH") || info.hasPrefix("ON-PAGE-NO-CARD") {
      // A fresh match attempt or an arrival — not a dead end.
      noNavStrikes = 0
    }
  }

  /// v2.69: a terminal page (auth wall, or an explicit "doesn't exist / event
  /// has ended" page) was detected. There's nothing to recover here, so stop
  /// the walk and move on. No-op once a stream is already playing or the
  /// WebView-player fallback is active — those mean we found something.
  private func abortTerminal() {
    guard avPlayer == nil, !webViewFallbackActivated else { return }
    handleDeadEnd()
  }

  /// v2.62: stop the in-page walk once playback has started so it can't click a
  /// server-switcher / reload the player and kill the stream "after a few
  /// seconds." The embed subframe self-halts when it sees its own <video>; this
  /// sets the flag in the TOP frame (which can't see a cross-origin embed's
  /// video). `engagePlayerMode(reload:true)` later re-injects a fresh shim, so
  /// an AVPlayer-failure fallback still re-enables walking.
  private func haltWalk() {
    webBridge.webView?.evaluateJavaScript("window.__sc_stopWalk = true;", completionHandler: nil)
  }

  /// v2.72: the embed's own <video> started playing — the WebView is the
  /// working player. Make it the visible player; no AVPlayer required
  /// (WKWebView <video> AirPlays natively). No reload — it's playing. Success
  /// is recorded only once playback has lasted, so a stream that dies right
  /// away (and an attempt that then fails) isn't logged as having worked.
  private func handleWebViewPlaybackStarted() {
    guard avPlayer == nil else { return }  // AVPlayer already owns playback
    cancelBudgetTimer()
    revealTask?.cancel(); revealTask = nil
    recoveryWatchdog?.cancel(); recoveryWatchdog = nil
    if !webViewFallbackActivated { webViewFallbackActivated = true }
    webBridge.coordinator?.engagePlayerMode(reload: false)
    webBridge.coordinator?.framePlayer()
    haltWalk()
    // Show just the video, under the app's controls (not in Debug Mode,
    // which is for inspecting the page). Again after every reload: a new
    // document starts untaken.
    if !debugScraping {
      Task { @MainActor in
        videoTakenOver = await webBridge.coordinator?.takeOverVideo() ?? false
        takeoverFailed = !videoTakenOver
      }
    }
    noNavStrikes = 0
    guard webSuccessTask == nil, let attemptID = currentAttempt?.id else { return }
    webSuccessTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 15_000_000_000)
      guard !Task.isCancelled, currentAttempt?.id == attemptID,
            webViewFallbackActivated, avPlayer == nil else { return }
      confirmPlaybackWorked()
    }
  }

  /// The site's own player swapped its video for an error screen. Do what a
  /// person would: reload, or after repeated failures pick another free
  /// server; give up (next source) once PlayerRecovery says it's hopeless.
  private func handlePlayerError(_ info: String) {
    guard avPlayer == nil, let webView = webBridge.webView,
          let attemptID = currentAttempt?.id else { return }
    Task { @MainActor in
      let raw = try? await webView.evaluateJavaScript(
        "window.__sc_freeServers ? window.__sc_freeServers() : []")
      guard currentAttempt?.id == attemptID else { return }
      let servers = ((raw as? [String]) ?? []).compactMap(URL.init(string:))
      let action = playerRecovery.next(notStarted: info.hasPrefix("not_started"),
                                       current: webView.url, freeServers: servers)
      switch action {
      case .reload:
        logEvent("player_recover", "reload")
        videoTakenOver = false
        takeoverFailed = false
        navVisitCounts = [:]  // recoveries are bounded by PlayerRecovery
        webView.reload()
        armRecoveryWatchdog()
      case .switchServer(let url):
        logEvent("player_recover", "server→ \(url.absoluteString)")
        videoTakenOver = false
        takeoverFailed = false
        navVisitCounts = [:]
        webView.load(URLRequest(url: url))
        armRecoveryWatchdog()
      case .giveUp:
        logEvent("player_gave_up", info)
        failCurrentAttempt()
      }
    }
  }

  /// A recovery that never brings video back (black page, no error text)
  /// counts as another failure.
  private func armRecoveryWatchdog() {
    recoveryWatchdog?.cancel()
    let attemptID = currentAttempt?.id
    recoveryWatchdog = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 25_000_000_000)
      guard !Task.isCancelled, currentAttempt?.id == attemptID else { return }
      recoveryWatchdog = nil
      handlePlayerError("no video after recovery")
    }
  }

  /// v2.72: once we've arrived at a player embed, arm a one-shot timer that
  /// reveals it for the user's REAL tap if nothing auto-starts within the
  /// window. This converts the play-button-gated `budget_timeout` cases (the
  /// embed mints the stream URL only on a trusted gesture) into a tappable
  /// player. Engages player mode WITHOUT reload so the tap's manifest loads.
  private func armRevealOnArrival() {
    guard revealTask == nil, avPlayer == nil, !webViewFallbackActivated else { return }
    revealTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 11_000_000_000)
      guard !Task.isCancelled, avPlayer == nil, !webViewFallbackActivated else { return }
      // Let the player load its stream, and press play for the user (a real
      // gesture) instead of showing them the page. The budget keeps running:
      // if it still won't start, the attempt fails as usual.
      webBridge.coordinator?.engagePlayerMode(reload: false)
      webViewFallbackActivated = true
      logEvent("press_play", "tap-to-start player")
      await webBridge.coordinator?.pressPlay()
    }
  }

  /// The current source can identify the game but can't open it.
  /// The walk's premium signals: a paywall page, or a game page whose player
  /// is paywalled with no free server.
  static func isPremiumWall(_ info: String) -> Bool {
    info.hasPrefix("paywall") || info.hasPrefix("premium_only")
  }

  private func handleDeadEnd() {
    logEvent("dead_end", "card found but not openable on this source")
    failCurrentAttempt()
  }

  /// v2.41: clear per-page diagnostic state when the WebView commits
  /// a navigation to a different host or path. Prevents two pages'
  /// data from overlapping on screen (the v2.40 streameast case where
  /// stale detected-cards from v2.streameast.ga hung over the new
  /// auth.streamea.st landing). A "Walk clicked" event in the last
  /// 1.5s is preserved — it's user-facing feedback we just gave them.
  private func resetPerPageState() {
    detectedCards = []
    authWallReason = nil
    autoFollowedPairs = []
    noNavStrikes = 0
    if let event = lastWalkEvent {
      let isFreshClick = (event.kind == "clicked" || event.kind == "category_click")
                       && Date().timeIntervalSince(event.at) < 1.5
      if !isFreshClick { lastWalkEvent = nil }
    }
  }

  /// Reads a website game page's player frames over plain HTTP (EmbedResolver)
  /// and plays the first working stream in AVPlayer — trying every free
  /// server and skipping DRM embeds and dead mirrors, which the WebView walk
  /// can't. Runs alongside the walk; whichever plays first wins.
  @MainActor
  private func tryDirectEmbeds(on page: URL) {
    guard isOnScreen, avPlayer == nil, !webViewFallbackActivated,
          let current = currentAttempt, stremioAddon(for: current) == nil,
          directTriedPages.insert(page.absoluteString).inserted else { return }
    let attemptID = current.id
    embedTasks.append(Task { @MainActor in
      let found = await EmbedResolver.candidates(forGamePage: page)
      guard !Task.isCancelled, currentAttempt?.id == attemptID, avPlayer == nil else { return }
      logEvent("embed_resolved", "\(found.count) direct stream(s) on \(page.path)")
      guard !found.isEmpty else { return }
      let viable = found.map {
        (StremioStream.direct(url: $0.url, label: $0.via, headers: $0.headers), $0.headers)
      }
      if await playViable(viable, from: 0, attemptID: attemptID, eventPrefix: "embed") {
        haltWalk()
        cancelBudgetTimer()
      }
    })
  }

  /// True when `url`'s path names both teams — the walk has reached a game page.
  private func isGamePage(_ url: URL) -> Bool {
    let text = " " + HomeView.normalizeForMatch(url.path.replacingOccurrences(of: "-", with: " ")) + " "
    return GameTextMatcher(game).matches(text)
  }

  private func appendNavigation(_ url: URL) {
    if isGamePage(url) { tryDirectEmbeds(on: url) }
    if navigationHistory.last == url { return }
    noNavStrikes = 0  // the page actually moved — not a dead end
    navigationHistory.append(url)
    if navigationHistory.count > 8 {
      navigationHistory.removeFirst(navigationHistory.count - 8)
    }
    // v2.68: detect a navigation loop (e.g. sources.bintvs.fun ⇄ bintv.net/
    // ?cat=Baseball). Ignore the query so trivial param churn still counts as
    // the same page. If we keep landing back on the same URL, this source is
    // bouncing us in circles — give up and move on rather than hang.
    var key = url.absoluteString
    if let q = url.absoluteString.firstIndex(of: "?") { key = String(url.absoluteString[..<q]) }
    let count = (navVisitCounts[key] ?? 0) + 1
    navVisitCounts[key] = count
    if count >= Self.maxRevisits {
      logEvent("nav_loop", key)
      handleDeadEnd()
    }
  }

  /// Plays a stream the walk captured (`auto_play`) or the user tapped in the
  /// Debug Mode strip (`user_play`). The single commit path for walk streams:
  /// never over a committed AVPlayer stream, and never over the WebView's own
  /// player unless the user explicitly asked for this one.
  private func commit(_ cand: StreamCandidate, kind: String) {
    if pageUsesDRM, kind == "auto_play" {
      logEvent("stream_skipped", "the page plays it with DRM — keeping the page's player")
      return
    }
    guard avPlayer == nil, kind == "user_play" || !webViewFallbackActivated else { return }
    // AirPlaying: the TV can't send the Referer/cookies this stream needs, so
    // it goes through the stream proxy (on the Wi-Fi), which adds them.
    if airplay.isExternalActive, cand.url.absoluteString.contains("m3u8") {
      let headers = Self.requestHeaders(cookies: cand.cookies, referer: cand.referer)
      Task { @MainActor in
        guard let local = await LocalHLSProxy.shared.localURL(for: cand.url, headers: headers),
              isOnScreen, avPlayer == nil, kind == "user_play" || !webViewFallbackActivated,
              let p = makePlayer(url: local, headers: headers)
        else { return }
        started(p, url: cand.url, kind: kind)
      }
      return
    }
    guard let p = makePlayer(url: cand.url, cookies: cand.cookies, referer: cand.referer)
    else { return }  // nil player: stale channel — user surfed away
    started(p, url: cand.url, kind: kind)
  }

  private func started(_ p: AVPlayer, url: URL, kind: String) {
    cancelBudgetTimer()
    avPlayer = p
    haltWalk()  // v2.62: AVPlayer owns playback now — stop the WebView walk
    startAVPlayerWatchdog(p)
    logEvent(kind, url.absoluteString)
  }

  /// After AVPlayer starts, wait 8 s and check whether it has produced any
  /// video. If the player reported a failure or is still waiting at position
  /// 0, fall back to the WebView-player mode — the stream is session-gated
  /// (e.g. ppv.to → indianservers.st) and only works inside the WebView's
  /// browser context. Real progress (playing, past 1 s) confirms success.
  private func startAVPlayerWatchdog(_ player: AVPlayer) {
    // The player is shared across channels, so identity can't tell us whether
    // this watchdog still owns the playback — compare the *item* it started on.
    // If a later channel already swapped in a new item, this watchdog is stale.
    let watchedItem = player.currentItem
    playbackWatchdog?.cancel()
    playbackWatchdog = Task { @MainActor in
      try? await Task.sleep(nanoseconds: 8_000_000_000)
      guard !Task.isCancelled, avPlayer != nil, player.currentItem === watchedItem else { return }
      let item = player.currentItem
      let hasFailed  = item?.status == .failed || item?.error != nil
      let isStalled  = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
                    && player.currentTime().seconds < 0.1
      guard hasFailed || isStalled else {
        // A paused or not-yet-started player proves nothing; only count it
        // when the playhead is really moving.
        if player.timeControlStatus == .playing, player.currentTime().seconds > 1 {
          confirmPlaybackWorked()
        }
        return
      }
      fallBackToWebPlayer(reason: hasFailed ? "item_failed" : "stalled_at_0")
    }
  }

  /// AVPlayer can't play this stream: the page's own player takes over.
  private func fallBackToWebPlayer(reason: String) {
    logEvent("avplayer_fallback", reason)
    playbackWatchdog?.cancel(); playbackWatchdog = nil
    // Release the item from the shared player so it doesn't keep buffering a
    // dead stream; the WebView becomes the player from here.
    PlaybackEngine.shared.stop()
    avPlayer = nil
    webViewFallbackActivated = true
    // v2.71: hand the stream to the embed's own player — stop cancelling its
    // manifest/segment loads and reload so it can fetch the gated stream the
    // browser (unlike AVPlayer) supplies the right Referer/Origin for.
    webBridge.coordinator?.engagePlayerMode()
  }

  /// v2.64: read the source site and find this game's exact page URL, then
  /// point the current attempt at it so the WebView loads it directly —
  /// instead of loading the homepage and relying on the synthetic-click
  /// walk. No-op when the attempt already targets a deep link (a
  /// listing-time match) or when reading the site finds no confident URL
  /// (the walk then handles it as before).
  @MainActor
  private func resolveCurrentAttemptIfNeeded() async {
    guard let attemptID = currentAttempt?.id, let url = currentAttempt?.pageURL else { return }
    let path = url.path
    guard path.isEmpty || path == "/" else { return }
    resolving = true
    defer { resolving = false }
    guard let resolved = await GameURLResolver.resolve(game: game, sourceRoot: url),
          resolved.absoluteString != url.absoluteString,
          !Task.isCancelled, currentAttempt?.id == attemptID else { return }
    attempts[currentAttemptIdx].pageURL = resolved
  }

  /// Rebuilds the attempt list and starts from the first source. Used on
  /// first appearance, on returning mid-search, and by Try Again.
  /// Fresh ESPN check for ESPN-listed games, capped at 3 s so a slow ESPN
  /// never delays the stream search; unknown counts as still on.
  private func gameHasEnded() async -> Bool {
    guard game.id.hasPrefix("espn|") else { return false }
    let eventID = String(game.id.dropFirst("espn|".count))
    let league = game.league
    let ended = await Task {
      await ESPNScoreboardService.shared.hasEnded(eventID: eventID, league: league)
    }.value(waitingUpTo: 3)
    return ended == true
  }

  /// The source set changed: the video reloads against it. On screen, right
  /// away; off screen (the user is in Settings), when the channel returns.
  private func sourcesDidChange() {
    guard isOnScreen else { sourcesChanged = true; return }
    PlaybackEngine.shared.stop()
    avPlayer = nil
    allFailed = false
    restartAttempts()
  }

  private func restartAttempts() {
    attemptSessionIDs = []
    avPlayer = nil
    pausedOffscreen = false
    buildAttempts()
    if attempts.isEmpty {
      allFailed = true
    } else {
      startAttempt()
    }
  }

  /// Starts the current attempt from clean per-attempt state.
  private func startAttempt() {
    resetAttemptState()
    attemptTask = Task { await startCurrentAttempt() }
  }

  /// Cancels everything the previous attempt started and clears its state.
  private func resetAttemptState() {
    attemptTask?.cancel(); attemptTask = nil
    embedTasks.forEach { $0.cancel() }; embedTasks = []
    cancelBudgetTimer()
    revealTask?.cancel(); revealTask = nil  // v2.72: re-arm reveal for the new source
    recoveryWatchdog?.cancel(); recoveryWatchdog = nil
    playerRecovery = PlayerRecovery()
    pageUsesDRM = false
    videoTakenOver = false
    takeoverFailed = false
    playbackWatchdog?.cancel(); playbackWatchdog = nil
    webSuccessTask?.cancel(); webSuccessTask = nil
    capturedStreams = []
    navigationHistory = []
    navVisitCounts = [:]
    lastWalkEvent = nil
    loadFailure = nil
    detectedCards = []
    authWallReason = nil
    authWallRootRetried = false
    autoFollowedPairs = []
    noNavStrikes = 0
    webViewFallbackActivated = false
    directTriedPages = []
    allFailed = false
  }

  /// Resolve the current attempt's direct URL, then open its traversal
  /// session. Used on first load and on every advance so the session's
  /// recorded URL reflects what we actually load.
  @MainActor
  private func startCurrentAttempt() async {
    guard let current = currentAttempt else { return }
    SourceHealth.shared.recordAttempt(sourceID: current.sourceID)
    if let addon = stremioAddon(for: current) {
      startTraversalSession()
      await runStremioAttempt(addon, attemptID: current.id)
      return
    }
    await resolveCurrentAttemptIfNeeded()
    guard !Task.isCancelled, currentAttempt?.id == current.id else { return }
    startTraversalSession()
    // Already on a game page: resolve its player frames directly while the
    // WebView walk starts in parallel.
    if let page = currentAttempt?.pageURL, !(page.path.isEmpty || page.path == "/") {
      tryDirectEmbeds(on: page)
    }
    if let page = currentAttempt?.pageURL {
      logEvent("resolved", page.absoluteString)
    }
    startBudgetTimer()
  }

  /// Arms the per-attempt watchdog for the current source. Cancels any prior
  /// timer first. In Debug Mode the user drives advancement manually, so we
  /// don't auto-advance there.
  private func startBudgetTimer() {
    budgetTask?.cancel()
    guard !debugScraping, let attemptID = currentAttempt?.id else { return }
    budgetTask = Task { @MainActor in
      try? await Task.sleep(nanoseconds: UInt64(Self.perSourceBudget * 1_000_000_000))
      guard !Task.isCancelled,
            avPlayer == nil, !webViewFallbackActivated, !allFailed,
            currentAttempt?.id == attemptID else { return }
      logEvent("budget_timeout", "no playable stream within \(Int(Self.perSourceBudget))s")
      failCurrentAttempt()
    }
  }

  private func cancelBudgetTimer() {
    budgetTask?.cancel()
    budgetTask = nil
  }

  /// Moves on to the next source, or surfaces the retry UI when this was the
  /// last one.
  private func failCurrentAttempt() {
    guard currentAttempt != nil else { return }
    if currentAttemptIdx + 1 < attempts.count {
      advanceAttempt()
    } else {
      resetAttemptState()
      endTraversalSession()
      PlaybackEngine.shared.stop()
      allFailed = true
    }
  }

  /// Advance to the next attempt (budget/dead-end, or "Try next" in Debug Mode).
  private func advanceAttempt() {
    guard currentAttemptIdx + 1 < attempts.count else { return }
    // v2.46: close out the prior attempt's traversal session before
    // starting a new one for the next source.
    endTraversalSession()
    currentAttemptIdx += 1
    startAttempt()
  }

  /// Playback has been sustained: record the source's success (once per
  /// attempt) and mark the traversal session as having worked.
  private func confirmPlaybackWorked() {
    guard let current = currentAttempt else { return }
    if let sid = traversalSessionID { TraversalLog.shared.markOutcome(sid, .worked) }
    guard successRecordedAttempt != current.id else { return }
    successRecordedAttempt = current.id
    SourceHealth.shared.recordSuccess(sourceID: current.sourceID)
    SourcePreference.shared.recordSuccess(league: game.league, sourceID: current.sourceID)
  }

  // MARK: Stremio add-on attempts

  private var currentAttempt: SourceAttempt? {
    currentAttemptIdx < attempts.count ? attempts[currentAttemptIdx] : nil
  }

  private func stremioAddon(for attempt: SourceAttempt) -> StremioAddonSource? {
    registry.sources.first(where: { $0.id == attempt.sourceID })?.stremioAddon
  }

  /// Plays a game straight from a Stremio add-on: use the listing-time stream
  /// endpoint (or search the add-on's catalogs for the game), fetch its
  /// streams, and try each in AVPlayer until one actually starts playing.
  /// Fails the attempt — advancing to the next source — when none do.
  @MainActor
  private func runStremioAttempt(_ addon: StremioAddonSource, attemptID: UUID) async {
    func stillCurrent() -> Bool {
      !Task.isCancelled && currentAttempt?.id == attemptID && avPlayer == nil
    }

    // 1. The game list already found this game's entry: go straight to its
    //    streams — no catalog reads, no searching.
    var tried = Set<String>()
    if let listed = currentAttempt?.pageURL, addon.isStreamEndpoint(listed) {
      logEvent("resolved", "listing match: \(listed.absoluteString)")
      tried.insert(listed.absoluteString)
      if await playFirstWorking(from: [listed], addon: addon, attemptID: attemptID) {
        return
      }
      guard stillCurrent() else { return }
    }

    // 2. Otherwise (or if that entry's streams were all dead), look the game
    //    up the way this add-on's catalogs support — see streamEndpoints.
    let endpoints = await addon.streamEndpoints(for: game)
      .filter { !tried.contains($0.absoluteString) }
    guard stillCurrent() else { return }
    guard let first = endpoints.first else {
      logEvent("stremio_no_match", tried.isEmpty ? "game not found in add-on" : "no other entries for this game")
      PlaybackEngine.shared.stop()
      failCurrentAttempt()
      return
    }
    attempts[currentAttemptIdx].pageURL = first
    logEvent("resolved", "\(endpoints.count) entr\(endpoints.count == 1 ? "y" : "ies"): \(first.absoluteString)")
    if await playFirstWorking(from: endpoints, addon: addon, attemptID: attemptID) {
      return
    }
    guard stillCurrent() else { return }
    PlaybackEngine.shared.stop()
    failCurrentAttempt()
  }

  /// Fetches the streams behind `endpoints`, preflights them in parallel
  /// (keeping the add-on's order) so dead or DRM-encrypted mirrors are skipped
  /// without a 10 s wait each, then plays the first that actually starts.
  @MainActor
  private func playFirstWorking(from endpoints: [URL], addon: StremioAddonSource,
                                attemptID: UUID) async -> Bool {
    func stillCurrent() -> Bool {
      !Task.isCancelled && currentAttempt?.id == attemptID && avPlayer == nil
    }
    let streams = await addon.streams(atAll: endpoints)
    guard stillCurrent() else { return false }
    logEvent("stremio_streams", "\(streams.count) unique playable stream(s)")
    if streams.isEmpty, let setup = await addon.setupURL(among: endpoints) {
      logEvent("stremio_needs_setup", setup.absoluteString)
      return false
    }

    // Hosts that have played for this add-on before go first; hosts that keep
    // failing go last (StreamHostMemory, learned per source).
    let sourceID = currentAttempt?.sourceID ?? addon.id
    let hosts = StreamHostMemory.shared
    func rank(_ s: StremioStream) -> Int {
      if hosts.isKnownGood(sourceID: sourceID, host: s.url?.host) { return 0 }
      if hosts.isKnownBad(sourceID: sourceID, host: s.url?.host) { return 2 }
      return 1
    }
    let ordered = streams.enumerated()
      .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
      .map(\.element)
    // playViable tries 8 at a time (plus more after a stall), so preflighting
    // the best-ranked 16 is plenty and keeps the parallel probe burst small.
    let candidates = Array(ordered.prefix(16)).map { stream -> (StremioStream, [String: String]) in
      var headers = stream.requestHeaders
      if !headers.keys.contains(where: { $0.lowercased() == "user-agent" }) {
        headers["User-Agent"] = StreamWebView.safariUserAgent
      }
      return (stream, headers)
    }
    // On now (a whip-around counts once it has started): only a live feed is the game.
    let live = game.isCurrentlyLive
    let verdicts = await candidates.concurrentMap { cand in
      guard let url = cand.0.url else { return false }
      return await StremioStreamPreflight.isLikelyPlayable(url, headers: cand.1, live: live)
    }
    guard stillCurrent() else { return false }
    let viable = zip(candidates, verdicts).filter(\.1).map(\.0)
    logEvent("stremio_preflight", "\(viable.count) of \(candidates.count) passed")

    if await playViable(viable, from: 0, attemptID: attemptID) { return true }
    // Nothing behind these entries played: try them last for a while.
    if currentAttempt?.id == attemptID, !Task.isCancelled {
      for endpoint in endpoints {
        AddonLearning.shared.recordFailure(sourceID: sourceID, endpoint: endpoint)
      }
    }
    return false
  }

  private func logEvent(_ kind: String, _ info: String) {
    if let sid = traversalSessionID {
      TraversalLog.shared.recordEvent(sid, kind: kind, info: info)
    }
  }

  /// Tries `viable[from...]` (at most 8) in order and plays the first that
  /// starts. HLS goes through `LocalHLSProxy`, which keeps IPTV session
  /// redirects and per-session segment tokens from freezing AVPlayer.
  /// Each try loads its item into the shared player, so an abandoned or
  /// failed trial item is released rather than left playing underneath.
  @MainActor
  private func playViable(_ viable: [(StremioStream, [String: String])], from start: Int,
                          attemptID: UUID, eventPrefix: String = "stremio") async -> Bool {
    func stillCurrent() -> Bool {
      !Task.isCancelled && isOnScreen && currentAttempt?.id == attemptID
        && avPlayer == nil && !webViewFallbackActivated
    }
    func release(_ trial: AVPlayerItem?) {
      if let trial, PlaybackEngine.shared.player.currentItem === trial { PlaybackEngine.shared.stop() }
    }
    guard start < viable.count else { return false }
    var lastTrial: AVPlayerItem? = nil
    for i in start..<min(viable.count, start + 8) {
      let (stream, headers) = viable[i]
      guard let url = stream.url, stillCurrent() else { release(lastTrial); return false }
      var playURL = url
      if url.pathExtension.lowercased() == "m3u8",
         let local = await LocalHLSProxy.shared.localURL(for: url, headers: headers) {
        playURL = local
      }
      guard stillCurrent() else { release(lastTrial); return false }
      guard let player = makePlayer(url: playURL, headers: headers) else { return false }  // stale channel
      let trial = player.currentItem
      lastTrial = trial
      logEvent("\(eventPrefix)_try", stream.label.isEmpty ? url.absoluteString : "\(stream.label): \(url.absoluteString)")
      let started = await waitForPlayback(player)
      // Another path swapped in its own item: not this stream's fault, and
      // not ours to stop.
      guard player.currentItem === trial else { return false }
      guard stillCurrent() else { release(trial); return false }
      if started {
        avPlayer = player
        logEvent("auto_play", url.absoluteString)
        if let sid = traversalSessionID { TraversalLog.shared.recordStream(sid, url: url) }
        watchStremioPlayback(player, viable: viable, next: i + 1, attemptID: attemptID,
                             eventPrefix: eventPrefix)
        return true
      }
      logEvent("\(eventPrefix)_stream_failed", url.absoluteString)
      if let sid = currentAttempt?.sourceID {
        StreamHostMemory.shared.recordBad(sourceID: sid, streamURL: url)
      }
    }
    release(lastTrial)
    return false
  }

  /// After an add-on/embed stream starts: confirms success once it has played
  /// 15 s, and if the picture stops advancing for 10 s (not a user pause),
  /// moves on to the next viable stream — or fails the attempt when none are
  /// left — rather than leaving a frozen frame on screen.
  @MainActor
  private func watchStremioPlayback(_ player: AVPlayer, viable: [(StremioStream, [String: String])],
                                    next: Int, attemptID: UUID, eventPrefix: String) {
    playbackWatchdog?.cancel()
    let item = player.currentItem
    playbackWatchdog = Task { @MainActor in
      var lastTime = player.currentTime().seconds
      var stuckSince: Date? = nil
      var healthy: TimeInterval = 0
      var marked = false
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        guard !Task.isCancelled, player.currentItem === item, avPlayer === player,
              currentAttempt?.id == attemptID else { return }
        let t = player.currentTime().seconds
        let userPaused = player.timeControlStatus == .paused
        if t > lastTime + 0.5 || userPaused {
          stuckSince = nil
          if !userPaused { healthy += 2 }
        } else if stuckSince == nil {
          stuckSince = Date()
        }
        lastTime = t
        if !marked, healthy >= 15 {
          marked = true
          confirmPlaybackWorked()
          // Learn from a confirmed success: this stream host plays for this
          // source, and (for add-ons) this entry is the channel to use next time.
          let playing = viable[next - 1].0
          if let sourceID = currentAttempt?.sourceID {
            if let url = playing.url {
              StreamHostMemory.shared.recordGood(sourceID: sourceID, streamURL: url)
            }
            if let endpoint = playing.endpoint {
              AddonLearning.shared.recordSuccess(sourceID: sourceID, endpoint: endpoint)
            }
          }
        }
        let failed = item?.status == .failed
        if failed || (stuckSince.map { Date().timeIntervalSince($0) >= 10 } ?? false) {
          logEvent("\(eventPrefix)_stalled", failed ? "player item failed" : "no progress for 10s")
          avPlayer = nil
          if await playViable(viable, from: next, attemptID: attemptID,
                              eventPrefix: eventPrefix) { return }
          // Cancelled (attempt reset), off-screen (.task restarts the search
          // on return), or the WebView's own player took over: nothing to fail.
          guard !Task.isCancelled, isOnScreen, currentAttempt?.id == attemptID,
                !webViewFallbackActivated else { return }
          PlaybackEngine.shared.stop()
          failCurrentAttempt()
          return
        }
      }
    }
  }

  /// Polls the freshly loaded item for up to `timeout` seconds. True once the
  /// playhead has moved (real media is flowing); false on failure or timeout.
  @MainActor
  private func waitForPlayback(_ player: AVPlayer, timeout: TimeInterval = 10) async -> Bool {
    let item = player.currentItem
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      guard !Task.isCancelled, player.currentItem === item else { return false }
      if item?.status == .failed || item?.error != nil { return false }
      if player.currentTime().seconds > 0.1 { return true }
      try? await Task.sleep(nanoseconds: 250_000_000)
    }
    return false
  }

  private func sourceName(for sourceID: String) -> String {
    if sourceID == "espn" { return "ESPN page" }
    return registry.sources.first(where: { $0.id == sourceID })?.name ?? "Source"
  }

  /// v2.74: snapshot the WebView's current top document (URL + full HTML) and
  /// the target game into Documents/fixtures for the offline fixture tests.
  private func savePageFixture() async {
    guard let webView = webBridge.webView else { return }
    let js = "JSON.stringify({url: location.href, html: document.documentElement.outerHTML})"
    guard let json = try? await webView.evaluateJavaScript(js) as? String,
          let data = json.data(using: .utf8),
          let page = try? JSONDecoder().decode([String: String].self, from: data),
          let urlString = page["url"], let url = URL(string: urlString) else { return }
    let fixture = PageFixture(
      name: PageFixtureStore.makeName(for: url),
      url: urlString,
      html: page["html"] ?? "",
      home: game.homeTeam,
      away: game.awayTeam,
      league: game.league.rawValue,
      recordedAt: Date(),
      expectedNextHop: nil,
      notes: lastWalkEvent.map { "last walk event: \($0.kind) \($0.info)" }
    )
    guard (try? PageFixtureStore.save(fixture)) != nil else { return }
    logEvent("fixture_saved", fixture.name)
    fixtureSavedFlash = true
    try? await Task.sleep(nanoseconds: 1_500_000_000)
    fixtureSavedFlash = false
  }

  /// v2.74: one diagnosis per source tried on this tap (latest session wins
  /// when an attempt restarted), in the order the sources were tried.
  private var failureReasons: [(source: String, diagnosis: TraversalDiagnosis)] {
    var latest: [String: TraversalSession] = [:]
    var order: [String] = []
    for id in attemptSessionIDs {
      guard let s = TraversalLog.shared.sessions.first(where: { $0.id == id }) else { continue }
      if latest[s.sourceName] == nil { order.append(s.sourceName) }
      latest[s.sourceName] = s
    }
    return order.compactMap { name in
      latest[name].map { (source: name, diagnosis: TraversalDiagnosis.diagnose($0)) }
    }
  }

  private var retryUI: some View {
    ZStack {
      // "Lost signal" TV static behind the error slate. The slate is kept
      // small (just the error line + Try Again) so the static reads clearly
      // around it rather than being covered by a large panel.
      TVStaticView()
      VStack(spacing: 10) {
        Text("Error: could not load stream")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.white)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
        // v2.74: say WHY each source failed instead of one generic error.
        let reasons = failureReasons
        if !reasons.isEmpty {
          VStack(alignment: .leading, spacing: 4) {
            ForEach(reasons, id: \.source) { r in
              Text("\(Text(r.source).fontWeight(.semibold)) — \(r.diagnosis.headline)")
                .font(.caption)
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            }
            Text("Details in Settings → Traversal Log")
              .font(.caption2)
              .foregroundStyle(.white.opacity(0.5))
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
        Button {
          restartAttempts()
        } label: {
          Label("Try Again", systemImage: "arrow.clockwise")
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(Color.white.opacity(0.18), in: Capsule())
            .foregroundStyle(.white)
        }
      }
      .padding(.horizontal, 18)
      .padding(.vertical, 14)
      .background(Color.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
      .padding(.horizontal, 24)
    }
  }

  /// Covers the (blank) inline player while its video plays on the TV.
  private var playingOnTVPanel: some View {
    ZStack {
      Color.black
      VStack(spacing: 10) {
        Image(systemName: "tv.and.mediabox.fill")
          .font(.system(size: 34, weight: .semibold))
          .foregroundStyle(.white)
        VStack(spacing: 3) {
          Text("Playing on \(airplay.routeName)")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.white)
          Text(game.title)
            .font(.caption)
            .foregroundStyle(.white.opacity(0.65))
            .multilineTextAlignment(.center)
            .lineLimit(2)
        }
        .padding(.horizontal, 16)
      }
    }
    .transition(.opacity)
  }

  /// Over the site's own player while AirPlaying: the TV only gets sound.
  private var audioOnlyAirPlayHint: some View {
    VStack {
      Label("This source sends only sound over AirPlay. For the picture, use Screen Mirroring.",
            systemImage: "airplayaudio")
        .font(.footnote.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .glassBackground(in: Capsule())
        .padding(.top, 10).padding(.horizontal, 12)
      Spacer()
    }
    .allowsHitTesting(false)
  }

  private func makePlayer(url: URL, cookies: [HTTPCookie], referer: URL) -> AVPlayer? {
    makePlayer(url: url, headers: Self.requestHeaders(cookies: cookies, referer: referer))
  }

  /// What a stream captured from a page needs sent with each request: the
  /// page's cookies, and the embed that played it as Referer/Origin.
  private static func requestHeaders(cookies: [HTTPCookie], referer: URL) -> [String: String] {
    var headers = HTTPCookie.requestHeaderFields(with: cookies)
    headers["User-Agent"] = StreamWebView.safariUserAgent
    headers["Referer"] = referer.absoluteString
    headers["Origin"]  = (referer.scheme ?? "https") + "://" + (referer.host ?? "")
    return headers
  }

  private func makePlayer(url: URL, headers: [String: String]) -> AVPlayer? {
    streamReachesTV = LocalHLSProxy.shared.isSharedURL(url)
      || (url.host != "127.0.0.1" && headers.keys.allSatisfy { $0 == "User-Agent" })
    let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
    // Reuse the one long-lived player so switching channels swaps the item
    // in place instead of tearing down the player (which would drop AirPlay).
    // Returns nil when this channel is no longer active — a stale scrape that
    // finished after the user surfed away must not hijack the screen.
    let item = AVPlayerItem(asset: asset)
    guard PlaybackEngine.shared.load(item, for: game.id) else { return nil }
    return PlaybackEngine.shared.player
  }
}

// MARK: - Loading overlay (single mode, replaces v2.29's StreamSearchingOverlay)

private struct StreamLoadingOverlay: View {
  let attemptIndex: Int
  let totalAttempts: Int
  let sourceName: String

  var body: some View {
    ZStack {
      TVColorBarsView()
      // Black broadcast band with the loading label, like a channel slate.
      VStack(spacing: 3) {
        Text("Loading…")
          .font(.system(size: 22, weight: .bold))
          .foregroundStyle(.white)
        if totalAttempts > 0 {
          Text(totalAttempts > 1
               ? "\(sourceName) (\(attemptIndex + 1) of \(totalAttempts))"
               : sourceName)
            .font(.subheadline)
            .foregroundStyle(.white.opacity(0.7))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 24)
        }
      }
      .frame(maxWidth: .infinity)
      .padding(.vertical, 14)
      .background(Color.black.opacity(0.88))
    }
  }
}

