import Foundation
import Observation

/// The user's league order for the guide, and the leagues they've hidden.
///
/// The guide lists leagues with a live game first, then the rest — each group
/// in this order. Hidden leagues are left out entirely: no guide row, no
/// channel surfing or auto-tune to them, no stream matching.
@Observable
final class LeaguePreferences {
  static let shared = LeaguePreferences()

  /// Shown leagues, top of the guide first.
  private(set) var order: [SportLeague] = []
  /// Leagues taken off the guide; the user can add them back.
  private(set) var hidden: [SportLeague] = []

  /// Every league the guide can list.
  static var allLeagues: [SportLeague] { ScheduleAggregator.leagues }

  private static let orderKey = "leagues_order"
  private static let hiddenKey = "leagues_hidden"
  /// The old favorites (pre-ordering); seeds the first order.
  private static let legacyFavoritesKey = "favorites_leagues"

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    let resolved = Self.resolve(
      storedOrder: defaults.stringArray(forKey: Self.orderKey),
      storedHidden: defaults.stringArray(forKey: Self.hiddenKey),
      legacyFavorites: defaults.stringArray(forKey: Self.legacyFavoritesKey),
      all: Self.allLeagues
    )
    order = resolved.order
    hidden = resolved.hidden
    save()
  }

  /// Position in the user's order (lower = higher on the guide).
  func rank(of league: SportLeague) -> Int {
    order.firstIndex(of: league) ?? order.count
  }

  func isHidden(_ league: SportLeague) -> Bool { hidden.contains(league) }

  /// Moves `leagues` (in the given order) to just before `target`, or to the
  /// end when `target` is nil — the shape of a drag-to-reorder drop.
  func move(_ leagues: [SportLeague], before target: SportLeague?) {
    let moving = leagues.filter(order.contains)
    guard !moving.isEmpty else { return }
    order.removeAll { moving.contains($0) }
    let index = target.flatMap { order.firstIndex(of: $0) } ?? order.count
    order.insert(contentsOf: moving, at: index)
    save()
  }

  /// `onMove`'s offsets form: `destination` indexes the order before the move.
  func move(fromOffsets source: IndexSet, toOffset destination: Int) {
    let moving = source.map { order[$0] }
    let target = order[min(destination, order.count)...].first { !moving.contains($0) }
    move(moving, before: target)
  }

  func hide(_ league: SportLeague) {
    guard let i = order.firstIndex(of: league) else { return }
    order.remove(at: i)
    hidden.append(league)
    save()
  }

  /// Adds a hidden league back, at the bottom of the order.
  func show(_ league: SportLeague) {
    guard let i = hidden.firstIndex(of: league) else { return }
    hidden.remove(at: i)
    order.append(league)
    save()
  }

  private func save() {
    defaults.set(order.map(\.rawValue), forKey: Self.orderKey)
    defaults.set(hidden.map(\.rawValue), forKey: Self.hiddenKey)
  }

  /// The saved order and hidden list, cleaned up against today's leagues.
  /// First run: the old favorite leagues lead, the rest follow by popularity.
  /// Later runs: saved order kept; unknown names dropped; leagues added to
  /// the app since are appended (shown), so they're never silently missing.
  static func resolve(storedOrder: [String]?, storedHidden: [String]?,
                      legacyFavorites: [String]?, all: [SportLeague])
    -> (order: [SportLeague], hidden: [SportLeague]) {
    let byPopularity = all.sorted { $0.popularityRank < $1.popularityRank }
    func leagues(_ raw: [String]?) -> [SportLeague] {
      var seen = Set<SportLeague>()
      return (raw ?? []).compactMap(SportLeague.init(rawValue:))
        .filter { all.contains($0) && seen.insert($0).inserted }
    }

    guard storedOrder != nil else {
      let favorites = Set(leagues(legacyFavorites))
      return (byPopularity.filter { favorites.contains($0) }
                + byPopularity.filter { !favorites.contains($0) }, [])
    }
    let hidden = leagues(storedHidden)
    var order = leagues(storedOrder).filter { !hidden.contains($0) }
    order += byPopularity.filter { !order.contains($0) && !hidden.contains($0) }
    return (order, hidden)
  }
}
