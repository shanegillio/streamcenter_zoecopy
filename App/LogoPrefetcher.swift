import Foundation

/// Downloads the day's team logos into the URL cache in the background, so
/// guide blocks render them instantly instead of flashing initials. The URLs
/// come with each game from ESPN (`Game.homeLogo` / `awayLogo`).
actor LogoPrefetcher {
  static let shared = LogoPrefetcher()

  private var fetched: Set<URL> = []

  func warm(games: [Game]) {
    let urls = Set(games.flatMap { [$0.homeLogo, $0.awayLogo] }.compactMap { $0 })
      .subtracting(fetched)
    fetched.formUnion(urls)
    guard !urls.isEmpty else { return }
    Task.detached(priority: .utility) {
      await withTaskGroup(of: Void.self) { group in
        for url in urls {
          group.addTask {
            // ESPN serves these cacheable, so URLCache keeps them for the views.
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 10)
            _ = try? await URLSession.shared.data(for: request)
          }
        }
      }
    }
  }
}
