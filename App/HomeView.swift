import SwiftUI

struct HomeView: View {
  @Environment(SourceRegistry.self) private var registry
  @Environment(LeaguePreferences.self) private var leagues
  /// Compact height = landscape on iPhone. In that case the stream takes over
  /// the whole screen (guide + header hidden) with the channel controls beside.
  @Environment(\.verticalSizeClass) private var verticalSizeClass
  @Environment(\.scenePhase) private var scenePhase
  @State private var allLiveGames: [Game] = []
  @State private var allUpcomingGames: [Game] = []
  @State private var isLoadingLeagues = true
  @State private var isLoadingLive = false
  @State private var isRetrying = false
  /// Bumped at the start of every load. A load only publishes its results if
  /// it's still the latest, so a slow older load (poll vs. a settings change
  /// vs. pull-to-refresh) can't overwrite newer data.
  @State private var loadGeneration = 0
  /// When the guide last published fresh data — the 60 s refresh loop sleeps
  /// while the app is in the background, so coming back can show hours-old
  /// listings (games that ended still marked live) until it wakes.
  @State private var lastLoadAt = Date.distantPast
  /// Each source's last non-empty listing matches (see `carryOverMatches`).
  @State private var lastGoodMatches: [String: (at: Date, matches: [String: URL])] = [:]

  /// The game currently shown in the TV. Auto-selected on first load (best
  /// live game in the user's league order); changed by tapping a guide block or
  /// channel-surfing with the up/down controls.
  @State private var selectedGame: Game? = nil
  /// Stack of previously viewed game IDs, powering the "prev." button.
  @State private var history: [String] = []

  var body: some View {
    NavigationStack {
      ZStack {
        GuideTheme.background.ignoresSafeArea()
        content
      }
      .toolbar(.hidden, for: .navigationBar)
    }
    .task { await loadLeagues() }
    .task(id: registry.selectedSource.id) {
      guard !registry.sources.isEmpty else { return }
      while !Task.isCancelled {
        try? await Task.sleep(nanoseconds: 60_000_000_000)
        guard !Task.isCancelled else { return }
        await loadAllLiveGames()
      }
    }
    .onChange(of: scenePhase) { _, phase in
      if phase == .active { FreezeMonitor.logOverlayWindows() }
      if phase == .active, Date().timeIntervalSince(lastLoadAt) > 60 {
        Task { await loadAllLiveGames() }
      }
    }
    .task {
      // The player found the selected game already over: refresh (its fresh
      // ESPN check updated the schedule) and tune to what's on instead.
      for await note in NotificationCenter.default.notifications(named: .gameEnded) {
        let endedID = note.object as? String
        await loadAllLiveGames()
        if selectedGame?.id == endedID {
          selectedGame = nil
          rebindOrAutoSelect()
        }
      }
    }
    .onChange(of: registry.selectedSource) { _, _ in Task { await loadLeagues() } }
    .onChange(of: registry.sources)        { _, _ in Task { await loadLeagues() } }
    .onChange(of: registry.enabledSourceIDs) { _, _ in Task { await loadLeagues() } }
    .onChange(of: leagues.order) { _, _ in resortGames() }
    // Hidden leagues are dropped before stream matching, so showing one again
    // needs a reload, not just a re-sort.
    .onChange(of: leagues.hidden) { _, _ in
      Task {
        await loadAllLiveGames()
        // Hid the league being watched: tune to what the guide now leads with.
        if let current = selectedGame, leagues.isHidden(current.league) {
          selectedGame = nil
          rebindOrAutoSelect()
        }
      }
    }
  }

  // MARK: - Header

  private var header: some View {
    HStack {
      Text("StreamCenter")
        .font(.system(size: 26, weight: .heavy))
        .foregroundStyle(GuideTheme.text)
      Spacer()
      NavigationLink {
        SettingsView()
          .environment(leagues)
          .environment(registry)
      } label: {
        Image(systemName: "gearshape.fill")
          .font(.system(size: 18, weight: .semibold))
          .foregroundStyle(GuideTheme.text)
          .padding(11)
          .glassBackground(in: Circle())
      }
      .accessibilityLabel("Settings")
    }
    .padding(.horizontal, 16)
    .padding(.top, 8)
  }

  // MARK: - Main content

  @ViewBuilder
  private var content: some View {
    let isLandscape = verticalSizeClass == .compact
    VStack(spacing: isLandscape ? 0 : 12) {
      if !isLandscape { header }
      if registry.enabledSources.isEmpty {
        noSourcesState
      } else if isLoadingLeagues && allLiveGames.isEmpty && allUpcomingGames.isEmpty {
        Spacer()
        LoadingPhraseView()
        Spacer()
      } else {
        TVStageView(
          game: selectedGame,
          canGoPrev: !history.isEmpty,
          onChannelUp: { surf(by: -1) },
          onChannelDown: { surf(by: 1) },
          onPrev: { goToPreviousChannel() },
          isLandscape: isLandscape
        )
        // Landscape is a full-screen viewer: hide the guide so only the stream
        // and its channel controls show. The controls keep their portrait
        // behavior (surf up/down, prev).
        if !isLandscape { guideArea }
      }
    }
    // Let the stage fill the screen in landscape so the TV frame can size to
    // the full height; portrait keeps its natural top-down layout.
    .frame(maxWidth: .infinity, maxHeight: isLandscape ? .infinity : nil)
  }

  @ViewBuilder
  private var guideArea: some View {
    if isLoadingLive && allLiveGames.isEmpty && allUpcomingGames.isEmpty {
      Spacer()
      ProgressView().tint(.secondary).scaleEffect(1.3)
      Spacer()
    } else if allLiveGames.isEmpty && allUpcomingGames.isEmpty {
      Spacer(); emptyState; Spacer()
    } else {
      GeometryReader { geo in
        ScrollViewReader { proxy in
          ScrollView(.vertical, showsIndicators: false) {
            TVGuideView(
              channels: surfChannels,
              selectedGameID: selectedGame?.id,
              availableWidth: geo.size.width,
              onSelect: { select($0) }
            )
          }
          .refreshable { await loadLeagues(forceRefresh: true) }
          .clipShape(RoundedRectangle(cornerRadius: 14))
          // Subtle frame around the guide so blocks scrolling past the edge
          // read as clipped by a container rather than abruptly cut off.
          .overlay(
            RoundedRectangle(cornerRadius: 14)
              .stroke(GuideTheme.separator, lineWidth: 1)
          )
          // Keep the tuned-in channel on screen. A nil anchor scrolls the
          // minimum amount, so the guide only "pages" when the selected
          // channel is off-screen and stays put when it's already visible.
          // Keyed on the id so a data refresh of the same game doesn't scroll.
          .onChange(of: selectedGame?.id) { _, id in
            guard let id,
                  let channel = surfChannels.first(where: { ch in
                    ch.games.contains { $0.id == id }
                  }) else { return }
            withAnimation(.easeInOut(duration: 0.3)) {
              proxy.scrollTo("ch-\(channel.id)", anchor: nil)
            }
          }
        }
      }
      .padding(.horizontal, 16)
      .padding(.bottom, 12)
    }
  }

  // MARK: - Selection / channel surfing

  /// The guide's channel rows in the exact order they're drawn on screen, so
  /// the up/down controls walk the listing top-to-bottom like a TV remote.
  private var surfChannels: [GuideChannel] {
    TVGuideLayout.channels(live: allLiveGames, upcoming: allUpcomingGames, now: Date(),
                           rank: leagues.rank(of:))
  }

  /// The game a channel row "tunes to": the live game if one is on, otherwise
  /// the next game up on that channel.
  private func tunedGame(for channel: GuideChannel) -> Game? {
    channel.games.first(where: { $0.isLive }) ?? channel.games.first
  }

  private func select(_ game: Game) {
    if let current = selectedGame, current.id != game.id {
      history.append(current.id)
    }
    selectedGame = game
  }

  /// Move up (-1) or down (+1) the channel listing, wrapping around. This walks
  /// channels in display order rather than jumping through the live-games list,
  /// so pressing down always lands on the next channel shown in the guide.
  private func surf(by delta: Int) {
    let channels = surfChannels
    guard !channels.isEmpty else { return }
    // Find the channel that currently holds the selected game.
    let currentIdx = channels.firstIndex { ch in
      ch.games.contains { $0.id == selectedGame?.id }
    }
    let nextIdx: Int
    if let i = currentIdx {
      nextIdx = (i + delta + channels.count) % channels.count
    } else {
      nextIdx = delta >= 0 ? 0 : channels.count - 1
    }
    if let game = tunedGame(for: channels[nextIdx]) {
      select(game)
    }
  }

  private func goToPreviousChannel() {
    guard let prevID = history.popLast() else { return }
    let all = allLiveGames + allUpcomingGames
    if let game = all.first(where: { $0.id == prevID }) {
      selectedGame = game
    }
  }

  /// After a load: with nothing selected, tune to the guide's top game. With a selection,
  /// re-bind it to the fresh copy so live status, score, and stream URLs stay
  /// current. If it has left the feed, keep showing the last snapshot rather
  /// than switching channels on the user.
  private func rebindOrAutoSelect() {
    guard let current = selectedGame else {
      // "Top game" = what the guide shows first: the first row with a live
      // game, else the top row's next game — the same order the up/down
      // controls walk.
      let channels = surfChannels
      // A real game, not a whip-around channel: those depend on a source
      // carrying the channel, so they're for picking, not auto-tuning.
      let gameRows = channels.filter { $0.label == nil }
      selectedGame = gameRows.lazy.compactMap { $0.games.first(where: \.isLive) }.first
        ?? gameRows.first.flatMap(tunedGame)
      return
    }
    if let fresh = (allLiveGames + allUpcomingGames).first(where: { $0.id == current.id }) {
      selectedGame = fresh
    }
  }

  // MARK: - No-sources state (first launch)

  private var noSourcesState: some View {
    VStack(spacing: 16) {
      Spacer()
      Image(systemName: "antenna.radiowaves.left.and.right")
        .font(.system(size: 58))
        .foregroundStyle(GuideTheme.textDim)
      Text("No sources yet")
        .font(.title3.weight(.semibold))
        .foregroundStyle(GuideTheme.text)
      Text("Add a sports streaming site by pressing Add Source below to get started.")
        .font(.subheadline)
        .foregroundStyle(GuideTheme.textDim)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
      Spacer()
      NavigationLink {
        SourceListView(autoPresentAdd: registry.sources.isEmpty)
          .environment(registry)
      } label: {
        Text("Add Source")
          .font(.headline)
          .foregroundStyle(GuideTheme.text)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 16)
          .glassBackground(in: RoundedRectangle(cornerRadius: 16))
      }
      .padding(.horizontal, 24)
      .padding(.bottom, 24)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  // MARK: - Empty state

  private var emptyState: some View {
    VStack(spacing: 16) {
      Image(systemName: "sportscourt")
        .font(.system(size: 52))
        .foregroundStyle(GuideTheme.textDim)
      Text("No games right now")
        .font(.headline)
        .foregroundStyle(GuideTheme.text)
      Text("Pull to refresh, or check back closer to game time.")
        .font(.subheadline)
        .foregroundStyle(GuideTheme.textDim)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 28)
      Button("Retry") {
        guard !isRetrying else { return }
        isRetrying = true
        Task { await loadLeagues(forceRefresh: true); isRetrying = false }
      }
      .disabled(isRetrying)
      .buttonStyle(.bordered)
      .tint(.accentColor)
    }
  }

  // MARK: - Data loading

  private func loadLeagues(forceRefresh: Bool = false) async {
    isLoadingLeagues = true
    await loadAllLiveGames(forceRefresh: forceRefresh)
  }

  private func loadAllLiveGames(forceRefresh: Bool = false) async {
    loadGeneration += 1
    let generation = loadGeneration
    isLoadingLive = true
    let enabled = registry.enabledSources

    let schedule = await ScheduleAggregator.shared.todaysGames(forceRefresh: forceRefresh)
    // Only games the guide can show: anything else would be stream-matched
    // and could be auto-tuned or surfed to with no row on screen.
    let now = Date()
    let canonicalGames = schedule.filter {
      !Self.isFinished($0) && !leagues.isHidden($0.league) && TVGuideLayout.isOnGuide($0, now: now)
    }
    // Channel-style Stremio add-ons are matched to games through TV listings;
    // fetch those in the background now so they're ready by the time a game
    // is tapped (the first download/parse takes a while).
    if enabled.contains(where: { $0.kind == .stremioAddon }) {
      Task.detached(priority: .utility) { await SportsEPG.shared.warm() }
    }

    // Slotted by source index so each game's `streamURLs` keep the registry's
    // source order from load to load, whichever source answers first.
    var matchesBySource = [(sourceID: String, matches: [String: URL])](
      repeating: ("", [:]), count: enabled.count
    )
    await withTaskGroup(of: (Int, (String, [String: URL])).self) { group in
      for (index, source) in enabled.enumerated() {
        group.addTask {
          (index, await Self.boundedMatchedGameURLs(
            source: source, canonical: canonicalGames, budgetSeconds: 15
          ))
        }
      }
      for await (index, pair) in group { matchesBySource[index] = pair }
    }

    // A source that comes back empty (rate-limited, throttled, slow) keeps
    // its recent matches instead of losing every game until the next good
    // refresh.
    for i in matchesBySource.indices {
      let (sourceID, matches) = matchesBySource[i]
      matchesBySource[i].matches = Self.carryOverMatches(
        matches, previous: lastGoodMatches[sourceID], now: now)
      if !matches.isEmpty { lastGoodMatches[sourceID] = (now, matches) }
    }

    var streamsByGameID: [String: [GameStreamCandidate]] = [:]
    for (sourceID, matches) in matchesBySource {
      for (gameID, url) in matches {
        streamsByGameID[gameID, default: []].append(
          GameStreamCandidate(sourceID: sourceID, pageURL: url)
        )
      }
    }

    let games: [Game] = canonicalGames.map { game in
      var game = game
      game.streamURLs = streamsByGameID[game.id] ?? []
      game.pageURL = game.streamURLs.first?.pageURL ?? game.pageURL
      return game
    }

    await LogoPrefetcher.shared.warm(games: games)

    guard generation == loadGeneration else { return }
    lastLoadAt = Date()
    publishSorted(games)
    rebindOrAutoSelect()
    isLoadingLive = false
    isLoadingLeagues = false
  }

  /// How long a source's last good matches stand in for an empty refresh.
  static let matchCarryOver: TimeInterval = 15 * 60

  /// `fresh`, or — when a refresh found nothing — the source's matches from
  /// the last `matchCarryOver`, so one bad refresh doesn't drop its games.
  static func carryOverMatches(_ fresh: [String: URL],
                               previous: (at: Date, matches: [String: URL])?,
                               now: Date) -> [String: URL] {
    guard fresh.isEmpty, let previous, now.timeIntervalSince(previous.at) < matchCarryOver else { return fresh }
    return previous.matches
  }

  static func boundedMatchedGameURLs(
    source: AnyStreamSource,
    canonical: [Game],
    budgetSeconds: Int
  ) async -> (String, [String: URL]) {
    let result = await withTaskGroup(of: (String, [String: URL])?.self) { group in
      group.addTask {
        let m = await source.matchedGameURLs(amongCanonical: canonical)
        return (source.id, m)
      }
      group.addTask {
        try? await Task.sleep(nanoseconds: UInt64(budgetSeconds) * 1_000_000_000)
        return nil
      }
      let winner = await group.next() ?? nil
      group.cancelAll()
      return winner
    }
    return result ?? (source.id, [:])
  }

  /// Heuristic for "this game is over and should be hidden." Live games are
  /// never finished. A non-live game is finished when ESPN tagged it with a
  /// final marker (Final / FT / full time), when it's a completed event
  /// (no known time but a populated status line), or when it started long
  /// enough ago that its typical run-time has elapsed.
  static func isFinished(_ game: Game) -> Bool {
    if game.isLive { return false }
    if let end = game.scheduledEnd { return Date() > end }
    if let s = game.liveStatus?.lowercased(), !s.isEmpty {
      if s.contains("final") || s.contains("ft") || s.contains("full time")
        || s.contains("ended") || s.contains("result") {
        return true
      }
      // Completed ESPN event: time is unknown but a status line exists.
      if game.scheduledTime == nil || !game.timeIsKnown { return true }
    }
    if let t = game.scheduledTime, game.timeIsKnown {
      let elapsed = -t.timeIntervalSinceNow
      // A non-live game whose typical run-time has fully elapsed is over.
      // (Anything still actually playing would be flagged `isLive`.)
      let runtime = Double(game.league.typicalDurationMinutes) * 60
      if elapsed > runtime { return true }
    }
    return false
  }

  /// Lowercase, fold diacritics, every character outside `[a-z0-9 ]` → one
  /// space, trimmed — the haystack form all matchers compare. One shared
  /// implementation lives in TeamAliasIndex.
  nonisolated static func normalizeForMatch(_ s: String) -> String {
    TeamAliasIndex.normalizeForMatch(s)
  }

  /// Splits `games` into the live and upcoming lists in the user's league
  /// order (upcoming by start time first). Reads the order at call time so
  /// it's right for both loads and reorders.
  private func publishSorted(_ games: [Game]) {
    func byLeagueThenTitle(_ a: Game, _ b: Game) -> Bool {
      let ra = leagues.rank(of: a.league), rb = leagues.rank(of: b.league)
      return ra != rb ? ra < rb : a.title < b.title
    }
    allLiveGames = games.filter(\.isLive).sorted(by: byLeagueThenTitle)
    allUpcomingGames = games.filter { !$0.isLive }.sorted { a, b in
      switch (a.scheduledTime, b.scheduledTime) {
      case let (at?, bt?) where at != bt: return at < bt
      case (.some, .none): return true
      case (.none, .some): return false
      default: return byLeagueThenTitle(a, b)
      }
    }
  }

  private func resortGames() {
    publishSorted(allLiveGames + allUpcomingGames)
  }
}

// MARK: - Loading phrase view

/// Cycles through sports-themed "thinking" phrases while leagues load. Same
/// vibe as Claude's "Cogitating…" / "Pondering…" — short, present-progressive,
/// athlete-anchored. Starts at a random phrase so two consecutive loads don't
/// open with the same line, and rotates every 2.5 s with a fade transition.
struct LoadingPhraseView: View {
  @State private var index: Int = Int.random(in: 0..<LoadingPhraseView.phrases.count)

  private static let admiringPhrases: [String] = [
    "Lobbing it up for LeBron",
    "Catching passes from Mahomes",
    "Serving to Alcaraz",
    "Practicing my jumper with Durant",
    "Setting screens for Caitlin Clark",
    "Studying tape with Belichick",
    "Warming up with Shohei Ohtani",
    "Skating circles with McDavid",
    "Boxing out for Embiid",
    "Trash-talking with Steph",
    "Drawing up a play with Spoelstra",
    "Lacing up with Sabrina Ionescu",
    "Cornering for Pacquiao",
    "Calling the audible with Patrick",
    "Threading a no-look to Jokić",
    "Tying my cleats with Messi",
    "Stretching with Serena",
    "Spotting for A'ja Wilson",
    "Holding the bag for Canelo",
    "Pacing the dugout with Judge",
    "Reading the route tree with Justin Jefferson",
    "Drafting Caleb Williams",
    "Working the corner with Crawford",
    "Driving the lane with Clark",
    "Calling pitches with Buster Posey",
    "Shadowboxing with Tyson Fury",
    "Cooling down with Bolt",
    "Rolling out the mat for Khabib",
    "Charting laps with Verstappen",
    "Splitting tens with Tiger",
  ]

  private static let jabPhrases: [String] = [
    "Choking the playoffs with Harden",
    "Blowing a 3-1 lead with Steph",
    "Missing free throws with Shaq",
    "Throwing INTs with Jameis",
    "Practicing the flop with Reaves",
    "Tanking the season with the Sixers",
    "Hitting the post with Salah",
    "Air-balling the game-winner with Ben Simmons",
    "Coughing it up at the goal line with Pete Carroll",
    "Calling it Hard-Knocks-life with the Jets",
    "Drafting a punter in round one",
    "Forgetting how many fingers Tristan points",
    "Bricking the at-bat with the interpreter",
    "Running the option wrong with Zach Wilson",
    "Trying to medal in skiing with Lindsey",
  ]

  static let phrases: [String] = {
    var out: [String] = []
    var ai = 0, ji = 0
    while ai < admiringPhrases.count || ji < jabPhrases.count {
      if ai < admiringPhrases.count { out.append(admiringPhrases[ai]); ai += 1 }
      if ai < admiringPhrases.count { out.append(admiringPhrases[ai]); ai += 1 }
      if ji < jabPhrases.count     { out.append(jabPhrases[ji]);     ji += 1 }
    }
    return out
  }()

  var body: some View {
    VStack(spacing: 14) {
      ProgressView().scaleEffect(1.3).tint(.secondary)
      Text(Self.phrases[index % Self.phrases.count] + "…")
        .font(.subheadline)
        .foregroundStyle(GuideTheme.textDim)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 24)
        .id(index)
        .transition(.opacity.combined(with: .move(edge: .top)))
    }
    .onReceive(Timer.publish(every: 2.5, on: .main, in: .common).autoconnect()) { _ in
      withAnimation(.easeInOut(duration: 0.35)) {
        index += 1
      }
    }
  }
}
