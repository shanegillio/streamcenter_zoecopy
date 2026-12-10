import Foundation

/// Canonical game listing for every supported league, built entirely from
/// ESPN's scoreboard API (`ESPNScoreboardService`, which owns the per-league
/// cache and the keep-last-good-result fallback). Stream sources only attach
/// `streamURLs` to these games downstream — they never replace team names,
/// times, scores, or league assignments.
struct ScheduleAggregator: Sendable {
  static let shared = ScheduleAggregator()

  /// Leagues we ask ESPN about. `.soccer` and `.mma` are left out because
  /// they share ESPN slugs with `.mls` and `.ufc`. If one ESPN event shows up
  /// under two leagues, the earlier-listed league wins.
  static let leagues: [SportLeague] = [
    .nba, .wnba, .ncaab, .nfl, .ncaaf, .mlb, .nhl, .mls,
    .premierLeague, .laLiga, .serieA, .bundesliga, .ligue1,
    .eredivisie, .ligaMx, .championsLeague, .europaLeague,
    .worldCup, .clubWorldCup, .euros, .copaAmerica, .nationsLeague,
    .f1, .nascar, .ufc,
  ]

  /// Not-yet-finished games across every supported league. `forceRefresh`
  /// bypasses the per-league cache (pull-to-refresh / Retry).
  func todaysGames(forceRefresh: Bool = false) async -> [Game] {
    // Slot results by league index so the merge order is deterministic
    // regardless of which fetch finishes first.
    var results = [[ESPNScoreboardService.ESPNEvent]](repeating: [], count: Self.leagues.count)
    await withTaskGroup(of: (Int, [ESPNScoreboardService.ESPNEvent]).self) { group in
      for (index, league) in Self.leagues.enumerated() {
        group.addTask {
          (index, await ESPNScoreboardService.shared.events(for: league, forceRefresh: forceRefresh))
        }
      }
      for await (index, events) in group { results[index] = events }
    }

    var seenIDs = Set<String>()
    var games: [Game] = []
    for (league, events) in zip(Self.leagues, results) {
      for event in events where !event.isCompleted {
        let game = Self.makeGame(from: event, league: league)
        if seenIDs.insert(game.id).inserted { games.append(game) }
      }
      // Built from all of the day's events, finished ones included: RedZone
      // stays on between the 1 PM and 4 PM windows.
      games += WhipAround.games(for: league, events: events)
    }
    return games
  }

  /// `pageURL` defaults to the ESPN game page; `streamURLs` stays empty until
  /// HomeView attaches source matches.
  private static func makeGame(from event: ESPNScoreboardService.ESPNEvent, league: SportLeague) -> Game {
    let espnURL = URL(string: "https://www.espn.com/\(league.rawValue)/game/_/gameId/\(event.id)")
                  ?? URL(string: "https://www.espn.com")!
    return Game(
      id: "espn|\(event.id)",
      homeTeam: event.homeTeam,
      awayTeam: event.awayTeam,
      scheduledTime: event.scheduledDate,
      isLive: event.isLive,
      liveStatus: event.liveStatus,
      isEvent: event.isEvent,
      pageURL: espnURL,
      league: league,
      broadcasters: event.broadcasters,
      homeLogo: event.homeLogo,
      awayLogo: event.awayLogo
    )
  }
}
