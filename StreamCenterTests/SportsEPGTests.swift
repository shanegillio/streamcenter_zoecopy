import Foundation
import Testing
@testable import StreamCenter

/// Which TV channel is airing a game, from (hand-built) EPG airings.
@Suite("Sports EPG channel ranking")
struct SportsEPGTests {

  private static let kickoff = Date(timeIntervalSince1970: 1_793_000_000)

  private func game(_ home: String, _ away: String, _ league: SportLeague,
                    at start: Date = kickoff) -> Game {
    Game(id: "\(home)|\(away)", homeTeam: home, awayTeam: away, scheduledTime: start,
         isLive: false, liveStatus: nil, pageURL: URL(string: "https://espn.example")!, league: league)
  }

  /// An airing covering kickoff, with text padded the way the XMLTV reader stores it.
  private func airing(_ channel: String, _ text: String, live: Bool = true,
                      from: TimeInterval = -15 * 60, to: TimeInterval = 3 * 3600) -> SportsEPG.Airing {
    SportsEPG.Airing(channel: channel, country: "US",
                     start: Self.kickoff.addingTimeInterval(from), end: Self.kickoff.addingTimeInterval(to),
                     text: " " + TeamAliasIndex.normalizeForMatch(text) + " ", isLive: live)
  }

  private func rank(_ airings: [SportsEPG.Airing], for g: Game, among others: [Game] = []) -> [SportsEPG.ChannelHit] {
    SportsEPG.rankChannels(airings, for: g, among: others, now: Self.kickoff)
  }

  private var packersPanthers: Game { game("Carolina Panthers", "Green Bay Packers", .nfl) }

  @Test("An airing naming both teams of the game is that game's channel")
  func bothTeams() {
    let hits = rank([airing("Sky Sports NFL", "Live NFL: Green Bay Packers at Carolina Panthers")],
                    for: packersPanthers)
    #expect(hits.map(\.name) == ["Sky Sports NFL"])
    #expect(hits.first?.score == 5)
  }

  @Test("A concurrent game naming more of its teams in full claims the airing")
  func rivalClaimsAiring() {
    // "bruins"/"rangers" are shared nicknames, so UCLA Bruins vs Texas Rangers
    // token-matches an NHL Boston Bruins at New York Rangers airing.
    let weak = game("UCLA Bruins", "Texas Rangers", .ncaab)
    let real = game("New York Rangers", "Boston Bruins", .nhl)
    let a = airing("NESN", "Live NHL: Boston Bruins at New York Rangers")
    #expect(rank([a], for: weak).map(\.name) == ["NESN"])          // precondition: tokens hit
    #expect(rank([a], for: weak, among: [real]).isEmpty)
    #expect(rank([a], for: real, among: [weak]).map(\.name) == ["NESN"])
  }

  @Test("Coverage about the game (highlights) isn't the game")
  func highlightsExcluded() {
    let hits = rank([airing("NFL Network", "NFL Highlights: Packers v Carolina Panthers", live: false)],
                    for: packersPanthers)
    #expect(hits.isEmpty)
  }

  @Test("One team + league name + live ranks below both teams")
  func oneTeamWithLeague() {
    let hits = rank([
      airing("WBTV", "Live NFL Football from Bank of America Stadium: Carolina Panthers"),
      airing("Sky Sports NFL", "Live NFL: Green Bay Packers at Carolina Panthers"),
    ], for: packersPanthers)
    #expect(hits.map(\.name) == ["Sky Sports NFL", "WBTV"])
    #expect(hits.map(\.score) == [5, 3])
  }

  @Test("An airing that ends before kickoff + 10 min is excluded")
  func endsTooEarly() {
    let hits = rank([airing("Sky Sports NFL", "Live NFL: Green Bay Packers at Carolina Panthers",
                            from: -2 * 3600, to: 5 * 60)],
                    for: packersPanthers)
    #expect(hits.isEmpty)
  }

  @Test("Same score: full-power station before low-power repeater")
  func repeaterRanksLast() {
    let text = "Live NFL: Green Bay Packers at Carolina Panthers"
    let hits = rank([airing("K17HB-D", text), airing("KMCC-DT", text)], for: packersPanthers)
    #expect(hits.map(\.name) == ["KMCC-DT", "K17HB-D"])
  }

  @Test("A channel listed twice keeps its best score")
  func duplicateChannelKeepsBest() {
    let hits = rank([
      airing("WBTV", "Live NFL: Green Bay Packers at Carolina Panthers"),
      airing("WBTV", "Live NFL Football: Carolina Panthers", from: 3600),
    ], for: packersPanthers)
    #expect(hits.count == 1)
    #expect(hits.first?.score == 5)
  }

  // MARK: XMLTV reading

  private func collect(_ programmes: String) -> [SportsEPG.Airing] {
    let xml = """
      <?xml version="1.0" encoding="UTF-8"?>
      <tv>
      <channel id="c1"><display-name>NESN</display-name></channel>
      \(programmes)
      </tv>
      """
    let collector = XMLTVCollector(country: "US", window: Date.distantPast...Date.distantFuture)
    let parser = XMLParser(data: Data(xml.utf8))
    parser.delegate = collector
    parser.parse()
    return collector.airings
  }

  private func programme(_ title: String, desc: String = "",
                         start: String = "20261031015000 +0000", stop: String = "20261031045000 +0000") -> String {
    #"<programme channel="c1" start="\#(start)" stop="\#(stop)"><title>\#(title)</title><desc>\#(desc)</desc></programme>"#
  }

  @Test("'Team at Team' with a sport word is kept even without 'Live'")
  func keepsMatchupWithoutLive() throws {
    let a = try #require(collect(programme("Golden Knights at Bruins", desc: "NHL Hockey")).first)
    #expect(a.channel == "NESN")
    #expect(!a.isLive)
    #expect(a.text.contains(" golden knights at bruins "))
  }

  @Test("Non-sport and paid programming are dropped", arguments: [
    "Meet at the Park", "Live Paid Programming",
  ])
  func dropsNonSport(_ title: String) {
    #expect(collect(programme(title)).isEmpty)
  }

  @Test("'+0000' stamps get epg.pw's 8 h clock-skew correction; real offsets are taken as stated")
  func clockSkew() throws {
    let skewed = try #require(collect(programme("Live: Bruins vs Rangers")).first)
    #expect(skewed.start == ISO8601DateFormatter().date(from: "2026-10-30T17:50:00Z"))
    let stated = try #require(collect(programme("Live: Bruins vs Rangers",
                                                start: "20261030195000 -0400",
                                                stop: "20261030225000 -0400")).first)
    #expect(stated.start == ISO8601DateFormatter().date(from: "2026-10-30T23:50:00Z"))
  }
}
