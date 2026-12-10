import Foundation

/// A catalog entry pre-processed for matching: every piece of text that might
/// name the event, normalized once, plus its start time when the add-on gives
/// one. Built once per catalog fetch, then matched against every game.
///
/// Stremio itself never "knows" which game an entry is — its title card is just
/// the `poster` image the add-on serves. But add-ons build those cards (and
/// their ids) from the event data, so the teams are usually recoverable:
/// - CNCVerse: poster `card…/?teamA=Le+Havre&teamB=Paris+Saint-Germain&time=…`,
///   id = base64 JSON with `teamA`/`teamB`/`startTime`
/// - StremVerse: poster filename `villarreal-vs-espanyol_<hash>.png`, even when
///   the entry is only named "NBA"; ids are base64 nested twice
/// - Flix: description "Date: 2026-10-30 (UTC) / Time: 15:00", `videos[].released`
/// - TvVoo/StreamViX channels: description carries what's on now
struct IndexedStremioMeta: Sendable {
  let meta: StremioMeta
  /// Normalized, space-padded haystack for `GameTextMatcher`.
  let paddedText: String
  let start: Date?
  /// Has a start time or an "A vs B"-shaped name — what tells an event
  /// catalog from a channel list (`CatalogStyle.classify`).
  let looksLikeEvent: Bool

  init(_ meta: StremioMeta) {
    self.meta = meta
    let decodedID = StremioMetaText.decodedIDText(meta.id)
    var parts = [meta.name, meta.description ?? "", meta.releaseInfo ?? ""]
    parts += meta.genres
    parts += [meta.poster, meta.background].compactMap { $0 }.map(StremioMetaText.urlText)
    parts += decodedID.map(StremioMetaText.scrubURLs)
    paddedText = " " + HomeView.normalizeForMatch(parts.joined(separator: " ")) + " "

    // Most explicit sources first; free text last.
    var dateSources = [meta.eventStart].compactMap { $0 } + meta.videoReleased
    dateSources += decodedID
    dateSources += [meta.poster, meta.background].compactMap { $0 }.map(StremioMetaText.urlText)
    dateSources += [meta.releaseInfo, meta.description].compactMap { $0 }
    start = dateSources.lazy.compactMap(StremioMetaText.parseDate).first

    looksLikeEvent = start != nil || {
      let name = " " + HomeView.normalizeForMatch(meta.name) + " "
      return name.contains(" vs ") || name.contains(" v ") || meta.name.contains(" - ")
        || meta.name.contains(" @ ")
    }()
  }
}

enum StremioMetaText {

  // MARK: URLs

  /// The human-readable parts of an image URL: non-URL query values
  /// (`teamA=Le+Havre`) and the filename slug (`villarreal-vs-espanyol_…`).
  /// Host and path noise ("img sofascore com api team image") is dropped so it
  /// can't feed false team-token hits.
  static func urlText(_ raw: String) -> String {
    guard let comps = URLComponents(string: raw) else { return "" }
    var out: [String] = []
    for item in comps.queryItems ?? [] {
      guard let v = item.value, !v.isEmpty, !v.lowercased().hasPrefix("http") else { continue }
      out.append(v.replacingOccurrences(of: "+", with: " "))
    }
    let file = (comps.path as NSString).lastPathComponent
    let stem = (file as NSString).deletingPathExtension
    // Only slugs that look like words ("a-vs-b"), not opaque hashes/ids.
    if stem.contains("-") || stem.contains("_") {
      out.append(String(stem.map { "-_+".contains($0) ? " " : $0 }))
      // StremVerse: `pro_<base64 "Ligue 1-Lille-vs-Lens…">_<hash>.png`.
      for chunk in stem.split(separator: "_") {
        if let decoded = decodeBase64(String(chunk)) { out.append(readable(decoded)) }
      }
    }
    return out.joined(separator: " ")
  }

  /// Replaces every URL inside free text with its `urlText`, so decoded JSON
  /// that embeds a poster URL contributes the URL's teams but not its host.
  private static let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s"'\\]+"#)

  static func scrubURLs(_ text: String) -> String {
    guard let regex = urlRegex else { return text }
    let ns = text as NSString
    var result = ""
    var cursor = 0
    for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      result += ns.substring(with: NSRange(location: cursor, length: m.range.location - cursor))
      result += " " + urlText(ns.substring(with: m.range)) + " "
      cursor = m.range.location + m.range.length
    }
    result += ns.substring(from: cursor)
    return result
  }

  // MARK: Encoded ids

  /// Decodes base64 segments of an id (`cnc:<b64>`, `prefix|<b64>`), following
  /// one more level when the decoded text is itself base64 (StremVerse).
  static func decodedIDText(_ id: String) -> [String] {
    var out: [String] = []
    var queue = [id]
    for _ in 0..<2 {
      var next: [String] = []
      for text in queue {
        for segment in text.split(whereSeparator: { ":|/".contains($0) }) {
          guard let decoded = decodeBase64(String(segment)) else { continue }
          out.append(readable(decoded))
          next.append(decoded)
        }
      }
      queue = next
    }
    return out
  }

  private static func decodeBase64(_ s: String) -> String? {
    guard s.count >= 16,
          s.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+/=_-".contains($0)) })
    else { return nil }
    var b64 = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    b64 = b64.trimmingCharacters(in: CharacterSet(charactersIn: "="))
    b64 += String(repeating: "=", count: (4 - b64.count % 4) % 4)
    guard let data = Data(base64Encoded: b64),
          let text = String(data: data, encoding: .utf8), !text.isEmpty else { return nil }
    // Random bytes that happen to be valid UTF-8 are mostly control chars.
    let printable = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.count
    guard Double(printable) / Double(text.unicodeScalars.count) > 0.95 else { return nil }
    return text
  }

  /// Decoded payloads are often URL-encoded JSON or slugs: percent-decode,
  /// turn "+" back into spaces, and split words glued to ids/timestamps
  /// ("Lens1793338609461" → "Lens 1793…") so team tokens stand alone.
  private static func readable(_ text: String) -> String {
    let s = (text.removingPercentEncoding ?? text).replacingOccurrences(of: "+", with: " ")
    guard let regex = gluedDigitsRegex else { return s }
    return regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s),
                                          withTemplate: "$1 $2")
  }
  private static let gluedDigitsRegex = try? NSRegularExpression(pattern: #"(\p{L})(\d{5,})"#)

  // MARK: Dates

  private static let months = ["jan", "feb", "mar", "apr", "may", "jun",
                               "jul", "aug", "sep", "oct", "nov", "dec"]

  /// Best-effort start time from the formats add-ons use. Times without a zone
  /// are taken as UTC (what every surveyed add-on uses); it only has to be
  /// close enough to tell today's fixture from next week's.
  static func parseDate(_ raw: String) -> Date? {
    let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !s.isEmpty else { return nil }
    if let d = isoFractional.date(from: s) ?? iso.date(from: s) { return d }

    // URL-encoded text uses "+" for spaces ("12:45+AM"); without this the
    // meridiem is missed and 12:45 AM reads as 12:45 PM.
    let lower = s.lowercased().replacingOccurrences(of: "+", with: " ")
    let time = firstMatch(timeRegex, in: lower)
    func hourMinute() -> (Int, Int) {
      guard let t = time, var h = Int(t[1]), let m = Int(t[2]) else { return (0, 0) }
      if t[3] == "pm", h < 12 { h += 12 }
      if t[3] == "am", h == 12 { h = 0 }
      return (h, m)
    }
    // 2026-10-30 / 2026/10/30 (+ a time anywhere in the string)
    if let d = firstMatch(ymdRegex, in: lower),
       let y = Int(d[1]), let mo = Int(d[2]), let day = Int(d[3]) {
      let (h, m) = hourMinute()
      return utcDate(y, mo, day, h, m)
    }
    // "Oct 30, 2026 06:00 PM"
    if let d = firstMatch(mdyRegex, in: lower),
       let mo = months.firstIndex(of: d[1]), let day = Int(d[2]), let y = Int(d[3]) {
      let (h, m) = hourMinute()
      return utcDate(y, mo + 1, day, h, m)
    }
    // "30 Oct 2026 · 22:00"
    if let d = firstMatch(dmyRegex, in: lower),
       let day = Int(d[1]), let mo = months.firstIndex(of: d[2]), let y = Int(d[3]) {
      let (h, m) = hourMinute()
      return utcDate(y, mo + 1, day, h, m)
    }
    return nil
  }

  private static func utcDate(_ y: Int, _ mo: Int, _ d: Int, _ h: Int, _ mi: Int) -> Date? {
    guard (1...12).contains(mo), (1...31).contains(d), (0...23).contains(h), (0...59).contains(mi)
    else { return nil }
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal.date(from: DateComponents(year: y, month: mo, day: d, hour: h, minute: mi))
  }

  // Compiled once — parseDate runs for every entry of every catalog.
  private static let isoFractional: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
  }()
  private static let iso = ISO8601DateFormatter()
  private static let timeRegex = try? NSRegularExpression(pattern: #"(\d{1,2}):(\d{2})\s*(am|pm)?"#)
  /// 2026-10-30 / 2026/10/30
  private static let ymdRegex = try? NSRegularExpression(pattern: #"(\d{4})[-/](\d{1,2})[-/](\d{1,2})"#)
  /// "Oct 30, 2026"
  private static let mdyRegex = try? NSRegularExpression(pattern: #"\b([a-z]{3})[a-z]*\.?\s+(\d{1,2}),?\s+(\d{4})"#)
  /// "30 Oct 2026"
  private static let dmyRegex = try? NSRegularExpression(pattern: #"\b(\d{1,2})\s+([a-z]{3})[a-z]*\.?\s+(\d{4})"#)

  /// Capture groups of the first match ("" for groups that didn't participate).
  private static func firstMatch(_ regex: NSRegularExpression?, in s: String) -> [String]? {
    guard let regex,
          let m = regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
    return (0..<m.numberOfRanges).map { i in
      Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
    }
  }
}
