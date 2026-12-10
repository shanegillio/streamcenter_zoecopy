import Foundation

/// Finds a game page's playable streams with plain HTTP — no WebView — by
/// following its player iframes and reading stream URLs out of their HTML.
///
/// Why: aggregator game pages bury the real stream several frames deep and
/// often offer several servers, only some of which work in WebKit/AVPlayer.
/// StreamEast was the first case (2026-11-02):
///   game page ─ iframe → embedme.st/play/game-<id>.php
///             ─ iframe → xstream.st/livetv.php?stream=tv<id>
///             ─ JW Player with `const streamUrls = [ …6 m3u8 URLs… ]`
/// Its default "Free Server 1" was a ClearKey-DRM embed WebKit can't play, and
/// of xstream's six URLs the first three had dead (504) segments. mybuffstreams
/// (2026-11-21) is the other shape: game page ─ iframe → gooz…/new-stream-embed/<id>
/// whose player config is `const SOURCE = "https:\/\/…/playlist/<id>/load-playlist"`
/// (no `.m3u8` anywhere), with sibling servers only reachable through
/// `onclick="changeStream(<id>)"` buttons. So playlists are recognized by
/// content (`#EXTM3U`), not extension, and every candidate's segments must
/// actually download before it's returned.
enum EmbedResolver {
  struct Candidate: Sendable {
    let url: URL
    /// Headers the page's player would send (Referer/Origin of the frame that
    /// listed the stream — CDNs gate on them).
    let headers: [String: String]
    /// Human-readable path, e.g. "Free Server 2 › xstream.st".
    let via: String
  }

  /// Frames that are never the player: auth, chat, social, ads, analytics.
  private static let ignoredFrameHints = [
    "about:", "javascript:", "sso-frame", "auth.", "/login", "chat", "comments", "disqus",
    "facebook.com", "twitter.com", "google", "doubleclick", "recaptcha", "turnstile",
    "adservice", "adsystem", "adnxs", "histats", "analytics", "/ads/", "banner",
  ]
  /// Player configs the player can't decrypt — skip that frame's own streams.
  private static let drmHints = ["clearkey", "widevine", "playready", "com.widevine", "drmtoday"]
  /// Labels of server links worth trying ("Free Server 2", "Stream 3", "Mirror").
  private static let serverWords = ["server", "stream", "mirror", "link", "source", "option"]
  /// Labels of servers that need an account. Whole words only, so "Promo
  /// Stream" isn't taken for a "pro" server. Not "HD": StreamEast marks its
  /// paid HD servers by class (`stream-alt-item-pro`), and free "HD Server 2"
  /// links exist elsewhere.
  private static let premiumWords: Set<String> = ["premium", "vip", "pro"]
  /// At most this many of a page's iframes are followed (in parallel).
  private static let maxFrames = 4

  /// Working stream candidates for `page`, best first: the page's own player,
  /// then its alternate servers in listed order. Resolution and verification
  /// both stop at `budget`; whatever verified by then is returned.
  static func candidates(forGamePage page: URL, budget: TimeInterval = 10) async -> [Candidate] {
    let deadline = Date().addingTimeInterval(budget)
    let found = VerifiedCandidates()
    let work = Task {
      guard let html = await fetch(page, referer: rootURL(page), deadline: deadline) else { return }
      let servers: [(url: URL, label: String)] = [(page, "Default server")]
        + alternateServers(in: html, page: page).prefix(5)
      // Servers resolve and verify in parallel; ranks keep listed order.
      _ = await Array(servers.indices).concurrentMap { i -> Void in
        let server = servers[i]
        let body = i == 0 ? html : await fetch(server.url, referer: page, deadline: deadline)
        guard let body else { return }
        let streams = await streams(in: body, pageURL: server.url, via: server.label,
                                    depth: 0, deadline: deadline)
        _ = await Array(streams.prefix(8).enumerated()).concurrentMap { item -> Void in
          guard await isPlayable(item.element, deadline: deadline) else { return }
          await found.add(item.element, rank: i * 100 + item.offset)
        }
      }
    }
    _ = await work.value(waitingUpTo: budget)
    work.cancel()
    return await found.ordered()
  }

  private actor VerifiedCandidates {
    private var items: [(rank: Int, candidate: Candidate)] = []
    func add(_ c: Candidate, rank: Int) { items.append((rank, c)) }
    func ordered() -> [Candidate] {
      var seen = Set<String>()
      return items.sorted { $0.rank < $1.rank }.map(\.candidate)
        .filter { seen.insert($0.url.absoluteString).inserted }
    }
  }

  // MARK: Servers

  private static let anchorRegex = try? NSRegularExpression(
    pattern: #"<a\b([^>]*)>(.*?)</a>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
  private static let hrefRegex = try? NSRegularExpression(
    pattern: #"\bhref\s*=\s*["']([^"']+)["']"#, options: .caseInsensitive)
  private static let classRegex = try? NSRegularExpression(
    pattern: #"\bclass\s*=\s*["']([^"']*)["']"#, options: .caseInsensitive)
  /// An element whose attributes switch the player in JS: mybuffstreams'
  /// `<div id="stream-btn-60608" onclick="window.changeStream(60608)">Server1</div>`.
  private static let streamButtonRegex = try? NSRegularExpression(
    pattern: #"<(\w+)\b([^>]*(?:changeStream\s*\(|stream-btn-)[^>]*)>(.*?)</\1>"#,
    options: [.caseInsensitive, .dotMatchesLineSeparators])
  private static let streamButtonIDRegex = try? NSRegularExpression(
    pattern: #"(?:changeStream\s*\(\s*["']?|stream-btn-)(\d+)"#, options: .caseInsensitive)

  /// Other servers for this game, in listed order:
  /// - same-site links whose path extends the game page's ("/nba/<game>/2")
  ///   or that carry a server/stream query, labelled like a server;
  /// - JS-only server buttons (`changeStream(<id>)`), turned into embed URLs
  ///   by swapping the id at the end of the page's player iframe src.
  /// Premium servers (a `-pro`/premium/vip class, or such a label) are skipped.
  static func alternateServers(in html: String, page: URL) -> [(url: URL, label: String)] {
    var out: [(url: URL, label: String)] = []
    var seen = Set([page.absoluteString])
    let basePath = page.path.hasSuffix("/") ? page.path : page.path + "/"
    for m in matches(anchorRegex, in: html) {
      guard let attrs = group(1, of: m, in: html), let inner = group(2, of: m, in: html),
            let href = firstGroup(hrefRegex, in: attrs),
            let url = URL(string: decodeEntities(href), relativeTo: page)?.absoluteURL,
            url.host == page.host else { continue }
      let label = plainText(inner)
      let query = (url.query ?? "").lowercased()
      let pathExtends = url.path.hasPrefix(basePath) && url.path.count > basePath.count
      guard pathExtends || query.contains("server") || query.contains("stream"),
            serverWords.contains(where: label.lowercased().contains),
            !isPremium(attrs: attrs, label: label),
            seen.insert(url.absoluteString).inserted else { continue }
      out.append((url, label.isEmpty ? url.lastPathComponent : label))
    }
    if let player = iframes(in: html, base: page).first {
      seen.insert(player.absoluteString)  // the default server already plays it
      for m in matches(streamButtonRegex, in: html) {
        guard let attrs = group(2, of: m, in: html), let inner = group(3, of: m, in: html),
              let id = firstGroup(streamButtonIDRegex, in: attrs),
              let url = siblingEmbed(of: player, id: id),
              !isPremium(attrs: attrs, label: plainText(inner)),
              seen.insert(url.absoluteString).inserted else { continue }
        let label = plainText(inner)
        out.append((url, label.isEmpty ? "Server \(id)" : label))
      }
    }
    return out
  }

  /// `player` with its trailing numeric id (path `…/123` or query `…=123`,
  /// possibly empty before the game starts) replaced by `id`.
  private static func siblingEmbed(of player: URL, id: String) -> URL? {
    let s = player.absoluteString
    guard player.path.count > 1,
          let r = s.range(of: #"[/=]\d*$"#, options: .regularExpression) else { return nil }
    return URL(string: String(s[..<r.lowerBound]) + s[r].prefix(1) + id)
  }

  private static func isPremium(attrs: String, label: String) -> Bool {
    let classes = (firstGroup(classRegex, in: attrs) ?? "").lowercased()
      .split(whereSeparator: \.isWhitespace)
    if classes.contains(where: { $0 == "pro" || $0.hasSuffix("-pro") || $0.contains("premium") || $0.contains("vip") }) {
      return true
    }
    let words = label.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    return !premiumWords.isDisjoint(with: words)
  }

  // MARK: Frames

  /// Streams listed in `html` itself, plus those found by following its
  /// player iframes (up to 3 levels, in parallel), each tagged with the
  /// headers its frame would send. A frame whose player config is DRM'd
  /// contributes none of its own URLs but its iframes are still followed; a
  /// paywalled player (`data-state="gate"`) contributes nothing.
  static func streams(in html: String, pageURL: URL, via: String, depth: Int,
                      deadline: Date) async -> [Candidate] {
    if html.range(of: #"data-state\s*=\s*["']gate["']"#, options: .regularExpression) != nil { return [] }
    let scripts = scriptText(in: html).lowercased()
    var out = drmHints.contains(where: scripts.contains) ? [] : streamURLs(in: html, base: pageURL).map {
      Candidate(url: $0, headers: headers(referer: pageURL), via: via)
    }
    guard depth < 3, Date() < deadline else { return out }
    let frames = Array(iframes(in: html, base: pageURL).prefix(maxFrames))
    let nested = await frames.concurrentMap { frame -> [Candidate] in
      guard let body = await fetch(frame, referer: pageURL, deadline: deadline) else { return [] }
      return await streams(in: body, pageURL: frame, via: "\(via) › \(frame.host ?? "")",
                           depth: depth + 1, deadline: deadline)
    }
    out += nested.joined()
    return out
  }

  private static let iframeRegex = try? NSRegularExpression(
    pattern: #"<iframe\b[^>]*?\bsrc\s*=\s*["']([^"']*)["']"#, options: .caseInsensitive)

  /// The page's player iframes, in order (tags may span lines).
  static func iframes(in html: String, base: URL) -> [URL] {
    var seen = Set<String>()
    return matches(iframeRegex, in: html).compactMap { m -> URL? in
      guard let raw = group(1, of: m, in: html) else { return nil }
      let src = decodeEntities(raw)
      guard !src.isEmpty, !ignoredFrameHints.contains(where: src.lowercased().contains),
            let url = URL(string: src, relativeTo: base)?.absoluteURL,
            url.scheme == "https" || url.scheme == "http",
            seen.insert(url.absoluteString).inserted else { return nil }
      return url
    }
  }

  // MARK: Stream URLs

  private static let m3u8Regex = try? NSRegularExpression(
    pattern: #"(?:https?:)?(?:\\?/){2}[^"'`\s<>()]+?\.m3u8(?:[^"'`\s<>()]*)"#)
  /// A string literal assigned to a player-config key: `const SOURCE = "…"`,
  /// `file: '…'`, `"hls":"…"`, `streamUrl = "…"`.
  private static let configValueRegex = try? NSRegularExpression(
    pattern: #"\b(?:source|file|src|hls|hlsurl|playlist|streamurls?|stream_url)["']?\s*[:=]\s*["'`]([^"'`\s]+)["'`]"#,
    options: .caseInsensitive)
  private static let atobRegex = try? NSRegularExpression(
    pattern: #"atob\(\s*["']([A-Za-z0-9+/=_-]{8,})["']\s*\)"#)
  /// Any URL literal; kept only when it names a playlist endpoint.
  private static let urlRegex = try? NSRegularExpression(
    pattern: #"(?:https?:)?(?:\\?/){2}[^"'`\s<>()]+"#)
  private static let scriptRegex = try? NSRegularExpression(
    pattern: #"<script\b[^>]*>(.*?)</script>"#, options: [.caseInsensitive, .dotMatchesLineSeparators])
  /// Config values that are page assets, not playlists.
  private static let assetExtensions = [".js", ".css", ".png", ".jpg", ".jpeg", ".gif", ".svg",
                                        ".webp", ".ico", ".woff", ".woff2", ".mp4", ".webm", ".mp3"]

  /// Possible playlist URLs in the page, unescaped from JS/HTML, in order:
  /// `.m3u8` URLs anywhere; string literals assigned to player-config keys
  /// (`SOURCE`, `file`, `src`, `hls`, `playlist`, `streamUrls`) inside
  /// scripts; `atob('…')` literals that decode to a URL; and URLs naming a
  /// playlist endpoint (`/playlist/`, `load-playlist`). Protocol-relative
  /// URLs take `base`'s scheme. Unverified — callers check the content.
  static func streamURLs(in html: String, base: URL) -> [URL] {
    let scripts = scriptText(in: html)
    var raw: [String] = matches(m3u8Regex, in: html).compactMap { group(0, of: $0, in: html) }
    raw += matches(configValueRegex, in: scripts).compactMap { group(1, of: $0, in: scripts) }
    raw += matches(atobRegex, in: scripts).compactMap { m in
      group(1, of: m, in: scripts).flatMap { Data(base64Encoded: $0) }
        .map { String(decoding: $0, as: UTF8.self) }
    }
    raw += matches(urlRegex, in: scripts).compactMap { group(0, of: $0, in: scripts) }
      .filter { let s = unescape($0).lowercased(); return s.contains("/playlist/") || s.contains("load-playlist") }

    var seen = Set<String>()
    return raw.compactMap { s -> URL? in
      var text = unescape(s)
      if text.hasPrefix("//") { text = "\(base.scheme ?? "https"):" + text }
      guard text.lowercased().hasPrefix("http"), let url = URL(string: text),
            url.host != nil, !assetExtensions.contains(where: url.path.lowercased().hasSuffix),
            seen.insert(url.absoluteString).inserted else { return nil }
      return url
    }
  }

  private static func scriptText(in html: String) -> String {
    matches(scriptRegex, in: html).compactMap { group(1, of: $0, in: html) }.joined(separator: "\n")
  }

  private static func unescape(_ s: String) -> String {
    decodeEntities(s)
      .replacingOccurrences(of: "\\/", with: "/")
      .replacingOccurrences(of: "\\u0026", with: "&")
      .replacingOccurrences(of: "\\u003d", with: "=")
      .replacingOccurrences(of: "\\u002f", with: "/", options: .caseInsensitive)
  }

  // MARK: Verification

  /// True when `c` serves an HLS playlist (by content: `#EXTM3U`, whatever
  /// the extension) without encryption AVPlayer can't play, and the newest
  /// segment of its (first variant's) media playlist downloads as media.
  /// Dead mirrors serve a fine-looking playlist with 504 segments.
  private static func isPlayable(_ c: Candidate, deadline: Date) async -> Bool {
    let timeout = { min(8, deadline.timeIntervalSinceNow) }
    guard timeout() > 0,
          let playlist = await HLSPlaylist.fetch(c.url, headers: c.headers, timeout: timeout())?.text,
          playlist.hasPrefix("#EXTM3U"),
          !StremioStreamPreflight.usesUnsupportedEncryption(playlist), timeout() > 0,
          let media = await HLSPlaylist.mediaPlaylist(playlist, at: c.url, headers: c.headers,
                                                      timeout: timeout()),
          media.text.hasPrefix("#EXTM3U"),
          !StremioStreamPreflight.usesUnsupportedEncryption(media.text),
          let seg = HLSPlaylist.uris(in: media.text, base: media.url).last,
          timeout() > 0 else { return false }
    var headers = c.headers
    headers["Range"] = "bytes=0-2047"
    guard let (data, _) = await HTTP.get(seg, headers: headers, timeout: timeout()), !data.isEmpty
    else { return false }
    // An HTML error page dressed as a segment isn't media.
    return !String(decoding: data.prefix(64), as: UTF8.self).lowercased().contains("<html")
  }

  // MARK: HTTP

  /// What the frame's player sends: its full URL as Referer, its origin as
  /// Origin, and a Safari UA (some playlist hosts 403 unknown clients).
  static func headers(referer: URL) -> [String: String] {
    let origin = "\(referer.scheme ?? "https")://\(referer.host ?? "")"
      + (referer.port.map { ":\($0)" } ?? "")
    return ["User-Agent": HTTP.safariUserAgent, "Referer": referer.absoluteString, "Origin": origin]
  }

  private static func fetch(_ url: URL, referer: URL, deadline: Date) async -> String? {
    let timeout = min(8, deadline.timeIntervalSinceNow)
    guard timeout > 0 else { return nil }
    let headers = ["User-Agent": HTTP.safariUserAgent, "Referer": referer.absoluteString]
    guard let (data, _) = await HTTP.get(url, headers: headers, timeout: timeout) else { return nil }
    return String(decoding: data, as: UTF8.self)
  }

  private static func rootURL(_ url: URL) -> URL {
    URL(string: "\(url.scheme ?? "https")://\(url.host ?? "")/") ?? url
  }

  // MARK: Parsing helpers

  private static func matches(_ re: NSRegularExpression?, in s: String) -> [NSTextCheckingResult] {
    re?.matches(in: s, range: NSRange(s.startIndex..., in: s)) ?? []
  }

  private static func group(_ i: Int, of m: NSTextCheckingResult, in s: String) -> String? {
    Range(m.range(at: i), in: s).map { String(s[$0]) }
  }

  private static func firstGroup(_ re: NSRegularExpression?, in s: String) -> String? {
    matches(re, in: s).first.flatMap { group(1, of: $0, in: s) }
  }

  private static func plainText(_ html: String) -> String {
    html.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespaces)
  }

  private static func decodeEntities(_ s: String) -> String {
    s.replacingOccurrences(of: "&amp;", with: "&").replacingOccurrences(of: "&#038;", with: "&")
  }
}
