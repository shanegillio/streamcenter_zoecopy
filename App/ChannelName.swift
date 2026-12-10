import Foundation

/// Normalizes TV channel names so a guide's "beIN Sports En Español HD" lines
/// up with an add-on's "USA: BEIN SPORTS EN ESPANOL." or "beIN Sports XTRA en
/// Espanol (1080p)" — stripping country prefixes, quality tags and symbols.
enum ChannelName {
  /// Quality/format tags that don't identify a channel.
  private static let noise: Set<String> = [
    "hd", "fhd", "uhd", "sd", "lhd", "4k", "hevc", "h265", "raw", "1080p", "720p", "480p",
    "360p", "backup", "vip", "hq", "lq", "fps", "50fps", "60fps",
  ]
  /// Prefixes also used bare, without a colon ("US YES Network", "USA NBC
  /// Sports Boston"). "de"/"fr" are excluded — they start real names.
  private static let barePrefixes: Set<String> = ["us", "usa", "uk", "gb", "ca", "can", "au", "aus", "ire"]
  /// "(A)", "(720p)", "[Not 24/7]", "(NBC Sports Washington)" — feed/alias tags.
  private static let bracketRegex = try? NSRegularExpression(pattern: #"\([^)]*\)|\[[^\]]*\]"#)
  /// Country prefixes add-ons use ("UK:", "USA:", "ARG:") → EPG country code.
  private static let prefixCountries: [String: String] = [
    "us": "US", "usa": "US", "uk": "GB", "gb": "GB", "ire": "GB", "ie": "GB",
    "ca": "CA", "can": "CA", "au": "AU", "aus": "AU", "fr": "FR", "de": "DE", "ger": "DE",
  ]
  private static let prefixRegex = try? NSRegularExpression(pattern: #"^\s*\(?([\p{L}]{2,4})\)?\s*[:|]\s*"#)

  /// (country code from a "XX:" prefix, normalized key).
  static func parse(_ raw: String) -> (country: String?, key: String) {
    var name = raw
    var country: String?
    if let regex = prefixRegex,
       let m = regex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)),
       let r = Range(m.range(at: 1), in: raw), let whole = Range(m.range, in: raw) {
      country = prefixCountries[raw[r].lowercased()]
      name = String(raw[whole.upperBound...])
    }
    if let regex = bracketRegex {
      name = regex.stringByReplacingMatches(in: name, range: NSRange(name.startIndex..., in: name),
                                            withTemplate: " ")
    }
    var words = HomeView.normalizeForMatch(name).split(separator: " ")
      .map(String.init).filter { !noise.contains($0) }
    if country == nil, words.count >= 2, barePrefixes.contains(words[0]) {
      country = prefixCountries[words[0]]
      words.removeFirst()
    }
    return (country, words.joined(separator: " "))
  }

  /// Feeds numbered per provider — "NBA League Pass 3", NHL Centre Ice
  /// "GAME 3", "MLS Direct Kick". One guide's feed 3 is another provider's
  /// feed 64, so matching them by name would play the wrong game.
  static func isProviderNumberedFeed(_ name: String) -> Bool {
    let key = parse(name).key
    if ["league pass", "centre ice", "center ice", "direct kick", "sunday ticket"]
      .contains(where: key.contains) { return true }
    return numberedFeedRegex?.matches(key) ?? false
  }

  private static let numberedFeedRegex = try? NSRegularExpression(pattern: #"^(game|event|ppv)\s?\d+$"#)
  private static let callSignRegex = try? NSRegularExpression(
    pattern: #"^[KWXC][A-Z0-9]{2,4}-[A-Z]{1,3}\d?$"#)
  /// ESPN's "KFAA-TV" style station names.
  private static let espnStationRegex = try? NSRegularExpression(
    pattern: #"^[KWXC][A-Z0-9]{2,4}-(TV|DT|CD|LD)$"#)

  /// US/Mexican/Canadian over-the-air station call signs ("KFMS-LD",
  /// "XHCJH-TDT", "WPLG-DT") — local affiliates IPTV add-ons never carry.
  /// The suffix is required so networks like "CBS"/"CNN" aren't caught.
  static func isBroadcastCallSign(_ name: String) -> Bool {
    callSignRegex?.matches(name.trimmingCharacters(in: .whitespaces)) ?? false
  }

  /// Free streaming services that re-air a station's *news* 24/7 ("Tubi: WSOC
  /// Charlotte") — never the network broadcast carrying the game.
  private static let fastServicePrefixes = ["tubi", "xumo", "pluto", "samsung", "roku", "local now"]

  /// A local station in an add-on, matched by call sign as a whole word
  /// ("WSOC-DT" ↔ "NC | Charlotte | ABC WSOC", "US ABC (WSOC)"). Brackets are
  /// kept here — add-ons often put the call sign in them. 3, +1 when the name
  /// also names a team's market; 1 for "Amazon US:" news re-airs; nil for
  /// FAST news channels or no call-sign match.
  static func stationScore(addonName: String, callSign: String, markets: [String]) -> Int? {
    guard let base = callSign.split(separator: "-").first.map({ $0.lowercased() }),
          base.count >= 3 else { return nil }
    let padded = " " + HomeView.normalizeForMatch(addonName) + " "
    guard padded.contains(" \(base) ") else { return nil }
    let lower = addonName.lowercased()
    if fastServicePrefixes.contains(where: { lower.hasPrefix($0) }) { return nil }
    if lower.hasPrefix("amazon") { return 1 }
    let inMarket = markets.contains { padded.contains(" " + HomeView.normalizeForMatch($0) + " ") }
    return inMarket ? 4 : 3
  }

  /// Multi-word nicknames, so "Portland Trail Blazers" → "Portland".
  private static let twoWordNicknames = [
    "trail blazers", "red sox", "white sox", "blue jays", "maple leafs", "golden knights",
    "red wings", "blue jackets", "golden state", "red bulls",
  ]
  /// Team "cities" that aren't the TV market's city name.
  private static let marketAliases: [String: String] = [
    "la": "Los Angeles", "golden state": "San Francisco", "utah": "Salt Lake City",
    "indiana": "Indianapolis", "minnesota": "Minneapolis", "carolina": "Raleigh",
    "tampa bay": "Tampa", "new england": "Boston", "arizona": "Phoenix",
    "florida": "Miami", "vegas": "Las Vegas", "texas": "Dallas", "colorado": "Denver",
    "new jersey": "New York", "golden": "San Francisco",
  ]

  /// The TV market for a team's display name ("Charlotte Hornets" →
  /// "Charlotte", "LA Clippers" → "Los Angeles"), used to search an add-on
  /// for that market's local stations. nil when no usable city remains.
  static func market(forTeam team: String) -> String? {
    var name = HomeView.normalizeForMatch(team)
    if let nick = twoWordNicknames.first(where: { name.hasSuffix(" " + $0) }) {
      name = String(name.dropLast(nick.count + 1))
    } else if let space = name.lastIndex(of: " ") {
      name = String(name[..<space])
    } else {
      return nil
    }
    if let alias = marketAliases[name] { return alias }
    guard name.count >= 4 else { return nil }
    return name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }
      .joined(separator: " ")
  }

  /// ESPN broadcaster short names → the channel name add-ons use. Only
  /// abbreviations that don't already read as the channel's name.
  private static let broadcasterNames: [String: String] = [
    "nhl net": "NHL Network", "nba tv": "NBA TV", "mlb net": "MLB Network",
    "nfl net": "NFL Network", "mnmt": "Monumental Sports Network",
    "mnmt2": "Monumental Sports Network 2", "dsn": "Detroit SportsNet",
    "chsn": "CHSN Chicago Sports Network", "chsn+": "CHSN Plus",
    "nbc sports ba": "NBC Sports Bay Area", "nbcs-ba": "NBC Sports Bay Area",
    "nbcs-ca": "NBC Sports California", "nbc sports ca": "NBC Sports California",
    "nbcs-bos": "NBC Sports Boston", "nbcsb": "NBC Sports Boston",
    "nbcs-phi": "NBC Sports Philadelphia", "nbcsp": "NBC Sports Philadelphia",
    "nbcs-phi+": "NBC Sports Philadelphia Plus", "msgsn": "MSG Sportsnet",
    "msg+": "MSG Plus", "gcsen": "Gulf Coast Sports and Entertainment Network",
    "schn": "Space City Home Network", "sn": "Sportsnet", "sn1": "Sportsnet One",
    "sne": "Sportsnet East", "sno": "Sportsnet Ontario", "snp": "Sportsnet Pacific",
    "snw": "Sportsnet West", "sn360": "Sportsnet 360", "tvas": "TVA Sports",
    "tvas2": "TVA Sports 2", "yes": "YES Network", "kong": "KONG",
    "mytv": "MyNetworkTV",
  ]
  /// ESPN entries that aren't TV channels an add-on could carry: streaming
  /// services, team apps/sites, and "Scripps Sports" (a group of local
  /// stations — those come through the listings and market search instead).
  private static let notChannels = [
    "espn+", "prime video", "peacock", "paramount+", "max", "apple tv", "netflix",
    "youtube", "league pass", "power play", "nhl.tv", "mlb.tv", "scripps sports",
    "victory+", "fanatiz", "dazn",
  ]

  /// The add-on channel name for an ESPN broadcaster ("NHL Net" → "NHL
  /// Network", "DAZN (YES)" → "YES Network", "KFAA-TV" stays a call sign), or
  /// nil for streaming services and apps.
  static func channel(forBroadcaster raw: String) -> String? {
    var name = raw.trimmingCharacters(in: .whitespaces)
    // "DAZN (YES)": the bracketed part is the actual channel.
    if let open = name.firstIndex(of: "("), let close = name.lastIndex(of: ")"), open < close {
      name = String(name[name.index(after: open)..<close]).trimmingCharacters(in: .whitespaces)
    }
    let lower = name.lowercased()
    if lower.contains(".com") || lower.hasSuffix(" app") || lower.hasSuffix("+ app") { return nil }
    if let mapped = broadcasterNames[lower] { return mapped }
    if notChannels.contains(where: { lower == $0 || lower.hasPrefix($0 + " ") }) { return nil }
    if lower.hasPrefix("fdsn ") { return "FanDuel Sports " + name.dropFirst(5) }
    // "KFAA-TV" → "KFAA-DT"-style call sign so station matching applies.
    if espnStationRegex?.matches(name) == true {
      return String(name.prefix(while: { $0 != "-" })) + "-DT"
    }
    return name.count >= 2 ? name : nil
  }

  /// What to type into an add-on's channel search for a guide's channel name.
  static func searchQuery(_ epgName: String) -> String {
    parse(epgName).key
  }

  /// nil when the names refer to different channels; otherwise higher is
  /// closer: 3 exact, 2 one name extends the other ("bein sports en espanol"
  /// ⊂ "bein sports en espanol xtra"), 1 a short name prefixes a regional
  /// feed ("msg" ⊂ "msg zone 1"); +1 when the add-on's country prefix matches
  /// the guide's country, −1 when it names a different one.
  static func score(addonName: String, epgName: String, epgCountry: String) -> Int? {
    let a = parse(addonName), e = parse(epgName)
    guard a.key.count >= 3, e.key.count >= 3 else { return nil }
    var score: Int
    if a.key == e.key {
      score = 3
    } else if a.key.hasPrefix(e.key + " ") || e.key.hasPrefix(a.key + " ") {
      score = min(a.key.count, e.key.count) >= 6 ? 2 : 1
    } else {
      return nil
    }
    if let c = a.country {
      if c == epgCountry { score += 1 } else { score -= 1 }
    }
    return score
  }
}
