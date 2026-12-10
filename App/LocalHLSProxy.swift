import Foundation
import Network

/// A tiny HTTP server on 127.0.0.1 that sits between AVPlayer and add-on HLS
/// streams, so AVPlayer sees a stable, well-behaved playlist even when the
/// upstream isn't.
///
/// While AirPlaying (`sharesOnLAN`), it also serves on the phone's Wi-Fi
/// address: AirPlay hands the TV the stream's URL and the TV fetches it
/// itself — it can't reach 127.0.0.1, and it can't send the headers these
/// streams need. Through the proxy the TV gets the same fixed-up stream the
/// phone would play, headers added here.
///
/// Why: IPTV ("Xtream") lines behind channel add-ons like MediaFusion answer
/// the channel URL (`best-line.live/live/<user>/<pass>/<id>.m3u8`) with a 302
/// to a short-lived signed session. Played directly, AVPlayer follows that
/// redirect once, keeps polling the session URL, and freezes 2–5 s in when the
/// shared line 403s it. Measured fixes, all done here:
/// - **Fresh session per poll.** Every playlist request re-fetches the
///   *original* channel URL, which mints a new working session.
/// - **Stable segment URLs.** Each session signs the same segment with a new
///   token; AVPlayer treats changing URLs for one media sequence as a corrupt
///   playlist ("Media Entry URL not match previous playlist") and stalls. We
///   serve segments (and init maps/keys, which need the same headers) at
///   local URLs keyed by their (session-independent) file name, mapped to the
///   newest signed upstream URL.
/// - **403 recovery.** If a segment or variant playlist fetch is refused,
///   mint a fresh session from the playlist that lists it, take that
///   session's URL, and retry.
/// - **Last-good playlist.** A failed refresh re-serves the previous playlist
///   instead of an error, which would make AVPlayer restart from the live edge.
final class LocalHLSProxy: @unchecked Sendable {
  static let shared = LocalHLSProxy()

  private let lock = NSLock()
  private let queue = DispatchQueue(label: "LocalHLSProxy", attributes: .concurrent)
  /// One listener on 127.0.0.1, and — once AirPlay first needs it — one on
  /// every interface (keyed by `lan`). The second is only opened on demand so
  /// iOS's local-network prompt doesn't come up for people who never AirPlay.
  private var listeners: [Bool: NWListener] = [:]
  private var ports: [Bool: UInt16] = [:]
  private var readyWaiters: [Bool: [CheckedContinuation<UInt16?, Never>]] = [:]
  private var _sharesOnLAN = false
  /// Lets devices on the Wi-Fi (the AirPlay receiver) fetch streams, and
  /// makes new stream URLs use the Wi-Fi address. Set while AirPlaying.
  var sharesOnLAN: Bool {
    get { lock.withLock { _sharesOnLAN } }
    set { lock.withLock { _sharesOnLAN = newValue } }
  }
  /// Registered streams, least recently used first. Only the newest few are
  /// kept so channel surfing doesn't accumulate state.
  private var streams: [(id: String, stream: Stream)] = []
  private static let maxStreams = 8
  private let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.httpMaximumConnectionsPerHost = 6
    return URLSession(configuration: config)
  }()

  /// Per-stream state. Guarded by `lock`.
  final class Stream {
    let headers: [String: String]
    /// Playlist id → upstream URL. "main" is the stream's own URL (fetched
    /// fresh each time); variants point into the newest session.
    var playlists: [String: URL] = [:]
    /// Variant playlist id → the playlist listing it, re-read for a fresh
    /// session when the variant's URL stops working.
    var playlistParent: [String: String] = [:]
    /// Media key (segment, init map, key) → where to fetch it now.
    var media: [String: MediaRef] = [:]
    /// Playlist id → how many times it has been rewritten.
    var generation: [String: Int] = [:]
    /// Playlists whose media are told apart by query, not file name.
    var queryKeyed: Set<String> = []
    /// Playlist id → last playlist body served.
    var lastGood: [String: Data] = [:]
    /// Recently fetched segment bodies, for AVPlayer's byte-range re-requests.
    private var segmentCache: [String: Data] = [:]
    private var segmentOrder: [String] = []
    private var cachedBytes = 0

    init(headers: [String: String]) { self.headers = headers }

    func cached(_ key: String) -> Data? { segmentCache[key] }

    func cache(_ data: Data, for key: String) {
      guard segmentCache[key] == nil else { return }
      segmentCache[key] = data
      segmentOrder.append(key)
      cachedBytes += data.count
      while segmentOrder.count > 6 || cachedBytes > 24 << 20, segmentOrder.count > 1 {
        cachedBytes -= segmentCache.removeValue(forKey: segmentOrder.removeFirst())?.count ?? 0
      }
    }

    func dropCache() {
      segmentCache = [:]
      segmentOrder = []
      cachedBytes = 0
    }
  }

  struct MediaRef {
    let url: URL
    /// Playlist that lists it (refreshed for a new signed URL on 403).
    let parent: String
    /// The parent's generation that last listed it.
    let seen: Int
  }

  // MARK: Public

  /// A local URL that plays `url` through the proxy, or nil if the server
  /// couldn't start (callers then play `url` directly).
  /// While `sharesOnLAN`, the URL uses the phone's Wi-Fi address, which an
  /// AirPlay receiver can fetch too.
  func localURL(for url: URL, headers: [String: String]) async -> URL? {
    let lanHost = sharesOnLAN ? Self.wifiAddress() : nil
    guard let port = await start(lan: lanHost != nil) else { return nil }
    // Unguessable: on the Wi-Fi, the id is all that stands between a stream
    // and anyone else on the network.
    let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()
    let stream = Stream(headers: headers)
    stream.playlists["main"] = url
    lock.withLock {
      // Playback moves to the new stream: older ones keep their mappings
      // (a late request still works) but not their cached segment bytes.
      for entry in streams { entry.stream.dropCache() }
      streams.append((String(id), stream))
      if streams.count > Self.maxStreams { streams.removeFirst() }
    }
    return URL(string: "http://\(lanHost ?? "127.0.0.1"):\(port)/\(id)/main.m3u8")
  }

  /// True for a URL this proxy serves on the Wi-Fi — one an AirPlay
  /// receiver can play.
  func isSharedURL(_ url: URL) -> Bool {
    guard let host = url.host, host != "127.0.0.1",
          let port = lock.withLock({ ports[true] }) else { return false }
    return host == Self.wifiAddress() && url.port == Int(port)
  }

  /// The phone's IPv4 address on Wi-Fi (en0), if connected.
  static func wifiAddress() -> String? {
    var list: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&list) == 0, let first = list else { return nil }
    defer { freeifaddrs(list) }
    for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
      let ifa = p.pointee
      guard String(cString: ifa.ifa_name) == "en0", let addr = ifa.ifa_addr,
            addr.pointee.sa_family == UInt8(AF_INET) else { continue }
      var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
      guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                        nil, 0, NI_NUMERICHOST) == 0 else { continue }
      return String(cString: host)
    }
    return nil
  }

  /// The stream registered as `id`, marked most recently used.
  private func stream(_ id: String) -> Stream? {
    lock.withLock {
      guard let i = streams.firstIndex(where: { $0.id == id }) else { return nil }
      let entry = streams.remove(at: i)
      streams.append(entry)
      return entry.stream
    }
  }

  // MARK: Server lifecycle

  private func start(lan: Bool) async -> UInt16? {
    if let p = lock.withLock({ ports[lan] }), p != 0 { return p }
    return await withCheckedContinuation { (cont: CheckedContinuation<UInt16?, Never>) in
      let shouldCreate: Bool = lock.withLock {
        readyWaiters[lan, default: []].append(cont)
        return listeners[lan] == nil
      }
      guard shouldCreate else { return }
      func finish(_ port: UInt16?) {
        let waiters = lock.withLock { () -> [CheckedContinuation<UInt16?, Never>] in
          if let port { ports[lan] = port } else { listeners[lan] = nil; ports[lan] = nil }
          defer { readyWaiters[lan] = [] }
          return readyWaiters[lan] ?? []
        }
        waiters.forEach { $0.resume(returning: port) }
      }
      do {
        let params = NWParameters.tcp
        if !lan {
          params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        }
        let l = try NWListener(using: params)
        l.newConnectionHandler = { [weak self] conn in
          guard let self else { conn.cancel(); return }
          if lan, !self.admits(conn.endpoint) { conn.cancel(); return }
          self.handle(conn)
        }
        l.stateUpdateHandler = { state in
          switch state {
          case .ready:
            let p = l.port?.rawValue ?? 0
            finish(p == 0 ? nil : p)
          case .failed, .cancelled:
            finish(nil)
          default:
            break
          }
        }
        lock.withLock { listeners[lan] = l }
        l.start(queue: queue)
      } catch {
        finish(nil)
      }
    }
  }

  /// Who may use the Wi-Fi listener: the phone itself always (its AVPlayer
  /// plays the Wi-Fi URL too), other devices only while AirPlaying.
  private func admits(_ endpoint: NWEndpoint) -> Bool {
    guard case .hostPort(let host, _) = endpoint else { return false }
    let v4: IPv4Address?
    switch host {
    case .ipv4(let a): v4 = a
    case .ipv6(let a): if a.isLoopback { return true }; v4 = a.asIPv4
    default: v4 = nil
    }
    guard let v4 else { return false }
    if v4.isLoopback || sharesOnLAN { return true }
    return Self.wifiAddress().flatMap { IPv4Address($0) } == v4
  }

  // MARK: HTTP

  private func handle(_ conn: NWConnection) {
    conn.start(queue: queue)
    receiveRequest(conn, buffer: Data())
  }

  private func receiveRequest(_ conn: NWConnection, buffer: Data) {
    conn.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
      guard let self else { conn.cancel(); return }
      var buf = buffer
      if let data { buf.append(data) }
      if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: buf[..<end.lowerBound], as: UTF8.self)
        Task { await self.respond(to: head, on: conn) }
      } else if done || error != nil || buf.count > 64 * 1024 {
        conn.cancel()
      } else {
        self.receiveRequest(conn, buffer: buf)
      }
    }
  }

  private func respond(to head: String, on conn: NWConnection) async {
    let lines = head.components(separatedBy: "\r\n")
    let parts = lines.first?.split(separator: " ") ?? []
    guard parts.count >= 2 else { return send(conn, status: 400, type: "text/plain", body: Data()) }
    let path = String(parts[1])
    let range = lines.first { $0.lowercased().hasPrefix("range:") }
      .flatMap { Self.parseRange(String($0.dropFirst(6))) }
    let comps = path.split(separator: "/").map(String.init)
    guard comps.count == 2, let stream = stream(comps[0]) else {
      return send(conn, status: 404, type: "text/plain", body: Data())
    }
    let name = comps[1]
    if name.hasSuffix(".m3u8") {
      let pid = String(name.dropLast(5))
      if let body = await playlist(pid, stream: stream) {
        send(conn, status: 200, type: "application/vnd.apple.mpegurl", body: body)
      } else {
        send(conn, status: 502, type: "text/plain", body: Data())
      }
    } else if let data = await segment(name, stream: stream) {
      send(conn, status: 200, type: Self.contentType(for: name), body: data, range: range)
    } else {
      send(conn, status: 502, type: "text/plain", body: Data())
    }
  }

  private func send(_ conn: NWConnection, status: Int, type: String, body: Data,
                    range: ClosedRange<Int>? = nil) {
    var payload = body
    var code = status
    var extra = ""
    if let range, status == 200, !body.isEmpty {
      let lo = min(range.lowerBound, body.count - 1)
      let hi = min(range.upperBound, body.count - 1)
      payload = body.subdata(in: lo..<(hi + 1))
      code = 206
      extra = "Content-Range: bytes \(lo)-\(hi)/\(body.count)\r\n"
    }
    let reason = [200: "OK", 206: "Partial Content", 400: "Bad Request",
                  404: "Not Found", 502: "Bad Gateway"][code] ?? "OK"
    let header = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\n" +
      "Content-Length: \(payload.count)\r\n\(extra)Accept-Ranges: bytes\r\n" +
      "Cache-Control: no-cache\r\nConnection: close\r\n\r\n"
    conn.send(content: Data(header.utf8) + payload, completion: .contentProcessed { _ in
      conn.cancel()
    })
  }

  private static func parseRange(_ value: String) -> ClosedRange<Int>? {
    let v = value.trimmingCharacters(in: .whitespaces)
    guard v.hasPrefix("bytes=") else { return nil }
    let nums = v.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
    guard nums.count == 2, let lo = Int(nums[0]) else { return nil }
    let hi = Int(nums[1]) ?? Int.max - 1
    return lo <= hi ? lo...hi : nil
  }

  private static func contentType(for name: String) -> String {
    switch (name as NSString).pathExtension.lowercased() {
    case "ts": return "video/mp2t"
    case "aac": return "audio/aac"
    case "mp4", "m4s", "m4v": return "video/mp4"
    case "m4a": return "audio/mp4"
    case "vtt", "webvtt": return "text/vtt"
    default: return "application/octet-stream"
    }
  }

  // MARK: Upstream

  /// Fetches playlist `pid` from upstream, records its media mappings, and
  /// returns it rewritten to local URLs. Falls back to the last good copy
  /// when upstream refuses.
  private func playlist(_ pid: String, stream: Stream) async -> Data? {
    guard lock.withLock({ stream.playlists[pid] }) != nil else { return nil }
    for attempt in 0..<2 {
      if attempt > 0 {
        try? await Task.sleep(nanoseconds: 400_000_000)
        // A variant's URL may belong to an expired session: re-read the
        // playlist that lists it (a fresh session) to re-point it.
        if let parent = lock.withLock({ stream.playlistParent[pid] }) {
          _ = await playlist(parent, stream: stream)
        }
      }
      guard let url = lock.withLock({ stream.playlists[pid] }),
            let (data, response) = await HTTP.get(url, headers: stream.headers, session: session),
            String(decoding: data.prefix(16), as: UTF8.self).contains("#EXTM3U") else { continue }
      let body = rewrite(String(decoding: data, as: UTF8.self), base: response.url ?? url,
                         pid: pid, stream: stream)
      let out = Data(body.utf8)
      lock.withLock { stream.lastGood[pid] = out }
      return out
    }
    return lock.withLock { stream.lastGood[pid] }
  }

  /// Bytes for media `key`, refreshing its playlist for a new signed URL
  /// when upstream refuses the current one.
  private func segment(_ key: String, stream: Stream) async -> Data? {
    if let cached = lock.withLock({ stream.cached(key) }) { return cached }
    for attempt in 0..<3 {
      if attempt > 0, let parent = lock.withLock({ stream.media[key]?.parent }) {
        // New session → new token for the same segment name.
        _ = await playlist(parent, stream: stream)
      }
      guard let url = lock.withLock({ stream.media[key]?.url }) else { return nil }
      if let (data, _) = await HTTP.get(url, headers: stream.headers, session: session), !data.isEmpty {
        lock.withLock { stream.cache(data, for: key) }
        return data
      }
    }
    return nil
  }

  // MARK: Rewriting

  private static let uriAttribute = try? NSRegularExpression(pattern: #"URI="([^"]+)""#)

  /// Points variants/renditions at local playlist URLs and segments, init
  /// maps and keys at local media URLs (recording the newest upstream URL for
  /// each); other URIs are made absolute.
  func rewrite(_ text: String, base: URL, pid: String, stream: Stream) -> String {
    var out: [String] = []
    /// Media lines to point at local keys once all of them are known:
    /// (line index, upstream URL, URI attribute range or nil for a bare line).
    var media: [(line: Int, url: URL, uri: Range<String.Index>?)] = []
    var variants: [(id: String, url: URL)] = []
    // Variants are numbered by position: a fresh session renames their URLs
    // but not their order, so AVPlayer keeps one local URL per variant.
    func variant(_ url: URL) -> String {
      let id = "\(pid)-v\(variants.count)"
      variants.append((id, url))
      return id + ".m3u8"   // relative to /<stream id>/
    }
    var nextIsVariant = false
    for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
      let line = String(raw).trimmingCharacters(in: .whitespaces)
      if line.hasPrefix("#EXT-X-STREAM-INF") {
        nextIsVariant = true
        out.append(line)
      } else if line.hasPrefix("#") {
        guard let m = Self.uriAttribute?.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let r = Range(m.range(at: 1), in: line),
              let abs = URL(string: String(line[r]), relativeTo: base)?.absoluteURL else {
          out.append(line)
          continue
        }
        if line.hasPrefix("#EXT-X-MEDIA:") || line.hasPrefix("#EXT-X-I-FRAME-STREAM-INF") {
          out.append(line.replacingCharacters(in: r, with: variant(abs)))
        } else if line.hasPrefix("#EXT-X-MAP:") || line.hasPrefix("#EXT-X-KEY:"),
                  abs.scheme == "http" || abs.scheme == "https" {
          media.append((out.count, abs, r))
          out.append(line)
        } else {
          out.append(line.replacingCharacters(in: r, with: abs.absoluteString))
        }
      } else if line.isEmpty {
        out.append(line)
      } else if let abs = URL(string: line, relativeTo: base)?.absoluteURL {
        if nextIsVariant {
          out.append(variant(abs))
          nextIsVariant = false
        } else {
          media.append((out.count, abs, nil))
          out.append(line)
        }
      } else {
        out.append(line)
      }
    }

    let names = media.map { Self.fileName($0.url) }
    var urlByName: [String: URL] = [:]
    let namesRepeat = zip(names, media).contains { name, m in
      urlByName.updateValue(m.url, forKey: name).map { $0 != m.url } ?? false
    }
    lock.withLock {
      // Once a playlist lists different media under one name (`chunk.ts?n=1`,
      // `chunk.ts?n=2`), its keys include the query for good, so they stay
      // the same from one refresh to the next.
      if namesRepeat { stream.queryKeyed.insert(pid) }
      let byQuery = stream.queryKeyed.contains(pid)
      let gen = (stream.generation[pid] ?? 0) + 1
      stream.generation[pid] = gen
      for (m, name) in zip(media, names) {
        let key = byQuery ? "\(pid)-\(Self.shortHash(m.url.path + "?" + (m.url.query ?? "")))-\(name)"
                          : "\(pid)-\(name)"
        stream.media[key] = MediaRef(url: m.url, parent: pid, seen: gen)
        out[m.line] = m.uri.map { out[m.line].replacingCharacters(in: $0, with: key) } ?? key
      }
      // Forget media that left this playlist a few refreshes ago — a live
      // stream lists new segments forever.
      stream.media = stream.media.filter { $0.value.parent != pid || $0.value.seen > gen - 4 }
      for v in variants {
        stream.playlists[v.id] = v.url
        stream.playlistParent[v.id] = pid
      }
    }
    return out.joined(separator: "\n")
  }

  /// Session-independent local name for a media URL: its file name (the
  /// signed directory and ?token differ per session; the name doesn't),
  /// limited to URL-safe characters. Keeps the extension for Content-Type.
  private static func fileName(_ url: URL) -> String {
    let file = url.lastPathComponent
    guard !file.isEmpty, file != "/" else { return "seg" }
    let safe = file.unicodeScalars.map { s -> Character in
      s.isASCII && (CharacterSet.alphanumerics.contains(s) || s == "." || s == "-" || s == "_")
        ? Character(s) : "_"
    }
    return String(safe)
  }

  /// Short FNV-1a hash — stable for a given string, unlike `hashValue`.
  private static func shortHash(_ s: String) -> String {
    var h: UInt64 = 0xcbf2_9ce4_8422_2325
    for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
    return String(h, radix: 36)
  }
}
