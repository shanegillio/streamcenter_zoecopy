import Foundation

/// Synchronous, read-only reverse index of team display name → match tokens,
/// built once from the bundled `teams.json` plus `TeamNameVariants`.
///
/// The game-URL matchers need a team's aliases *synchronously* — at the moment
/// a WKWebView is built we have no chance to await — keyed by the team's
/// display name, abbreviations included. The payoff is matching
/// abbreviation-routed sites: ppv.to routes the Nationals-vs-Diamondbacks page
/// as `/live/mlb/2026-06-07/wsh-ari`, never the full slug.
///
/// Tokens must be team-SPECIFIC. A word several teams share — a city
/// ("boston", "new york"), a qualifier ("united", "real", "state") — is
/// dropped, otherwise an NHL Bruins game matches an NBA
/// `/boston-celtics-vs-…` link. What survives per team: its full names as
/// phrases ("boston bruins"), their compact form ("bostonbruins"), words no
/// other team uses, nicknames ("bruins" — even when another league reuses
/// them, since both sides of a game must match), and explicit abbreviations
/// ("bos", "wsh").
final class TeamAliasIndex: @unchecked Sendable {
  static let shared = TeamAliasIndex()

  /// Match tokens for one team, split by how they may be matched.
  struct Tokens {
    /// Length ≥4 — safe to match as a plain substring (e.g. "nationals",
    /// "boston bruins").
    var long: [String]
    /// Length 2–3, letters only — abbreviations like "wsh"/"ari". These must
    /// be matched only as a bounded slug segment (delimited by non-alnum on
    /// both sides) so "ari" doesn't fire inside "marina".
    var abbr: [String]
  }

  /// normalized team name (canonical or variant) → its tokens. Immutable
  /// after init, so concurrent reads are safe.
  private let known: [String: Tokens]
  /// Every word of every known team's names/aliases. A name the index doesn't
  /// know can't claim one of these as identifying (an unlisted "Boston
  /// College Eagles" mustn't match on "boston" or "eagles").
  private let knownWords: Set<String>

  private let unknownLock = NSLock()
  private var unknownCache: [String: Tokens] = [:]

  private init() {
    var entities: [Entity] = []
    var entityByName: [String: Int] = [:]

    if let schema = Self.loadBundledSchema() {
      for league in schema.leagues.values {
        for team in league.teams {
          let key = Self.normalize(team.name)
          guard !key.isEmpty else { continue }
          if entityByName[key] == nil {
            entities.append(Entity())
            entityByName[key] = entities.count - 1
          }
          let i = entityByName[key]!
          entities[i].names.insert(key)
          entities[i].aliases.append(team.name)
          entities[i].aliases.append(contentsOf: team.aliases ?? [])
        }
      }
    }

    // Variant groups name one team several ways ("Turkey"/"Türkiye"); fold
    // each group into a single entity so its names don't count as "shared"
    // with each other.
    for group in TeamNameVariants.groups {
      let names = group.map(Self.normalize).filter { !$0.isEmpty }
      let hits = Array(Set(names.compactMap { entityByName[$0] })).sorted()
      let target: Int
      if let first = hits.first {
        target = first
        for other in hits.dropFirst() {
          entities[target].absorb(entities[other])
          for name in entities[other].names { entityByName[name] = target }
          entities[other] = Entity()
        }
      } else {
        entities.append(Entity())
        target = entities.count - 1
      }
      for name in names {
        entityByName[name] = target
        entities[target].names.insert(name)
      }
      entities[target].variantAliases.append(contentsOf: group)
    }

    let candidates = entities.map(Self.candidates(for:))
    var owners: [String: Int] = [:]
    var nonFinal = Set<String>()
    var words = Set<String>()
    for c in candidates {
      // A team "uses" a word it has as a token or as a qualifier, so "MAN"
      // (Man United) counts as shared with Man City's "man".
      for t in c.tokens.union(c.nonFinalWords) { owners[t, default: 0] += 1 }
      nonFinal.formUnion(c.nonFinalWords)
      words.formUnion(c.words)
    }

    var tokensByEntity: [Int: Tokens] = [:]
    for (i, c) in candidates.enumerated() where !entities[i].names.isEmpty {
      let ownNames = Set(entities[i].names.map(Self.spaced))
      let kept = c.tokens.filter { t in
        if ownNames.contains(t) || owners[t, default: 0] <= 1 { return true }
        // Shared: only a nickname-like word (never a location qualifier) or
        // an explicit abbreviation survives.
        return c.words.contains(t) && !nonFinal.contains(t)
          && (t.count >= 4 || c.explicitAbbrs.contains(t))
      }
      tokensByEntity[i] = Self.classify(kept)
    }
    known = entityByName.compactMapValues { tokensByEntity[$0] }
    knownWords = words.union(nonFinal)
  }

  /// Tokens for a team identified by its display name. Teams outside the
  /// database get tokens derived from their own name, minus any word a known
  /// team uses (and no abbreviations — short words like "de"/"fc" in an
  /// unknown name aren't identifying).
  /// Words in many school names that say nothing about which school
  /// ("Boston College" vs "Amherst College"); never a token on their own.
  private static let genericSchoolWords: Set<String> = [
    "college", "state", "university", "univ", "tech", "institute", "saint",
    "north", "south", "east", "west", "central", "eastern", "western",
    "northern", "southern", "christian", "baptist", "methodist", "international",
  ]

  func tokens(forTeam displayName: String) -> Tokens {
    let key = Self.normalize(displayName)
    guard !key.isEmpty else { return Tokens(long: [], abbr: []) }
    if let t = known[key] { return t }
    unknownLock.lock()
    defer { unknownLock.unlock() }
    if let t = unknownCache[key] { return t }
    let folded = Self.spaced(key)
    let parts = folded.split(separator: " ").map(String.init)
    var raw: Set<String> = [folded, folded.replacingOccurrences(of: " ", with: "")]
    if parts.count > 1 {
      raw.formUnion(parts.filter {
        $0.count >= 4 && !knownWords.contains($0) && !Self.genericSchoolWords.contains($0)
      })
      // The school without its mascot, as listings usually write it:
      // "Boston College Eagles" → "boston college" (its words alone are a
      // shared city, a generic word and another team's nickname).
      for n in stride(from: parts.count - 1, through: 2, by: -1) {
        raw.insert(parts.prefix(n).joined(separator: " "))
      }
    }
    var t = Self.classify(raw)
    if parts.count > 1 { t.abbr = [] }
    unknownCache[key] = t
    return t
  }

  /// True when the database (or a name-variant group) knows this team and it
  /// kept at least one team-specific token.
  func hasTokens(forTeam displayName: String) -> Bool {
    guard let t = known[Self.normalize(displayName)] else { return false }
    return !t.long.isEmpty || !t.abbr.isEmpty
  }

  // MARK: - Building

  private struct Entity {
    var names = Set<String>()        // normalized names this team is looked up by
    var aliases: [String] = []       // teams.json name + aliases
    var variantAliases: [String] = [] // TeamNameVariants spellings

    mutating func absorb(_ other: Entity) {
      names.formUnion(other.names)
      aliases += other.aliases
      variantAliases += other.variantAliases
    }
  }

  private struct Candidates {
    var tokens = Set<String>()
    /// Single words: whole one-word aliases plus ≥4-char words of multi-word
    /// database aliases.
    var words = Set<String>()
    /// Words appearing before the last word of a multi-word alias — the
    /// "Boston" / "New" / "Real" position, i.e. locations and qualifiers.
    var nonFinalWords = Set<String>()
    /// One-word 2–3 letter aliases ("BOS", "WSH").
    var explicitAbbrs = Set<String>()
  }

  private static func candidates(for entity: Entity) -> Candidates {
    var c = Candidates()
    func add(_ alias: String, splitWords: Bool) {
      let folded = spaced(normalize(alias))
      guard !folded.isEmpty else { return }
      let parts = folded.split(separator: " ").map(String.init)
      guard parts.count > 1 else {
        c.tokens.insert(folded)
        c.words.insert(folded)
        if folded.count <= 3 { c.explicitAbbrs.insert(folded) }
        return
      }
      var phrases = [folded]
      // "Man United" is written "Man Utd" at least as often.
      if parts.last == "united" {
        phrases.append((parts.dropLast() + ["utd"]).joined(separator: " "))
      }
      // Sites drop club suffixes: "Inter Miami CF" → "inter-miami". (Not for
      // two-word names — "Toronto FC" minus "fc" is just the city.)
      if parts.count > 2, let last = parts.last, ["fc", "cf", "sc", "afc"].contains(last) {
        phrases.append(parts.dropLast().joined(separator: " "))
      }
      for p in phrases {
        c.tokens.insert(p)
        c.tokens.insert(p.replacingOccurrences(of: " ", with: ""))
      }
      // Variant spellings contribute whole names only: their words
      // ("costa" in "costa de marfil") identify some other team.
      guard splitWords else { return }
      for (i, w) in parts.enumerated() {
        if w.count >= 4 {
          c.tokens.insert(w)
          c.words.insert(w)
        }
        if i < parts.count - 1 { c.nonFinalWords.insert(w) }
      }
    }
    for alias in entity.aliases { add(alias, splitWords: true) }
    for alias in entity.variantAliases { add(alias, splitWords: false) }
    return c
  }

  private static func classify<S: Sequence>(_ raw: S) -> Tokens where S.Element == String {
    var long: [String] = []
    var abbr: [String] = []
    for t in Set(raw) {
      if t.count >= 4 {
        long.append(t)
      } else if t.count >= 2, t.allSatisfy({ $0.isLetter }) {
        abbr.append(t)
      }
    }
    return Tokens(long: long, abbr: abbr)
  }

  /// `normalize` keeps hyphens; matcher haystacks (`HomeView.normalizeForMatch`)
  /// turn them into spaces, so phrase tokens must too.
  private static func spaced(_ normalized: String) -> String {
    guard normalized.contains("-") else { return normalized }
    return normalized.split(whereSeparator: { $0 == " " || $0 == "-" }).joined(separator: " ")
  }

  // MARK: - Loading

  /// The bundled `teams.json` shape (only the fields we read).
  private struct Schema: Decodable {
    let leagues: [String: League]
    struct League: Decodable { let teams: [Team] }
    struct Team: Decodable {
      let name: String
      let aliases: [String]?
    }
  }

  private static func loadBundledSchema() -> Schema? {
    guard let url = Bundle.main.url(forResource: "teams", withExtension: "json"),
          let data = try? Data(contentsOf: url) else { return nil }
    return try? JSONDecoder().decode(Schema.self, from: data)
  }

  // MARK: - Normalization

  private static let foldingLocale = Locale(identifier: "en_US")

  /// Lowercased, diacritic-folded, everything except `a-z0-9-` turned into a
  /// single space, trimmed. Scalar loop instead of regexes: this runs for
  /// every token lookup and every scraped link.
  static func normalize(_ s: String) -> String {
    let folded = s.lowercased().folding(options: .diacriticInsensitive, locale: foldingLocale)
    var out = String.UnicodeScalarView()
    var pendingSpace = false
    for u in folded.unicodeScalars {
      let v = u.value
      let keep = (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 45  // a-z 0-9 -
      if keep {
        if pendingSpace, !out.isEmpty { out.append(" ") }
        pendingSpace = false
        out.append(u)
      } else {
        pendingSpace = true
      }
    }
    return String(out)
  }

  /// `normalize` with hyphens also turned into spaces — the haystack form
  /// every matcher tests tokens against (`HomeView.normalizeForMatch` forwards
  /// here).
  static func normalizeForMatch(_ s: String) -> String {
    spaced(normalize(s))
  }
}
