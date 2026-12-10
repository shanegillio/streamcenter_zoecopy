import Foundation
import Testing
@testable import StreamCenter

/// Playlist rewriting in the local HLS proxy: local names must stay stable
/// across upstream session changes, and always point at the newest upstream URL.
@Suite("Local HLS proxy playlist rewriting")
struct LocalHLSProxyTests {

  private func lines(_ s: String) -> [String] {
    s.split(whereSeparator: \.isNewline).map(String.init).filter { !$0.hasPrefix("#") }
  }

  @Test("Variant ids stay the same when a refresh renames the variant URLs")
  func variantIDsStable() {
    let proxy = LocalHLSProxy()
    let stream = LocalHLSProxy.Stream(headers: [:])
    func master(_ session: String) -> String {
      """
      #EXTM3U
      #EXT-X-STREAM-INF:BANDWIDTH=800000
      https://cdn.example/\(session)/low.m3u8
      #EXT-X-STREAM-INF:BANDWIDTH=3000000
      https://cdn.example/\(session)/high.m3u8
      """
    }
    let base = URL(string: "https://cdn.example/master.m3u8")!
    let first = proxy.rewrite(master("sessA"), base: base, pid: "main", stream: stream)
    #expect(lines(first) == ["main-v0.m3u8", "main-v1.m3u8"])

    let second = proxy.rewrite(master("sessB"), base: base, pid: "main", stream: stream)
    #expect(lines(second) == ["main-v0.m3u8", "main-v1.m3u8"])
    #expect(stream.playlists["main-v0"]?.absoluteString == "https://cdn.example/sessB/low.m3u8")
    #expect(stream.playlists["main-v1"]?.absoluteString == "https://cdn.example/sessB/high.m3u8")
  }

  @Test("The same segment from a new session keeps its local key and points at the new URL")
  func segmentKeyFollowsNewestSession() throws {
    let proxy = LocalHLSProxy()
    let stream = LocalHLSProxy.Stream(headers: [:])
    let base = URL(string: "https://cdn.example/media.m3u8")!
    let a = proxy.rewrite("#EXTM3U\n#EXTINF:6,\nhttps://cdn.example/sessA/tok/seg_101.ts?t=1",
                          base: base, pid: "main-v0", stream: stream)
    let b = proxy.rewrite("#EXTM3U\n#EXTINF:6,\nhttps://cdn.example/sessB/tok2/seg_101.ts?t=2",
                          base: base, pid: "main-v0", stream: stream)
    let keyA = try #require(lines(a).first)
    #expect(lines(b) == [keyA])
    #expect(stream.media[keyA]?.url.absoluteString == "https://cdn.example/sessB/tok2/seg_101.ts?t=2")
  }

  @Test("Media told apart only by query get distinct keys, stable across refreshes")
  func queryKeyedMedia() {
    let proxy = LocalHLSProxy()
    let stream = LocalHLSProxy.Stream(headers: [:])
    let base = URL(string: "https://cdn.example/live/media.m3u8")!
    let text = "#EXTM3U\n#EXTINF:6,\nchunk.ts?n=1\n#EXTINF:6,\nchunk.ts?n=2"
    let keys = lines(proxy.rewrite(text, base: base, pid: "main", stream: stream))
    #expect(keys.count == 2)
    #expect(Set(keys).count == 2)
    #expect(stream.media[keys[0]]?.url.absoluteString == "https://cdn.example/live/chunk.ts?n=1")
    #expect(stream.media[keys[1]]?.url.absoluteString == "https://cdn.example/live/chunk.ts?n=2")

    // Next refresh lists only n=2 (n=1 slid out): it keeps n=2's key.
    let next = lines(proxy.rewrite("#EXTM3U\n#EXTINF:6,\nchunk.ts?n=2", base: base, pid: "main", stream: stream))
    #expect(next == [keys[1]])
  }
}

/// AirPlay: the TV fetches the stream itself, from the proxy on the Wi-Fi.
@Suite("Local HLS proxy shared on the Wi-Fi")
struct LocalHLSProxySharingTests {
  @Test("Not AirPlaying: 127.0.0.1 only. AirPlaying: Wi-Fi URLs, served on the Wi-Fi")
  func sharing() async throws {
    let proxy = LocalHLSProxy()
    let upstream = URL(string: "https://cdn.example/live/main.m3u8")!
    let local = try #require(await proxy.localURL(for: upstream, headers: [:]))
    #expect(local.host == "127.0.0.1")
    #expect(!proxy.isSharedURL(local))

    guard let wifi = LocalHLSProxy.wifiAddress() else { return }  // no Wi-Fi here
    proxy.sharesOnLAN = true
    let shared = try #require(await proxy.localURL(for: upstream, headers: [:]))
    #expect(shared.host == wifi)
    #expect(proxy.isSharedURL(shared))
    // Reachable at the Wi-Fi address: the proxy itself answers (404 for an
    // unknown stream) rather than the connection being refused.
    var unknown = try #require(URLComponents(url: shared, resolvingAgainstBaseURL: false))
    unknown.path = "/nosuchstream/main.m3u8"
    let (_, response) = try await URLSession.shared.data(from: try #require(unknown.url))
    #expect((response as? HTTPURLResponse)?.statusCode == 404)
  }
}
