import Foundation

/// v2.74: plain-language "why didn't this source play?" for a traversal
/// session. Every failure we've debugged so far (streameasto's mirror hop
/// blocked as an ad, ntv.cx's Facebook-sharer detour, crashed page processes)
/// was obvious in the event timeline and invisible in the app. This reads the
/// same timeline and names the most likely cause, so the user (and we) can see
/// it without exporting the log.
///
/// Pure function of the session — no app state — so it works on old sessions
/// already on disk and is unit-testable.
struct TraversalDiagnosis: Equatable {
  enum Kind: String, Equatable {
    case played
    case pageCrashed
    case rateLimited
    case loginRequired
    case gameGone
    case ownNavBlocked
    case navLoop
    case streamNotLive
    case playerRejected
    case playerNotStarted
    case noPlayerOnPage
    case gameNotFound
    case notOpenable
    case loadFailed
    case blankPage
    case unknown
  }

  let kind: Kind
  let headline: String
  let detail: String

  var isFailure: Bool { kind != .played }

  static func diagnose(_ s: TraversalSession) -> TraversalDiagnosis {
    let ev = s.events
    func has(_ kind: String) -> Bool { ev.contains { $0.kind == kind } }
    func last(_ kind: String) -> TraversalEvent? { ev.last { $0.kind == kind } }
    let lastPage = s.navigationHops.last.flatMap { URL(string: $0) }
    let lastHost = lastPage?.host ?? "the site"

    // The site's own player failed and recovery gave up — whether or not it
    // played for a while first, this attempt ended in failure.
    if let e = last("player_gave_up") {
      if e.info.hasPrefix("not_started") {
        return .init(kind: .streamNotLive, headline: "Event hasn't started on this site",
                     detail: "\(lastHost)'s player says the stream hasn't started yet.")
      }
      return .init(kind: .playerRejected, headline: "The site's player kept failing",
                   detail: "\(lastHost)'s own player showed its error screen (\(e.info)) and reloading or switching servers didn't bring it back.")
    }
    // Success first: a real playing signal beats any earlier hiccup.
    if s.playbackOutcome == .worked || has("video_playing") {
      return .init(kind: .played, headline: "Played", detail: "The stream started on \(lastHost).")
    }
    // A stall only counts if nothing started playing after it — the engine
    // moves on to the next server/stream and emits a fresh `auto_play` when
    // that one takes over.
    func unrecoveredStall(_ kind: String) -> Bool {
      guard let i = ev.lastIndex(where: { $0.kind == kind }) else { return false }
      return !ev[(i + 1)...].contains { $0.kind == "auto_play" }
    }
    if unrecoveredStall("embed_stalled") {
      return .init(kind: .playerRejected, headline: "Stream froze",
                   detail: "A stream read straight from the game page's player started but stopped advancing, and no other server kept playing.")
    }
    if unrecoveredStall("stremio_stalled") {
      return .init(kind: .playerRejected, headline: "Add-on stream froze",
                   detail: "A stream started but stopped advancing, and no other stream from the add-on kept playing.")
    }
    if (has("auto_play") || has("user_play")) && !has("avplayer_fallback")
        && s.playbackOutcome != .failed {
      return .init(kind: .played, headline: "Stream handed to the player",
                   detail: "A live stream was found and started.")
    }

    // Terminal conditions the page itself reported.
    if let e = last("webcontent_dead") ?? last("webcontent_crashed") {
      return .init(kind: .pageCrashed, headline: "The page kept crashing",
                   detail: "The web page's process died (\(e.info)). On the simulator this is usually a broken runtime; on a device, a memory-heavy page.")
    }
    if has("rate_limited") {
      return .init(kind: .rateLimited, headline: "Rate-limited by the site",
                   detail: "\(lastHost) is blocking repeated requests (Cloudflare 1015). Wait a few minutes before retrying.")
    }
    if let e = last("auth_wall"), PlayerView.isPremiumWall(e.info) {
      return .init(kind: .loginRequired, headline: "Only premium streams found",
                   detail: "\(lastHost) only offers this game on its paid tier. Another source may have it free.")
    }
    if let e = last("auth_wall") {
      return .init(kind: .loginRequired, headline: "Login required",
                   detail: "\(lastHost) asked for an account (\(e.info)).")
    }
    if let e = last("dead_page") {
      return .init(kind: .gameGone, headline: "Game page says it's gone",
                   detail: "The page reported \"\(e.info)\" — the event may have ended or moved.")
    }

    // Our own chosen navigation got cancelled by the anti-hijack pin.
    if let blocked = ownNavBlocked(ev) {
      return .init(kind: .ownNavBlocked, headline: "Next step blocked as a pop-up",
                   detail: "The walk tried to open \(blocked) (it looked like the game link) but it was blocked as an off-site ad. If that's the site's own mirror or player, it needs allowing.")
    }
    if let e = last("nav_loop") {
      return .init(kind: .navLoop, headline: "Stuck in a navigation loop",
                   detail: "Kept returning to the same page (\(e.info)).")
    }

    // A stream was found but wasn't usable.
    if has("avplayer_fallback") {
      return .init(kind: .playerRejected, headline: "Stream found but wouldn't play",
                   detail: "A stream URL was captured but the player couldn't start it (likely gated by the site's own player).")
    }
    if has("stream_rejected") {
      return .init(kind: .streamNotLive, headline: "Only non-live streams found",
                   detail: "Streams were captured but none were a live, reachable playlist (filler, replay, or dead endpoint).")
    }

    // Stremio add-on attempts never load a page — diagnose them from their
    // own events rather than as a blank page.
    if ev.contains(where: { $0.kind.hasPrefix("stremio_") }) {
      if let e = last("stremio_needs_setup") {
        return .init(kind: .loginRequired, headline: "Add-on needs to be set up",
                     detail: "The add-on asks to be reinstalled. Open \(e.info) to get your personal add-on link, then update this source in Settings → Sources.")
      }
      if let e = last("stremio_no_match") {
        return .init(kind: .gameNotFound, headline: "Game not found in this add-on",
                     detail: "The add-on has no entry or channel for this game (\(e.info)).")
      }
      if has("stremio_stream_failed") {
        return .init(kind: .playerRejected, headline: "Add-on streams wouldn't play",
                     detail: "The add-on returned streams for this game, but none started in the player.")
      }
      if let e = last("stremio_preflight") {
        return .init(kind: .streamNotLive, headline: "No playable streams from the add-on",
                     detail: "Every stream was dead, DRM-protected, a \"starting soon\" clip rather than the live game, or in a format the player can't open (\(e.info)).")
      }
    }

    // Nothing ever loaded.
    let pageStates = ev.filter { $0.kind == "page_state" }
    if let e = last("load_failure") {
      return .init(kind: .loadFailed, headline: "The page failed to load", detail: e.info)
    }
    if pageStates.isEmpty && !ev.contains(where: { $0.kind == "navigation" || $0.kind == "scan" }) {
      return .init(kind: .blankPage, headline: "The page never loaded",
                   detail: "No page content ever appeared — the page process likely crashed at launch, or the site is unreachable.")
    }

    if let e = last("dead_end") {
      return .init(kind: .notOpenable, headline: "Found the game but couldn't open it",
                   detail: e.info)
    }

    // Walked somewhere but found no stream: how far did we get?
    let state = pageStates.last.map { PageState($0.info) }
    if let st = state, st.hasPlayerSignal {
      let where_ = st.iframeHost.map { " (player from \($0))" } ?? ""
      return .init(kind: .playerNotStarted, headline: "Reached the player, it never started",
                   detail: "On \(lastHost)\(where_) the player didn't start on its own. It may need a real tap, or it's gated.")
    }
    if onGamePage(s) {
      return .init(kind: .noPlayerOnPage, headline: "Reached the game page, no player",
                   detail: "Got to \(lastHost)\(lastPage?.path ?? "") but found no player or stream link there.")
    }
    if let t = last("target"), t.info.hasPrefix("NO-MATCH") || t.info.hasPrefix("NO-PAIRS") {
      return .init(kind: .gameNotFound, headline: "Couldn't find this game on the site",
                   detail: "The walk never matched \(s.gameTitle) on \(lastHost) (\(t.info.prefix(80))).")
    }
    if has("budget_timeout") {
      return .init(kind: .unknown, headline: "Timed out",
                   detail: "No playable stream within the time budget; last page was \(lastHost).")
    }
    return .init(kind: .unknown, headline: "No stream found", detail: "Last page was \(lastHost).")
  }

  /// A `popup_blocked` for the same host the walk had just chosen to navigate
  /// to (`slug`/`routed`/`auto_nav` "nav→ URL" within 2 s) is our own step
  /// being blocked — not an ad being stopped. Returns the host.
  static func ownNavBlocked(_ ev: [TraversalEvent]) -> String? {
    var lastNav: (host: String, at: Date)?
    for e in ev {
      if ["slug", "routed", "auto_nav", "clicked"].contains(e.kind),
         let r = e.info.range(of: "nav→ ") {
        let urlStr = String(e.info[r.upperBound...]).trimmingCharacters(in: .whitespaces)
        if let host = URL(string: urlStr)?.host { lastNav = (host.lowercased(), e.at) }
      } else if e.kind == "popup_blocked", let nav = lastNav,
                e.info.lowercased() == nav.host, e.at.timeIntervalSince(nav.at) < 2 {
        return nav.host
      }
    }
    return nil
  }

  /// Did any visited page's URL name both teams (≥4-char words)?
  static func onGamePage(_ s: TraversalSession) -> Bool {
    func words(_ team: String) -> [String] {
      team.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 4 }
    }
    let home = words(s.gameHome), away = words(s.gameAway)
    guard !home.isEmpty, !away.isEmpty else { return false }
    return s.navigationHops.dropFirst().contains { hop in
      let low = hop.lowercased()
      return home.contains { low.contains($0) } && away.contains { low.contains($0) }
    }
  }

  /// Parsed `page_state` info: "rs=interactive dom=448 iframes=1 vid=0 playBtns=27 ifh=ntv.cx".
  struct PageState {
    var iframes = 0, videos = 0, playButtons = 0
    var iframeHost: String?
    init(_ info: String) {
      for part in info.split(separator: " ") {
        let kv = part.split(separator: "=", maxSplits: 1).map(String.init)
        guard kv.count == 2 else { continue }
        switch kv[0] {
        case "iframes": iframes = Int(kv[1]) ?? 0
        case "vid": videos = Int(kv[1]) ?? 0
        case "playBtns": playButtons = Int(kv[1]) ?? 0
        case "ifh": iframeHost = kv[1]
        default: break
        }
      }
    }
    var hasPlayerSignal: Bool { videos > 0 || iframeHost != nil }
  }
}
