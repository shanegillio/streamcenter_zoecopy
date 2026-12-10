import Foundation

/// What to do when a site's own player (WebView-player mode) shows its error
/// screen instead of video.
///
/// Why: StreamEast's player drops out mid-game ("This stream is not available
/// right now.") after a bad playlist refresh, and a person fixes it by tapping
/// Try again or picking another server — the stream itself is fine (simulator,
/// 2026-11-21: reload brought video back in ~1 s). So: reload first; if the
/// same server keeps failing, move to another free server; if the page keeps
/// failing regardless, give up so the next source gets a turn.
struct PlayerRecovery {
  enum Action: Equatable {
    case reload
    case switchServer(URL)
    case giveUp
  }

  /// Recoveries are counted over this window, so a long game can survive
  /// occasional dropouts while a page that keeps failing still gives up.
  static let window: TimeInterval = 180
  static let maxRecoveries = 5
  /// Errors on one server (within the window) before trying another.
  static let errorsBeforeSwitch = 2

  private var recoveries: [Date] = []
  private var errorsByServer: [String: [Date]] = [:]

  /// - Parameters:
  ///   - notStarted: the page says the event hasn't started — retrying won't help.
  ///   - current: the page showing the error.
  ///   - freeServers: the game's free server pages, in the site's order.
  mutating func next(notStarted: Bool, current: URL?, freeServers: [URL], now: Date = Date()) -> Action {
    if notStarted { return .giveUp }
    recoveries.removeAll { now.timeIntervalSince($0) >= Self.window }
    guard recoveries.count < Self.maxRecoveries else { return .giveUp }
    recoveries.append(now)

    let key = current.map(Self.serverKey) ?? ""
    var errors = (errorsByServer[key] ?? []).filter { now.timeIntervalSince($0) < Self.window }
    errors.append(now)
    errorsByServer[key] = errors
    if errors.count >= Self.errorsBeforeSwitch,
       let other = Self.server(after: current, in: freeServers) {
      return .switchServer(other)
    }
    return .reload
  }

  /// The server listed after `current` (wrapping), skipping `current` itself.
  static func server(after current: URL?, in servers: [URL]) -> URL? {
    guard !servers.isEmpty else { return nil }
    let keys = servers.map(serverKey)
    let cur = current.map(serverKey)
    let start = cur.flatMap { keys.firstIndex(of: $0) } ?? -1
    for offset in 1...servers.count {
      let i = (start + offset) % servers.count
      if keys[i] != cur { return servers[i] }
    }
    return nil
  }

  private static func serverKey(_ url: URL) -> String {
    let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
    return ((url.host ?? "") + path).lowercased()
  }
}
