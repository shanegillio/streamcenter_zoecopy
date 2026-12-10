import Foundation
import Testing
@testable import StreamCenter

/// Website game discovery without a WebView: JSON feeds, gateway/share-link
/// handling in `LinkHaystacks`, and the resolver's fuzzy fallback. Fixtures
/// under Fixtures/web are trimmed real pages captured 2026-11-21.
@Suite("Website game discovery")
struct WebsiteDiscoveryTests {

  private func game(_ home: String, _ away: String, league: SportLeague) -> Game {
    Game(id: "\(home)|\(away)", homeTeam: home, awayTeam: away, scheduledTime: nil,
         isLive: true, liveStatus: nil, pageURL: URL(string: "https://example.com")!, league: league)
  }

  private func link(_ href: String, _ text: String = "") -> ScrapedLink {
    ScrapedLink(href: href, text: text, status: "", containerClass: "")
  }

  // ppv.st's open feed names US games "Away at Home"; only " vs" names used
  // to be kept, so every NFL/college game was missed.
  @Test("ppv.st feed: fixtures named with ' at ' or ' vs. ' are kept with their embed URL")
  func ppvFeed() throws {
    let data = try Data(contentsOf: WebFixture.url("web-ppv-api-streams", ext: "json"))
    var links: [ScrapedLink] = []
    CustomStreamSource.extractGameLinksFromJSON(try JSONSerialization.jsonObject(with: data), into: &links)
    let byName = Dictionary(links.map { ($0.text, $0.href) }, uniquingKeysWith: { a, _ in a })
    #expect(byName["BYU Cougars at Kansas Jayhawks"] == "https://taifood-blog.asia/embed/cfb/2026-11-21/byu-ku")
    #expect(byName["Milwaukee Bucks vs. Philadelphia 76ers"] == "https://taifood-blog.asia/embed/nba/2026-11-21/mil-phi")
    #expect(byName["NFL Network"] == nil)

    let bills = game("Buffalo Bills", "Miami Dolphins", league: .nfl)
    let found = LinkHaystacks(links, base: URL(string: "https://ppv.st/")!)
      .firstURL(matching: GameTextMatcher(bills))
    #expect(found?.absoluteString == "https://taifood-blog.asia/embed/nfl/2026-11-22/mia-buf")
  }

  @Test("mybuffstreams homepage: the game's slugged link is found")
  func mybuffstreamsHome() throws {
    let html = try WebFixture.text("web-mybuffstreams-home", ext: "html")
    // What the scraper reports: each anchor's href and its title text.
    let re = try NSRegularExpression(pattern: #"<a\b[^>]*?(?:title="([^"]*)"[^>]*?)?href="([^"]+)""#)
    let links = re.matches(in: html, range: NSRange(html.startIndex..., in: html)).map { m in
      link(Range(m.range(at: 2), in: html).map { String(html[$0]) } ?? "",
           Range(m.range(at: 1), in: html).map { String(html[$0]) } ?? "")
    }
    let found = LinkHaystacks(links, base: URL(string: "https://mybuffstreams.plus/")!)
      .firstURL(matching: GameTextMatcher(game("Milwaukee Bucks", "Philadelphia 76ers", league: .nba)))
    #expect(found?.absoluteString == "https://mybuffstreams.plus/nba/philadelphia-76ers-milwaukee-bucks/1645992")
  }

  // StreamEast's only link naming the game can be the nav Login link:
  // login?return_to=…/connect.php?redirect=/nba/<game>/ — connect.php is a
  // gateway that bounces straight back, so it must not be the stored link.
  @Test("A nested login gateway resolves to the game page, not connect.php")
  func nestedGateway() {
    let login = "https://auth.streamea.st/login/?return_to=https%3A%2F%2Fv2.streameast.ga%2Fconnect.php"
      + "%3Fredirect%3D%252Fnba%252Flakers-vs-celtics-123%252F"
    let found = LinkHaystacks([link("/nba"), link(login, "Login")], base: URL(string: "https://v2.streameast.ga/")!)
      .firstURL(matching: GameTextMatcher(game("Los Angeles Lakers", "Boston Celtics", league: .nba)))
    #expect(found?.absoluteString == "https://v2.streameast.ga/nba/lakers-vs-celtics-123/")
  }

  @Test("Share links carrying both team slugs never win", arguments: [
    "https://www.facebook.com/sharer/sharer.php?u=https%3A%2F%2Fntv.cx%2Fwatch%2Flakers-vs-celtics",
    "https://share.example.net/share?url=https%3A%2F%2Fntv.cx%2Fwatch%2Flakers-vs-celtics",
  ])
  func shareLinks(_ sharer: String) {
    let game = "https://ntv.cx/watch/lakers-vs-celtics/stream"
    let found = LinkHaystacks([link(sharer), link(game)], base: URL(string: "https://ntv.cx/")!)
      .firstURL(matching: GameTextMatcher(self.game("Los Angeles Lakers", "Boston Celtics", league: .nba)))
    #expect(found?.absoluteString == game)
  }

  @Test("Fuzzy fallback: misspelled teams match; shared city words alone don't", arguments: [
    ("https://s.example/mlb/chicago-cubbs-vs-new-york-yankes", true),
    ("https://s.example/mlb/chicago-white-sox-vs-new-york-mets", false),
  ])
  func fuzzyMatch(_ href: String, _ expected: Bool) {
    let cubs = game("Chicago Cubs", "New York Yankees", league: .mlb)
    let found = GameURLResolver.fuzzyMatchGame(
      in: LinkHaystacks([link(href)], base: URL(string: "https://s.example/")!), game: cubs)
    #expect((found?.absoluteString == href) == expected)
    #expect(expected || found == nil)
  }
}

// MARK: - Fixture loading

private final class WebFixtureToken {}

/// Fixtures/web files: bundled (Xcode flattens synchronized-group resources),
/// else read from the source tree.
enum WebFixture {
  static func url(_ name: String, ext: String) throws -> URL {
    let bundle = Bundle(for: WebFixtureToken.self)
    for sub in [nil, "web", "Fixtures/web"] {
      if let url = bundle.url(forResource: name, withExtension: ext, subdirectory: sub) { return url }
    }
    let local = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
      .appendingPathComponent("Fixtures/web/\(name).\(ext)")
    guard FileManager.default.fileExists(atPath: local.path) else {
      throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: local.path])
    }
    return local
  }

  static func text(_ name: String, ext: String) throws -> String {
    try String(contentsOf: url(name, ext: ext), encoding: .utf8)
  }
}
