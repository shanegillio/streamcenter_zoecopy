import Foundation
import Testing
@testable import StreamCenter

/// Whip-around channels (NFL RedZone, MLB Big Inning, ESPN Goal Line).
@Suite("Whip-around channels")
struct WhipAroundTests {
  private let cal = WhipAround.etCalendar
  /// Sunday 2026-11-22, ET.
  private func sunday(_ hour: Int, _ minute: Int = 0) -> Date {
    cal.date(from: DateComponents(year: 2026, month: 11, day: 22, hour: hour, minute: minute))!
  }
  private func event(_ id: String, _ kickoff: Date, live: Bool = false, done: Bool = false) -> ESPNScoreboardService.ESPNEvent {
    .init(id: id, homeTeam: "H\(id)", awayTeam: "A\(id)", isEvent: false, scheduledDate: kickoff,
          isLive: live, isCompleted: done, liveStatus: nil, broadcasters: [])
  }
  private var sundaySlate: [ESPNScoreboardService.ESPNEvent] {
    [event("1", sunday(9, 30)),                       // London morning game: not RedZone
     event("2", sunday(13)), event("3", sunday(13)),
     event("4", sunday(16, 25)),
     event("5", sunday(20, 20))]                      // Sunday night: not RedZone
  }

  @Test("RedZone runs from the 1 PM kickoff to the end of the last 4 PM-window game")
  func redZoneWindow() throws {
    let rz = try #require(WhipAround.games(for: .nfl, events: sundaySlate, now: sunday(11)).first)
    #expect(rz.homeTeam == "NFL RedZone" && rz.broadcasters == ["NFL RedZone"])
    #expect(rz.scheduledTime == sunday(13))
    #expect(rz.scheduledEnd == sunday(16, 25).addingTimeInterval(210 * 60))
    #expect(!rz.isLive)                                 // 11 AM: upcoming
    #expect(rz.liveStatus == "3 games")
  }

  @Test("RedZone stays live between windows, and is gone once its games are over")
  func redZoneLiveUntilLastGame() {
    // 3:45 PM: the 1 PM games are over, the 4:25 hasn't started — still on.
    var slate = sundaySlate
    slate[1] = event("2", sunday(13), done: true)
    slate[2] = event("3", sunday(13), done: true)
    let between = WhipAround.games(for: .nfl, events: slate, now: sunday(15, 45))
    #expect(between.first?.isLive == true)
    // Every covered game final (SNF still to come): no RedZone.
    slate[3] = event("4", sunday(16, 25), done: true)
    #expect(WhipAround.games(for: .nfl, events: slate, now: sunday(20)).isEmpty)
  }

  @Test("No RedZone on a day without a Sunday-afternoon slate", arguments: [
    [20],          // only Sunday night
    [13],          // a single afternoon game: nothing to whip around
  ])
  func noRedZone(_ hours: [Int]) {
    let events = hours.enumerated().map { event("\($0.offset)", sunday($0.element)) }
    #expect(WhipAround.games(for: .nfl, events: events, now: sunday(12)).isEmpty)
  }

  @Test("Guide: the whip-around gets its own labeled row, first in its league, never packed with games")
  func ownRowFirst() throws {
    let rz = try #require(WhipAround.games(for: .nfl, events: sundaySlate, now: sunday(14)).first)
    let snf = Game(id: "snf", homeTeam: "Chiefs", awayTeam: "Bills", scheduledTime: sunday(20, 20),
                   isLive: false, liveStatus: nil, pageURL: URL(string: "https://e.com")!, league: .nfl)
    let early = Game(id: "early", homeTeam: "Lions", awayTeam: "Bears", scheduledTime: sunday(13),
                     isLive: true, liveStatus: nil, pageURL: URL(string: "https://e.com")!, league: .nfl)
    let rows = TVGuideLayout.channels(live: [early, rz], upcoming: [snf], now: sunday(14), rank: { _ in 0 })
    #expect(rows.first?.label == "NFL RZ")
    #expect(rows.first?.games.map(\.id) == [rz.id])
    #expect(!rows.dropFirst().contains { $0.games.contains { $0.whipAround != nil } })
  }
}
