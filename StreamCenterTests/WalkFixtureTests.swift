import Foundation
import Testing
import WebKit
@testable import StreamCenter

/// Replays recorded (or reconstructed) source pages through the REAL injected
/// walk script and checks which link it would follow next. A rule change that
/// fixes one site but breaks another shows up here instead of in the field.
///
/// Adding a fixture: in Debug Mode tap "Save page" (tray icon) in the player's
/// top strip, copy the JSON from the app's Documents/fixtures folder into
/// StreamCenterTests/Fixtures, and set `expectedNextHop` to the URL the walk
/// SHOULD pick ("" = nothing). Unlabeled fixtures are skipped.
@MainActor
@Suite("Walk link choice on fixture pages", .serialized)
struct WalkFixtureTests {

  @Test("Walk picks the expected next hop", arguments: FixtureLibrary.labeledNames)
  func nextHop(_ name: String) async throws {
    let fixture = try #require(FixtureLibrary.named(name))
    let expected = try #require(fixture.expectedNextHop)
    let harness = WalkHarness()
    try await harness.load(fixture)
    let picked = try await harness.eval("window.__sc_debug.nextHop()")
    #expect(picked == expected, "\(name): \(fixture.notes ?? "")")
  }

  // Simulator, 2026-11-21: StreamEast's hls.js player never started in our
  // WebView (played in 5 s in Safari). Our XHR hook redefined
  // onreadystatechange per request and never handed the page's handler to the
  // real XHR, so hls.js never saw its playlist arrive and gave up at 60 s.
  @Test("A page's XHR readystatechange handler still reaches the real XHR")
  func xhrHandlerReachesNative() async throws {
    let fixture = try #require(FixtureLibrary.named("ads-only-no-game"))
    let harness = WalkHarness()
    try await harness.load(fixture)
    let js = """
      (function(){
        var x = new XMLHttpRequest();
        x.open('GET', '/playlist.m3u8');
        var called = false;
        var fn = function(){ called = true; };
        x.onreadystatechange = fn;
        var nativeGet = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'onreadystatechange').get;
        var installed = nativeGet.call(x);
        if (typeof installed === 'function') installed.call(x);
        return String(called && x.onreadystatechange === fn);
      })()
      """
    #expect(try await harness.eval(js) == "true")
  }

  // Simulator, 2026-11-21: URLs lifted from inline JSON kept "\u0026", which
  // new URL() turned into %5Cu0026 — the probe fetched a dead URL and called a
  // live stream not-live.
  @Test("Captured URLs are JSON-unescaped before use", arguments: [
    (#"https://candyshop.st/live3/F188/index.m3u8?t=abc\u0026e=123"#,
     "https://candyshop.st/live3/F188/index.m3u8?t=abc&e=123"),
    (#"https:\/\/cdn.example\/hls\/index.m3u8"#, "https://cdn.example/hls/index.m3u8"),
    ("https://cdn.example/a/index.m3u8?x=1&y=2", "https://cdn.example/a/index.m3u8?x=1&y=2"),
  ])
  func capturedURLUnescaped(_ raw: String, _ expected: String) async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("ads-only-no-game")))
    let arg = String(data: try JSONEncoder().encode(raw), encoding: .utf8)!
    #expect(try await harness.eval("window.__sc_debug.capturedURL(\(arg))") == expected)
  }

  @Test("Recovery's server list is the game's free tabs: not paid ones, not this page")
  func freeServers() async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-free-server-tabs")))
    #expect(try await harness.eval("JSON.stringify(window.__sc_freeServers())")
            == #"["https://www.thestreameast.online/cfb/byu-cougars-vs-kansas-jayhawks/1"]"#)
  }

  @Test("The site player's error screen is recognized; paused or script text isn't", arguments: [
    ("<div id=p><div>This stream is not available right now.</div><button>Try again</button></div>",
     "This stream is not available right now."),
    ("<div id=p><div>Event has not started yet.</div></div>", "Event has not started yet."),
    ("<div id=p style='display:none'><div>This stream is not available right now.</div></div>", ""),
    ("<div id=p><span>Stream 2 · Free</span></div>", ""),
  ])
  func playerErrorScreen(_ html: String, _ expected: String) async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-free-server-tabs")))
    let arg = String(data: try JSONEncoder().encode(html), encoding: .utf8)!
    _ = try await harness.eval("document.body.insertAdjacentHTML('beforeend', \(arg)); ''")
    #expect(try await harness.eval("window.__sc_debug.playerErrorText()") == expected)
    // The hook native calls on returning to the channel sees the same screen.
    #expect(try await harness.eval("window.__sc_playerErrorText()") == expected)
  }

  // Simulator, 2026-11-21: Syracuse–Boston College always failed on
  // StreamEast — the homepage renders only the first games per sport; the rest
  // sit in a "Load more" button's data until pressed.
  @Test("A Load more control whose data lists the game is pressed; one that doesn't isn't")
  func loadMoreForHiddenGame() async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-home-load-more")))
    #expect(try await harness.eval("window.__sc_debug.loadMore()") == "Load more CFB games")
    // After the batch loads, the site rewrites the list to what's still
    // hidden. Home and away now appear only in DIFFERENT entries ("amherst
    // college" is not Boston College), so there's nothing to press.
    let rest = #"["bridgewater state (ma) vs amherst college cfb", "syracuse orange - pittsburgh panthers cfb"]"#
    let arg = String(data: try JSONEncoder().encode(rest), encoding: .utf8)!
    _ = try await harness.eval("document.querySelector('.m-show-more').setAttribute('data-search-q', \(arg)); ''")
    #expect(try await harness.eval("window.__sc_debug.loadMore()") == "")
  }

  // Simulator, 2026-11-21 (Bucks–76ers on StreamEast): the page played a
  // clearkey-encrypted NBA.com stream; we committed its URL to AVPlayer, which
  // has no key (-12906), and tore down the page's working player.
  @Test("A page decrypting its media (EME 'encrypted') is flagged as DRM")
  func drmPlaybackFlagged() async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-free-server-tabs")))
    #expect(try await harness.eval("String(window.__sc_debug.drmReported())") == "false")
    _ = try await harness.eval("""
      var v = document.createElement('video'); document.body.appendChild(v);
      v.dispatchEvent(new Event('encrypted')); ''
      """)
    #expect(try await harness.eval("String(window.__sc_debug.drmReported())") == "true")
  }

  // Same session: StreamEast's "NBA" nav pill and its "Go ad-free" promo lead
  // to /buy-premium/; following either stranded the attempt on the paywall.
  @Test("Paywall links are never followed; the site's own pages still are", arguments: [
    ("https://v2.streameast.ga/buy-premium/", false),
    ("/buy-premium/?from=stream&redirect=%2Fnba%2Fmilwaukee-bucks-vs-philadelphia-76ers-3%2F", false),
    ("/nba-streams/", true),
    ("/cfb/byu-cougars-vs-kansas-jayhawks/", true),
  ])
  func paywallLinksRejected(_ href: String, _ ok: Bool) async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-free-server-tabs")))
    #expect(try await harness.eval("String(window.__sc_debug.navHrefOK('\(href)'))") == String(ok))
  }

  @Test("A paywalled player with only paid servers is premium-only — until a free server is listed")
  func premiumOnly() async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-premium-only")))
    #expect(try await harness.eval("String(window.__sc_debug.premiumOnly())") == "true")
    // Same paywalled page, plus one free server: the walk switches to it instead.
    _ = try await harness.eval("""
      document.querySelector('.stream-alt-list').insertAdjacentHTML('beforeend',
        '<a class="stream-alt-item" href="/soccer/west-ham-united-vs-preston-north-end/3">Free Server 3</a>'); ''
      """)
    #expect(try await harness.eval("String(window.__sc_debug.premiumOnly())") == "false")
  }

  // Device, 2026-11-21: StreamEast played as its whole web page with the
  // site's own controls. The takeover leaves only the video, filling the view.
  @Test("Video takeover pins the video over the view and hides the rest of the page")
  func videoTakeover() async throws {
    let harness = WalkHarness()
    try await harness.load(try #require(FixtureLibrary.named("streameast-free-server-tabs")))
    _ = try await harness.eval("""
      var w = document.createElement('div'); w.style.transform = 'scale(1)';
      w.innerHTML = '<video controls width="320" height="180"></video>'; document.body.appendChild(w); ''
      """)
    #expect(try await harness.eval("String(\(StreamWebView.Coordinator.focusJS(selector: "video")))") == "true")
    let state = try await harness.eval("""
      (function(){
        var v = document.querySelector('video'), cs = getComputedStyle(v), r = v.getBoundingClientRect();
        return [cs.visibility, cs.position, v.controls, Math.round(r.width) === innerWidth,
                getComputedStyle(document.querySelector('h1')).visibility].join(',');
      })()
      """)
    #expect(state == "visible,fixed,false,true,hidden")
  }

  @Test("Share links are never usable hops")
  func shareLinksRejected() async throws {
    let fixture = try #require(FixtureLibrary.named("ntv-watch-page-share-links"))
    let harness = WalkHarness()
    try await harness.load(fixture)
    let shares = [
      "https://www.facebook.com/sharer/sharer.php?u=https%3A%2F%2Fntv.cx%2Fwatch%2Fkobra%2Findiana-fever-vs-las-vegas-aces-2610972",
      "https://twitter.com/intent/tweet?url=https%3A%2F%2Fntv.cx%2Fwatch%2Fkobra%2Findiana-fever-vs-las-vegas-aces-2610972",
      "https://api.whatsapp.com/send?text=https%3A%2F%2Fntv.cx%2Fwatch%2Fkobra%2Findiana-fever-vs-las-vegas-aces-2610972",
    ]
    for s in shares {
      #expect(try await harness.eval("String(window.__sc_debug.isShareLink('\(s)'))") == "true", "\(s)")
    }
    // An embed that passes the current page as a referrer is NOT a share link.
    let embed = "https://player.example/embed?ref=https://ntv.cx/watch/kobra/indiana-fever-vs-las-vegas-aces-2610972"
    #expect(try await harness.eval("String(window.__sc_debug.isShareLink('\(embed)'))") == "false")
  }
}

// MARK: - Fixture loading

private final class BundleToken {}

enum FixtureLibrary {
  static var all: [PageFixture] {
    let bundle = Bundle(for: BundleToken.self)
    let urls = (bundle.urls(forResourcesWithExtension: "json", subdirectory: nil) ?? [])
      + (bundle.urls(forResourcesWithExtension: "json", subdirectory: "Fixtures") ?? [])
    var seen = Set<String>()
    return urls
      .compactMap { try? PageFixtureStore.decode(Data(contentsOf: $0)) }
      .filter { seen.insert($0.name).inserted }
      .sorted { $0.name < $1.name }
  }
  static var labeledNames: [String] { all.filter { $0.expectedNextHop != nil }.map(\.name) }
  static func named(_ name: String) -> PageFixture? { all.first { $0.name == name } }
}

// MARK: - WebView harness

/// Loads a fixture's HTML at its original URL (so `location` matches the real
/// site) with the production target-game + walk scripts injected. The walk is
/// halted (`__sc_stopWalk`) so nothing is clicked or navigated, and a strict
/// CSP stops the page's own scripts and any network fetches — only our
/// injected scripts run, making the result deterministic.
@MainActor
final class WalkHarness: NSObject, WKNavigationDelegate {
  enum HarnessError: Error { case badFixtureURL, loadFailed(String) }

  private var webView: WKWebView?
  private var loadContinuation: CheckedContinuation<Void, Error>?

  func load(_ fixture: PageFixture) async throws {
    guard let url = URL(string: fixture.url) else { throw HarnessError.badFixtureURL }
    let config = WKWebViewConfiguration()
    let scripts = config.userContentController
    scripts.addUserScript(WKUserScript(
      source: "window.__sc_testHarness = true; window.__sc_stopWalk = true;",
      injectionTime: .atDocumentStart, forMainFrameOnly: true))
    let game = Game(
      id: fixture.name, homeTeam: fixture.home, awayTeam: fixture.away,
      scheduledTime: nil, isLive: true, liveStatus: nil, pageURL: url,
      league: SportLeague(rawValue: fixture.league) ?? .mlb)
    scripts.addUserScript(WKUserScript(
      source: StreamWebView.slugConfigJS(for: game),
      injectionTime: .atDocumentStart, forMainFrameOnly: true))
    scripts.addUserScript(WKUserScript(
      source: StreamWebView.autoPlayAndInterceptJS,
      injectionTime: .atDocumentStart, forMainFrameOnly: true))

    // Phone-sized, so layout and visibility checks behave as in the app.
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
    webView.navigationDelegate = self
    self.webView = webView
    let csp = #"<meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">"#
    try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
      loadContinuation = c
      webView.loadHTMLString(csp + fixture.html, baseURL: url)
    }
  }

  func eval(_ js: String) async throws -> String {
    guard let webView else { return "" }
    let result = try await webView.evaluateJavaScript(js)
    return (result as? String) ?? String(describing: result ?? "")
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    loadContinuation?.resume()
    loadContinuation = nil
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    loadContinuation?.resume(throwing: HarnessError.loadFailed(error.localizedDescription))
    loadContinuation = nil
  }

  func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
               withError error: Error) {
    loadContinuation?.resume(throwing: HarnessError.loadFailed(error.localizedDescription))
    loadContinuation = nil
  }
}
