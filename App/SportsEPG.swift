import Foundation
import Compression

/// Live-sports TV listings, used to work out which TV channel is showing a
/// game. Channel-style Stremio add-ons (MediaFusion, TvVoo, iptv-org) only list
/// channels — "UK: TNT SPORT 1", "USA: BEIN SPORTS EN ESPANOL" — with no word
/// of what's on them, so we look the game up in public EPG data instead:
/// epg.pw's per-country XMLTV guides list airings like "Live: Fútbol Ligue 1 —
/// Le Havre se enfrenta a Paris Saint-Germain" on "beIN Sports En Español HD".
///
/// Guides are big (US: 22 MB gzipped, 157 MB of XML), so they're decompressed
/// to a temp file and stream-parsed, keeping only live-sport airings in the
/// next day and a half; the result is cached on disk for 12 h.
actor SportsEPG {
  static let shared = SportsEPG()

  /// Countries epg.pw publishes guides for (ES/IT/MX return 404 or empty).
  static let countries = ["US", "GB", "CA", "AU", "FR", "DE"]

  /// epg.pw stamps times "+0000" but they're actually China Standard Time:
  /// across 447 US airings that named both teams of a known game, start was
  /// UTC kickoff + 8 h every time (446/447; CA/FR/AU the same). Applied only
  /// to "+0000" stamps, so a guide that starts stating a real offset is read
  /// as given.
  static let epgPwClockSkew: TimeInterval = 8 * 3600

  struct Airing: Codable, Sendable {
    let channel: String
    let country: String
    let start: Date
    let end: Date
    /// Normalized, space-padded title + description.
    let text: String
    let isLive: Bool
  }

  /// A channel airing the game, best first.
  struct ChannelHit: Sendable {
    let name: String
    let country: String
    /// 2 = names one team + the league, 4 = names both teams; +1 if "Live".
    let score: Int
  }

  private struct CacheFile: Codable {
    let generatedAt: Date
    let airings: [Airing]
  }

  private static let refreshInterval: TimeInterval = 12 * 3600

  private var airings: [Airing] = []
  private var loadedAt: Date?
  private var loadTask: Task<[Airing], Never>?

  private static var cacheURL: URL {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
      // v2: also keeps "Team at Team" listings (see XMLTVCollector.keep).
      .appendingPathComponent("sports-epg-v2.json")
  }

  // MARK: Public API

  /// Starts a background load if the listings are missing or stale.
  func warm() {
    _ = loadIfNeeded()
  }

  /// Channels airing `game`, best first. Waits up to `seconds` for a load in
  /// progress (the first-ever load of the guides takes a while); returns []
  /// if listings aren't ready by then, while the load carries on.
  func channels(for game: Game, among others: [Game] = [],
                waitingUpTo seconds: TimeInterval) async -> [ChannelHit] {
    guard let ready = await loadIfNeeded().value(waitingUpTo: seconds) else { return [] }
    return Self.rankChannels(ready, for: game, among: others, now: Date())
  }

  // MARK: Matching

  /// Channels with an airing that overlaps the game and mentions it: both
  /// teams (strong), or one team plus the league/sport (weak — some guides only
  /// say "Live: French Ligue 1 Soccer — From Stade Océane in Le Havre").
  ///
  /// `others` (the rest of today's schedule) guards against airings that only
  /// share generic words with this game: "Georgia State Panthers vs Coastal
  /// Carolina" token-matches Sky Sports NFL's *Carolina Panthers* game. If
  /// another game overlapping in time names more of its teams in full in that
  /// airing, the airing is that game's, not ours.
  static func rankChannels(_ airings: [Airing], for game: Game, among others: [Game] = [],
                           now: Date) -> [ChannelHit] {
    let matcher = GameTextMatcher(game)
    let ownSpecificity = { (text: String) in fullNameHits(game, in: text) }
    let rivals: [(game: Game, matcher: GameTextMatcher)] = others
      .filter { $0.id != game.id && overlaps($0, game) }
      .map { ($0, GameTextMatcher($0)) }
    // Only the league's own name counts for one-team matches — sport words
    // ("football", "nfl") are too broad and let betting/news shows through.
    let leagueName = " " + HomeView.normalizeForMatch(game.league.displayName) + " "
    // Game window: kickoff → a typical game length; for unknown times, "now".
    let (from, to): (Date, Date) = {
      if let s = game.scheduledTime, game.timeIsKnown {
        return (s.addingTimeInterval(10 * 60), s.addingTimeInterval(90 * 60))
      }
      return (now, now.addingTimeInterval(30 * 60))
    }()

    var best: [String: ChannelHit] = [:]
    for a in airings where a.start <= to && a.end >= from {
      // Highlights/replays/shows about the game aren't the game.
      guard !notTheGame.contains(where: { a.text.contains($0) }) else { continue }
      let mine = ownSpecificity(a.text)
      let score: Int
      if matcher.matches(a.text), a.isLive || mine > 0 {
        // Both teams named. Without a live marker, require a full team name:
        // "NFL Highlights: Packers v Carolina Panthers" token-matches
        // "Georgia State Panthers vs Coastal Carolina" otherwise.
        score = 4
      } else if a.isLive, matcher.mentionsEitherTeam(a.text), a.text.contains(leagueName) {
        score = 2
      } else {
        continue
      }
      if rivals.contains(where: { r in
        r.matcher.mentionsEitherTeam(a.text) && fullNameHits(r.game, in: a.text) > mine
      }) { continue }
      let total = score + (a.isLive ? 1 : 0)
      let key = a.country + "|" + a.channel
      if (best[key]?.score ?? 0) < total {
        best[key] = ChannelHit(name: a.channel, country: a.country, score: total)
      }
    }
    // One-team matches rank below both-team ones but are kept: a team's own
    // network often names just the venue/one side ("Live NHL Hockey from the
    // SAP Center at San Jose") while a dead overseas feed names both.
    let hits = Array(best.values)
    // Within a score, full-power stations ("KMCC-DT") before low-power
    // repeaters ("K17HB-D", "K32GW-LD") that rebroadcast them — add-ons carry
    // the main station, and the repeaters would otherwise crowd it out.
    func isRepeater(_ name: String) -> Bool {
      name.hasSuffix("-D") || name.hasSuffix("-LD") || name.hasSuffix("-CD")
    }
    return hits.sorted {
      if $0.score != $1.score { return $0.score > $1.score }
      if isRepeater($0.name) != isRepeater($1.name) { return !isRepeater($0.name) }
      return $0.name < $1.name
    }
  }

  /// Programme words that mean coverage *about* a game rather than the game.
  private static let notTheGame = [
    " highlights ", " highlight ", " replay ", " classic ", " classics ", " rewind ",
    " recap ", " review ", " preview ", " pregame ", " postgame ", " pre game ",
    " post game ", " best of ", " resumen ", " repeticion ", " temas ",
  ]

  /// How many of the game's teams appear by full display name ("carolina
  /// panthers"), as opposed to via a shared nickname or city.
  private static func fullNameHits(_ game: Game, in padded: String) -> Int {
    [game.homeTeam, game.awayTeam]
      .map(HomeView.normalizeForMatch)
      .filter { !$0.isEmpty && padded.contains(" \($0) ") }
      .count
  }

  /// Games close enough in time to be competing for the same airing.
  private static func overlaps(_ a: Game, _ b: Game) -> Bool {
    guard let x = a.scheduledTime, let y = b.scheduledTime, a.timeIsKnown, b.timeIsKnown
    else { return true }
    return abs(x.timeIntervalSince(y)) < 4 * 3600
  }

  // MARK: Loading

  private func loadIfNeeded() -> Task<[Airing], Never> {
    if let loadedAt, Date().timeIntervalSince(loadedAt) < Self.refreshInterval {
      let current = airings
      return Task { current }
    }
    if let loadTask { return loadTask }
    let task = Task.detached(priority: .utility) { () -> [Airing] in
      if let cached = Self.readCache() { return cached }
      let fresh = await Self.downloadAll()
      Self.writeCache(fresh)
      return fresh
    }
    loadTask = task
    Task { await self.finish(task) }
    return task
  }

  private func finish(_ task: Task<[Airing], Never>) async {
    let result = await task.value
    loadTask = nil
    // Nothing loaded (offline, every guide failed): leave the listings stale
    // so the next lookup tries again instead of serving nothing for 12 h.
    guard !result.isEmpty else { return }
    airings = result
    loadedAt = Date()
  }

  private static func readCache() -> [Airing]? {
    guard let data = try? Data(contentsOf: cacheURL),
          let file = try? JSONDecoder().decode(CacheFile.self, from: data),
          Date().timeIntervalSince(file.generatedAt) < refreshInterval else { return nil }
    return file.airings
  }

  private static func writeCache(_ airings: [Airing]) {
    // An empty result means every download failed — don't pin that for 12 h.
    guard !airings.isEmpty,
          let data = try? JSONEncoder().encode(CacheFile(generatedAt: Date(), airings: airings))
    else { return }
    try? data.write(to: cacheURL, options: .atomic)
  }

  private static func downloadAll() async -> [Airing] {
    await countries.concurrentMap { await download(country: $0) }.flatMap { $0 }
  }

  private static func download(country: String) async -> [Airing] {
    guard let url = URL(string: "https://epg.pw/xmltv/epg_\(country).xml.gz"),
          let (gz, response) = try? await URLSession.shared.download(from: url),
          (response as? HTTPURLResponse)?.statusCode == 200 else { return [] }
    let xml = FileManager.default.temporaryDirectory
      .appendingPathComponent("epg-\(country)-\(UUID().uuidString).xml")
    defer {
      try? FileManager.default.removeItem(at: gz)
      try? FileManager.default.removeItem(at: xml)
    }
    guard (try? Gunzip.decompress(gz, to: xml)) != nil,
          let stream = InputStream(url: xml) else { return [] }
    let now = Date()
    let collector = XMLTVCollector(country: country,
                                   window: now.addingTimeInterval(-6 * 3600)...now.addingTimeInterval(36 * 3600))
    let parser = XMLParser(stream: stream)
    parser.delegate = collector
    parser.parse()
    return collector.airings
  }
}

// MARK: - XMLTV stream parser

/// SAX-style XMLTV reader: remembers channel display names, and for each
/// `<programme>` keeps it only if it looks like live sport and falls in the
/// window. Never holds more than one programme's text at a time.
final class XMLTVCollector: NSObject, XMLParserDelegate {
  let country: String
  let window: ClosedRange<Date>
  private(set) var airings: [Airing] = []
  typealias Airing = SportsEPG.Airing

  private var channelNames: [String: String] = [:]
  private var currentChannelID: String?
  private var programme: (channel: String, start: String, stop: String)?
  private var title = ""
  private var desc = ""
  private var buffer = ""
  private var capturing = false

  private static let liveMarkers = [" live ", " en vivo ", " en directo ", " en direct ",
                                    " ao vivo ", " in diretta ", " direct "]
  /// US guides list games as "Golden Knights at Bruins", often without the
  /// word "Live" (NESN's Bruins broadcast). "at" is too common on its own, so
  /// it only counts alongside a sports word.
  private static let sportWords = [" nhl ", " nba ", " nfl ", " mlb ", " mls ", " wnba ", " ncaa ",
                                   " hockey ", " basketball ", " football ", " baseball ", " soccer ",
                                   " college ", " ufc ", " boxing "]

  init(country: String, window: ClosedRange<Date>) {
    self.country = country
    self.window = window
  }

  func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
              qualifiedName: String?, attributes: [String: String] = [:]) {
    switch name {
    case "channel":
      currentChannelID = attributes["id"]
    case "programme":
      programme = (attributes["channel"] ?? "", attributes["start"] ?? "", attributes["stop"] ?? "")
      title = ""
      desc = ""
    case "display-name", "title", "desc":
      buffer = ""
      capturing = true
    default:
      break
    }
  }

  func parser(_ parser: XMLParser, foundCharacters string: String) {
    // Descriptions can be long; the first few hundred chars name the event.
    if capturing, buffer.count < 400 { buffer += string }
  }

  func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?,
              qualifiedName: String?) {
    switch name {
    case "display-name":
      if let id = currentChannelID, channelNames[id] == nil { channelNames[id] = buffer }
      capturing = false
    case "title":
      title = buffer
      capturing = false
    case "desc":
      desc = buffer
      capturing = false
    case "channel":
      currentChannelID = nil
    case "programme":
      if let p = programme { keep(p) }
      programme = nil
    default:
      break
    }
  }

  private func keep(_ p: (channel: String, start: String, stop: String)) {
    // Time window first: parsing two digit stamps is far cheaper than
    // normalizing the text, and most of a guide falls outside the window.
    guard let channel = channelNames[p.channel],
          let start = Self.date(p.start), let end = Self.date(p.stop),
          end >= window.lowerBound, start <= window.upperBound else { return }
    let text = " " + HomeView.normalizeForMatch(title + " " + desc) + " "
    let isLive = Self.liveMarkers.contains(where: text.contains)
    let isMatchup = text.contains(" vs ") || text.contains(" v ")
      || (text.contains(" at ") && Self.sportWords.contains(where: text.contains))
    guard isLive || isMatchup, !text.contains(" paid programming ") else { return }
    airings.append(Airing(channel: channel, country: country, start: start, end: end,
                          text: text, isLive: isLive))
  }

  /// "20261031015000 +0000" → Date. A "+0000" (or missing) offset gets
  /// epg.pw's clock-skew correction; any other offset is taken as stated.
  private static func date(_ raw: String) -> Date? {
    let digits = Array(raw.prefix(14).utf8)
    guard digits.count == 14, digits.allSatisfy({ (48...57).contains($0) }) else { return nil }
    func num(_ r: Range<Int>) -> Int { r.reduce(0) { $0 * 10 + Int(digits[$1] - 48) } }
    var comps = DateComponents()
    comps.year = num(0..<4); comps.month = num(4..<6); comps.day = num(6..<8)
    comps.hour = num(8..<10); comps.minute = num(10..<12); comps.second = num(12..<14)
    guard let stamped = utcCalendar.date(from: comps) else { return nil }
    let offset = utcOffset(raw.dropFirst(14).trimmingCharacters(in: .whitespaces)) ?? 0
    return offset == 0
      ? stamped.addingTimeInterval(-SportsEPG.epgPwClockSkew)
      : stamped.addingTimeInterval(-offset)
  }

  /// "+0530" → 19800 s, "-0400" → -14400 s; nil if not of that form.
  private static func utcOffset(_ s: String) -> TimeInterval? {
    let chars = Array(s.prefix(5))
    guard chars.count == 5, chars[0] == "+" || chars[0] == "-",
          let hh = Int(String(chars[1...2])), let mm = Int(String(chars[3...4])) else { return nil }
    let seconds = TimeInterval(hh * 3600 + mm * 60)
    return chars[0] == "-" ? -seconds : seconds
  }

  private static let utcCalendar: Calendar = {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = TimeZone(identifier: "UTC")!
    return cal
  }()
}

// MARK: - Streaming gunzip

/// Decompresses a .gz file to disk in 1 MB chunks. Foundation has no gzip
/// reader, and Compression's `.zlib` is raw DEFLATE — so we skip the gzip
/// header ourselves (RFC 1952) and feed the DEFLATE body through `InputFilter`.
enum Gunzip {
  enum Failure: Error { case notGzip }

  static func decompress(_ source: URL, to destination: URL) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    guard let header = try input.read(upToCount: 10), header.count == 10,
          header[0] == 0x1f, header[1] == 0x8b, header[2] == 8 else { throw Failure.notGzip }
    let flags = header[3]
    if flags & 0x04 != 0, let len = try input.read(upToCount: 2), len.count == 2 {   // FEXTRA
      _ = try input.read(upToCount: Int(len[0]) | Int(len[1]) << 8)
    }
    for flag in [UInt8(0x08), 0x10] where flags & flag != 0 {                       // FNAME, FCOMMENT
      while let byte = try input.read(upToCount: 1), byte.first != 0, !byte.isEmpty {}
    }
    if flags & 0x02 != 0 { _ = try input.read(upToCount: 2) }                      // FHCRC

    FileManager.default.createFile(atPath: destination.path, contents: nil)
    let output = try FileHandle(forWritingTo: destination)
    defer { try? output.close() }
    let filter = try InputFilter(.decompress, using: .zlib) { length in
      try input.read(upToCount: length)
    }
    while let chunk = try filter.readData(ofLength: 1 << 20), !chunk.isEmpty {
      try output.write(contentsOf: chunk)
    }
  }
}
