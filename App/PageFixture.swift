import Foundation

/// v2.74: a recorded source page for regression-testing the walk's link
/// matching. Captured from the live WebView in Debug Mode ("Save page") so the
/// exact DOM that fooled (or satisfied) the walk can be replayed offline in
/// the fixture tests — a fix for one site then can't silently break another.
///
/// `expectedNextHop` is the label: the URL the walk SHOULD pick next on this
/// page ("" = nothing should be followed). It's nil on a fresh recording and
/// filled in when the fixture is added to the test suite.
struct PageFixture: Codable, Identifiable {
  var id: String { name }
  var name: String
  var url: String
  var html: String
  var home: String
  var away: String
  var league: String
  var recordedAt: Date
  var expectedNextHop: String?
  var notes: String?
}

enum PageFixtureStore {
  /// Documents/fixtures — reachable via the Files app / simulator container.
  static var directory: URL {
    let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    return docs.appendingPathComponent("fixtures", isDirectory: true)
  }

  /// Writes the fixture as pretty JSON and returns its file URL.
  @discardableResult
  static func save(_ fixture: PageFixture) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    let file = directory.appendingPathComponent("\(fixture.name).json")
    try encoder.encode(fixture).write(to: file, options: .atomic)
    return file
  }

  /// A filesystem-safe name: host + path slug + timestamp.
  static func makeName(for url: URL, at date: Date = Date()) -> String {
    let raw = (url.host ?? "page") + url.path
    let slug = raw.lowercased().map { $0.isLetter || $0.isNumber ? $0 : "-" }
    let collapsed = String(slug).split(separator: "-").joined(separator: "-")
    let stamp = Int(date.timeIntervalSince1970)
    return "\(collapsed.prefix(80))-\(stamp)"
  }

  static func decode(_ data: Data) throws -> PageFixture {
    let decoder = JSONDecoder()
    decoder.dateDecodingStrategy = .iso8601
    return try decoder.decode(PageFixture.self, from: data)
  }
}
