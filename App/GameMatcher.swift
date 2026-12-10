import Foundation

/// One game's team-match rules, resolved once so they can be tested against
/// thousands of catalog entries cheaply. Same rules as the website matcher —
/// TeamAliasIndex tokens when both teams are known (nicknames, "Man Utd",
/// abbreviations as whole words), else plain substring.
struct GameTextMatcher {
  private let home: TeamAliasIndex.Tokens?
  private let away: TeamAliasIndex.Tokens?
  private let soloEvent: Bool
  private let plainHome: String
  private let plainAway: String
  /// For single events (F1 races, UFC cards): the words of the event name that
  /// identify it, minus generic ones every event shares ("ufc", "fight",
  /// "night", "grand", "prix"). Matching on a generic word let "UFC Fight
  /// Night: Procházka vs. Stirling" match a 24/7 "US| FIGHT NETWORK HD" channel.
  private let eventWords: [String]

  /// Words that describe the kind of event rather than which one it is.
  private static let genericEventWords: Set<String> = [
    "ufc", "fight", "fights", "night", "card", "main", "prelims", "early", "event",
    "grand", "prix", "gp", "race", "formula", "f1", "nascar", "indycar", "motogp",
    "cup", "series", "championship", "championships", "round", "tour", "open",
    "world", "live", "the", "and", "of", "at", "vs", "v", "presented", "by",
  ]

  init(_ game: Game) {
    let index = TeamAliasIndex.shared
    plainHome = HomeView.normalizeForMatch(game.homeTeam)
    plainAway = HomeView.normalizeForMatch(game.awayTeam)
    soloEvent = plainAway.isEmpty
    eventWords = plainAway.isEmpty
      ? plainHome.split(separator: " ").map(String.init)
          .filter { $0.count >= 3 && !Self.genericEventWords.contains($0) }
      : []
    let h = index.tokens(forTeam: game.homeTeam)
    let a = index.tokens(forTeam: game.awayTeam)
    func usable(_ t: TeamAliasIndex.Tokens) -> Bool { !t.long.isEmpty || !t.abbr.isEmpty }
    if usable(h), soloEvent || usable(a) {
      home = h
      away = soloEvent ? nil : a
    } else {
      home = nil
      away = nil
    }
  }

  func matches(_ padded: String) -> Bool {
    if soloEvent, !eventWords.isEmpty {
      // Two distinctive words (both fighters; "las" + "vegas") when the name
      // has them — sites drop sponsors ("Heineken"), so not all are required.
      let hits = eventWords.filter { padded.contains(" \($0) ") }.count
      return hits >= min(2, eventWords.count)
    }
    guard let home else {
      guard !plainHome.isEmpty else { return false }
      return padded.contains(plainHome) && (plainAway.isEmpty || padded.contains(plainAway))
    }
    return Self.hit(home, padded) && (away.map { Self.hit($0, padded) } ?? soloEvent)
  }

  /// True when either team is named — for TV listings that give the league and
  /// only one side ("Live: French Ligue 1 Soccer — … in Le Havre").
  func mentionsEitherTeam(_ padded: String) -> Bool {
    guard let home else {
      return (!plainHome.isEmpty && padded.contains(plainHome))
        || (!plainAway.isEmpty && padded.contains(plainAway))
    }
    return Self.hit(home, padded) || (away.map { Self.hit($0, padded) } ?? false)
  }

  private static func hit(_ t: TeamAliasIndex.Tokens, _ padded: String) -> Bool {
    t.long.contains(where: { padded.contains($0) })
      || t.abbr.contains(where: { padded.contains(" \($0) ") })
  }
}
