import SwiftUI

/// Team logo with an initials fallback while (or if) the logo can't load.
/// `url` is the logo ESPN listed with the game (see `Game.homeLogo`).
struct TeamLogo: View {
  let teamName: String
  let league: SportLeague
  let url: URL?
  var size: CGFloat = 36

  private var initials: String {
    teamName.split(separator: " ").suffix(2).compactMap { $0.first }.map(String.init).joined()
  }

  var body: some View {
    Group {
      if let url {
        CachedAsyncImage(url: url) { image in
          image.resizable().scaledToFit()
        } placeholder: {
          initialsView
        }
      } else {
        initialsView
      }
    }
    .frame(width: size, height: size)
  }

  private var initialsView: some View {
    ZStack {
      Circle().fill(league.accentColor.opacity(0.15))
      Text(initials)
        .font(.system(size: max(8, size * 0.3), weight: .bold))
        .foregroundStyle(league.accentColor)
    }
  }
}
