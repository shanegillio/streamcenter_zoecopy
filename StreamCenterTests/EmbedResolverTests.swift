import Foundation
import Testing
@testable import StreamCenter

/// Plain-HTTP game-page resolution: which server links are tried and which
/// stream URLs are read out of page HTML. No network: only HTML parsing.
@Suite("Embed resolver page parsing")
struct EmbedResolverTests {

  private static let page = URL(string: "https://site.example/nba/game-123")!

  @Test("Alternate server links", arguments: [
    (#"<a href="/nba/game-123/2">Free Server 2</a>"#, "https://site.example/nba/game-123/2"),
    (#"<a href="?server=3"><span>Stream</span> 3</a>"#, "https://site.example/nba/game-123?server=3"),
    (#"<a href="/nba/game-123/4">Promo Stream</a>"#, "https://site.example/nba/game-123/4"),
    (#"<a href="/nba/game-123/5">Premium Server</a>"#, nil),
    (#"<a href="/nba/game-123/6">HD Server 2</a>"#, "https://site.example/nba/game-123/6"),
    (#"<a class="stream-alt-item stream-alt-item-pro" href="/nba/game-123/6">Free Server 2</a>"#, nil),
    (#"<a href="/nba/game-123/7">VIP Stream</a>"#, nil),
    (#"<a href="https://other.example/nba/game-123/2">Server 2</a>"#, nil),
    (#"<a href="/nba/other-game">Server 2</a>"#, nil),
    (#"<a href="/nba/game-123/chat">Chat</a>"#, nil),
  ] as [(String, String?)])
  func alternateServer(_ html: String, _ expected: String?) {
    let found = EmbedResolver.alternateServers(in: html, page: Self.page).map(\.url.absoluteString)
    #expect(found == (expected.map { [$0] } ?? []))
  }

  @Test("Server labels are kept as listed (tags stripped)")
  func serverLabel() {
    let html = #"<a href="?server=3"><span>Stream</span>   3</a>"#
    #expect(EmbedResolver.alternateServers(in: html, page: Self.page).map(\.label) == ["Stream 3"])
  }

  // StreamEast (2026-11-21): every server on this game is paid — marked by
  // the `stream-alt-item-pro` class, labelled only "HD <channel>".
  @Test("StreamEast's -pro servers are skipped")
  func streamEastProServers() throws {
    let html = try WebFixture.text("web-streameast-game", ext: "html")
    let page = URL(string: "https://v2.streameast.ga/soccer/west-ham-united-e371-vs-preston-north-end-e394/")!
    #expect(EmbedResolver.alternateServers(in: html, page: page).isEmpty)
  }

  @Test("mybuffstreams: the game page's player iframe is the gooz embed")
  func mybuffstreamsPlayerFrame() throws {
    let html = try WebFixture.text("web-mybuffstreams-game", ext: "html")
    let page = URL(string: "https://mybuffstreams.plus/premier-league/chelsea-leeds-united/1479897")!
    #expect(EmbedResolver.iframes(in: html, base: page).map(\.absoluteString)
            == ["https://gooz.aapmains.net/new-stream-embed/60599"])
  }

  @Test("JS-only server buttons become sibling embed URLs; premium ones are skipped")
  func serverButtons() throws {
    let html = try WebFixture.text("web-mybuffstreams-game", ext: "html") + """
      <div id="streams">
        <div id="stream-btn-60599" class="btn m-2 bb-btn" onclick="window.changeStream(60599)">Server1</div>
        <div id="stream-btn-60608" class="btn m-2 bb-btn" onclick="window.changeStream(60608)">Server2</div>
        <div id="stream-btn-60610" class="btn m-2 bb-btn premium" onclick="window.changeStream(60610)">Server3</div>
      </div>
      """
    let page = URL(string: "https://mybuffstreams.plus/premier-league/chelsea-leeds-united/1479897")!
    let servers = EmbedResolver.alternateServers(in: html, page: page)
    #expect(servers.map(\.url.absoluteString) == ["https://gooz.aapmains.net/new-stream-embed/60608"])
    #expect(servers.map(\.label) == ["Server2"])
  }

  @Test("mybuffstreams' gooz embed yields its load-playlist URL (SOURCE const and atob)")
  func goozEmbedPlaylist() throws {
    let html = try WebFixture.text("web-gooz-embed", ext: "html")
    let page = URL(string: "https://gooz.aapmains.net/new-stream-embed/60599")!
    #expect(EmbedResolver.streamURLs(in: html, base: page).map(\.absoluteString)
            == ["https://chatgpt.hereisman.net/playlist/60599/load-playlist-multi"])
  }

  @Test("Stream URLs are unescaped, entity-decoded and de-duplicated; non-HLS ignored")
  func streamURLs() {
    let html = #"""
      <script>var streamUrls = ["https:\/\/cdn.x\/a.m3u8?t=1&e=2", "https://cdn.x/a.m3u8?t=1&e=2"];</script>
      <source src="https://cdn.y/b.m3u8?a=1&amp;b=2" type="application/x-mpegURL">
      <video src="https://cdn.z/clip.mp4"></video>
      """#
    let urls = EmbedResolver.streamURLs(in: html, base: Self.page).map(\.absoluteString)
    #expect(urls == ["https://cdn.x/a.m3u8?t=1&e=2", "https://cdn.y/b.m3u8?a=1&b=2"])
  }

  @Test("Config values: protocol-relative, base64 and extensionless playlist URLs; assets ignored")
  func configValues() {
    // "https://cdn.b/hls/live" base64-encoded.
    let html = #"""
      <script>
        player.setup({ file: "//cdn.a/live/stream", poster: "//cdn.a/p.jpg" });
        var hls = window.atob('aHR0cHM6Ly9jZG4uYi9obHMvbGl2ZQ==');
        var lib = { src: "https://cdn.c/player.js" };
      </script>
      """#
    let urls = EmbedResolver.streamURLs(in: html, base: Self.page).map(\.absoluteString)
    #expect(urls == ["https://cdn.a/live/stream", "https://cdn.b/hls/live"])
  }

  @Test("A DRM embed contributes no streams even if it lists HLS URLs")
  func drmPageYieldsNothing() async {
    let html = #"""
      <script>jwplayer().setup({file: "https://cdn.x/a.m3u8", drm: {clearkey: {keyId: "k", key: "v"}}});</script>
      """#
    let found = await EmbedResolver.streams(in: html, pageURL: Self.page, via: "Default server",
                                            depth: 0, deadline: .distantFuture)
    #expect(found.isEmpty)
  }

  @Test("A paywalled player (data-state=gate) contributes no streams")
  func gatedPlayerYieldsNothing() async {
    let html = #"""
      <div class="se-player" id="se-player-root" data-state="gate"></div>
      <script>var src = "https://cdn.x/a.m3u8";</script>
      """#
    let found = await EmbedResolver.streams(in: html, pageURL: Self.page, via: "Default server",
                                            depth: 0, deadline: .distantFuture)
    #expect(found.isEmpty)
  }

  @Test("A plain page's HLS URLs become candidates with the frame's full URL as referer")
  func plainPageYieldsCandidates() async {
    let html = #"<script>var src = "https://cdn.x/a.m3u8";</script>"#
    let found = await EmbedResolver.streams(in: html, pageURL: Self.page, via: "Default server",
                                            depth: 0, deadline: .distantFuture)
    #expect(found.map(\.url.absoluteString) == ["https://cdn.x/a.m3u8"])
    #expect(found.first?.headers["Referer"] == "https://site.example/nba/game-123")
    #expect(found.first?.headers["Origin"] == "https://site.example")
  }
}
