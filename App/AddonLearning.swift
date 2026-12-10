import Foundation

/// What a channel-style add-on has taught us about itself, learned from
/// playback outcomes and persisted across launches.
///
/// Why: finding a game's channel on MediaFusion costs channel searches, and
/// MediaFusion silently returns empty results after ~10 searches a minute — so
/// a first tap often found nothing, or found a dead copy of the right channel,
/// and only a retry (after the throttle cooled) worked. Once a channel has
/// actually played for a network ("NBC Sports Boston" → `US : NBC Sports
/// Boston`, mf1693907), we remember it and go straight there next time: no
/// search, no throttle. Channels whose streams all failed are tried last for a
/// while rather than first. (Stream hosts are learned separately, in
/// StreamHostMemory, keyed by the add-on's source id.)
@MainActor
final class AddonLearning {
  static let shared = AddonLearning()

  /// An add-on entry that played for a channel.
  struct Channel: Codable, Equatable {
    let id: String
    let type: String
    var lastGood: Date
  }

  /// "sourceID|channel key" → channels that played, most recent first.
  private var learned: [String: [Channel]] = [:]
  /// "sourceID|entry id" → when its streams last all failed.
  private var failedAt: [String: Date] = [:]
  /// Endpoint → channel key it was found for, noted during the current
  /// lookup so a later success can be filed under the right channel.
  private var noted: [String: String] = [:]

  /// How long a failed channel stays at the back of the queue.
  private static let failurePenalty: TimeInterval = 6 * 3600
  private static let maxPerChannel = 4

  private init() { load() }

  // MARK: Lookup

  /// Entries that have played for `channelKey` on this add-on, best first.
  func knownEntries(sourceID: String, channelKey: String) -> [Channel] {
    learned[Self.key(sourceID, channelKey)] ?? []
  }

  /// True when every stream behind `endpoint` failed recently.
  func recentlyFailed(sourceID: String, endpoint: URL) -> Bool {
    guard let id = Self.entryID(endpoint),
          let at = failedAt[Self.key(sourceID, id)] else { return false }
    return Date().timeIntervalSince(at) < Self.failurePenalty
  }

  /// Remember which channel an endpoint was chosen for.
  func note(endpoint: URL, channelKey: String) {
    noted[endpoint.absoluteString] = channelKey
  }

  // MARK: Outcomes

  /// A stream behind `endpoint` played steadily.
  func recordSuccess(sourceID: String, endpoint: URL) {
    guard let id = Self.entryID(endpoint), let type = Self.entryType(endpoint) else { return }
    failedAt[Self.key(sourceID, id)] = nil
    if let channelKey = noted[endpoint.absoluteString] {
      let k = Self.key(sourceID, channelKey)
      var list = learned[k] ?? []
      list.removeAll { $0.id == id }
      list.insert(Channel(id: id, type: type, lastGood: Date()), at: 0)
      learned[k] = Array(list.prefix(Self.maxPerChannel))
    }
    save()
  }

  /// No stream behind `endpoint` played. A learned channel that keeps
  /// failing is forgotten, so a stale memory can't block a fresh search.
  func recordFailure(sourceID: String, endpoint: URL) {
    guard let id = Self.entryID(endpoint) else { return }
    failedAt[Self.key(sourceID, id)] = Date()
    if let channelKey = noted[endpoint.absoluteString] {
      learned[Self.key(sourceID, channelKey)]?.removeAll { $0.id == id }
    }
    save()
  }

  // MARK: Helpers

  private static func key(_ a: String, _ b: String) -> String { a + "|" + b }

  /// `…/stream/tv/mf1693907.json` → "mf1693907"; `…/cnc%3Aab%2Fcd.json` →
  /// "cnc:ab/cd". Split on the encoded path, since ids may contain "/".
  static func entryID(_ endpoint: URL) -> String? {
    let parts = encodedPathComponents(endpoint)
    guard let last = parts.last, last.hasSuffix(".json") else { return nil }
    let id = String(last.dropLast(5))
    return id.removingPercentEncoding ?? id
  }

  /// `…/stream/tv/mf1693907.json` → "tv".
  static func entryType(_ endpoint: URL) -> String? {
    let parts = encodedPathComponents(endpoint)
    guard parts.count >= 2 else { return nil }
    let type = parts[parts.count - 2]
    return type.removingPercentEncoding ?? type
  }

  private static func encodedPathComponents(_ url: URL) -> [String] {
    let path = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedPath ?? url.path
    return path.split(separator: "/").map(String.init)
  }

  // MARK: Persistence

  private static let storageKey = "AddonLearning.v1"

  private struct Stored: Codable {
    var learned: [String: [Channel]]
    var failedAt: [String: Date]
  }

  private func load() {
    guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
          let stored = try? JSONDecoder().decode(Stored.self, from: data) else { return }
    learned = stored.learned
    // Drop expired failures on load.
    failedAt = stored.failedAt.filter { Date().timeIntervalSince($0.value) < Self.failurePenalty }
  }

  private func save() {
    let stored = Stored(learned: learned, failedAt: failedAt)
    if let data = try? JSONEncoder().encode(stored) {
      UserDefaults.standard.set(data, forKey: Self.storageKey)
    }
  }
}
