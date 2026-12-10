import Foundation

// MARK: - Scrape cache

/// 5 min cache of `WebViewScraper` results keyed by URL, shared by the guide's
/// refreshes and taps. Not every minute: a homepage load per site per minute
/// over hours is what gets the app rate-limited (StreamEast answers 429 /
/// Cloudflare 1015), after which games stop being found. Game links don't
/// change within minutes. Empty results aren't cached — a timeout or
/// Cloudflare challenge often clears on the next try.
private enum ScrapeCache {
  static let shared = TTLCache<URL, [ScrapedLink]>()
  static func set(_ links: [ScrapedLink], for url: URL) async {
    guard !links.isEmpty else { return }
    await shared.set(links, for: url, ttl: 300)
  }
}

// MARK: - URLClassifier

/// Shared auth/login URL classification + redirect-target unwrapping.
/// Many sites wrap a game deep-link in a login URL whose redirect param carries
/// the game slug — ppv.to: `/auth/login?to=/live/mlb/2026-06-07/sea-cle`;
/// StreamEast: `auth.streamea.st/sso-frame.php?redirect=%2Fmlb%2F<slug>`. Our
/// team-token matchers used to see both team tokens inside that redirect param
/// and treat the wrapper as the game itself, navigating straight into the auth
/// wall. These helpers let the discovery matcher (and, mirrored in the in-player
/// walk's JS) reject the bare wrapper and recover the inner game URL instead.
enum URLClassifier {
  static let authHostPrefixes = ["auth.", "login.", "signin.", "sso.", "accounts.", "id."]
  static let authPathFragments = ["/sso", "/signin", "/sign-in", "/login", "/log-in", "/auth", "/oauth"]
  /// Query-param names whose value is a post-login redirect target.
  static let redirectParams = ["to", "redirect", "redirect_uri", "redirect_url",
                               "return", "return_to", "returnurl", "next", "url",
                               "continue", "dest", "destination", "r"]

  static func isAuthURL(_ url: URL) -> Bool {
    let host = (url.host ?? "").lowercased()
    let path = url.path.lowercased()
    if authHostPrefixes.contains(where: { host.hasPrefix($0) }) { return true }
    if authPathFragments.contains(where: { path.contains($0) }) { return true }
    return false
  }

  /// If `url` is an auth URL carrying a redirect param that points at a
  /// non-auth path/URL, return that inner URL resolved against `base`. Else nil.
  static func unwrapRedirect(_ url: URL, base: URL?) -> URL? {
    guard isAuthURL(url),
          let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
          let items = comps.queryItems else { return nil }
    for name in redirectParams {
      guard let raw = items.first(where: { $0.name.lowercased() == name })?.value,
            !raw.isEmpty else { continue }
      if let inner = URL(string: raw, relativeTo: base ?? url)?.absoluteURL,
         !isAuthURL(inner) {
        return inner
      }
    }
    return nil
  }

  /// The redirect targets nested inside `url`, outermost first (≤3 levels):
  /// StreamEast's login link
  /// `auth.streamea.st/login/?return_to=…/connect.php?redirect=%2Fnba%2F<game>%2F`
  /// yields connect.php (itself a gateway that bounces straight back) and
  /// then the game page. Auth targets end the chain. Callers decide which hop
  /// is the game — the in-player walk's `_redirectInner` takes the innermost
  /// one naming both teams; `LinkHaystacks` does the same.
  static func redirectChain(_ url: URL, base: URL?) -> [URL] {
    var chain: [URL] = []
    var current = url
    while chain.count < 3,
          let items = URLComponents(url: current, resolvingAgainstBaseURL: false)?.queryItems,
          let inner = redirectParams.lazy.compactMap({ name in
            items.first(where: { $0.name.lowercased() == name })?.value
          }).compactMap({ URL(string: $0, relativeTo: base ?? current)?.absoluteURL }).first,
          inner.scheme == "http" || inner.scheme == "https", !isAuthURL(inner) {
      chain.append(inner)
      current = inner
    }
    return chain
  }

  /// Social-network hosts whose links are "share this" buttons, never a game.
  static let socialHosts = ["facebook.com", "fb.com", "twitter.com", "x.com", "t.me",
                            "telegram.me", "telegram.org", "wa.me", "whatsapp.com", "reddit.com",
                            "pinterest.com", "linkedin.com", "tumblr.com", "vk.com",
                            "instagram.com", "tiktok.com", "threads.net", "bsky.app", "line.me"]

  /// "Share this page" links — mirrors WalkShim's `_isShareLink`. ntv.cx's
  /// watch page links facebook.com/sharer/sharer.php?u=<this page>, which
  /// carries both team slugs and used to win the slug match. A link on a
  /// social host, or a cross-site share/intent/submit URL whose query embeds
  /// `site`'s host.
  static func isShareLink(_ url: URL, site: URL) -> Bool {
    let host = (url.host ?? "").lowercased()
    let siteHost = (site.host ?? "").lowercased()
    guard !host.isEmpty, host != siteHost else { return false }
    if socialHosts.contains(where: { host == $0 || host.hasSuffix("." + $0) }) { return true }
    let path = url.path.lowercased()
    guard ["share", "intent", "submit", "sendmessage", "bookmark"].contains(where: path.contains)
    else { return false }
    let query = ((url.query ?? "") + (url.fragment ?? "")).removingPercentEncoding ?? url.query ?? ""
    return !siteHost.isEmpty && query.lowercased().contains(siteHost)
  }
}

// MARK: - CustomStreamSource

/// A website aggregator. Its only job: given today's canonical games, return
/// a `gameID → matchedURL` map for the games this source's homepage (or, if
/// the homepage lists none, one of its "matches/live/schedule" sections)
/// links to. Matching is `GameTextMatcher` — team-specific alias tokens,
/// including abbreviations for abbreviation-routed sites.
struct CustomStreamSource: StreamSource {
  let name: String
  let baseURL: URL

  var id: String { baseURL.host ?? baseURL.absoluteString }

  /// When the homepage matches nothing, follows up to 2 section links in case
  /// games live on a subpage (e.g. ntv.cx whose homepage is a server-selector;
  /// games are at /matches/kobra).
  func matchedGameURLs(amongCanonical games: [Game]) async -> [String: URL] {
    let rootLinks = await scrapeLinks()
    guard !rootLinks.isEmpty else { return [:] }

    let matchers = games.map { ($0.id, GameTextMatcher($0)) }
    func match(_ haystacks: LinkHaystacks) -> [String: URL] {
      var out: [String: URL] = [:]
      for (id, matcher) in matchers {
        if let url = haystacks.firstURL(matching: matcher) { out[id] = url }
      }
      return out
    }

    let matches = match(LinkHaystacks(rootLinks, base: baseURL))
    guard matches.isEmpty else { return matches }

    // Runs only when the homepage was genuinely empty of game links — no
    // extra latency for sites that work normally.
    let sections = Array(sectionURLs(in: rootLinks).prefix(2))
    guard !sections.isEmpty else { return matches }
    let extra = await withTaskGroup(of: [ScrapedLink].self) { group in
      for url in sections {
        group.addTask { await Self.scrape(url, timeout: 10) }
      }
      var out: [ScrapedLink] = []
      for await batch in group { out.append(contentsOf: batch) }
      return out
    }
    return match(LinkHaystacks(rootLinks + extra, base: baseURL))
  }

  /// Returns same-domain links from `rootLinks` whose path or text contains
  /// a "matches/live/schedule/fixtures" keyword — these are candidate
  /// game-listing subpages when the homepage itself has no game links.
  private func sectionURLs(in rootLinks: [ScrapedLink]) -> [URL] {
    let keywords = ["matches", "live", "schedule", "fixtures", "streams"]
    var seen = Set<String>()
    var result: [URL] = []
    for link in rootLinks {
      guard !link.href.isEmpty, link.href != "/" else { continue }
      let hay = link.href.lowercased() + " " + link.text.lowercased()
      guard keywords.contains(where: { hay.contains($0) }) else { continue }
      // Same site — or the same name on the stand-in mirror (HostFallback).
      guard let url = URL(string: link.href, relativeTo: baseURL)?.absoluteURL,
            let host = url.host, let own = baseURL.host,
            host == own || HostFallback.hostPrefix(of: host) == HostFallback.hostPrefix(of: own)
      else { continue }
      guard seen.insert(url.absoluteString).inserted else { continue }
      result.append(url)
    }
    return result
  }

  // MARK: Scraping

  /// Loads the source's baseURL in a WKWebView and extracts anchor links.
  /// Also fetches any JSON API endpoints the page's JS called during load
  /// (captured by WebViewScraper's XHR shim) and extracts game-like entries
  /// from their responses — this picks up SPA sources like ppv.to whose
  /// game data arrives via XHR rather than being present in the initial HTML.
  /// A host that fails DNS is retried on sibling TLDs via `HostFallback` for
  /// this scrape only — the saved URL stays as the user entered it. Cached via
  /// `ScrapeCache`, so the listing refresh and a tap right after (through
  /// `GameURLResolver`) share one scrape.
  func scrapeLinks(timeout: TimeInterval = 15) async -> [ScrapedLink] {
    if let cached = await ScrapeCache.shared.get(baseURL) { return cached }
    let sid = id
    var result = await Self.scrapeWithDiagnostic(baseURL, timeout: timeout)
    var mirror: URL?
    if Self.indicatesUnresolvedHost(result.diagnostic),
       let fallback = await HostFallback.shared.tryVariants(of: baseURL) {
      mirror = fallback
      result = await Self.scrapeWithDiagnostic(fallback, timeout: timeout)
    }

    var pageLinks = result.links
    if let mirror {
      // Relative hrefs belong to the mirror; callers resolve against the
      // saved (unreachable) baseURL.
      pageLinks = pageLinks.map { link in
        let href = URL(string: link.href, relativeTo: mirror)?.absoluteString ?? link.href
        return ScrapedLink(href: href, text: link.text, status: link.status,
                           containerClass: link.containerClass)
      }
    }
    var apiURLs = result.diagnostic.observedAPIUrls
    // An SPA shell whose feed the scrape didn't see (relative/late fetches):
    // try the conventional `/api/streams` once (ppv.st serves its schedule at
    // api.ppv.st/api/streams).
    if apiURLs.isEmpty, pageLinks.count < 10 {
      apiURLs = Self.conventionalFeedURLs(for: mirror ?? baseURL)
    }
    let apiLinks = await Self.fetchAPILinks(from: apiURLs)
    // Feed entries first: they carry the player embed itself, while the
    // page's own link to the same game is often an app route (ppv.st's
    // `/live/...` is login-gated and bounces to `/`).
    let allLinks = apiLinks + pageLinks
    await ScrapeCache.set(allLinks, for: baseURL)
    if let mirror { await ScrapeCache.set(allLinks, for: mirror) }
    let diagnostic = result.diagnostic
    await MainActor.run {
      SourceRegistry.shared.recordScrape(diagnostic, links: allLinks, for: sid)
    }
    return allLinks
  }

  /// Plain cached scrape of any page (section/sub-pages): links only, no API
  /// follow-up, no diagnostics, no host fallback.
  static func scrape(_ url: URL, timeout: TimeInterval) async -> [ScrapedLink] {
    if let cached = await ScrapeCache.shared.get(url) { return cached }
    let links = await scrapeWithDiagnostic(url, timeout: timeout).links
    await ScrapeCache.set(links, for: url)
    return links
  }

  private static func scrapeWithDiagnostic(
    _ url: URL, timeout: TimeInterval
  ) async -> (links: [ScrapedLink], diagnostic: ScrapeDiagnostic) {
    let scraper = await MainActor.run { WebViewScraper() }
    return await scraper.scrapeWithDiagnostic(url: url, timeout: timeout)
  }

  /// JSON feed responses (and failures), 60 s per URL — the listing refresh
  /// and a tap right after share one request, and sites that ask clients not
  /// to poll more than once a minute (ppv.st) aren't hammered.
  private static let feedCache = TTLCache<URL, [ScrapedLink]>()

  /// `<root>/api/streams` and `api.<site>/api/streams`.
  private static func conventionalFeedURLs(for root: URL) -> [URL] {
    guard let host = root.host else { return [] }
    let site = host.split(separator: ".").suffix(2).joined(separator: ".")
    return ["\(root.scheme ?? "https")://\(host)/api/streams", "https://api.\(site)/api/streams"]
      .compactMap(URL.init(string:))
  }

  /// Fetches up to 5 of the API URLs observed during the WebViewScraper run —
  /// likeliest feeds first — parses their JSON, and extracts game-like entries
  /// (see `extractGameLinksFromJSON`). Works for any SPA that loads game data
  /// via a JSON API — no site-specific code.
  private static func fetchAPILinks(from apiURLs: [URL]) async -> [ScrapedLink] {
    let feedWords = ["api", "stream", "match", "event", "game", "schedule", "live", "json"]
    let ranked = apiURLs.enumerated().sorted { a, b in
      let fa = feedWords.contains(where: a.element.absoluteString.lowercased().contains)
      let fb = feedWords.contains(where: b.element.absoluteString.lowercased().contains)
      return fa != fb ? fa : a.offset < b.offset
    }.map(\.element)
    let batches = await Array(ranked.prefix(5)).concurrentMap { url -> [ScrapedLink] in
      if let cached = await feedCache.get(url) { return cached }
      var links: [ScrapedLink] = []
      if let (data, _) = await HTTP.get(url, headers: ["User-Agent": HTTP.safariUserAgent,
                                                       "Accept": "application/json"], timeout: 10),
         let json = try? JSONSerialization.jsonObject(with: data) {
        extractGameLinksFromJSON(json, into: &links)
      }
      await feedCache.set(links, for: url, ttl: 60)
      return links
    }
    return Array(batches.joined())
  }

  /// Separators between two sides of a fixture: "A vs B", "A vs. B", "A v B",
  /// "A @ B", "A at B" (ppv.st writes US games "BYU Cougars at Kansas
  /// Jayhawks"). Loose on purpose — `GameTextMatcher` decides the teams.
  private static let fixtureSeparators = [" vs", " v ", " @ ", " at "]

  /// Recursively walks any JSON value looking for objects whose "name" (or
  /// similar) names a fixture and that have an HTTP URL field. The player
  /// embed (`iframe`/`embed`) is preferred: the attempt loads it directly.
  /// Depth-first so nested arrays (e.g. ppv.st's categories→streams) are
  /// fully traversed.
  static func extractGameLinksFromJSON(_ value: Any, into results: inout [ScrapedLink]) {
    if let array = value as? [Any] {
      for item in array { extractGameLinksFromJSON(item, into: &results) }
    } else if let dict = value as? [String: Any] {
      let nameKeys = ["name", "title", "game", "event", "match"]
      let urlKeys  = ["iframe", "embed", "embed_url", "url", "href", "stream_url",
                      "link", "source", "video_url", "stream"]
      if let name = nameKeys.compactMap({ dict[$0] as? String }).first,
         fixtureSeparators.contains(where: name.lowercased().contains),
         let url = urlKeys.compactMap({ dict[$0] as? String }).first(where: { $0.hasPrefix("http") }) {
        // Don't store an auth/login wrapper as a game link — unwrap it
        // to the inner game URL, or skip it entirely if it's a bare auth URL.
        var stored: String? = url
        if let parsed = URL(string: url) {
          if let inner = URLClassifier.unwrapRedirect(parsed, base: nil) {
            stored = inner.absoluteString
          } else if URLClassifier.isAuthURL(parsed) {
            stored = nil
          }
        }
        if let stored {
          results.append(ScrapedLink(href: stored, text: name, status: "", containerClass: ""))
        }
      }
      for val in dict.values { extractGameLinksFromJSON(val, into: &results) }
    }
  }

  /// Only an unresolvable/unreachable host justifies probing (and persisting)
  /// a sibling TLD. A Cloudflare page, timeout or TLS error means the host
  /// exists, and a "working" variant could be a squatted lookalike.
  private static func indicatesUnresolvedHost(_ d: ScrapeDiagnostic) -> Bool {
    guard d.reason == .provisionalError || d.reason == .navError,
          let code = d.urlErrorCode else { return false }
    return [NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed,
            NSURLErrorCannotConnectToHost].contains(code)
  }
}

// MARK: - Link haystacks

/// A scrape's links resolved and normalized once, so every game's matcher can
/// scan them without re-normalizing per game.
struct LinkHaystacks {
  struct Entry {
    /// The URL we'd store/navigate to: an auth/login wrapper carrying a
    /// redirect param is unwrapped to its inner game URL; links that are bare
    /// auth URLs never become entries. Team tokens hiding in a login URL's
    /// `?to=`/`?redirect=` param must not masquerade as the game deep-link.
    let url: URL
    /// Padded, normalized `url` — the slug is the strongest signal.
    let hrefKey: String
    /// Padded, normalized link text.
    let textKey: String
    /// Redirect targets nested in `url` (connect.php?redirect=<game>),
    /// innermost first, with their padded keys. When one names the game, it
    /// is the link — never the gateway wrapping it.
    let nested: [(url: URL, key: String)]
  }

  let entries: [Entry]

  init(_ links: [ScrapedLink], base: URL) {
    entries = links.compactMap { link in
      guard let url = URL(string: link.href, relativeTo: base)?.absoluteURL,
            !URLClassifier.isShareLink(url, site: base) else { return nil }
      let effective: URL
      if let inner = URLClassifier.unwrapRedirect(url, base: base) {
        effective = inner
      } else if URLClassifier.isAuthURL(url) {
        return nil
      } else {
        effective = url
      }
      return Entry(url: effective,
                   hrefKey: Self.key(effective.absoluteString),
                   textKey: Self.key(link.text),
                   nested: URLClassifier.redirectChain(effective, base: base).reversed()
                     .map { ($0, Self.key($0.absoluteString)) })
    }
  }

  private static func key(_ s: String) -> String { " " + TeamAliasIndex.normalizeForMatch(s) + " " }

  /// First link whose URL names the game, else first whose text does —
  /// slugs (`/mlb/houston-astros-detroit-tigers/123`, ppv.to's
  /// `/live/mlb/2026-06-07/wsh-ari`) beat spammy anchor text. A gateway
  /// link resolves to the innermost redirect target naming the game.
  func firstURL(matching matcher: GameTextMatcher) -> URL? {
    for e in entries where matcher.matches(e.hrefKey) {
      return e.nested.first(where: { matcher.matches($0.key) })?.url ?? e.url
    }
    return entries.first(where: { matcher.matches($0.textKey) })?.url
  }
}
