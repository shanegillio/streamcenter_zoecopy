import Foundation

/// A channel that covers many of a league's games at once — NFL RedZone, MLB
/// Big Inning, ESPN Goal Line — rather than one game.
///
/// It's on the air while the games it covers are: from the first covered
/// kickoff until the last covered game ends, as ESPN reports them. It gets
/// its own guide row at the top of its league, and when tapped the sources
/// are searched for the channel by name (`Game.broadcasters`), the way a
/// game's TV network is.
struct WhipAround: Hashable {
  /// The channel's name, as add-ons list it ("US| NFL REDZONE HD").
  let name: String
  let league: SportLeague
  /// Short label for the guide's channel column ("NFL RZ").
  let channelLabel: String
  /// ET weekdays it airs (1 = Sunday … 7 = Saturday).
  let weekdays: Set<Int>
  /// ET kickoff window, in minutes after midnight, of the games it covers.
  let kickoffs: Range<Int>
  /// Fewer covered games than this and there's nothing to whip around.
  let minimumGames: Int

  static let all: [WhipAround] = [
    // Sunday afternoon: the 1:00 and 4:05/4:25 PM ET windows (not the
    // international morning game, not Sunday/Monday/Thursday night).
    WhipAround(name: "NFL RedZone", league: .nfl, channelLabel: "NFL RZ",
               weekdays: [1], kickoffs: (12 * 60 + 30)..<(17 * 60), minimumGames: 2),
    // Regular-season weeknights.
    WhipAround(name: "MLB Big Inning", league: .mlb, channelLabel: "MLB BI",
               weekdays: [2, 3, 4, 5, 6], kickoffs: (18 * 60 + 30)..<(22 * 60), minimumGames: 3),
    // College football Saturdays, noon through the evening kickoffs.
    WhipAround(name: "ESPN Goal Line", league: .ncaaf, channelLabel: "NCAF GL",
               weekdays: [7], kickoffs: (12 * 60)..<(20 * 60), minimumGames: 3),
  ]

  /// The whip-around channels on (or still to come) today for `league`'s
  /// events. Events must include finished games: a channel between windows
  /// (1 PM games over, 4 PM not started) is still on.
  static func games(for league: SportLeague, events: [ESPNScoreboardService.ESPNEvent],
                    now: Date = Date()) -> [Game] {
    let today = etCalendar.startOfDay(for: now)
    return all.filter { $0.league == league }.compactMap { whip in
      let covered = events.filter { whip.covers($0.scheduledDate) && etCalendar.startOfDay(for: $0.scheduledDate) == today }
      guard covered.count >= whip.minimumGames,
            !covered.allSatisfy(\.isCompleted),
            let start = covered.map(\.scheduledDate).min(),
            let lastStart = covered.map(\.scheduledDate).max() else { return nil }
      let end = lastStart.addingTimeInterval(TimeInterval(league.typicalDurationMinutes * 60))
      let started = now >= start
      return Game(
        id: "whip|\(whip.channelLabel)|\(Int(today.timeIntervalSince1970))",
        homeTeam: whip.name, awayTeam: "", scheduledTime: start,
        isLive: started, liveStatus: "\(covered.count) games",
        isEvent: true,
        pageURL: URL(string: "https://www.espn.com/\(league.rawValue)/scoreboard")!,
        league: league, broadcasters: [whip.name],
        scheduledEnd: end, whipAround: whip
      )
    }
  }

  func covers(_ kickoff: Date) -> Bool {
    let c = Self.etCalendar.dateComponents([.weekday, .hour, .minute], from: kickoff)
    guard let day = c.weekday, weekdays.contains(day) else { return false }
    return kickoffs.contains((c.hour ?? 0) * 60 + (c.minute ?? 0))
  }

  static let etCalendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "America/New_York") ?? .current
    return cal
  }()
}
