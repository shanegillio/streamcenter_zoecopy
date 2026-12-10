import Foundation
import Testing
@testable import StreamCenter

/// The event sequences below mirror real traversal-log sessions.
@Suite("Traversal failure diagnosis")
struct TraversalDiagnosisTests {

  @Test("Our own mirror hop blocked as a pop-up (streameasto → streamseaste)")
  func ownNavBlocked() {
    let s = session(
      home: "Houston Astros", away: "Chicago White Sox",
      hops: ["https://streameasto.cx", "https://streameasto.cx/live/mlb/2026-09-29/houston-astros-vs-chicago-white-sox"],
      events: [
        ("resolved", "https://streameasto.cx", 0),
        ("slug", "nav→ https://streamseaste.cx/live/mlb/2026-09-29/houston-astros-vs-chicago-white-sox", 1.3),
        ("popup_blocked", "streamseaste.cx", 1.3),
        ("stream_probed", "ok-not-live: https://streameasto.cx/live/mlb/…", 1.5),
        ("budget_timeout", "no playable stream within 30s", 30),
      ])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .ownNavBlocked)
    #expect(d.detail.contains("streamseaste.cx"))
  }

  @Test("An ad pop-up we didn't ask for is not 'our step blocked'")
  func unrelatedPopupIsNotOwnNav() {
    let s = session(
      home: "Indiana Fever", away: "Las Vegas Aces",
      hops: ["https://ntv.cx", "https://ntv.cx/watch/kobra/indiana-fever-vs-las-vegas-aces-2610972"],
      events: [
        ("resolved", "https://ntv.cx", 0),
        ("popup_blocked", "therestgroup.com", 2),
        ("page_state", "rs=interactive dom=448 iframes=1 vid=0 playBtns=27 ifh=embed.st", 2.5),
        ("budget_timeout", "no playable stream within 30s", 30),
      ])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .playerNotStarted)
    #expect(d.detail.contains("embed.st"))
  }

  // Simulator, 2026-11-21: StreamEast bounced Nice–PSG to its paywall, whose
  // redirect= named the game, and the walk ping-ponged back until nav_loop.
  @Test("A paywall bounce or a paywalled player reads as premium-only", arguments: ["paywall: /buy-premium/", "premium_only: /soccer/west-ham-vs-preston/"])
  func paywall(_ info: String) {
    let s = session(
      home: "Nice", away: "Paris Saint-Germain",
      hops: ["https://v2.streameast.ga", "https://v2.streameast.ga/buy-premium/?from=stream&redirect=%2Fsoccer%2Fnice-vs-paris-saint-germain%2F"],
      events: [
        ("resolved", "https://v2.streameast.ga", 0),
        ("auth_wall", info, 3),
      ])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .loginRequired)
    #expect(d.headline == "Only premium streams found")
  }

  @Test("Recovery giving up beats an earlier video_playing", arguments: [
    ("This stream is not available right now.", TraversalDiagnosis.Kind.playerRejected),
    ("not_started: Event has not started yet.", .streamNotLive),
  ])
  func playerGaveUp(_ info: String, _ expected: TraversalDiagnosis.Kind) {
    let s = session(
      home: "BYU Cougars", away: "Kansas Jayhawks",
      hops: ["https://v2.streameast.ga", "https://www.thestreameast.online/cfb/byu-cougars-vs-kansas-jayhawks/"],
      events: [
        ("resolved", "https://v2.streameast.ga", 0),
        ("video_playing", "www.thestreameast.online", 10),
        ("player_error", info, 40),
        ("player_recover", "reload", 41),
        ("player_gave_up", info, 300),
      ])
    #expect(TraversalDiagnosis.diagnose(s).kind == expected)
  }

  @Test("Nothing ever loaded → blank page")
  func blankPage() {
    let s = session(home: "Houston Astros", away: "Chicago White Sox",
                    hops: ["https://ntv.cx"],
                    events: [("resolved", "https://ntv.cx", 0), ("budget_timeout", "no playable stream within 30s", 31.9)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .blankPage)
  }

  @Test("Repeated page-process crashes")
  func pageCrashed() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://ntv.cx"],
                    events: [("resolved", "https://ntv.cx", 0),
                             ("webcontent_crashed", "#1 ntv.cx", 1),
                             ("webcontent_dead", "#3 ntv.cx", 3)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .pageCrashed)
  }

  @Test("Only non-live captures")
  func streamNotLive() {
    let s = session(home: "A Team", away: "B Team",
                    hops: ["https://x.example", "https://x.example/watch/a-team-vs-b-team"],
                    events: [("resolved", "https://x.example", 0),
                             ("stream_probed", "ok-not-live: https://cdn.example/vod.m3u8", 4),
                             ("stream_rejected", "not-live cdn.example", 4),
                             ("budget_timeout", "no playable stream within 30s", 30)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .streamNotLive)
  }

  @Test("Game never matched on the listing")
  func gameNotFound() {
    let s = session(home: "Houston Astros", away: "Chicago White Sox",
                    hops: ["https://streameasto.cx", "https://streameasto.cx/"],
                    events: [("resolved", "https://streameasto.cx", 0),
                             ("page_state", "rs=loading dom=33 iframes=0 vid=0 playBtns=0", 0.1),
                             ("target", "NO-PAIRS tgt=houston-astros|chicago-white-sox cands=0", 0.1),
                             ("budget_timeout", "no playable stream within 30s", 31)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .gameNotFound)
  }

  @Test("Login wall")
  func loginRequired() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://ppv.to"],
                    events: [("resolved", "https://ppv.to", 0), ("auth_wall", "sign in to continue", 2)])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .loginRequired)
    #expect(d.detail.contains("sign in to continue"))
  }

  @Test("A real playing signal beats earlier failures")
  func playedBeatsEarlierFailure() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://ntv.cx"],
                    events: [("resolved", "https://ntv.cx", 0),
                             ("popup_blocked", "ads.example", 1),
                             ("webcontent_crashed", "#1 ntv.cx", 2),
                             ("auth_wall", "sign in to continue", 3),
                             ("rate_limited", "1015", 3.5),
                             ("video_playing", "embed.st", 5)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .played)
  }

  @Test("A pop-up for the same host >2 s after our nav is not our step being blocked")
  func lateSameHostPopupIsNotOwnNav() {
    let ev = [("slug", "nav→ https://streamseaste.cx/live/mlb/x", 1.0),
              ("popup_blocked", "streamseaste.cx", 3.5)]
      .map { TraversalEvent(at: Date(timeIntervalSince1970: 1_800_000_000).addingTimeInterval($0.2),
                            kind: $0.0, info: $0.1) }
    #expect(TraversalDiagnosis.ownNavBlocked(ev) == nil)
  }

  @Test("Rate limiting outranks a login wall")
  func rateLimitedBeatsAuthWall() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://ppv.to"],
                    events: [("resolved", "https://ppv.to", 0),
                             ("auth_wall", "sign in to continue", 1),
                             ("rate_limited", "cloudflare 1015", 2)])
    #expect(TraversalDiagnosis.diagnose(s).kind == .rateLimited)
  }

  @Test("A crashed page process outranks rate limiting")
  func crashBeatsRateLimited() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://ntv.cx"],
                    events: [("resolved", "https://ntv.cx", 0),
                             ("rate_limited", "cloudflare 1015", 1),
                             ("webcontent_crashed", "#1 ntv.cx", 2)])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .pageCrashed)
    #expect(d.detail.contains("#1 ntv.cx"))
  }

  @Test("A stall followed by a later auto_play was recovered — not 'froze'",
        arguments: ["stremio_stalled", "embed_stalled"])
  func recoveredStallIsPlayed(_ stallKind: String) {
    let s = session(home: "A Team", away: "B Team", hops: ["https://addon.example"],
                    events: [("auto_play", "https://cdn.example/a.m3u8", 1),
                             (stallKind, "no progress 10s", 12),
                             ("stremio_try", "stream 2 of 4", 13),
                             ("auto_play", "https://cdn.example/b.m3u8", 15)])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .played)
    #expect(!d.headline.contains("froze"))
  }

  @Test("An unrecovered stall is 'froze'", arguments: [
    ("stremio_stalled", "Add-on stream froze"),
    ("embed_stalled", "Stream froze"),
  ])
  func unrecoveredStallFroze(_ stallKind: String, _ headline: String) {
    let s = session(home: "A Team", away: "B Team", hops: ["https://addon.example"],
                    events: [("auto_play", "https://cdn.example/a.m3u8", 1),
                             (stallKind, "no progress 10s", 12)])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .playerRejected)
    #expect(d.headline == headline)
  }

  @Test("Stremio add-on needs setup → login required, with the setup URL")
  func stremioNeedsSetup() {
    let s = session(home: "A Team", away: "B Team", hops: ["https://addon.example"],
                    events: [("stremio_needs_setup", "https://addon.example/configure", 1)])
    let d = TraversalDiagnosis.diagnose(s)
    #expect(d.kind == .loginRequired)
    #expect(d.detail.contains("https://addon.example/configure"))
  }

  @Test("Stremio add-on outcomes", arguments: [
    ("stremio_no_match", "no entry for a team vs b team", TraversalDiagnosis.Kind.gameNotFound),
    ("stremio_preflight", "0 of 12 passed", .streamNotLive),
    ("stremio_stream_failed", "all 3 failed", .playerRejected),
  ])
  func stremioOutcome(_ kind: String, _ info: String, _ expected: TraversalDiagnosis.Kind) {
    let s = session(home: "A Team", away: "B Team", hops: ["https://addon.example"],
                    events: [(kind, info, 1)])
    #expect(TraversalDiagnosis.diagnose(s).kind == expected)
  }

  // MARK: helpers

  private func session(home: String, away: String, hops: [String],
                       events: [(String, String, TimeInterval)]) -> TraversalSession {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    return TraversalSession(
      id: UUID(), startedAt: start, sourceID: URL(string: hops[0])?.host ?? "src",
      sourceName: "Source", sourceURL: hops[0],
      gameHome: home, gameAway: away, gameLeague: "mlb",
      navigationHops: hops,
      events: events.map { TraversalEvent(at: start.addingTimeInterval($0.2), kind: $0.0, info: $0.1) },
      capturedStreams: [], endedAt: start.addingTimeInterval(31), playbackOutcome: nil)
  }
}
