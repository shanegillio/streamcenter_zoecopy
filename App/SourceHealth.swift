import Foundation

/// v2.30: rolling per-source health stats over a 7-day window.
///
/// Used by `PlayerView.buildAttempts` to order the attempt list by recent
/// success rate. Source-agnostic — no source IDs appear in code.
///
/// "Attempt" semantics: one attempt = one tap on a game that resulted in
/// PlayerView trying to extract a stream from that source. "Success" =
/// AVPlayer received a playable URL before all attempts were exhausted.
@MainActor
final class SourceHealth {
  static let shared = SourceHealth()

  /// Rolling window for the success-rate computation. Long enough to
  /// smooth over single bad nights; short enough that an aggressive
  /// site change shows up in ordering within a few days.
  static let window: TimeInterval = 7 * 24 * 60 * 60

  /// Demotion threshold. After at least `minAttemptsForDemotion`
  /// attempts, sources with success-rate below this go to the second
  /// wave of the attempt order.
  static let demotionThreshold: Double = 0.10
  static let minAttemptsForDemotion: Int = 5

  private struct Event: Codable {
    enum Kind: String, Codable { case attempt, success }
    let sourceID: String
    let kind: Kind
    let at: Date
  }

  private struct Stats {
    var attempts = 0
    var successes = 0
    var lastAttemptAt: Date?
    /// 0...1. nil when attempts == 0.
    var successRate: Double? {
      guard attempts > 0 else { return nil }
      return Double(successes) / Double(attempts)
    }
  }

  private var stats: [String: Stats] = [:]
  private var events: [Event] = []

  private init() {
    load()
    recomputeStats()
  }

  // MARK: Recording

  func recordAttempt(sourceID: String) {
    appendEvent(Event(sourceID: sourceID, kind: .attempt, at: Date()))
  }

  func recordSuccess(sourceID: String) {
    appendEvent(Event(sourceID: sourceID, kind: .success, at: Date()))
  }

  // MARK: Queries

  /// Orders the given source IDs by recent success rate, descending. Ties
  /// broken by recency of last attempt. Source-agnostic: no source-name
  /// branches.
  func orderedByHealth(_ sourceIDs: [String]) -> [String] {
    return sourceIDs.sorted { a, b in
      let sa = stats[a]
      let sb = stats[b]
      let ra = sa?.successRate ?? -1
      let rb = sb?.successRate ?? -1
      if ra != rb { return ra > rb }
      let la = sa?.lastAttemptAt ?? .distantPast
      let lb = sb?.lastAttemptAt ?? .distantPast
      return la > lb
    }
  }

  /// True iff the source's stats meet the demotion criteria. A demoted
  /// source still gets attempted — just only in the "second wave" if
  /// the high-health sources all returned nothing.
  func isDemoted(_ sourceID: String) -> Bool {
    guard let s = stats[sourceID], let rate = s.successRate else { return false }
    return s.attempts >= Self.minAttemptsForDemotion && rate < Self.demotionThreshold
  }

  // MARK: Internals

  private func appendEvent(_ event: Event) {
    events.append(event)
    pruneExpired()
    recomputeStats()
    save()
  }

  private func pruneExpired() {
    let cutoff = Date().addingTimeInterval(-Self.window)
    events.removeAll { $0.at < cutoff }
  }

  private func recomputeStats() {
    var byID: [String: Stats] = [:]
    for e in events {
      switch e.kind {
      case .attempt:
        byID[e.sourceID, default: Stats()].attempts += 1
        let last = byID[e.sourceID]?.lastAttemptAt ?? .distantPast
        if last < e.at { byID[e.sourceID]?.lastAttemptAt = e.at }
      case .success:
        byID[e.sourceID, default: Stats()].successes += 1
      }
    }
    stats = byID
  }

  // MARK: Persistence

  private static let storageKey = "SourceHealth.events.v1"

  private func load() {
    guard let data = UserDefaults.standard.data(forKey: Self.storageKey),
          let decoded = try? JSONDecoder().decode([Event].self, from: data)
    else { return }
    events = decoded
    pruneExpired()
  }

  private func save() {
    guard let data = try? JSONEncoder().encode(events) else { return }
    UserDefaults.standard.set(data, forKey: Self.storageKey)
  }
}
