import Foundation
import Testing
@testable import StreamCenter

/// Channel-name matching between EPG guides, ESPN broadcaster names and
/// add-on channel lists. Expected values come from names seen live.
@Suite("Channel name matching")
struct ChannelNameTests {

  @Test("parse splits a country prefix and normalizes the name", arguments: [
    ("UK: TNT SPORT 1", "GB", "tnt sport 1"),
    ("US YES Network", "US", "yes network"),
    ("beIN Sports XTRA en Espanol (1080p)", nil, "bein sports xtra en espanol"),
    ("DE Sky Sport", nil, "de sky sport"),
  ] as [(String, String?, String)])
  func parse(_ raw: String, _ country: String?, _ key: String) {
    let p = ChannelName.parse(raw)
    #expect(p.country == country)
    #expect(p.key == key)
  }

  @Test("score: exact / extension / prefix, adjusted by country", arguments: [
    ("US YES Network", "Yes Network", "US", 4),
    ("UK: TNT SPORT 1", "Yes Network", "US", nil),
    ("US : MSG", "MSG Zone 1", "US", 2),
    ("FOX", "FOX Sports 1", "US", 1),
  ] as [(String, String, String, Int?)])
  func score(_ addon: String, _ epg: String, _ country: String, _ expected: Int?) {
    #expect(ChannelName.score(addonName: addon, epgName: epg, epgCountry: country) == expected)
  }

  @Test("Over-the-air call signs need a suffix", arguments: [
    ("KFMS-LD", true), ("XHCJH-TDT", true), ("WPLG-DT", true), ("K17HB-D", true),
    ("CBS", false), ("CNN", false), ("TUDN", false),
  ])
  func broadcastCallSign(_ name: String, _ expected: Bool) {
    #expect(ChannelName.isBroadcastCallSign(name) == expected)
  }

  @Test("Provider-numbered feeds vs ordinary numbered channels", arguments: [
    ("NBA League Pass 3", true), ("GAME 3", true), ("NHL Centre Ice HD 1", true),
    ("ESPN 2", false), ("MSG Zone 1", false), ("TSN 5", false),
  ])
  func providerNumberedFeed(_ name: String, _ expected: Bool) {
    #expect(ChannelName.isProviderNumberedFeed(name) == expected)
  }

  @Test("Station score for WSOC-DT", arguments: [
    ("NC | Charlotte | ABC WSOC", ["Charlotte"], 4),
    ("US ABC (WSOC)", [], 3),
    ("Tubi: WSOC Charlotte", ["Charlotte"], nil),
    ("Amazon US: WSOC Charlotte (ABC)", ["Charlotte"], 1),
  ] as [(String, [String], Int?)])
  func stationScore(_ addon: String, _ markets: [String], _ expected: Int?) {
    #expect(ChannelName.stationScore(addonName: addon, callSign: "WSOC-DT", markets: markets) == expected)
  }

  @Test("TV market for a team", arguments: [
    ("Charlotte Hornets", "Charlotte"),
    ("LA Clippers", "Los Angeles"),
    ("Portland Trail Blazers", "Portland"),
    ("Golden State Warriors", "San Francisco"),
    ("Indiana Pacers", "Indianapolis"),
    ("Lakers", nil),
  ] as [(String, String?)])
  func market(_ team: String, _ expected: String?) {
    #expect(ChannelName.market(forTeam: team) == expected)
  }

  @Test("ESPN broadcaster → add-on channel name", arguments: [
    ("NHL Net", "NHL Network"),
    ("DAZN (YES)", "YES Network"),
    ("MNMT", "Monumental Sports Network"),
    ("KFAA-TV", "KFAA-DT"),
    ("FDSN Detroit", "FanDuel Sports Detroit"),
    ("ESPN+", nil), ("Peacock", nil), ("Pelicans.com", nil), ("Scripps Sports", nil),
  ] as [(String, String?)])
  func channelForBroadcaster(_ raw: String, _ expected: String?) {
    #expect(ChannelName.channel(forBroadcaster: raw) == expected)
  }
}
