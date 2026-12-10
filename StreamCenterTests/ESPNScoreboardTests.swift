import Foundation
import Testing
@testable import StreamCenter

/// Parsing ESPN scoreboard events into the guide's games.
@Suite("ESPN scoreboard parsing")
struct ESPNScoreboardTests {
  // Trimmed from the real college-football scoreboard, 2026-11-21.
  private let syracuseAtBC = #"""
  {"id": "401858309", "name": "Syracuse Orange at Boston College Eagles", "date": "2026-11-21T17:00Z",
   "competitions": [{"status": {"type": {"state": "in"}},
     "competitors": [
       {"homeAway": "home", "team": {"id": "103", "displayName": "Boston College Eagles", "logo": "https://a.espncdn.com/i/teamlogos/ncaa/500/103.png"}},
       {"homeAway": "away", "team": {"id": "183", "displayName": "Syracuse Orange", "logo": "https://a.espncdn.com/i/teamlogos/ncaa/500/183.png"}}],
     "geoBroadcasts": [{"type": {"shortName": "TV"}, "media": {"shortName": "ACC Network"}}]}]}
  """#

  // Simulator, 2026-11-21: logos were looked up by mascot keyword, so Boston
  // College *Eagles* showed the Philadelphia Eagles logo.
  @Test("Each team keeps the logo ESPN lists for it, not a same-mascot team's")
  func teamLogosComeFromTheEvent() throws {
    let json = try #require(try JSONSerialization.jsonObject(with: Data(syracuseAtBC.utf8)) as? [String: Any])
    let event = try #require(ESPNScoreboardService.parseEvent(json, league: .ncaaf))
    #expect(event.homeTeam == "Boston College Eagles")
    #expect(event.homeLogo?.absoluteString == "https://a.espncdn.com/i/teamlogos/ncaa/500/103.png")
    #expect(event.awayLogo?.absoluteString == "https://a.espncdn.com/i/teamlogos/ncaa/500/183.png")
    #expect(event.isLive && event.broadcasters == ["ACC Network"])
  }
}
