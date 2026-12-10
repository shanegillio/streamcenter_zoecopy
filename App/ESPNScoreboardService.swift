import Foundation

/// Fetches live and scheduled game data from ESPN's public scoreboard API.
/// Results are cached per league: 60 s when any game is live, 90 s otherwise.
actor ESPNScoreboardService {
  static let shared = ESPNScoreboardService()

  struct ESPNEvent {
    let id: String
    /// For racing / MMA (no home/away teams) this is the event name, e.g.
    /// "Las Vegas Grand Prix" or "UFC 320: …", and `awayTeam` is empty.
    let homeTeam: String
    let awayTeam: String
    let isEvent: Bool
    let scheduledDate: Date
    let isLive: Bool
    let isCompleted: Bool
    let liveStatus: String?
    /// TV/stream outlets ESPN lists for the game (`geoBroadcasts[].media
    /// .shortName`: "NESN", "MNMT", "DAZN (YES)", "ESPN+") — national and both
    /// teams' local feeds. Used to find the game's channel in channel-style
    /// add-ons when the TV listings don't carry that network.
    let broadcasters: [String]
    var homeLogo: URL? = nil
    var awayLogo: URL? = nil
  }

  private var cache: [SportLeague: (events: [ESPNEvent], expiry: Date)] = [:]

  /// Per-league last-known-good result, served when a fresh fetch comes back
  /// empty (network blip, ESPN 5xx, timeout) so a transient failure during the
  /// 60 s auto-refresh doesn't wipe a league's games from the UI. Bounded by
  /// `lastNonEmptyTTL` so a real outage (or a genuinely off-season league)
  /// eventually clears.
  private var lastNonEmpty: [SportLeague: (events: [ESPNEvent], at: Date)] = [:]
  private static let lastNonEmptyTTL: TimeInterval = 30 * 60

  private static let etCalendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/New_York")!
    return cal
  }()

  private static let queryDateFormatter: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.timeZone = TimeZone(identifier: "America/New_York")!
    f.dateFormat = "yyyyMMdd"
    return f
  }()

  // ESPN sport/slug for each supported league
  static func apiPath(for league: SportLeague) -> (sport: String, slug: String)? {
    switch league {
    case .nba:           return ("basketball", "nba")
    case .wnba:          return ("basketball", "wnba")
    case .ncaab:         return ("basketball", "mens-college-basketball")
    case .nfl:           return ("football", "nfl")
    case .ncaaf:         return ("football", "college-football")
    case .mlb:           return ("baseball", "mlb")
    case .nhl:           return ("hockey", "nhl")
    case .premierLeague: return ("soccer", "eng.1")
    case .laLiga:        return ("soccer", "esp.1")
    case .serieA:        return ("soccer", "ita.1")
    case .bundesliga:    return ("soccer", "ger.1")
    case .ligue1:        return ("soccer", "fra.1")
    case .eredivisie:    return ("soccer", "ned.1")
    case .mls:           return ("soccer", "usa.1")
    case .ligaMx:        return ("soccer", "mex.1")
    case .championsLeague: return ("soccer", "uefa.champions")
    case .europaLeague:  return ("soccer", "uefa.europa")
    // International tournaments. Listed here so ESPN's schedule for each
    // surfaces automatically; out-of-season slugs simply return no events.
    case .worldCup:      return ("soccer", "fifa.world")
    case .clubWorldCup:  return ("soccer", "fifa.cwc")
    case .euros:         return ("soccer", "uefa.euro")
    case .copaAmerica:   return ("soccer", "conmebol.america")
    case .nationsLeague: return ("soccer", "uefa.nations")
    // Generic .soccer catch-all stays on MLS; this is the bucket every
    // unclassified soccer game lands in, and US users are the primary
    // audience.
    case .soccer:        return ("soccer", "usa.1")
    case .f1:            return ("racing", "f1")
    case .nascar:        return ("racing", "nascar-premier")
    case .mma, .ufc:     return ("mma", "ufc")
    default:             return nil
    }
  }

  /// Returns cached (or freshly fetched) ESPN events for the league.
  /// `forceRefresh` skips the fresh-cache check (pull-to-refresh / Retry).
  /// Whether ESPN now reports the event over — checked fresh, right before
  /// searching for its stream, because the guide's copy can be minutes or
  /// (after the app sat in the background) hours old. nil when it can't tell
  /// (fetch failed, event no longer listed): callers carry on as before.
  func hasEnded(eventID: String, league: SportLeague) async -> Bool? {
    await events(for: league, forceRefresh: true).first { $0.id == eventID }?.isCompleted
  }

  func events(for league: SportLeague, forceRefresh: Bool = false) async -> [ESPNEvent] {
    if !forceRefresh, let cached = cache[league], Date() < cached.expiry {
      return cached.events
    }
    guard let (sport, slug) = Self.apiPath(for: league) else { return [] }

    // Yesterday + today + tomorrow ET. Yesterday catches games ESPN tags by
    // their ET start date that are still live past midnight ET (west-coast
    // NBA / NHL tip-offs); completed ones are dropped via `isCompleted`.
    let dateStrings: [String] = (-1...1).map { offset in
      let date = Self.etCalendar.date(byAdding: .day, value: offset, to: Date()) ?? Date()
      return Self.queryDateFormatter.string(from: date)
    }

    var allRaw: [[String: Any]] = []
    await withTaskGroup(of: [[String: Any]].self) { group in
      for dateStr in dateStrings {
        let urlStr = "https://site.api.espn.com/apis/site/v2/sports/\(sport)/\(slug)/scoreboard?dates=\(dateStr)"
        group.addTask {
          guard let url = URL(string: urlStr) else { return [] }
          var req = URLRequest(url: url, timeoutInterval: 10)
          req.setValue("application/json", forHTTPHeaderField: "Accept")
          guard let (data, _) = try? await URLSession.shared.data(for: req),
                let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                let events = json["events"] as? [[String: Any]] else { return [] }
          return events
        }
      }
      for await chunk in group { allRaw.append(contentsOf: chunk) }
    }

    // Deduplicate by event ID (same game can appear in both date windows around midnight)
    var seen = Set<String>()
    let parsed: [ESPNEvent] = allRaw.compactMap { raw -> ESPNEvent? in
      guard let ev = Self.parseEvent(raw, league: league) else { return nil }
      guard seen.insert(ev.id).inserted else { return nil }
      return ev
    }
    // Empty fetch: serve the last-known-good result with a short TTL so we
    // retry promptly.
    if parsed.isEmpty,
       let last = lastNonEmpty[league],
       Date().timeIntervalSince(last.at) < Self.lastNonEmptyTTL {
      cache[league] = (last.events, Date().addingTimeInterval(30))
      return last.events
    }
    let hasLive = parsed.contains { $0.isLive }
    // 60 s when live games exist (keeps score/period fresh), 90 s otherwise
    // (short enough to catch a game starting within two refresh cycles).
    cache[league] = (parsed, Date().addingTimeInterval(hasLive ? 60 : 90))
    if !parsed.isEmpty {
      lastNonEmpty[league] = (parsed, Date())
    }
    return parsed
  }

  // MARK: - JSON Parsing

  static func parseEvent(_ event: [String: Any], league: SportLeague) -> ESPNEvent? {
    guard let competitions = event["competitions"] as? [[String: Any]],
          let comp = competitions.first,
          let competitors = comp["competitors"] as? [[String: Any]] else { return nil }

    func side(_ homeAway: String) -> [String: Any]? {
      competitors.first(where: { ($0["homeAway"] as? String) == homeAway })
    }
    func logo(_ competitor: [String: Any]?) -> URL? {
      ((competitor?["team"] as? [String: Any])?["logo"] as? String).flatMap(URL.init(string:))
    }
    let homeName = (side("home")?["team"] as? [String: Any])?["displayName"] as? String ?? ""
    let awayName = (side("away")?["team"] as? [String: Any])?["displayName"] as? String ?? ""
    guard !homeName.isEmpty, !awayName.isEmpty else {
      return parseSoloEvent(event, competitions: competitions, league: league)
    }

    let eventID = event["id"] as? String ?? UUID().uuidString
    guard let scheduledDate = parseDate(event["date"] as? String ?? "") else { return nil }

    let statusObj = comp["status"] as? [String: Any]
    let state = (statusObj?["type"] as? [String: Any])?["state"] as? String ?? "pre"
    let isLive = state == "in"

    var liveStatus: String? = nil
    if isLive {
      let clock  = statusObj?["displayClock"] as? String
      let period = statusObj?["period"] as? Int ?? 0
      let hScore = side("home")?["score"] as? String ?? ""
      let aScore = side("away")?["score"] as? String ?? ""
      let score  = (!hScore.isEmpty && !aScore.isEmpty) ? "\(hScore)-\(aScore)" : nil
      let pLabel = periodLabel(period: period, league: league)
      let detail = statusObj.flatMap { ($0["type"] as? [String: Any])?["shortDetail"] as? String }
      if let d = detail, !d.isEmpty {
        liveStatus = (score != nil) ? "\(score!) • \(d)" : d
      } else if let p = pLabel {
        liveStatus = (score != nil) ? "\(score!) • \(p)" : p
        if let c = clock, c != "0:00", !c.isEmpty { liveStatus = (liveStatus ?? "") + " \(c)" }
      } else {
        liveStatus = score
      }
    }

    return ESPNEvent(
      id: eventID,
      homeTeam: homeName, awayTeam: awayName,
      isEvent: false,
      scheduledDate: scheduledDate,
      isLive: isLive, isCompleted: state == "post",
      liveStatus: liveStatus,
      broadcasters: broadcasters(of: comp),
      homeLogo: logo(side("home")), awayLogo: logo(side("away"))
    )
  }

  /// Racing and MMA scoreboards list athletes with no home/away side, so the
  /// whole event becomes one guide block named after the event. A racing event
  /// carries one competition per session (FP1…Qual, Race) and its event-level
  /// status is unreliable (it read "post" between qualifying and the race), so
  /// the block follows the live session, else the next one up. A UFC card's
  /// competitions are individual bouts; its event-level status and date
  /// describe the card as a whole.
  private static func parseSoloEvent(
    _ event: [String: Any], competitions: [[String: Any]], league: SportLeague
  ) -> ESPNEvent? {
    guard let eventID = event["id"] as? String,
          let name = event["name"] as? String, !name.isEmpty else { return nil }

    func state(_ obj: [String: Any]?) -> String {
      ((obj?["status"] as? [String: Any])?["type"] as? [String: Any])?["state"] as? String ?? "pre"
    }

    let anchor: [String: Any]
    let anchorState: String
    let date: Date?
    if ESPNScoreboardService.apiPath(for: league)?.sport == "racing" {
      let sessions = competitions
        .compactMap { c in parseDate(c["date"] as? String ?? "").map { (c, $0) } }
        .sorted { $0.1 < $1.1 }
      guard let session = sessions.first(where: { state($0.0) == "in" })
              ?? sessions.first(where: { state($0.0) == "pre" })
              ?? sessions.last else { return nil }
      anchor = session.0
      anchorState = state(session.0)
      date = session.1
    } else {
      anchor = competitions.first ?? [:]
      anchorState = competitions.contains { state($0) == "in" } ? "in" : state(event)
      date = parseDate(event["date"] as? String ?? "")
    }
    guard let date else { return nil }

    return ESPNEvent(
      id: eventID,
      homeTeam: name, awayTeam: "",
      isEvent: true,
      scheduledDate: date,
      isLive: anchorState == "in", isCompleted: anchorState == "post",
      liveStatus: nil,
      broadcasters: broadcasters(of: anchor)
    )
  }

  private static func broadcasters(of comp: [String: Any]) -> [String] {
    var out: [String] = []
    for b in comp["geoBroadcasts"] as? [[String: Any]] ?? [] {
      if let name = (b["media"] as? [String: Any])?["shortName"] as? String,
         !name.isEmpty, !out.contains(name) {
        out.append(name)
      }
    }
    return out
  }

  private static let isoFormatter = ISO8601DateFormatter()
  private static let isoFractionalFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  /// ESPN's most common pre-game format omits seconds: "2026-05-15T23:30Z".
  private static let noSecondsFormatters: [DateFormatter] =
    ["yyyy-MM-dd'T'HH:mmZ", "yyyy-MM-dd'T'HH:mmXXXXX", "yyyy-MM-dd'T'HH:mm:ssZ"].map { fmt in
      let df = DateFormatter()
      df.locale = Locale(identifier: "en_US_POSIX")
      df.dateFormat = fmt
      return df
    }

  /// Parses ESPN's ISO 8601 dates, which may or may not include seconds.
  private static func parseDate(_ str: String) -> Date? {
    guard !str.isEmpty else { return nil }
    if let d = isoFormatter.date(from: str) { return d }
    if let d = isoFractionalFormatter.date(from: str) { return d }
    for df in noSecondsFormatters {
      if let d = df.date(from: str) { return d }
    }
    return nil
  }

  private static func periodLabel(period: Int, league: SportLeague) -> String? {
    guard period > 0 else { return nil }
    let ord = ["1st", "2nd", "3rd", "4th", "5th", "OT"]
    let label = period <= 4 ? ord[period - 1] : "OT"
    switch league {
    case .nba, .wnba, .ncaab, .nfl, .ncaaf: return "\(label) Quarter"
    case .nhl:                               return "\(label) Period"
    case .mlb:                               return "\(label) Inning"
    default:                                 return nil
    }
  }
}
