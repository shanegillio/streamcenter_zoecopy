import Foundation

// MARK: - Source kind

/// How a source produces streams. A `.website` is an aggregator site we load in
/// a WebView and walk to find the stream; a `.stremioAddon` is a Stremio add-on
/// whose HTTP API hands us stream URLs directly — no site traversal at all.
enum StreamSourceKind: String, Codable {
  case website
  case stremioAddon
}

// MARK: - Stremio add-on protocol models

/// The subset of a Stremio add-on manifest we use. Decoding is lenient: add-ons
/// in the wild omit fields freely, and `resources` may mix plain strings with
/// `{ "name": "stream", "types": [...] }` objects.
struct StremioManifest: Decodable, Sendable {
  let id: String?
  let catalogs: [Catalog]
  let resources: [String]

  struct Catalog: Decodable, Sendable {
    let type: String
    let id: String
    let name: String?
    let extra: [Extra]

    struct Extra: Decodable, Sendable {
      let name: String
      let isRequired: Bool
      let options: [String]

      init(name: String, isRequired: Bool = false, options: [String] = []) {
        self.name = name
        self.isRequired = isRequired
        self.options = options
      }

      enum CodingKeys: String, CodingKey { case name, isRequired, options }
      init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        isRequired = (try? c.decode(Bool.self, forKey: .isRequired)) ?? false
        options = (try? c.decode([String].self, forKey: .options)) ?? []
      }
    }

    init(type: String, id: String, name: String?, extra: [Extra]) {
      self.type = type
      self.id = id
      self.name = name
      self.extra = extra
    }

    enum CodingKeys: String, CodingKey { case type, id, name, extra }
    init(from decoder: Decoder) throws {
      let c = try decoder.container(keyedBy: CodingKeys.self)
      type = try c.decode(String.self, forKey: .type)
      id = try c.decode(String.self, forKey: .id)
      name = try? c.decode(String.self, forKey: .name)
      extra = (try? c.decode([Extra].self, forKey: .extra)) ?? []
    }

    /// Browsable without user input (no required extra like `search`/`genre`).
    var isBrowsable: Bool { !extra.contains(where: \.isRequired) }
    var supportsSearch: Bool { extra.contains(where: { $0.name == "search" }) }
    var supportsSkip: Bool { extra.contains(where: { $0.name == "skip" }) }
    /// A required `genre` (e.g. StreamViX's per-league event catalogs): the
    /// catalog can only be read one option at a time.
    var requiredGenreOptions: [String]? {
      guard let genre = extra.first(where: { $0.name == "genre" }), genre.isRequired,
            !genre.options.isEmpty,
            !extra.contains(where: { $0.isRequired && $0.name != "genre" }) else { return nil }
      return genre.options
    }
  }

  private struct NamedResource: Decodable { let name: String }

  enum CodingKeys: String, CodingKey { case id, catalogs, resources }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try? c.decode(String.self, forKey: .id)
    catalogs = (try? c.decode([Catalog].self, forKey: .catalogs)) ?? []
    var names: [String] = []
    if var list = try? c.nestedUnkeyedContainer(forKey: .resources) {
      while !list.isAtEnd {
        if let s = try? list.decode(String.self) {
          names.append(s)
        } else if let r = try? list.decode(NamedResource.self) {
          names.append(r.name)
        } else {
          _ = try? list.decode(DiscardedValue.self)
        }
      }
    }
    resources = names
  }

  var providesStreams: Bool { resources.contains("stream") }

  /// The catalogs we can read. Unconfigured MediaFusion lists none, yet still
  /// serves its live-TV directory and channel search to anyone who asks; a
  /// configured install lists them itself.
  var readableCatalogs: [Catalog] {
    guard catalogs.isEmpty, (id ?? "").lowercased().contains("mediafusion") else { return catalogs }
    return [
      Catalog(type: "tv", id: "live_tv", name: "Live TV", extra: [.init(name: "skip")]),
      Catalog(type: "tv", id: "mediafusion_search_tv", name: "TV Search",
              extra: [.init(name: "search", isRequired: true)]),
    ]
  }

  /// Catalog types (and id/name keywords) that carry live events or channels.
  /// Bridge-style add-ons mix these with dozens of slow movie/series scrapers,
  /// and the type isn't standard — `tv` (CNCVerse), `sport` (highfly),
  /// `events` (MediaFusion) — so when any live-looking catalog exists we read
  /// only those, otherwise every catalog.
  private static let liveCatalogTypes: Set<String> = [
    "tv", "events", "event", "channel", "channels", "sport", "sports", "live",
  ]
  private static let liveCatalogKeywords = ["live", "sport", "event"]

  var relevantCatalogs: [Catalog] {
    let all = readableCatalogs
    let live = all.filter { c in
      if Self.liveCatalogTypes.contains(c.type.lowercased()) { return true }
      let label = (c.id + " " + (c.name ?? "")).lowercased()
      return Self.liveCatalogKeywords.contains(where: label.contains)
    }
    return live.isEmpty ? all : live
  }
}

/// Consumes one unknown JSON value so an unkeyed container can advance past it.
private struct DiscardedValue: Decodable {
  init(from decoder: Decoder) throws {}
}

/// A catalog entry. Beyond `name`, add-ons hide the event's teams and start
/// time in many places — poster-card URLs, base64 ids, release info — so we
/// keep every field that might carry them (see StremioMetaText.swift).
struct StremioMeta: Decodable, Sendable {
  let id: String
  let type: String
  let name: String
  let description: String?
  let poster: String?
  let background: String?
  let genres: [String]
  let releaseInfo: String?
  /// Non-standard but common start-time field (StreamViX).
  let eventStart: String?
  /// Release dates of the entry's videos (Flix puts the exact start here).
  let videoReleased: [String]
  /// Non-standard flag some add-ons set on "nothing today" stand-in entries.
  let isPlaceholder: Bool

  private struct Video: Decodable { let released: String? }

  enum CodingKeys: String, CodingKey {
    case id, type, name, description, poster, background, genres, releaseInfo
    case eventStart, videos
    case placeholder = "_placeholder"
  }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    id = try c.decode(String.self, forKey: .id)
    type = (try? c.decode(String.self, forKey: .type)) ?? ""
    name = (try? c.decode(String.self, forKey: .name)) ?? ""
    description = try? c.decode(String.self, forKey: .description)
    poster = try? c.decode(String.self, forKey: .poster)
    background = try? c.decode(String.self, forKey: .background)
    genres = (try? c.decode([String].self, forKey: .genres)) ?? []
    releaseInfo = try? c.decode(String.self, forKey: .releaseInfo)
    eventStart = try? c.decode(String.self, forKey: .eventStart)
    videoReleased = ((try? c.decode([Video].self, forKey: .videos)) ?? []).compactMap(\.released)
    isPlaceholder = (try? c.decode(Bool.self, forKey: .placeholder)) ?? false
  }
}

struct StremioStream: Decodable, Sendable {
  let url: URL?
  let name: String?
  let title: String?
  /// Request headers the add-on says the stream host requires
  /// (`behaviorHints.proxyHeaders.request`) — usually Referer/Origin/UA.
  let requestHeaders: [String: String]
  /// The add-on stream endpoint this came from (its catalog entry), so a
  /// playback outcome can be credited to that entry. Set after decoding.
  var endpoint: URL? = nil

  private struct BehaviorHints: Decodable {
    let proxyHeaders: ProxyHeaders?
    struct ProxyHeaders: Decodable { let request: [String: String]? }
  }

  private init(url: URL?, name: String?, title: String?, requestHeaders: [String: String]) {
    self.url = url
    self.name = name
    self.title = title
    self.requestHeaders = requestHeaders
  }

  /// A stream found outside any add-on (EmbedResolver on a website's game
  /// page), so it can go through the same trial/proxy/watchdog path.
  static func direct(url: URL, label: String, headers: [String: String]) -> StremioStream {
    StremioStream(url: url, name: label, title: nil, requestHeaders: headers)
  }

  /// IPTV ("Xtream Codes") servers behind channel add-ons hand out raw MPEG-TS
  /// (`/live/<user>/<pass>/<id>.ts`), which AVPlayer can't play — but the same
  /// servers usually also serve the channel as HLS at the `.m3u8` path
  /// (verified on MediaFusion's TUDN / Fox Sports AU feeds). Returns that
  /// HLS twin to try first.
  var hlsAlternate: StremioStream? {
    guard let url, url.pathExtension.lowercased() == "ts" else { return nil }
    let hls = url.deletingPathExtension().appendingPathExtension("m3u8")
    var twin = StremioStream(url: hls, name: name, title: title, requestHeaders: requestHeaders)
    twin.endpoint = endpoint
    return twin
  }

  enum CodingKeys: String, CodingKey { case url, name, title, behaviorHints }
  init(from decoder: Decoder) throws {
    let c = try decoder.container(keyedBy: CodingKeys.self)
    url = (try? c.decode(String.self, forKey: .url)).flatMap(URL.init(string:))
    name = try? c.decode(String.self, forKey: .name)
    title = try? c.decode(String.self, forKey: .title)
    let hints = try? c.decode(BehaviorHints.self, forKey: .behaviorHints)
    requestHeaders = hints?.proxyHeaders?.request ?? [:]
  }

  /// Only direct HTTP(S) URLs can go to AVPlayer. Torrent (`infoHash`),
  /// YouTube (`ytId`) and `externalUrl` entries have no `url` and are skipped.
  var isPlayable: Bool {
    guard let url, let scheme = url.scheme?.lowercased(),
          scheme == "http" || scheme == "https" else { return false }
    return !Self.isPlaceholder(url) && !isSetupPrompt
  }

  /// An add-on telling the user to set it up again instead of giving a stream
  /// — Sports Streams answers every game with "Please reinstall the addon" →
  /// `https://sports.highfly.to/configure` once a personal link is required.
  var isSetupPrompt: Bool {
    let text = label.lowercased()
    if ["reinstall the addon", "reinstall the add-on", "configure the addon",
        "please configure", "please reinstall"].contains(where: text.contains) { return true }
    return url?.path.lowercased().hasSuffix("/configure") == true
  }

  /// Add-ons answer "nothing available" with a stand-in stream rather than an
  /// empty list — MediaFusion serves `/static/exceptions/no_streams_live.mp4`
  /// (an error clip), CNCVerse a dead `https://no_link.m3u8`. Playing one would
  /// look like success, so they're never candidates.
  static func isPlaceholder(_ url: URL) -> Bool {
    let path = url.path.lowercased()
    let file = url.lastPathComponent.lowercased()
    let host = (url.host ?? "").lowercased()
    return path.contains("/exceptions/")
      || file.hasPrefix("no_stream") || file.hasPrefix("no_link")
      || host.hasPrefix("no_link") || host.hasPrefix("no_stream")
  }

  var label: String {
    [name, title].compactMap { $0 }.joined(separator: " — ")
  }
}

// MARK: - Stream preflight

/// Cheap pre-check of a stream before handing it to AVPlayer, which otherwise
/// costs a 10 s playback wait per dead stream. Rejects streams that are
/// unreachable, aren't playlists, or use formats AVPlayer can't play: DASH
/// manifests and CENC-style `SAMPLE-AES-CTR` / Widevine / PlayReady encryption
/// (common in add-on mirrors of DRM'd services — Stremio's own player can
/// decrypt these, AVPlayer can't).
enum StremioStreamPreflight {
  /// - Parameter live: the game is on now. A finite clip — a complete HLS
  ///   playlist or a plain video file — can't be a game in progress; add-ons
  ///   park "starting soon" slates on game entries (CNCVerse's PlayFy NBA
  ///   entries, 2026-11-23), and playing one hides that there's no real feed.
  static func isLikelyPlayable(_ url: URL, headers: [String: String], live: Bool = false) async -> Bool {
    if url.pathExtension.lowercased() == "mpd" { return false }
    // Only the head matters (a playlist fits in a few KB).
    guard let head = await HLSPlaylist.fetch(url, headers: headers, timeout: 6, maxBytes: 65536)
    else { return false }
    let text = head.text
    guard text.hasPrefix("#EXTM3U") else {
      // Raw MPEG-TS (sync byte 0x47 every 188 bytes): AVPlayer only plays TS
      // inside HLS, and fails these with "Operation Stopped".
      if Self.isMPEGTS(head.data) { return false }
      // Otherwise a progressive file (MP4, …): finite, so not a live game.
      return !live && !text.lowercased().contains("<html")
    }
    if usesUnsupportedEncryption(text) { return false }
    guard HLSPlaylist.isMaster(text) else { return !(live && isFinite(text)) }
    // Master playlist: keys live in the media playlists, so check the first.
    guard let media = await HLSPlaylist.mediaPlaylist(text, at: url, headers: headers, timeout: 6)
    else { return false }
    return media.text.hasPrefix("#EXTM3U") && !usesUnsupportedEncryption(media.text)
      && !(live && isFinite(media.text))
  }

  /// A complete (on-demand) media playlist: it ends, so it isn't live.
  static func isFinite(_ playlist: String) -> Bool {
    playlist.contains("#EXT-X-ENDLIST") || playlist.contains("#EXT-X-PLAYLIST-TYPE:VOD")
  }

  static func usesUnsupportedEncryption(_ playlist: String) -> Bool {
    let keyLines = playlist.split(whereSeparator: \.isNewline)
      .filter { $0.hasPrefix("#EXT-X-KEY") || $0.hasPrefix("#EXT-X-SESSION-KEY") }
      .map { $0.lowercased() }
    return keyLines.contains { line in
      line.contains("sample-aes-ctr") || line.contains("sample-aes-cenc")
        || line.contains("edef8ba9-79d6-4ace-a3c8-27dcd51d21ed")  // Widevine
        || line.contains("com.widevine") || line.contains("playready")
        || line.contains("9a04f079-9840-4286-ab92-e65be0885f95")  // PlayReady
    }
  }

  static func isMPEGTS(_ data: Data) -> Bool {
    let b = [UInt8](data.prefix(377))
    return b.count >= 377 && b[0] == 0x47 && b[188] == 0x47 && b[376] == 0x47
  }
}

// MARK: - StremioAddonSource

/// A source backed by a Stremio add-on. Listing time: read the add-on's
/// browsable catalogs and match their entries to today's canonical games by
/// team name; each match is stored as the add-on's stream endpoint
/// (`<base>/stream/<type>/<id>.json`). Tap time: `PlayerView` fetches that
/// endpoint and plays the returned URLs directly.
struct StremioAddonSource: StreamSource {
  let name: String
  /// Add-on base URL — the manifest URL minus `/manifest.json`. Keeps the path
  /// because configured add-ons encode their settings there.
  let baseURL: URL

  var id: String { Self.sourceID(for: baseURL) }
  var kind: StreamSourceKind { .stremioAddon }

  static func sourceID(for baseURL: URL) -> String {
    (baseURL.host ?? "") + baseURL.path
  }

  /// Accepts what users actually paste: `stremio://host/path/manifest.json`,
  /// `https://host/path/manifest.json`, or the bare base. Returns the base.
  static func normalizedBaseURL(from raw: String) -> URL? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.lowercased().hasPrefix("stremio://") {
      s = "https://" + s.dropFirst("stremio://".count)
    } else if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
      s = "https://" + s
    }
    guard var comps = URLComponents(string: s), comps.host != nil else { return nil }
    comps.query = nil
    comps.fragment = nil
    // Work on the encoded path: configured add-ons keep percent-encoded
    // settings (JSON/base64) in it, which must reach the server unchanged.
    var path = comps.percentEncodedPath
    if path.hasSuffix("/manifest.json") { path.removeLast("/manifest.json".count) }
    while path.hasSuffix("/") { path.removeLast() }
    comps.percentEncodedPath = path
    return comps.url
  }

  // MARK: Endpoints

  /// What a Stremio client lets through unencoded in a path component
  /// (encodeURIComponent, minus a few marks): ids like `cnc:ab/cd+ef=` and
  /// extras like "Basket & Co" must stay one component.
  private static let componentAllowed = CharacterSet(
    charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

  private static func encode(_ s: String) -> String {
    s.addingPercentEncoding(withAllowedCharacters: componentAllowed) ?? s
  }

  /// `<base><encodedPath>`. The base's own path is kept byte for byte:
  /// configured add-ons keep percent-encoded settings in it.
  private func endpoint(_ encodedPath: String) -> URL {
    guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return baseURL }
    comps.percentEncodedPath += encodedPath
    return comps.url ?? baseURL
  }

  var manifestURL: URL { endpoint("/manifest.json") }

  /// `<base>/catalog/<type>/<id>[/<k>=<v>&…].json`. Extra values are encoded
  /// like a query string (what Stremio itself sends), so "Ice Hockey" or
  /// "Basket & Co" survive the path.
  func catalogURL(_ catalog: StremioManifest.Catalog, extras: [(String, String)] = []) -> URL {
    let extraPath = extras.isEmpty ? ""
      : "/" + extras.map { Self.encode($0.0) + "=" + Self.encode($0.1) }.joined(separator: "&")
    return endpoint("/catalog/\(Self.encode(catalog.type))/\(Self.encode(catalog.id))\(extraPath).json")
  }

  func catalogURL(_ catalog: StremioManifest.Catalog, search: String) -> URL {
    catalogURL(catalog, extras: [("search", search)])
  }

  func streamURL(type: String, id: String) -> URL {
    endpoint("/stream/\(Self.encode(type))/\(Self.encode(id)).json")
  }

  /// True when `url` is one of this add-on's stream endpoints (i.e. a
  /// listing-time match) rather than the bare base URL.
  func isStreamEndpoint(_ url: URL) -> Bool {
    url.path.hasPrefix(baseURL.path + "/stream/") && url.pathExtension == "json"
  }

  // MARK: Networking

  private static func fetchJSON<T: Decodable>(_ type: T.Type, from url: URL,
                                              timeout: TimeInterval = 10) async -> T? {
    guard let (data, _) = await HTTP.get(url, headers: ["Accept": "application/json"], timeout: timeout)
    else { return nil }
    return try? JSONDecoder().decode(T.self, from: data)
  }

  /// Manifests, so a listing refresh and the taps after it don't each refetch.
  private static let manifestCache = TTLCache<URL, StremioManifest>()
  /// Catalog and search pages, already indexed — the tap-time lookup reuses
  /// what the listing refresh just read instead of re-fetching and
  /// re-indexing thousands of channel entries.
  private static let catalogCache = TTLCache<URL, [IndexedStremioMeta]>()
  /// Raw stream responses, briefly, so `setupURL(among:)` right after
  /// `streams(atAll:)` reuses them.
  private static let streamCache = TTLCache<URL, [StremioStream]>()

  func fetchManifest() async -> StremioManifest? {
    if let cached = await Self.manifestCache.get(manifestURL) { return cached }
    guard let manifest = await Self.fetchJSON(StremioManifest.self, from: manifestURL) else { return nil }
    await Self.manifestCache.set(manifest, for: manifestURL, ttl: 600)
    return manifest
  }

  /// Fetches the manifest for the Add Source check, explaining any failure in
  /// plain language — a dead add-on (rate-limited, parked behind a fake
  /// "verification" page, gone) otherwise just reads as "couldn't load".
  func checkManifest() async -> Result<StremioManifest, ManifestProblem> {
    var req = URLRequest(url: manifestURL, timeoutInterval: 15)
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: req)
    } catch let error as URLError {
      switch error.code {
      case .timedOut: return .failure(.init("The add-on server didn't respond."))
      case .cannotFindHost, .dnsLookupFailed:
        return .failure(.init("The add-on's address couldn't be found."))
      case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
           .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
        return .failure(.init("Couldn't make a secure connection to the add-on server."))
      case .notConnectedToInternet: return .failure(.init("You're offline."))
      default: return .failure(.init("Couldn't reach the add-on server."))
      }
    } catch {
      return .failure(.init("Couldn't reach the add-on server."))
    }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    switch status {
    case 200: break
    case 401, 403, 429, 503:
      return .failure(.init("The add-on server is refusing requests (HTTP \(status))."))
    case 404:
      return .failure(.init("There's no add-on manifest at this address (HTTP 404)."))
    default:
      return .failure(.init("The add-on server returned an error (HTTP \(status))."))
    }
    let head = String(decoding: data.prefix(512), as: UTF8.self)
      .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if head.isEmpty { return .failure(.init("The add-on server returned an empty response.")) }
    if head.hasPrefix("<") {
      return .failure(.init("The server returned a web page instead of an add-on manifest."))
    }
    guard let manifest = try? JSONDecoder().decode(StremioManifest.self, from: data) else {
      return .failure(.init("This doesn't look like a Stremio add-on manifest."))
    }
    guard manifest.providesStreams else {
      return .failure(.init("This add-on doesn't provide streams."))
    }
    await Self.manifestCache.set(manifest, for: manifestURL, ttl: 600)
    // Some add-ons only work from a personal link and answer every stream
    // request with a "reinstall/configure" prompt. Probe one catalog entry so
    // that shows up here rather than as "no playable streams" at play time.
    // Short timeouts: a slow probe counts as a pass, not a reason to make the
    // user wait.
    if let catalog = manifest.relevantCatalogs.first(where: \.isBrowsable),
       let entry = await entries(at: catalogURL(catalog), timeout: 4)
         .first(where: { !$0.meta.isPlaceholder }),
       let setup = await setupURL(among: [streamURL(type: entry.meta.type, id: entry.meta.id)],
                                  timeout: 4) {
      return .failure(.init("This add-on needs to be set up first. Open \(setup.absoluteString) to get your personal add-on link, then paste that link here."))
    }
    return .success(manifest)
  }

  /// A user-facing reason the manifest check failed.
  struct ManifestProblem: Error {
    let message: String
    init(_ message: String) { self.message = message }
  }

  private struct CatalogResponse: Decodable { let metas: [StremioMeta]? }
  private struct StreamResponse: Decodable { let streams: [StremioStream]? }

  /// A catalog or search page, indexed for matching. Placeholders are kept
  /// here so `skip` offsets count what the add-on actually returned. Empty
  /// results (failures, timeouts, MediaFusion's throttle) aren't cached, so a
  /// retry hits the network again. Five minutes by default: the guide
  /// re-matches every minute, and add-ons throttle (MediaFusion goes quiet
  /// after ~10 searches a minute).
  private func entries(at url: URL, timeout: TimeInterval = 8,
                       cacheFor ttl: TimeInterval = 300) async -> [IndexedStremioMeta] {
    if let cached = await Self.catalogCache.get(url) { return cached }
    let metas = await Self.fetchJSON(CatalogResponse.self, from: url, timeout: timeout)?.metas ?? []
    let entries = metas.map(IndexedStremioMeta.init)
    if !entries.isEmpty { await Self.catalogCache.set(entries, for: url, ttl: ttl) }
    return entries
  }

  /// One catalog (optionally one genre of it), following `skip` pagination for
  /// up to `maxPages` pages — some add-ons only show part of today's events on
  /// the first page (sports.highfly.dev's `sports_today` had 37 + 60 more).
  /// Page sizes aren't predictable (highfly: 42, then 20s), so we keep paging
  /// while pages add new ids, but never past `deadline`: slow add-ons
  /// (CNCVerse ≈ 5 s per request) then keep their first pages instead of
  /// blowing the caller's time budget.
  private func catalogEntries(_ catalog: StremioManifest.Catalog, genre: String?,
                              deadline: Date, maxPages: Int = 4) async -> [IndexedStremioMeta] {
    let base: [(String, String)] = genre.map { [("genre", $0)] } ?? []
    var all = await entries(at: catalogURL(catalog, extras: base))
    guard catalog.supportsSkip else { return all }
    var seen = Set(all.map(\.meta.id))
    for _ in 1..<maxPages where !all.isEmpty {
      let remaining = deadline.timeIntervalSinceNow
      guard remaining > 1 else { break }
      let url = catalogURL(catalog, extras: base + [("skip", String(all.count))])
      let page = await entries(at: url, timeout: min(6, remaining))
      // Add-ons that ignore `skip` return page one again — nothing fresh.
      let fresh = page.filter { seen.insert($0.meta.id).inserted }
      guard !fresh.isEmpty else { break }
      all += fresh
    }
    return all
  }

  /// Words an add-on might use as a genre for `league`'s games: the league
  /// itself, its sport, and the sport's common synonyms.
  static func genreKeywords(for league: SportLeague) -> [String] {
    var words = [league.displayName]
    switch ESPNScoreboardService.apiPath(for: league)?.sport {
    case "soccer": words += ["soccer", "football", "calcio", "futbol"]
    case "football": words += ["american football", "nfl"]
    case "hockey": words += ["hockey", "ice hockey", "nhl"]
    case "basketball": words += ["basketball", "basket"]
    case "baseball": words += ["baseball"]
    case "mma": words += ["combat sports", "mma", "ufc", "boxing", "fight"]
    case "racing": words += ["racing", "motorsport", "formula 1", "f1"]
    default: break
    }
    return words.map(HomeView.normalizeForMatch).filter { !$0.isEmpty }
  }

  /// For catalogs that can only be read one genre at a time, the options that
  /// fit these games' leagues (capped, since each option is a request).
  private func genres(of catalog: StremioManifest.Catalog, for games: [Game]) -> [String] {
    guard let options = catalog.requiredGenreOptions else { return [] }
    let keywords = Set(games.map(\.league)).flatMap(Self.genreKeywords)
    let picked = options.filter { option in
      let o = HomeView.normalizeForMatch(option)
      guard o.count >= 2 else { return false }
      return keywords.contains { k in o.contains(k) || (o.count >= 3 && k.contains(o)) }
    }
    return Array(picked.prefix(4))
  }

  /// One catalog's entries plus what kind of listing it is.
  struct CatalogGroup {
    let catalog: StremioManifest.Catalog
    let entries: [IndexedStremioMeta]
    let style: CatalogStyle
  }

  /// What a catalog lists — decided from its own entries, so each catalog is
  /// matched the way its data supports: events by their team names, channels
  /// by which channel the TV listings say is airing the game.
  enum CatalogStyle {
    /// Per-game entries ("Le Havre vs PSG", start times) — CNCVerse events,
    /// highfly, StremVerse, Flix.
    case events
    /// TV channels ("UK: TNT SPORT 1", "JioTV+ Star Sports") — MediaFusion,
    /// TvVoo, iptv-org, CNCVerse's JIO TV catalogs.
    case channels

    /// Events when at least a fifth of entries look like events (a start
    /// time or an "A vs B"-shaped name); channel lists have neither.
    static func classify(_ entries: [IndexedStremioMeta]) -> CatalogStyle {
      guard !entries.isEmpty else { return .channels }
      return entries.filter(\.looksLikeEvent).count * 5 >= entries.count ? .events : .channels
    }
  }

  /// Every relevant catalog — browsable ones paginated, required-genre ones
  /// read per matching genre — fetched in parallel, indexed and classified.
  /// Results keep catalog order.
  private func browseCatalogs(_ manifest: StremioManifest, for games: [Game],
                              within budget: TimeInterval) async -> [CatalogGroup] {
    let deadline = Date().addingTimeInterval(budget)
    var jobs: [(catalog: StremioManifest.Catalog, genre: String?)] = []
    for catalog in manifest.relevantCatalogs {
      if catalog.isBrowsable {
        jobs.append((catalog, nil))
      } else {
        jobs += genres(of: catalog, for: games).map { (catalog, $0) }
      }
    }
    let batches = await jobs.concurrentMap { job in
      await catalogEntries(job.catalog, genre: job.genre, deadline: deadline)
    }
    return zip(jobs, batches).compactMap { job, batch in
      let entries = batch.filter { !$0.meta.isPlaceholder }
      guard !entries.isEmpty else { return nil }
      return CatalogGroup(catalog: job.catalog, entries: entries, style: .classify(entries))
    }
  }

  /// Streams at a stream endpoint, playable ones only, in the add-on's order.
  func streams(at endpoint: URL) async -> [StremioStream] {
    await allStreams(at: endpoint).filter(\.isPlayable).map { stream in
      var tagged = stream
      tagged.endpoint = endpoint
      return tagged
    }
  }

  private func allStreams(at endpoint: URL, timeout: TimeInterval = 20) async -> [StremioStream] {
    if let cached = await Self.streamCache.get(endpoint) { return cached }
    let streams = await Self.fetchJSON(StreamResponse.self, from: endpoint, timeout: timeout)?.streams ?? []
    if !streams.isEmpty { await Self.streamCache.set(streams, for: endpoint, ttl: 30) }
    return streams
  }

  /// When every stream the add-on returns for `endpoints` is a "set me up
  /// again" prompt, the page it points to (e.g. its configure page). nil
  /// when any real stream came back, or no prompt names a URL.
  func setupURL(among endpoints: [URL]) async -> URL? {
    await setupURL(among: endpoints, timeout: 20)
  }

  private func setupURL(among endpoints: [URL], timeout: TimeInterval) async -> URL? {
    var prompt: URL?
    for endpoint in endpoints.prefix(3) {
      let all = await allStreams(at: endpoint, timeout: timeout)
      if all.contains(where: { !$0.isSetupPrompt && $0.url != nil }) { return nil }
      prompt = prompt ?? all.first(where: \.isSetupPrompt)?.url
    }
    return prompt
  }

  /// Streams from every endpoint, fetched in parallel, concatenated in
  /// endpoint order with duplicate URLs dropped (catalogs of one add-on often
  /// list the same game and return overlapping mirrors).
  func streams(atAll endpoints: [URL]) async -> [StremioStream] {
    let batches = await endpoints.concurrentMap { await streams(at: $0) }
    var seen = Set<String>()
    return batches.joined()
      .flatMap { stream in [stream.hlsAlternate, stream].compactMap { $0 } }
      .filter {
        guard let key = $0.url?.absoluteString else { return false }
        return seen.insert(key).inserted
      }
  }

  /// Stream endpoints of every entry matching `game`, deduplicated.
  private func endpoints(for entries: [IndexedStremioMeta], matching game: Game) -> [URL] {
    var seen = Set<String>()
    let matcher = GameTextMatcher(game)
    return entries.filter { Self.entry($0, matches: game, using: matcher) }
      .map { streamURL(type: $0.meta.type, id: $0.meta.id) }
      .filter { seen.insert($0.absoluteString).inserted }
  }

  // MARK: StreamSource

  func matchedGameURLs(amongCanonical games: [Game]) async -> [String: URL] {
    guard let manifest = await fetchManifest(), manifest.providesStreams else { return [:] }
    // HomeView abandons a source after 15 s; leave room for the manifest
    // fetch and matching so the pages we did get aren't thrown away.
    let entries = await browseCatalogs(manifest, for: games, within: 10).flatMap(\.entries)
    var out: [String: URL] = [:]
    for game in games {
      if let first = endpoints(for: entries, matching: game).first {
        out[game.id] = first
      }
    }
    return out
  }

  /// Tap-time resolution: EVERY stream endpoint for `game`, using only the
  /// lookups this add-on's catalogs support:
  /// 1. Any entry naming the game — event entries, or a channel whose
  ///    description says what's on now (TvVoo) — from the catalogs (usually
  ///    cached from listing time).
  /// 2. Event catalogs: the add-on's own search, by team name.
  /// 3. Channel catalogs: the TV listings say which channel airs the game;
  ///    find that channel in the add-on.
  /// Every matching entry is returned, since one may be a dead placeholder
  /// while another for the same game has working mirrors.
  func streamEndpoints(for game: Game) async -> [URL] {
    guard let manifest = await fetchManifest(), manifest.providesStreams else { return [] }
    let groups = await browseCatalogs(manifest, for: [game], within: 10)
    let direct = endpoints(for: groups.flatMap(\.entries), matching: game)
    if !direct.isEmpty { return direct }

    let relevant = manifest.relevantCatalogs
    func key(_ c: StremioManifest.Catalog) -> String { c.type + "/" + c.id }
    let styleByCatalog = Dictionary(groups.map { (key($0.catalog), $0.style) },
                                    uniquingKeysWith: { a, _ in a })
    let hasEvents = groups.contains { $0.style == .events }
    // A catalog we couldn't browse (search-only, like MediaFusion's TV search)
    // takes the add-on's overall style.
    let hasChannels = groups.contains { $0.style == .channels } || (!hasEvents && !relevant.isEmpty)
    func style(of c: StremioManifest.Catalog) -> CatalogStyle {
      styleByCatalog[key(c)] ?? (hasEvents ? .events : .channels)
    }

    if hasEvents {
      let searchCatalogs = relevant.filter { $0.supportsSearch && style(of: $0) == .events }
      let found = await searchEntries(in: searchCatalogs,
                                      queries: [game.homeTeam, game.awayTeam].filter { !$0.isEmpty })
      let searched = endpoints(for: found, matching: game)
      if !searched.isEmpty { return searched }
    }
    guard hasChannels else { return [] }
    let channelEntries = groups.filter { $0.style == .channels }.flatMap(\.entries)
    let channelSearch = relevant.filter { $0.supportsSearch && style(of: $0) == .channels }
    return await channelEndpoints(for: game, browsedChannels: channelEntries,
                                  searchCatalogs: channelSearch)
  }

  /// Runs every query against every catalog in parallel; results keep
  /// (catalog, query) order.
  private func searchEntries(in catalogs: [StremioManifest.Catalog], queries: [String],
                             cacheFor ttl: TimeInterval = 120) async -> [IndexedStremioMeta] {
    let jobs = catalogs.flatMap { c in queries.map { (catalog: c, query: $0) } }
    let found = await jobs.concurrentMap { job in
      await entries(at: catalogURL(job.catalog, search: job.query), cacheFor: ttl)
    }
    return found.joined().filter { !$0.meta.isPlaceholder }
  }

  // MARK: Channel fallback

  /// For channel catalogs: ask the TV listings which channels are airing
  /// `game`, then find those channels in this add-on — among the channels
  /// already browsed and via the add-on's channel search. Ranked by how sure
  /// the listings are, then how well the names agree.
  private func channelEndpoints(for game: Game, browsedChannels: [IndexedStremioMeta],
                                searchCatalogs: [StremioManifest.Catalog]) async -> [URL] {
    let schedule = await ScheduleAggregator.shared.todaysGames(forceRefresh: false)
    // Provider-numbered feeds (League Pass 3, Centre Ice "GAME 3") can't be
    // matched across providers. Networks (MSG, YES, NBC Sports Boston) and
    // local stations by call sign ("WSOC-DT") are matched separately: many
    // NBA games now air only on local TV, and IPTV add-ons carry those
    // stations under names like "NC | Charlotte | ABC WSOC".
    let all = await SportsEPG.shared.channels(for: game, among: schedule, waitingUpTo: 10)
      .filter { !ChannelName.isProviderNumberedFeed($0.name) }
    // ESPN's broadcaster list is authoritative for US games and covers
    // networks the TV listings lack entirely (NESN, Detroit SportsNet), so its
    // channels go first, scored above any listing match.
    let espn = game.broadcasters.compactMap(ChannelName.channel(forBroadcaster:))
    func espnHit(_ name: String) -> SportsEPG.ChannelHit {
      SportsEPG.ChannelHit(name: name, country: "US", score: 6)
    }
    let espnNetworks = espn.filter { !ChannelName.isBroadcastCallSign($0) }.map(espnHit)
    let espnStations = espn.filter { ChannelName.isBroadcastCallSign($0) }.map(espnHit)
    let networkHits = Array((espnNetworks + all.filter { !ChannelName.isBroadcastCallSign($0.name) })
      .prefix(6))
    let stationHits = Array((espnStations + all.filter { ChannelName.isBroadcastCallSign($0.name) })
      .prefix(24))
    let hits = networkHits + stationHits
    guard !hits.isEmpty else { return [] }

    // MediaFusion silently degrades search after ~10 queries in a minute
    // (200 OK, 0–1 results), so keep this to a few distinct names and cache
    // them — a channel directory doesn't change from one game to the next.
    // Channels that have already played for these networks/stations on this
    // add-on (AddonLearning) go first — and their networks need no search,
    // which is what keeps a tap under MediaFusion's search throttle.
    @Sendable func channelKey(_ hit: SportsEPG.ChannelHit) -> String {
      ChannelName.isBroadcastCallSign(hit.name)
        ? String(hit.name.prefix(while: { $0 != "-" })).lowercased()
        : ChannelName.parse(hit.name).key
    }
    let sourceID = id
    let learned: [(url: URL, key: String)] = await MainActor.run {
      var out: [(URL, String)] = []
      for hit in hits {
        let key = channelKey(hit)
        for ch in AddonLearning.shared.knownEntries(sourceID: sourceID, channelKey: key) {
          out.append((streamURL(type: ch.type, id: ch.id), key))
        }
      }
      return out
    }
    let learnedKeys = Set(learned.map(\.key))

    var queries: [String] = []
    for hit in networkHits where !learnedKeys.contains(channelKey(hit)) {
      let q = ChannelName.searchQuery(hit.name)
      if !q.isEmpty, !queries.contains(q) { queries.append(q) }
      if queries.count == 4 { break }
    }
    // One search per team market finds all of its local stations at once
    // ("Charlotte" → "NC | Charlotte | ABC WSOC", "US: WSOC Charlotte", …),
    // far cheaper than one search per call sign.
    let markets = [game.homeTeam, game.awayTeam].compactMap(ChannelName.market(forTeam:))
    if stationHits.contains(where: { !learnedKeys.contains(channelKey($0)) }) {
      for m in markets where !queries.contains(m) { queries.append(m) }
    }
    var searched = queries.isEmpty ? [] :
      await searchEntries(in: searchCatalogs, queries: queries, cacheFor: 1800)
    // Every search empty is MediaFusion's throttle, not "no such channel":
    // back off briefly and ask once more (empty results aren't cached).
    if !queries.isEmpty, !searchCatalogs.isEmpty, searched.isEmpty {
      try? await Task.sleep(nanoseconds: 2_000_000_000)
      searched = await searchEntries(in: searchCatalogs, queries: queries, cacheFor: 1800)
    }
    var bestByID: [String: (score: Int, meta: StremioMeta, key: String)] = [:]
    for meta in (browsedChannels + searched).map(\.meta) {
      for (rank, hit) in hits.enumerated() {
        let nameScore: Int?
        if ChannelName.isBroadcastCallSign(hit.name) {
          nameScore = ChannelName.stationScore(addonName: meta.name, callSign: hit.name,
                                               markets: markets)
        } else {
          nameScore = ChannelName.score(addonName: meta.name, epgName: hit.name,
                                        epgCountry: hit.country)
        }
        guard let nameScore else { continue }
        // Listing confidence dominates; earlier hits and closer names break ties.
        let score = hit.score * 100 - rank * 10 + nameScore
        if (bestByID[meta.id]?.score ?? .min) < score {
          bestByID[meta.id] = (score, meta, channelKey(hit))
        }
      }
    }
    let ranked: [(url: URL, key: String)] = bestByID.values.sorted { $0.score > $1.score }
      .prefix(10)
      .map { (streamURL(type: $0.meta.type.isEmpty ? "tv" : $0.meta.type, id: $0.meta.id), $0.key) }

    // Learned first, then fresh matches; anything whose streams all failed
    // recently goes to the back. Note each endpoint's channel for learning.
    var seen = Set<String>()
    let merged = (learned + ranked).filter { seen.insert($0.url.absoluteString).inserted }
    return await MainActor.run {
      for e in merged { AddonLearning.shared.note(endpoint: e.url, channelKey: e.key) }
      let failed = { (u: URL) in AddonLearning.shared.recentlyFailed(sourceID: sourceID, endpoint: u) }
      return merged.map(\.url).filter { !failed($0) } + merged.map(\.url).filter(failed)
    }
  }

  // MARK: Matching

  /// An entry matches when both teams appear anywhere in its recovered text
  /// (title, description, genres, poster-URL params, decoded id) and, when both
  /// sides have a start time, they're within `maxStartSkew` — so a search hit
  /// for next week's rematch isn't taken for tonight's game.
  static func entry(_ entry: IndexedStremioMeta, matches game: Game,
                    using matcher: GameTextMatcher? = nil) -> Bool {
    guard (matcher ?? GameTextMatcher(game)).matches(entry.paddedText) else { return false }
    if let a = entry.start, let b = game.scheduledTime, game.timeIsKnown {
      return abs(a.timeIntervalSince(b)) <= maxStartSkew
    }
    return true
  }

  /// Wide enough for zone slop (add-ons that print local time as UTC) and
  /// late listings; narrow enough to rule out another day's fixture.
  static let maxStartSkew: TimeInterval = 18 * 3600
}
