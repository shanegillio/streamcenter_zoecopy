import Foundation

/// One source's stream listing for a particular game. Multiple sources can
/// serve the same game; HomeView collects every match into `Game.streamURLs`
/// so on-tap resolution can try each in turn.
struct GameStreamCandidate: Equatable, Hashable, Codable {
  /// `AnyStreamSource.id` — the aggregator providing this URL.
  let sourceID: String
  /// Per-game landing page on the aggregator (`game.pageURL` equivalent).
  let pageURL: URL
}

struct Game: Identifiable, Equatable, Hashable {
  let id: String
  let homeTeam: String
  let awayTeam: String
  let scheduledTime: Date?
  /// False when we know the date (from a URL like /YYYY-MM-DD/) but couldn't
  /// parse a clock time. Used to suppress the misleading "12:00 AM ET" default.
  let timeIsKnown: Bool
  let isLive: Bool
  /// Live game state scraped from the source, e.g. "3-1 • 2nd Half", "3rd Quarter", "Overtime"
  let liveStatus: String?
  /// True for single-team events (drafts, combines, all-star games, etc.)
  let isEvent: Bool
  /// True when the source site indicates this stream requires a paid subscription.
  let isPremium: Bool
  /// Primary stream URL. For ESPN-canonical games that matched at least one
  /// source, this is `streamURLs.first?.pageURL`; otherwise the ESPN game page.
  var pageURL: URL
  /// Every enabled source that produced a matching listing for this game.
  /// Empty when no source surfaced one.
  var streamURLs: [GameStreamCandidate]
  let league: SportLeague
  /// TV/stream outlets carrying the game, as ESPN names them ("NESN", "MNMT",
  /// "DAZN (YES)"). Empty for non-ESPN sources.
  let broadcasters: [String]
  /// The teams' logos as ESPN lists them with the game — matched by ESPN's
  /// team id, so a college team never gets a same-mascot pro logo. nil for
  /// solo events and non-ESPN games.
  let homeLogo: URL?
  let awayLogo: URL?
  /// When it's expected to end, if known better than the league's typical
  /// length (a whip-around channel runs until its last covered game ends).
  let scheduledEnd: Date?
  /// Set for a whip-around channel (NFL RedZone …) instead of one game.
  let whipAround: WhipAround?

  init(id: String, homeTeam: String, awayTeam: String, scheduledTime: Date?,
       timeIsKnown: Bool = true,
       isLive: Bool, liveStatus: String?, isEvent: Bool = false, isPremium: Bool = false,
       pageURL: URL,
       streamURLs: [GameStreamCandidate] = [],
       league: SportLeague,
       broadcasters: [String] = [],
       homeLogo: URL? = nil, awayLogo: URL? = nil,
       scheduledEnd: Date? = nil, whipAround: WhipAround? = nil) {
    self.id = id
    self.homeTeam = homeTeam
    self.awayTeam = awayTeam
    self.scheduledTime = scheduledTime
    self.timeIsKnown = timeIsKnown
    self.isLive = isLive
    self.liveStatus = liveStatus
    self.isEvent = isEvent
    self.isPremium = isPremium
    self.pageURL = pageURL
    self.streamURLs = streamURLs
    self.league = league
    self.broadcasters = broadcasters
    self.homeLogo = homeLogo
    self.awayLogo = awayLogo
    self.scheduledEnd = scheduledEnd
    self.whipAround = whipAround
  }

  var title: String { isEvent || awayTeam.isEmpty ? homeTeam : "\(homeTeam) vs \(awayTeam)" }

  /// True when the source flagged the game live, or when its known start time
  /// has already passed but the game hasn't yet run past its league's typical
  /// duration. Some sources list an in-progress game with only a start time and
  /// never set `isLive`; this treats such a game as live so the guide shows it
  /// as on-the-air rather than as an upcoming start time.
  var isCurrentlyLive: Bool {
    if isLive { return true }
    guard let start = scheduledTime, timeIsKnown else { return false }
    let now = Date()
    guard start <= now else { return false }
    let dur = TimeInterval(league.typicalDurationMinutes * 60)
    return now < start.addingTimeInterval(dur)
  }

  // Clock time only, e.g. "7:00 PM ET". Shows "LIVE", a final-score line for
  // completed ESPN-enriched games, or "Upcoming" when no time/state is known.
  var displayTime: String {
    if isLive { return "LIVE" }
    // Completed ESPN events come back with scheduledTime=nil + timeIsKnown=false
    // but with a populated liveStatus ("FT 2-1"). Surface that instead of the
    // generic "Upcoming" placeholder so the user sees "this game has happened
    // already" at a glance.
    if scheduledTime == nil || !timeIsKnown,
       let status = liveStatus, !status.isEmpty {
      return status
    }
    // v2.19: defensive past-time guard. When a source (ppv.to) lists a game
    // with a `starts_at` already in the past and ESPN didn't catch it, the
    // clock time below would render misleadingly as "8:00 PM ET" for a game
    // that finished hours ago. If we've crossed the typical game-duration
    // window (4 h), prefer liveStatus when present, otherwise return "Final".
    if let time = scheduledTime, timeIsKnown,
       time.timeIntervalSinceNow < -4 * 60 * 60 {
      if let status = liveStatus, !status.isEmpty { return status }
      return "Final"
    }
    guard let time = scheduledTime, timeIsKnown else { return "Upcoming" }
    return Self.clockFormatter.string(from: time)
  }

  private static let clockFormatter: DateFormatter = {
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(identifier: "America/New_York")!
    fmt.amSymbol = "AM"
    fmt.pmSymbol = "PM"
    fmt.dateFormat = "h:mm a 'ET'"
    return fmt
  }()
}

extension Notification.Name {
  /// Posted (object: the game's id) when a game the guide still listed turns
  /// out to have ended; the guide refreshes so it drops off.
  static let gameEnded = Notification.Name("StreamCenter.gameEnded")
}
