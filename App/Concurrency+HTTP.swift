import Foundation

// MARK: - Concurrency

extension Array where Element: Sendable {
  /// `map` with every transform running concurrently; results keep input order.
  func concurrentMap<T: Sendable>(_ transform: @escaping @Sendable (Element) async -> T) async -> [T] {
    await withTaskGroup(of: (Int, T).self) { group in
      for (i, element) in enumerated() {
        group.addTask { (i, await transform(element)) }
      }
      var out = [T?](repeating: nil, count: count)
      for await (i, value) in group { out[i] = value }
      return out.map { $0! }
    }
  }
}

extension Task where Failure == Never {
  /// The task's value if it finishes within `seconds`, else nil; the task
  /// itself keeps running either way. (`await task.value` ignores the
  /// waiter's cancellation, so racing it against a timer in a task group
  /// still waits for the task — this returns on whichever finishes first.)
  func value(waitingUpTo seconds: TimeInterval) async -> Success? {
    await withCheckedContinuation { (cont: CheckedContinuation<Success?, Never>) in
      let once = ResumeOnce(cont)
      let timer = Task<Void, Never> {
        try? await Task<Never, Never>.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
        once.resume(nil)
      }
      Task<Void, Never> {
        let value = await self.value
        timer.cancel()
        once.resume(value)
      }
    }
  }
}

/// A continuation that only the first `resume` reaches.
private final class ResumeOnce<T>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, Never>?

  init(_ continuation: CheckedContinuation<T, Never>) { self.continuation = continuation }

  func resume(_ value: T) {
    let c = lock.withLock { () -> CheckedContinuation<T, Never>? in
      defer { continuation = nil }
      return continuation
    }
    c?.resume(returning: value)
  }
}

/// A small expiring cache. Callers decide what's worth caching — typically
/// not empty/failed results, so a retry goes back to the network.
actor TTLCache<Key: Hashable & Sendable, Value: Sendable> {
  private var store: [Key: (value: Value, expiry: Date)] = [:]

  func get(_ key: Key) -> Value? {
    guard let entry = store[key], Date() < entry.expiry else { return nil }
    return entry.value
  }

  func set(_ value: Value, for key: Key, ttl: TimeInterval) {
    let now = Date()
    store = store.filter { $0.value.expiry > now }
    store[key] = (value, now.addingTimeInterval(ttl))
  }
}

extension NSRegularExpression {
  /// True when the pattern matches anywhere in `s`.
  func matches(_ s: String) -> Bool {
    firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
  }
}

// MARK: - HTTP

enum HTTP {
  /// Mobile Safari, for hosts that turn away unknown clients.
  static let safariUserAgent =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"

  /// GET `url`; nil on a transport error or a non-2xx status. With
  /// `maxBytes`, reading stops there — enough for a playlist's head without
  /// downloading a progressive video in full.
  static func get(_ url: URL, headers: [String: String] = [:], timeout: TimeInterval = 10,
                  maxBytes: Int? = nil,
                  session: URLSession = .shared) async -> (data: Data, response: HTTPURLResponse)? {
    var req = URLRequest(url: url, timeoutInterval: timeout)
    for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
    guard let maxBytes else {
      guard let (data, resp) = try? await session.data(for: req),
            let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
      return (data, http)
    }
    guard let (bytes, resp) = try? await session.bytes(for: req),
          let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { return nil }
    defer { bytes.task.cancel() }
    // AsyncBytes is buffered internally; collecting into a reserved byte
    // array (not Data.append per byte) keeps this cheap.
    var buffer: [UInt8] = []
    buffer.reserveCapacity(min(maxBytes, 1 << 16))
    do {
      for try await byte in bytes {
        buffer.append(byte)
        if buffer.count >= maxBytes { break }
      }
    } catch {
      if buffer.isEmpty { return nil }
    }
    return (Data(buffer), http)
  }
}

// MARK: - HLS playlists

/// The bits of HLS that stream checks share: fetch a playlist, list its URIs,
/// and step from a master playlist to its first variant.
enum HLSPlaylist {
  /// A playlist (or whatever the URL serves) — raw head bytes plus text with
  /// any BOM and surrounding whitespace removed.
  static func fetch(_ url: URL, headers: [String: String], timeout: TimeInterval,
                    maxBytes: Int = 512 * 1024) async -> (data: Data, text: String)? {
    guard let (data, _) = await HTTP.get(url, headers: headers, timeout: timeout, maxBytes: maxBytes)
    else { return nil }
    var text = String(decoding: data, as: UTF8.self)
    if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
    return (data, text.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  static func isMaster(_ text: String) -> Bool { text.contains("#EXT-X-STREAM-INF") }

  /// Non-tag lines resolved against `base`, in order: variant playlists in a
  /// master, segments in a media playlist.
  static func uris(in text: String, base: URL) -> [URL] {
    text.split(whereSeparator: \.isNewline).compactMap { raw in
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
      return URL(string: line, relativeTo: base)?.absoluteURL
    }
  }

  /// `text` itself for a media playlist; for a master, its first variant
  /// fetched with the same headers. nil when that variant can't be read.
  static func mediaPlaylist(_ text: String, at url: URL, headers: [String: String],
                            timeout: TimeInterval) async -> (text: String, url: URL)? {
    guard isMaster(text) else { return (text, url) }
    guard let variant = uris(in: text, base: url).first,
          let body = await fetch(variant, headers: headers, timeout: timeout)?.text else { return nil }
    return (body, variant)
  }
}
