import Foundation

/// Resolves the exact game-page URL on a source site the way a person
/// does: read the page, find the link whose URL/text names the teams, and
/// go there. No synthetic clicks, no ad-popup fighting — just match an
/// anchor and load it directly.
///
/// Source-agnostic by construction. It keys off the game's team names and
/// league (universal sports terms), never a hardcoded site, path, or API.
/// If the game isn't on the landing page, it follows the best-matching
/// league/sport section once and looks again — covering the common
/// "homepage → MLB → game" layout without per-site rules.
enum GameURLResolver {
  /// Max league/section pages to follow when the game isn't on the root.
  private static let maxSections = 3

  /// Returns the deep-link game page on `sourceRoot`, or nil if reading the
  /// site didn't surface a confident match (caller falls back to the walk).
  /// The root scrape goes through `CustomStreamSource.scrapeLinks`, so a tap
  /// right after the listing refresh reuses its cached scrape (and gets the
  /// same JSON-API links and dead-host TLD fallback).
  static func resolve(game: Game, sourceRoot: URL, timeout: TimeInterval = 12) async -> URL? {
    let root = rootURL(sourceRoot)
    let rootLinks = await CustomStreamSource(name: "", baseURL: root).scrapeLinks(timeout: timeout)
    guard !rootLinks.isEmpty else { return nil }

    let matcher = GameTextMatcher(game)
    if let direct = match(LinkHaystacks(rootLinks, base: root), game: game, matcher: matcher) {
      return direct
    }
    // Sections are scraped in parallel under one overall cap; the
    // best-ranked section with a match wins.
    let sections = Array(sectionLinks(in: rootLinks, game: game, base: root).prefix(maxSections))
    guard !sections.isEmpty else { return nil }
    let scan = Task {
      await sections.concurrentMap { section -> URL? in
        let subLinks = await CustomStreamSource.scrape(section, timeout: timeout)
        return match(LinkHaystacks(subLinks, base: section), game: game, matcher: matcher)
      }
    }
    return await scan.value(waitingUpTo: timeout + 2)?.lazy.compactMap { $0 }.first
  }

  // MARK: - Matching

  /// Token match first (same rules as the listing: href, then text). No exact
  /// token hit → the link most *name-similar* to both teams, which catches
  /// spelling / transliteration variants the alias list doesn't enumerate.
  private static func match(_ haystacks: LinkHaystacks, game: Game,
                            matcher: GameTextMatcher) -> URL? {
    haystacks.firstURL(matching: matcher) ?? fuzzyMatchGame(in: haystacks, game: game)
  }

  /// Picks the link whose text/href most closely resembles both teams by
  /// character-bigram similarity — catching spellings the alias list doesn't
  /// enumerate ("cubbs", "yankes"). Only team-specific words count (the
  /// `TeamAliasIndex` tokens, never shared city words): scoring raw words let
  /// "chicago" + "york" pick White Sox–Mets for Cubs–Yankees. Requires a
  /// strong match on each team so a loose coincidence can't win.
  static func fuzzyMatchGame(in haystacks: LinkHaystacks, game: Game) -> URL? {
    let minPerTeam = 0.78
    let index = TeamAliasIndex.shared
    let homeTerms = identifyingTerms(index.tokens(forTeam: game.homeTeam))
    let awayTerms = game.awayTeam.isEmpty ? nil : identifyingTerms(index.tokens(forTeam: game.awayTeam))
    guard !homeTerms.isEmpty, awayTerms.map({ !$0.isEmpty }) ?? true else { return nil }
    var best: (url: URL, score: Double)?
    for entry in haystacks.entries {
      let words = (entry.textKey + entry.hrefKey).split(separator: " ").map(String.init)
      // Adjacent pairs too, so "white sox" in a link meets the "whitesox" term.
      let tokens = (words + zip(words, words.dropFirst()).map { $0 + $1 }).filter { $0.count >= 3 }
      guard !tokens.isEmpty else { continue }
      let homeScore = similarity(homeTerms, tokens)
      let awayScore = awayTerms.map { similarity($0, tokens) } ?? 1.0
      guard homeScore >= minPerTeam, awayScore >= minPerTeam else { continue }
      let score = homeScore + awayScore
      if score > (best?.score ?? 0) { best = (entry.url, score) }
    }
    return best?.url
  }

  /// A team's identifying alias tokens as single words: "cubs", and
  /// multi-word ones compacted ("chicagocubs", "whitesox"). Abbreviations
  /// are too short for bigram similarity.
  private static func identifyingTerms(_ t: TeamAliasIndex.Tokens) -> [String] {
    Array(Set(t.long.map { $0.replacingOccurrences(of: " ", with: "") }.filter { $0.count >= 4 }))
  }

  /// Best bigram similarity between any of `terms` and any link token.
  private static func similarity(_ terms: [String], _ tokens: [String]) -> Double {
    var best = 0.0
    for term in terms {
      for token in tokens { best = max(best, StringSimilarity.dice(term, token)) }
    }
    return best
  }

  /// League/section links worth following when the game isn't on the root,
  /// best (most league-specific keyword) first.
  private static func sectionLinks(in links: [ScrapedLink], game: Game, base: URL) -> [URL] {
    let keys = leagueKeys(game.league)
    guard !keys.isEmpty else { return [] }
    var scored: [(url: URL, rank: Int)] = []
    var seen = Set<String>()
    for link in links {
      let hay = TeamAliasIndex.normalizeForMatch(link.text + " " + link.href)
      guard let rank = keys.firstIndex(where: { hay.contains($0) }),
            let url = URL(string: link.href, relativeTo: base)?.absoluteURL,
            seen.insert(url.absoluteString).inserted else { continue }
      scored.append((url, rank))
    }
    return scored.sorted { $0.rank < $1.rank }.map(\.url)
  }

  /// Generic league → keyword aliases. Universal sports terminology only;
  /// nothing here is tied to a specific source site.
  private static func leagueKeys(_ league: SportLeague) -> [String] {
    switch league {
    case .nfl: return ["nfl", "football"]
    case .nba: return ["nba", "basketball"]
    case .mlb: return ["mlb", "baseball"]
    case .nhl: return ["nhl", "hockey"]
    case .mma: return ["mma"]
    case .ufc: return ["ufc", "mma"]
    case .boxing: return ["boxing"]
    case .soccer, .premierLeague, .laLiga, .serieA, .bundesliga, .ligue1,
         .eredivisie, .mls, .ligaMx, .championsLeague, .europaLeague,
         .worldCup, .clubWorldCup, .euros, .copaAmerica, .nationsLeague:
      return ["soccer", "football"]
    case .f1: return ["f1", "formula", "motor"]
    case .ncaaf: return ["ncaaf", "college", "football"]
    case .ncaab: return ["ncaab", "college", "basketball"]
    case .wnba: return ["wnba", "basketball"]
    case .wwe: return ["wwe", "wrestling"]
    case .tennis: return ["tennis"]
    case .golf: return ["golf"]
    case .nascar: return ["nascar", "motor"]
    case .cricket: return ["cricket"]
    case .iihf: return ["iihf", "hockey"]
    case .other: return []
    }
  }

  // MARK: - Helpers

  static func rootURL(_ url: URL) -> URL {
    var comp = URLComponents()
    comp.scheme = url.scheme ?? "https"
    comp.host = url.host
    comp.port = url.port
    return comp.url ?? url
  }
}
