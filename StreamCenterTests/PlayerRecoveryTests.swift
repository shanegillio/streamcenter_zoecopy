import Foundation
import Testing
@testable import StreamCenter

/// Recovery when a site's own player shows its error screen (StreamEast's
/// "This stream is not available right now.").
@Suite("Site player recovery")
struct PlayerRecoveryTests {
  private let game = "https://www.thestreameast.online/cfb/byu-cougars-vs-kansas-jayhawks"
  private var server1: URL { URL(string: game + "/1")! }
  private var server2: URL { URL(string: game + "/2")! }
  private let t0 = Date(timeIntervalSince1970: 1_000_000)

  @Test("A first dropout reloads the same server")
  func firstErrorReloads() {
    var r = PlayerRecovery()
    #expect(r.next(notStarted: false, current: server1, freeServers: [server1, server2], now: t0) == .reload)
  }

  @Test("A server that fails again gives way to the next free server")
  func repeatedErrorSwitches() {
    var r = PlayerRecovery()
    _ = r.next(notStarted: false, current: server1, freeServers: [server1, server2], now: t0)
    #expect(r.next(notStarted: false, current: server1, freeServers: [server1, server2],
                   now: t0 + 40) == .switchServer(server2))
  }

  @Test("With only one free server, repeated dropouts keep reloading it")
  func singleServerReloads() {
    var r = PlayerRecovery()
    _ = r.next(notStarted: false, current: server1, freeServers: [server1], now: t0)
    #expect(r.next(notStarted: false, current: server1, freeServers: [server1], now: t0 + 40) == .reload)
  }

  @Test("'Event has not started' gives up at once — retrying can't help")
  func notStartedGivesUp() {
    var r = PlayerRecovery()
    #expect(r.next(notStarted: true, current: server1, freeServers: [server1, server2], now: t0) == .giveUp)
  }

  @Test("A page that keeps failing gives up; old recoveries age out of the window")
  func capAndWindow() {
    var r = PlayerRecovery()
    for i in 0..<PlayerRecovery.maxRecoveries {
      #expect(r.next(notStarted: false, current: server1, freeServers: [server1],
                     now: t0 + Double(i) * 10) != .giveUp)
    }
    #expect(r.next(notStarted: false, current: server1, freeServers: [server1], now: t0 + 50) == .giveUp)
    // An hour-long game with a dropout every few minutes keeps recovering.
    #expect(r.next(notStarted: false, current: server1, freeServers: [server1],
                   now: t0 + PlayerRecovery.window + 60) == .reload)
  }

  @Test("Next server wraps around and never returns the current one", arguments: [
    ("/2", ["/1", "/2", "/3"], "/3"),
    ("/3", ["/1", "/2", "/3"], "/1"),
    ("/", ["/1"], "/1"),          // the game's base page isn't one of the tabs
    ("/1", ["/1"], nil),
    ("/1/", ["/1", "/2"], "/2"),  // trailing slash is the same page
  ] as [(String, [String], String?)])
  func serverAfter(_ current: String, _ servers: [String], _ expected: String?) {
    let url = { (s: String) in URL(string: self.game + s)! }
    #expect(PlayerRecovery.server(after: url(current), in: servers.map(url)) == expected.map(url))
  }
}
