import Foundation
import Testing
@testable import StreamCenter

/// Recovering a catalog entry's teams and start time from wherever the
/// add-on hid them.
@Suite("Stremio catalog text recovery")
struct StremioMetaTextTests {

  private static func utc(_ iso: String) -> Date? { ISO8601DateFormatter().date(from: iso) }

  @Test("Start times in add-on formats (zone-less = UTC)", arguments: [
    ("2026-10-30 12:45+AM", "2026-10-30T00:45:00Z"),
    ("Oct 30, 2026 06:00 PM", "2026-10-30T18:00:00Z"),
    ("30 Oct 2026 · 22:00", "2026-10-30T22:00:00Z"),
    ("Date: 2026-10-30 (UTC) / Time: 15:00", "2026-10-30T15:00:00Z"),
    ("2026-13-01", nil),
  ] as [(String, String?)])
  func parseDate(_ raw: String, _ expected: String?) {
    #expect(StremioMetaText.parseDate(raw) == expected.flatMap(Self.utc))
  }

  private func indexed(_ fields: [String: Any]) throws -> IndexedStremioMeta {
    var obj: [String: Any] = ["id": "plain-id", "type": "tv", "name": "Live"]
    obj.merge(fields) { $1 }
    let data = try JSONSerialization.data(withJSONObject: obj)
    return IndexedStremioMeta(try JSONDecoder().decode(StremioMeta.self, from: data))
  }

  @Test("Poster query values name the teams; host/path words don't count")
  func posterQuery() throws {
    let m = try indexed([
      "name": "Ligue 1",
      "poster": "https://img.sofascore.example/api/card/?teamA=Le+Havre&teamB=Paris+Saint-Germain&logo=https://x.example/a.png",
    ])
    #expect(m.paddedText.contains(" le havre "))
    #expect(m.paddedText.contains(" paris saint germain "))
    for hostWord in [" img ", " sofascore ", " api ", " card "] {
      #expect(!m.paddedText.contains(hostWord), "\(hostWord)")
    }
  }

  @Test("Poster filename slug names the teams")
  func posterFilename() throws {
    let m = try indexed(["name": "NBA", "poster": "https://cdn.example/posters/villarreal-vs-espanyol_ab12.png"])
    #expect(m.paddedText.contains(" villarreal "))
    #expect(m.paddedText.contains(" espanyol "))
  }

  @Test("Base64 chunk of a poster filename is decoded, glued ids split off")
  func posterBase64Chunk() throws {
    let chunk = Data("Ligue 1-Lille-vs-Lens1793338609461".utf8).base64EncodedString()
    let m = try indexed(["name": "Ligue 1", "poster": "https://cdn.example/p/pro_\(chunk)_9f8e7d.png"])
    #expect(m.paddedText.contains(" lille "))
    #expect(m.paddedText.contains(" lens "))
  }

  @Test("cnc: base64-JSON ids carry the teams and start time")
  func base64JSONID() throws {
    let json = #"{"teamA":"Le Havre","teamB":"Lens","startTime":"2026-10-30T15:00:00Z"}"#
    let m = try indexed(["id": "cnc:" + Data(json.utf8).base64EncodedString(), "name": "Ligue 1"])
    #expect(m.paddedText.contains(" le havre "))
    #expect(m.paddedText.contains(" lens "))
    #expect(m.start == Self.utc("2026-10-30T15:00:00Z"))
  }
}
