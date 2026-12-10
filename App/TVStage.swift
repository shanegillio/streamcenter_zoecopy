import SwiftUI

/// Selectable colors for the landscape mini TV (bezel + stand), chosen in
/// Settings → Display → TV color. Persisted by raw value.
enum TVFrameStyle: String, CaseIterable, Identifiable {
  case bubblegum, graphite, midnight, silver, gold, crimson, teal, royal

  /// UserDefaults / @AppStorage key for the user's choice.
  static let storageKey = "tvFrameStyle"
  /// Settings → Display → Mini TV: landscape shows the game on a miniature
  /// TV set (on) or fills the screen with it (off).
  static let miniTVKey = "miniTV"
  /// The default frame when the user hasn't picked one.
  static let defaultStyle = TVFrameStyle.bubblegum

  var id: String { rawValue }

  var displayName: String {
    switch self {
    case .bubblegum: return "Bubblegum"
    case .graphite:  return "Graphite"
    case .midnight:  return "Midnight"
    case .silver:    return "Silver"
    case .gold:      return "Gold"
    case .crimson:   return "Crimson"
    case .teal:      return "Teal"
    case .royal:     return "Royal"
    }
  }

  var color: Color {
    switch self {
    case .bubblegum: return Color(red: 0.91, green: 0.45, blue: 0.62)
    case .graphite:  return Color(white: 0.32)
    case .midnight:  return Color(red: 0.13, green: 0.16, blue: 0.30)
    case .silver:    return Color(white: 0.72)
    case .gold:      return Color(red: 0.80, green: 0.62, blue: 0.20)
    case .crimson:   return Color(red: 0.72, green: 0.16, blue: 0.20)
    case .teal:      return Color(red: 0.13, green: 0.50, blue: 0.50)
    case .royal:     return Color(red: 0.30, green: 0.28, blue: 0.62)
    }
  }
}

/// The TV at the top of the home screen. Hosts the embedded player for the
/// currently selected game and the channel-surfing controls (up / down /
/// prev). When nothing is selected it shows an idle "test pattern".
struct TVStageView: View {
  let game: Game?
  let canGoPrev: Bool
  let onChannelUp: () -> Void
  let onChannelDown: () -> Void
  let onPrev: () -> Void
  /// In landscape the stage takes over the whole screen — the TV box fills the
  /// available space and the guide/header are hidden by the parent — so the
  /// stream plays large with just the channel controls alongside.
  var isLandscape: Bool = false

  /// The user's chosen TV frame color (Settings → Display).
  @AppStorage(TVFrameStyle.storageKey) private var tvFrameStyleRaw = TVFrameStyle.defaultStyle.rawValue
  @AppStorage(TVFrameStyle.miniTVKey) private var miniTV = true
  /// Landscape with Mini TV on: the game on a TV set with channel controls.
  private var showsTVSet: Bool { isLandscape && miniTV }
  /// Landscape with Mini TV off: the game alone, edge to edge.
  private var fillsScreen: Bool { isLandscape && !miniTV }
  private var cornerRadius: CGFloat { fillsScreen ? 0 : 14 }
  private var bezelColor: Color {
    (TVFrameStyle(rawValue: tvFrameStyleRaw) ?? .defaultStyle).color
  }

  // Landscape TV-set geometry.
  private let bezel: CGFloat = 12
  private let neckH: CGFloat = 14
  private let baseH: CGFloat = 8
  private let controlsW: CGFloat = 52
  private let edgePad: CGFloat = 12

  /// ONE view tree for both orientations — only frames, padding and the bezel
  /// change with `isLandscape`. Branching into separate portrait/landscape
  /// trees gave the embedded `PlayerView` a new identity on rotation, and
  /// AVKit's full-screen button rotates to landscape: the old PlayerView
  /// disappeared (stopping the shared player → black full-screen video) and a
  /// new one restarted the stream search from scratch.
  var body: some View {
    // Landscape centers the set on the physical screen: lay out edge to edge
    // and keep the same inset on both sides — the larger of the two. Phones
    // with a cutout on one side only (iPhone Duo) have lopsided safe areas,
    // which pushed the set off-center.
    GeometryReader { outer in
      let inset = isLandscape
        ? max(outer.safeAreaInsets.leading, outer.safeAreaInsets.trailing) : 0
      stage
        .padding(.horizontal, inset)
        .ignoresSafeArea(edges: isLandscape ? .horizontal : [])
    }
    .frame(height: isLandscape ? nil : 200)
    .padding(.horizontal, isLandscape ? 0 : 16)
  }

  private var stage: some View {
    GeometryReader { geo in
      let size = landscapeScreenSize(in: geo.size)
      ZStack {
        // Landscape: a flat-screen TV (thin bezel) on a neck-and-base stand,
        // sized from the available geometry and centered. The stand hangs
        // beneath as an overlay so it doesn't shift the set off-center.
        // Portrait: the stream spans the full width at a fixed height.
        screen
          .frame(width: isLandscape ? size.width : nil,
                 height: isLandscape ? size.height : nil)
          .padding(isLandscape ? bezel : 0)
          .background(
            RoundedRectangle(cornerRadius: 18).fill(isLandscape ? bezelColor : .clear)
          )
          .overlay(alignment: .bottom) {
            if isLandscape { stand(screenWidth: size.width) }
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)

        // Channel controls on the trailing edge, vertically centered — beside
        // the set in landscape, overlaid on the stream (liquid glass) in portrait.
        controls
          .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
          .padding(.trailing, isLandscape ? edgePad : 10)
      }
    }
  }

  /// Largest 16:9 screen that fits, reserving symmetric room on both sides for
  /// the controls (so the centered set never collides with them) and top/bottom
  /// for the stand (so the set stays centered while the stand fits beneath).
  private func landscapeScreenSize(in size: CGSize) -> CGSize {
    let standTotal = neckH + baseH
    let availW = size.width - (controlsW + edgePad) * 2
    let availH = size.height - edgePad * 2 - standTotal * 2
    let maxScreenW = availW - bezel * 2
    let maxScreenH = availH - bezel * 2
    let screenH = max(0, min(maxScreenH, maxScreenW * 9.0 / 16.0))
    return CGSize(width: screenH * 16.0 / 9.0, height: screenH)
  }

  private func stand(screenWidth: CGFloat) -> some View {
    VStack(spacing: 0) {
      Rectangle()
        .fill(bezelColor)
        .frame(width: 18, height: neckH)
      RoundedRectangle(cornerRadius: 3)
        .fill(bezelColor)
        .frame(width: screenWidth * 0.42, height: baseH)
    }
    .offset(y: neckH + baseH)
  }

  /// The video surface: black backing + the player (or idle test pattern).
  /// Shared by both orientations.
  private var screen: some View {
    ZStack {
      RoundedRectangle(cornerRadius: 14)
        .fill(Color.black)
      if let game {
        // Tapping the video reveals AVKit's native transport controls,
        // which include a full-screen (expand) button. Going full screen
        // that way reuses this same AVPlayer instead of spinning up a
        // second player, so there's never a double-video.
        //
        // While AirPlaying, the player shows where the game is playing under
        // its controls — the phone becomes a remote, with the channel
        // controls alongside.
        PlayerView(game: game, embedded: true)
          .id(game.id)
          .clipShape(RoundedRectangle(cornerRadius: 14))
      } else {
        TestPatternView()
          .clipShape(RoundedRectangle(cornerRadius: 14))
      }
    }
  }

  private var controls: some View {
    VStack(spacing: 12) {
      Button(action: onChannelUp) {
        controlIcon("chevron.up")
      }
      .accessibilityLabel("Previous channel")
      Button(action: onChannelDown) {
        controlIcon("chevron.down")
      }
      .accessibilityLabel("Next channel")
      Button(action: onPrev) {
        Text("prev.")
          .font(.system(size: 12, weight: .semibold))
          .foregroundStyle(canGoPrev ? GuideTheme.text : GuideTheme.textDim)
          .padding(.horizontal, 10)
          .frame(height: 30)
          .glassBackground(in: Capsule())
      }
      .disabled(!canGoPrev)
      .accessibilityLabel("Previous channel viewed")
    }
    .frame(width: 52)
  }

  private func controlIcon(_ name: String) -> some View {
    Image(systemName: name)
      .font(.system(size: 18, weight: .bold))
      .foregroundStyle(GuideTheme.text)
      .frame(width: 46, height: 42)
      .glassBackground(in: RoundedRectangle(cornerRadius: 13))
  }
}

/// Idle "no signal" pattern shown in the TV when no game is selected.
struct TestPatternView: View {
  var body: some View {
    ZStack {
      TVColorBarsView()
      VStack(spacing: 6) {
        Image(systemName: "antenna.radiowaves.left.and.right")
          .font(.system(size: 26, weight: .semibold))
        Text("No live games")
          .font(.subheadline.weight(.semibold))
      }
      .foregroundStyle(.white)
      .padding(.horizontal, 14)
      .padding(.vertical, 10)
      .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 10))
    }
  }
}

// MARK: - Shared "broadcast" visuals (color bars + static)

/// SMPTE-style color-bar test pattern. The bar order rotates on a timer so the
/// pattern reads as a live, animated signal rather than a static image.
struct TVColorBarsView: View {
  private static let bars: [Color] = [
    Color(white: 0.78), .yellow, .cyan, .green,
    Color(red: 1, green: 0, blue: 1), .red, .blue
  ]
  private static let period: TimeInterval = 0.5

  var body: some View {
    TimelineView(.periodic(from: .now, by: Self.period)) { context in
      let step = Int(context.date.timeIntervalSinceReferenceDate / Self.period)
      let shift = ((step % Self.bars.count) + Self.bars.count) % Self.bars.count
      HStack(spacing: 0) {
        ForEach(0..<Self.bars.count, id: \.self) { i in
          Self.bars[(i + shift) % Self.bars.count]
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .animation(.easeInOut(duration: 0.35), value: shift)
    }
  }
}

/// Animated TV "snow" / static. Drawn as a grid of random-gray cells that
/// refresh each tick — cheap enough to run continuously behind an error state.
struct TVStaticView: View {
  private let cols = 46
  private let rows = 28

  var body: some View {
    TimelineView(.periodic(from: .now, by: 0.08)) { context in
      Canvas { ctx, size in
        _ = context.date
        let w = size.width / CGFloat(cols)
        let h = size.height / CGFloat(rows)
        var rng = SystemRandomNumberGenerator()
        for r in 0..<rows {
          for c in 0..<cols {
            let v = Double.random(in: 0...1, using: &rng)
            let rect = CGRect(x: CGFloat(c) * w, y: CGFloat(r) * h,
                              width: w + 0.5, height: h + 0.5)
            ctx.fill(Path(rect), with: .color(Color(white: v)))
          }
        }
      }
    }
    .background(Color.black)
  }
}
