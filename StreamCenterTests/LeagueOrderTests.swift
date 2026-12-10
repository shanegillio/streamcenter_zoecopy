import Foundation
import Testing
@testable import StreamCenter

/// The user's league order (Settings → Leagues) and how the guide follows it.
@Suite("League order")
struct LeagueOrderTests {
  private let all: [SportLeague] = [.nba, .nfl, .mlb, .premierLeague, .ufc]

  @Test("First run: old favorite leagues lead, the rest follow by popularity")
  func firstRunSeedsFromFavorites() {
    let r = LeaguePreferences.resolve(storedOrder: nil, storedHidden: nil,
                                      legacyFavorites: ["ufc", "premierLeague"], all: all)
    let byPopularity = all.sorted { $0.popularityRank < $1.popularityRank }
    #expect(Array(r.order.prefix(2)) == byPopularity.filter { [.ufc, .premierLeague].contains($0) })
    #expect(Array(r.order.dropFirst(2)) == byPopularity.filter { ![.ufc, .premierLeague].contains($0) })
    #expect(r.hidden.isEmpty)
  }

  @Test("Saved order and hidden list are kept; unknown names dropped; new leagues appended")
  func savedOrderSurvivesAppChanges() {
    let r = LeaguePreferences.resolve(
      storedOrder: ["mlb", "retiredLeague", "nba", "mlb"], storedHidden: ["nfl"],
      legacyFavorites: ["ufc"], all: all)
    #expect(Array(r.order.prefix(2)) == [.mlb, .nba])
    #expect(Set(r.order.dropFirst(2)) == [.premierLeague, .ufc])  // added since the save
    #expect(r.hidden == [.nfl])
    #expect(!r.order.contains(.nfl))
  }

  @Test("Hide, show and move persist and keep each league in exactly one list")
  func editing() throws {
    let suite = "LeagueOrderTests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(["nba", "nfl", "mlb"], forKey: "leagues_order")

    let prefs = LeaguePreferences(defaults: defaults)
    let start = prefs.order
    prefs.hide(.nfl)
    #expect(prefs.isHidden(.nfl) && !prefs.order.contains(.nfl))
    prefs.move(fromOffsets: [1], toOffset: 0)              // mlb above nba
    #expect(Array(prefs.order.prefix(2)) == [.mlb, .nba])
    prefs.show(.nfl)
    #expect(prefs.order.last == .nfl && prefs.hidden.isEmpty)
    #expect(Set(prefs.order) == Set(start))

    let reloaded = LeaguePreferences(defaults: defaults)    // relaunch
    #expect(reloaded.order == prefs.order && reloaded.hidden == prefs.hidden)
  }

  @Test("Drag-and-drop and onMove offsets land a league where it was dropped", arguments: [
    // (moved, dropped before, expected order) from [nba, nfl, mlb, nhl]
    (["nhl"], "nba", ["nhl", "nba", "nfl", "mlb"]),
    (["nba"], nil, ["nfl", "mlb", "nhl", "nba"]),               // to the very end
    (["nfl", "mlb"], "nba", ["nfl", "mlb", "nba", "nhl"]),
  ] as [([String], String?, [String])])
  func dropBefore(_ moved: [String], _ target: String?, _ expected: [String]) throws {
    let prefs = try freshPrefs(["nba", "nfl", "mlb", "nhl"])
    prefs.move(moved.compactMap(SportLeague.init(rawValue:)), before: target.flatMap(SportLeague.init(rawValue:)))
    // The other leagues are appended after these four; compare these only.
    #expect(prefs.order.map(\.rawValue).filter(expected.contains) == expected)
  }

  @Test("onMove offsets index the order before the move (dragging down)")
  func onMoveDown() throws {
    let prefs = try freshPrefs(["nba", "nfl", "mlb", "nhl"])
    prefs.move(fromOffsets: [0], toOffset: 3)              // NBA dropped below MLB
    #expect(Array(prefs.order.prefix(4)) == [.nfl, .mlb, .nba, .nhl])
  }

  private func freshPrefs(_ order: [String]) throws -> LeaguePreferences {
    let defaults = try #require(UserDefaults(suiteName: "LeagueOrderTests.\(UUID().uuidString)"))
    defaults.set(order, forKey: "leagues_order")
    return LeaguePreferences(defaults: defaults)
  }

  @Test("Guide: leagues with a live game first, then upcoming — each in the user's order")
  func guideRowOrder() {
    let now = Date()
    func game(_ league: SportLeague, live: Bool, startsIn minutes: Double) -> Game {
      Game(id: "\(league.rawValue)-\(minutes)", homeTeam: "\(league.rawValue) A", awayTeam: "\(league.rawValue) B",
           scheduledTime: now.addingTimeInterval(minutes * 60), isLive: live, liveStatus: nil,
           pageURL: URL(string: "https://example.com")!, league: league)
    }
    let order: [SportLeague] = [.nfl, .mlb, .nba, .premierLeague]
    let rank = { (l: SportLeague) in order.firstIndex(of: l) ?? order.count }
    let live = [game(.nba, live: true, startsIn: -30), game(.premierLeague, live: true, startsIn: -60)]
    // MLB starts sooner than NFL, but the user ranks NFL higher.
    let upcoming = [game(.mlb, live: false, startsIn: 30), game(.nfl, live: false, startsIn: 120)]
    let rows = TVGuideLayout.channels(live: live, upcoming: upcoming, now: now, rank: rank)
    #expect(rows.map(\.league) == [.nba, .premierLeague, .nfl, .mlb])
  }
}

/// Guide refreshes against sources (every minute).
@Suite("Source match carry-over")
struct SourceMatchCarryOverTests {
  private let t0 = Date(timeIntervalSince1970: 1_000_000)
  private let link = ["espn|1": URL(string: "https://site.example/nba/a-vs-b")!]

  @Test("An empty refresh keeps the source's recent matches; fresh results and stale memories don't")
  func carryOver() {
    // Rate-limited / throttled refresh: last good matches stand in.
    #expect(HomeView.carryOverMatches([:], previous: (t0, link), now: t0 + 300) == link)
    // Real results always win.
    let fresh = ["espn|2": URL(string: "https://site.example/nhl/c-vs-d")!]
    #expect(HomeView.carryOverMatches(fresh, previous: (t0, link), now: t0 + 300) == fresh)
    // Too old to trust: the games may have gone.
    #expect(HomeView.carryOverMatches([:], previous: (t0, link), now: t0 + HomeView.matchCarryOver + 1).isEmpty)
    #expect(HomeView.carryOverMatches([:], previous: nil, now: t0).isEmpty)
  }
}
