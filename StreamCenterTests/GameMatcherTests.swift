import Foundation
import Testing
@testable import StreamCenter

/// Team matching against link/catalog text, built the way production builds
/// haystacks: " " + normalizeForMatch(text) + " ".
@Suite("Game text matching")
struct GameMatcherTests {

  private func game(_ home: String, _ away: String, league: SportLeague) -> Game {
    Game(id: "\(home)|\(away)", homeTeam: home, awayTeam: away, scheduledTime: nil,
         isLive: true, liveStatus: nil, pageURL: URL(string: "https://example.com")!, league: league)
  }

  private func padded(_ s: String) -> String { " " + TeamAliasIndex.normalizeForMatch(s) + " " }

  @Test("Shared city words don't match another sport's teams", arguments: [
    ("Boston Bruins", "New York Rangers", SportLeague.nhl, "/boston-celtics-vs-new-york-knicks", false),
    ("Boston Celtics", "New York Knicks", .nba, "/boston-celtics-vs-new-york-knicks", true),
    ("Manchester United", "Chelsea", .premierLeague, "man utd vs chelsea", true),
    ("Manchester City", "Chelsea", .premierLeague, "man utd vs chelsea", false),
    // Simulator, 2026-11-21: Boston College's only short token was "college".
    ("Boston College Eagles", "Syracuse Orange", .ncaaf, "Syracuse vs Boston College", true),
    ("Boston College Eagles", "Syracuse Orange", .ncaaf, "Syracuse vs Amherst College", false),
    ("Boston College Eagles", "Syracuse Orange", .ncaaf, "/cfb/syracuse-orange-vs-boston-college-eagles/", true),
  ])
  func teamMatch(_ home: String, _ away: String, _ league: SportLeague, _ text: String, _ expected: Bool) {
    #expect(GameTextMatcher(game(home, away, league: league)).matches(padded(text)) == expected)
  }

  @Test("A solo event matches on its name alone")
  func soloEvent() {
    let m = GameTextMatcher(game("UFC 310: Pantoja vs Asakura", "", league: .ufc))
    #expect(m.matches(padded("Live: UFC 310: Pantoja vs Asakura — Main Card")))
    #expect(!m.matches(padded("UFC 311: Makhachev vs Moicano")))
  }

  // Regression (simulator, 2026-11-21): the UFC card matched CNCVerse's 24/7
  // "US| FIGHT NETWORK HD" channel through the generic word "fight".
  @Test("Solo events need their distinctive words, not generic ones", arguments: [
    ("UFC Fight Night: Procházka vs. Stirling", SportLeague.ufc, "US| FIGHT NETWORK HD", false),
    ("UFC Fight Night: Procházka vs. Stirling", .ufc, "UFC Fight Night - Prochazka vs Stirling", true),
    ("UFC Fight Night: Procházka vs. Stirling", .ufc, "Stirling ready for title shot", false),
    ("Heineken Las Vegas Grand Prix", .f1, "F1: Las Vegas Grand Prix", true),
    ("Heineken Las Vegas Grand Prix", .f1, "Sao Paulo Grand Prix", false),
  ])
  func soloEventWords(_ name: String, _ league: SportLeague, _ text: String, _ expected: Bool) {
    #expect(GameTextMatcher(game(name, "", league: league)).matches(padded(text)) == expected)
  }

  @Test("normalizeForMatch folds case, accents and punctuation", arguments: [
    ("Atlético de San Luis", "atletico de san luis"),
    ("St. Louis Blues", "st louis blues"),
    ("  A--B  ", "a b"),
    ("", ""),
  ])
  func normalize(_ raw: String, _ expected: String) {
    #expect(TeamAliasIndex.normalizeForMatch(raw) == expected)
    #expect(HomeView.normalizeForMatch(raw) == expected)
  }
}
