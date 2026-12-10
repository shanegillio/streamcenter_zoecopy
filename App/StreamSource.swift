import Foundation
import SwiftUI

protocol StreamSource {
  var id: String { get }
  var name: String { get }
  var baseURL: URL { get }
  var kind: StreamSourceKind { get }

  /// v2.32: the source's only job. For each canonical Game in `games`,
  /// return the per-game page URL on this source whose anchor text or
  /// href contains both team names. Empty when this source has no
  /// matches today.
  func matchedGameURLs(amongCanonical games: [Game]) async -> [String: URL]
}

extension StreamSource {
  var kind: StreamSourceKind { .website }
}

/// Type-erased wrapper around any `StreamSource` so the registry can
/// hold them in a single array regardless of concrete type.
struct AnyStreamSource: Identifiable, Equatable {
  let id: String
  let name: String
  let baseURL: URL
  let kind: StreamSourceKind
  let isBuiltIn: Bool
  private let _matchedGameURLs: ([Game]) async -> [String: URL]

  init<S: StreamSource>(_ source: S, builtIn: Bool = false) {
    id = source.id
    name = source.name
    baseURL = source.baseURL
    kind = source.kind
    isBuiltIn = builtIn
    _matchedGameURLs = source.matchedGameURLs(amongCanonical:)
  }

  func matchedGameURLs(amongCanonical games: [Game]) async -> [String: URL] {
    await _matchedGameURLs(games)
  }

  /// The add-on client for a `.stremioAddon` source; nil for websites.
  var stremioAddon: StremioAddonSource? {
    kind == .stremioAddon ? StremioAddonSource(name: name, baseURL: baseURL) : nil
  }

  /// Builds the concrete source for a kind. Websites are stored as the site
  /// root; add-ons keep their full base path (it carries their configuration).
  static func make(kind: StreamSourceKind, name: String, url: URL) -> AnyStreamSource {
    switch kind {
    case .website:
      return AnyStreamSource(CustomStreamSource(name: name, baseURL: GameURLResolver.rootURL(url)))
    case .stremioAddon:
      return AnyStreamSource(StremioAddonSource(name: name, baseURL: url))
    }
  }

  /// True for input that can only be a Stremio add-on: a `stremio://` link or
  /// a URL ending in `manifest.json`. Used to correct the source type when the
  /// Add Source picker was left on its "Website" default.
  static func looksLikeStremioAddon(_ urlString: String) -> Bool {
    let s = urlString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !s.isEmpty else { return false }
    let path = s.split(separator: "?").first.map(String.init) ?? s
    return s.hasPrefix("stremio://") || path.hasSuffix("/manifest.json") || path == "manifest.json"
  }

  /// Parses user input into the URL a source of `kind` is stored under.
  static func normalizedURL(_ urlString: String, kind: StreamSourceKind) -> URL? {
    switch kind {
    case .stremioAddon:
      return StremioAddonSource.normalizedBaseURL(from: urlString)
    case .website:
      var cleaned = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
      if !cleaned.hasPrefix("http://") && !cleaned.hasPrefix("https://") {
        cleaned = "https://" + cleaned
      }
      guard let parsed = URL(string: cleaned), parsed.host != nil else { return nil }
      // Store the site root; the app derives game URLs from there by reading
      // the site, so a pasted deep link shouldn't pin the source to one game.
      return GameURLResolver.rootURL(parsed)
    }
  }

  static func == (lhs: AnyStreamSource, rhs: AnyStreamSource) -> Bool {
    lhs.id == rhs.id
  }
}

@Observable
final class SourceRegistry {
  static let shared = SourceRegistry()

  private(set) var sources: [AnyStreamSource]
  var selectedSource: AnyStreamSource
  /// v2.23: the set of source IDs the user has enabled for stream
  /// resolution. Multiple sources can be active simultaneously; the
  /// HomeView orchestrator pools their scrapes for gap-filling against
  /// ESPN's canonical listing, and on-tap stream resolution tries each
  /// in turn. `selectedSource` is retained for backwards compatibility
  /// with code paths not yet migrated; it's the "primary" of the pool.
  var enabledSourceIDs: Set<String> {
    didSet {
      UserDefaults.standard.set(Array(enabledSourceIDs), forKey: Self.enabledSourceIDsKey)
    }
  }

  /// Computed pool: every added source whose id is in `enabledSourceIDs`.
  /// Order follows `sources` (insertion order). Empty when no sources are
  /// enabled — HomeView treats that as "ESPN-only listing".
  var enabledSources: [AnyStreamSource] {
    sources.filter { enabledSourceIDs.contains($0.id) }
  }

  // Per-source recent scrape diagnostics, surfaced by the in-app
  // Settings → Source Diagnostics view. Keeps the last 30 entries per source.
  private var scrapeDiagnostics: [String: [ScrapeDiagnostic]] = [:]
  // The most recent scraped link list per source, used by DiagnosticsView to
  // show the raw extracted anchors/cards.
  private var lastScrapeLinks: [String: [ScrapedLink]] = [:]

  private static let customSourcesKey  = "customSources"
  private static let enabledSourceIDsKey = "enabledSourceIDs_v2.23"

  private init() {
    var all: [AnyStreamSource] = []
    if let saved = UserDefaults.standard.array(forKey: Self.customSourcesKey) as? [[String: String]] {
      for entry in saved {
        if let name = entry["name"], let urlStr = entry["url"], let url = URL(string: urlStr) {
          // Entries saved before source kinds existed have no "kind" key and
          // are websites. A website is always the site root — `make` re-roots
          // it, self-healing any entry a prior version persisted as a deep
          // game link (which would make every fetch start from one stale page).
          var kind = entry["kind"].flatMap(StreamSourceKind.init(rawValue:)) ?? .website
          var sourceURL = url
          // Self-heal add-ons saved as websites (the Add Source picker
          // defaulted to Website): the root URL was stored, but the pasted
          // manifest URL usually survives as the name.
          if kind == .website, AnyStreamSource.looksLikeStremioAddon(name),
             let base = StremioAddonSource.normalizedBaseURL(from: name) {
            kind = .stremioAddon
            sourceURL = base
          }
          all.append(AnyStreamSource.make(kind: kind, name: name, url: sourceURL))
        }
      }
    }
    sources = all
    selectedSource = all.first ?? AnyStreamSource(
      CustomStreamSource(name: "None", baseURL: URL(string: "about:blank")!),
      builtIn: false
    )
    if let persisted = UserDefaults.standard.array(forKey: Self.enabledSourceIDsKey) as? [String] {
      enabledSourceIDs = Set(persisted)
    } else {
      enabledSourceIDs = Set(all.map(\.id))
    }
  }

  // MARK: - Scrape diagnostics (Settings → Source Diagnostics)

  func recordScrape(_ diagnostic: ScrapeDiagnostic, links: [ScrapedLink], for sourceID: String) {
    var entries = scrapeDiagnostics[sourceID] ?? []
    entries.insert(diagnostic, at: 0)
    if entries.count > 30 { entries = Array(entries.prefix(30)) }
    scrapeDiagnostics[sourceID] = entries
    if !links.isEmpty {
      lastScrapeLinks[sourceID] = links
    }
  }

  func recentScrapes(for sourceID: String) -> [ScrapeDiagnostic] {
    scrapeDiagnostics[sourceID] ?? []
  }

  func lastLinks(for sourceID: String) -> [ScrapedLink] {
    lastScrapeLinks[sourceID] ?? []
  }

  func addSource(name: String, urlString: String, kind: StreamSourceKind = .website) -> Bool {
    let kind = AnyStreamSource.looksLikeStremioAddon(urlString) ? .stremioAddon : kind
    guard let url = AnyStreamSource.normalizedURL(urlString, kind: kind) else { return false }
    let source = AnyStreamSource.make(kind: kind, name: name, url: url)
    guard !sources.contains(where: { $0.id == source.id }) else { return false }
    sources.append(source)
    // v2.23: newly-added sources are enabled by default — the v2.23 pool
    // model means "added" and "enabled" should be the same thing until
    // the user explicitly toggles one off in Settings.
    enabledSourceIDs.insert(source.id)
    persistCustomSources()
    return true
  }

  /// Edits an existing custom source's name and URL. Returns false when the
  /// name is empty, the URL is invalid, or the new host collides with a
  /// *different* existing source. The source id is derived from the host, so
  /// changing the host changes the id — we migrate the enabled flag and the
  /// current selection onto the new id so nothing silently drops out.
  @discardableResult
  func updateSource(_ source: AnyStreamSource, name: String, urlString: String,
                    kind: StreamSourceKind? = nil) -> Bool {
    guard let idx = sources.firstIndex(where: { $0.id == source.id }) else { return false }
    let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else { return false }
    let kind = AnyStreamSource.looksLikeStremioAddon(urlString) ? .stremioAddon : (kind ?? source.kind)
    guard let url = AnyStreamSource.normalizedURL(urlString, kind: kind) else { return false }
    let replacement = AnyStreamSource.make(kind: kind, name: trimmedName, url: url)
    let newID = replacement.id
    if newID != source.id, sources.contains(where: { $0.id == newID }) { return false }
    sources[idx] = replacement
    if source.id != newID {
      if enabledSourceIDs.contains(source.id) {
        enabledSourceIDs.remove(source.id)
        enabledSourceIDs.insert(newID)
      }
      scrapeDiagnostics[newID] = scrapeDiagnostics.removeValue(forKey: source.id)
      lastScrapeLinks[newID] = lastScrapeLinks.removeValue(forKey: source.id)
    }
    if selectedSource.id == source.id { selectedSource = replacement }
    persistCustomSources()
    return true
  }

  func removeSource(_ source: AnyStreamSource) {
    guard !source.isBuiltIn else { return }
    sources.removeAll { $0.id == source.id }
    enabledSourceIDs.remove(source.id)
    if selectedSource == source {
      selectedSource = sources.first ?? AnyStreamSource(
        CustomStreamSource(name: "None", baseURL: URL(string: "about:blank")!),
        builtIn: false
      )
    }
    persistCustomSources()
  }

  private func persistCustomSources() {
    let custom = sources.filter { !$0.isBuiltIn }.map {
      ["name": $0.name, "url": $0.baseURL.absoluteString, "kind": $0.kind.rawValue]
    }
    UserDefaults.standard.set(custom, forKey: Self.customSourcesKey)
  }
}
