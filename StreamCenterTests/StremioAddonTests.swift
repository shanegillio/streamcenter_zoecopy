import Foundation
import Testing
@testable import StreamCenter

@Suite("Stremio add-on streams and endpoints")
struct StremioAddonTests {

  // MARK: StremioStream

  private func stream(_ json: String) throws -> StremioStream {
    try JSONDecoder().decode(StremioStream.self, from: Data(json.utf8))
  }

  @Test("Decodes url, labels and proxy request headers")
  func decodesStream() throws {
    let s = try stream("""
      {"url":"https://cdn.example/live/1.m3u8","name":"Server A","title":"1080p",
       "behaviorHints":{"proxyHeaders":{"request":{"Referer":"https://site.example/"}}}}
      """)
    #expect(s.url?.absoluteString == "https://cdn.example/live/1.m3u8")
    #expect(s.label == "Server A — 1080p")
    #expect(s.requestHeaders == ["Referer": "https://site.example/"])
    #expect(s.isPlayable)
  }

  @Test("Torrent-style entries without a url aren't playable")
  func noURLNotPlayable() throws {
    let s = try stream(#"{"infoHash":"abc","name":"Torrent"}"#)
    #expect(s.url == nil)
    #expect(!s.isPlayable)
  }

  @Test("Stand-in 'no streams' URLs are placeholders", arguments: [
    ("https://mf.example/static/exceptions/no_streams_live.mp4", true),
    ("https://no_link.m3u8", true),
    ("https://cdn.example/live/stream.m3u8", false),
  ])
  func placeholder(_ url: String, _ expected: Bool) throws {
    let u = try #require(URL(string: url))
    #expect(StremioStream.isPlaceholder(u) == expected)
    #expect(try stream(#"{"url":"\#(url)"}"#).isPlayable == !expected)
  }

  @Test("Setup prompts are recognized and not playable", arguments: [
    #"{"url":"https://cdn.example/a.m3u8","name":"Sports","title":"Please reinstall the addon"}"#,
    #"{"url":"https://sports.highfly.to/configure","name":"Sports"}"#,
  ])
  func setupPrompt(_ json: String) throws {
    let s = try stream(json)
    #expect(s.isSetupPrompt)
    #expect(!s.isPlayable)
  }

  @Test("Raw .ts gets an .m3u8 twin keeping endpoint and headers; .m3u8 has none")
  func hlsAlternate() throws {
    var ts = try stream("""
      {"url":"http://iptv.example/live/u/p/123.ts","name":"TUDN",
       "behaviorHints":{"proxyHeaders":{"request":{"User-Agent":"VLC"}}}}
      """)
    let endpoint = try #require(URL(string: "https://addon.example/stream/tv/mf1.json"))
    ts.endpoint = endpoint
    let twin = try #require(ts.hlsAlternate)
    #expect(twin.url?.absoluteString == "http://iptv.example/live/u/p/123.m3u8")
    #expect(twin.endpoint == endpoint)
    #expect(twin.requestHeaders == ["User-Agent": "VLC"])
    #expect(twin.name == "TUDN")

    #expect(try stream(#"{"url":"https://cdn.example/a.m3u8"}"#).hlsAlternate == nil)
  }

  // MARK: Preflight

  @Test("Encryption AVPlayer can't decrypt", arguments: [
    ("#EXTM3U\n#EXT-X-KEY:METHOD=SAMPLE-AES-CTR,URI=\"skd://k\"\nseg.ts", true),
    ("#EXTM3U\n#EXT-X-SESSION-KEY:METHOD=SAMPLE-AES,KEYFORMAT=\"com.widevine\",URI=\"data:x\"\n", true),
    ("#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI=\"https://k.example/key\"\nseg.ts", false),
    ("#EXTM3U\n#EXTINF:6,widevine promo\nseg.ts", false),
  ])
  func unsupportedEncryption(_ playlist: String, _ expected: Bool) {
    #expect(StremioStreamPreflight.usesUnsupportedEncryption(playlist) == expected)
  }

  @Test("MPEG-TS sniffing: sync byte at 0, 188 and 376")
  func mpegTS() {
    var ts = Data(repeating: 0, count: 400)
    ts[0] = 0x47; ts[188] = 0x47; ts[376] = 0x47
    #expect(StremioStreamPreflight.isMPEGTS(ts))

    var short = Data(repeating: 0, count: 376)
    short[0] = 0x47; short[188] = 0x47
    #expect(!StremioStreamPreflight.isMPEGTS(short))

    let html = Data(("<html><body>" + String(repeating: "x", count: 400) + "</body></html>").utf8)
    #expect(!StremioStreamPreflight.isMPEGTS(html))
  }

  // MARK: Add-on URLs

  @Test("Pasted add-on URLs normalize to the base", arguments: [
    ("stremio://a.example/%7B%22k%22%3A1%7D/manifest.json", "https://a.example/%7B%22k%22%3A1%7D"),
    ("https://h/p/manifest.json?x=1#f", "https://h/p"),
    ("h.example/", "https://h.example"),
  ])
  func normalizedBaseURL(_ raw: String, _ expected: String) {
    #expect(StremioAddonSource.normalizedBaseURL(from: raw)?.absoluteString == expected)
  }

  @MainActor
  @Test("Stream ids with '/' and ':' stay one path component and round-trip")
  func streamURLEncodesID() throws {
    let base = try #require(URL(string: "https://a.example/cfg"))
    let source = StremioAddonSource(name: "A", baseURL: base)
    let url = source.streamURL(type: "tv", id: "cnc:ab/cd")
    #expect(url.absoluteString == "https://a.example/cfg/stream/tv/cnc%3Aab%2Fcd.json")
    #expect(source.isStreamEndpoint(url))
    #expect(AddonLearning.entryID(url) == "cnc:ab/cd")
  }

  @Test("Recognizes pasted Stremio add-on URLs", arguments: [
    ("stremio://addon.example/cfg/manifest.json", true),
    ("https://addon.example/cfg/manifest.json?v=2", true),
    ("  manifest.json ", true),
    ("https://streameast.example/", false),
    ("https://site.example/manifest.json.html", false),
    ("", false),
  ])
  func looksLikeStremioAddon(_ s: String, _ expected: Bool) {
    #expect(AnyStreamSource.looksLikeStremioAddon(s) == expected)
  }

  // MARK: Catalog matching

  private func meta(_ name: String, start: String? = nil) throws -> IndexedStremioMeta {
    var obj: [String: Any] = ["id": "x:\(UUID().uuidString)", "type": "tv", "name": name]
    if let start { obj["eventStart"] = start }
    let data = try JSONSerialization.data(withJSONObject: obj)
    return IndexedStremioMeta(try JSONDecoder().decode(StremioMeta.self, from: data))
  }

  @Test("Catalog style: events when ≥1/5 of entries look like events", arguments: [
    (0, 0, StremioAddonSource.CatalogStyle.channels),
    (1, 4, .events),
    (1, 5, .channels),
  ])
  func classify(_ events: Int, _ channels: Int, _ expected: StremioAddonSource.CatalogStyle) throws {
    let entries = try (0..<events).map { try meta("Team \($0) vs Other \($0)") }
      + (0..<channels).map { try meta("UK: Sky Sports \($0)") }
    #expect(StremioAddonSource.CatalogStyle.classify(entries) == expected)
  }

  @Test("Entry matches only within 18 h of a known kickoff", arguments: [
    (17.0, true, true),
    (19.0, true, false),
    (19.0, false, true),
  ])
  func startSkew(_ hoursApart: Double, _ timeIsKnown: Bool, _ expected: Bool) throws {
    let kickoff = Date(timeIntervalSince1970: 1_793_000_000)
    let game = Game(id: "g", homeTeam: "Boston Celtics", awayTeam: "New York Knicks",
                    scheduledTime: kickoff, timeIsKnown: timeIsKnown, isLive: false, liveStatus: nil,
                    pageURL: URL(string: "https://espn.example/g")!, league: .nba)
    let start = ISO8601DateFormatter().string(from: kickoff.addingTimeInterval(hoursApart * 3600))
    let entry = try meta("Boston Celtics vs New York Knicks", start: start)
    #expect(entry.start != nil)
    #expect(StremioAddonSource.entry(entry, matches: game) == expected)
  }
}

/// Device report, 2026-11-23: CNCVerse kept "matching" NBA games in progress to
/// a "starting soon" clip (PlayFy, video.twimg.com) — a complete playlist.
@Suite("Live games skip finite clips")
struct FiniteClipTests {
  @Test("A complete or on-demand playlist is finite; a live one isn't", arguments: [
    ("#EXTM3U\n#EXT-X-TARGETDURATION:4\n#EXTINF:4.0,\nseg1.ts\n#EXTINF:4.0,\nseg2.ts\n#EXT-X-ENDLIST\n", true),
    ("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD\n#EXTINF:6.0,\na.ts\n", true),
    ("#EXTM3U\n#EXT-X-TARGETDURATION:6\n#EXT-X-MEDIA-SEQUENCE:40912\n#EXTINF:6.0,\nlive40912.ts\n#EXTINF:6.0,\nlive40913.ts\n", false),
    ("#EXTM3U\n#EXT-X-PLAYLIST-TYPE:EVENT\n#EXTINF:6.0,\na.ts\n", false),
  ])
  func finite(_ playlist: String, _ expected: Bool) {
    #expect(StremioStreamPreflight.isFinite(playlist) == expected)
  }
}
