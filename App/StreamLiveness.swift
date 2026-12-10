import Foundation

/// Host-agnostic verification that a captured stream is a LIVE, reachable
/// playlist — the one signal takedown-evading aggregators can't fake by rotating
/// hosts/tokens. A real live game is a sliding HLS/DASH live window whose first
/// segment loads *right now*; filler loops, ad pre-rolls, recordings, dead
/// endpoints, and gated CDNs (segments 403) all fail this. Used as a commit gate
/// so we don't get fooled into committing a wrong/dead stream just because its
/// manifest parsed. Sources here are all live games, so VOD/finite = reject.
enum StreamLiveness {
  /// True iff `url` resolves to a live, currently-reachable stream. `referer`
  /// and `cookies` are the same request context playback will use, so a gated
  /// CDN is judged under the conditions AVPlayer (or the WebView) will face.
  static func isLive(_ url: URL, referer: URL?, cookies: [HTTPCookie]) async -> Bool {
    let headers = requestHeaders(referer: referer, cookies: cookies)
    guard let text = await HLSPlaylist.fetch(url, headers: headers, timeout: 5)?.text else { return false }

    // DASH: liveness is explicit in the MPD root (`type="dynamic"` vs "static").
    if url.absoluteString.lowercased().contains(".mpd") {
      return text.range(of: "type=\"dynamic\"", options: .caseInsensitive) != nil
    }

    // HLS; for a master playlist, judge its first variant.
    guard text.contains("#EXTM3U"),
          let media = await HLSPlaylist.mediaPlaylist(text, at: url, headers: headers, timeout: 5),
          media.text.contains("#EXTM3U") else { return false }
    // A live game isn't finite/VOD, and its first segment loads now.
    if media.text.range(of: "#EXT-X-ENDLIST", options: .caseInsensitive) != nil { return false }
    if media.text.range(of: "#EXT-X-PLAYLIST-TYPE:VOD", options: .caseInsensitive) != nil { return false }
    guard let segment = HLSPlaylist.uris(in: media.text, base: media.url).first else { return false }
    return await segmentReachable(segment, headers: headers)
  }

  /// Range-request the first bytes of a segment to confirm it actually serves
  /// data now (catches gated/dead endpoints whose manifest parses but whose
  /// segments 403/404). Lenient on ambiguous transport errors so a transient
  /// blip doesn't reject a good stream; only an explicit 4xx/5xx is a reject.
  private static func segmentReachable(_ url: URL, headers: [String: String]) async -> Bool {
    var req = URLRequest(url: url, timeoutInterval: 5)
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
    guard let (_, response) = try? await URLSession.shared.data(for: req),
          let http = response as? HTTPURLResponse else { return true }
    return !(400...599).contains(http.statusCode)
  }

  private static func requestHeaders(referer: URL?, cookies: [HTTPCookie]) -> [String: String] {
    var headers = ["User-Agent": HTTP.safariUserAgent]
    if let referer {
      headers["Referer"] = referer.absoluteString
      headers["Origin"] = (referer.scheme ?? "https") + "://" + (referer.host ?? "")
    }
    if !cookies.isEmpty {
      headers.merge(HTTPCookie.requestHeaderFields(with: cookies)) { _, new in new }
    }
    return headers
  }
}
