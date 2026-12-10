import SwiftUI

// SettingsView is pushed onto HomeView's NavigationStack — it must NOT wrap
// itself in its own NavigationStack.
struct SettingsView: View {
  @Environment(LeaguePreferences.self) private var leagues
  @Environment(SourceRegistry.self) private var registry
  @AppStorage("debugScrapingView") private var debugScraping = false
  @AppStorage(TVFrameStyle.miniTVKey) private var miniTV = true
  @AppStorage(TVFrameStyle.storageKey) private var tvColorRaw = TVFrameStyle.defaultStyle.rawValue

  var body: some View {
    List {
      // Custom large title — the system large title renders in the default
      // (dark) label color, which is invisible on the dark-purple background,
      // so we draw our own white one here.
      Text("Settings")
        .font(.system(size: 34, weight: .bold))
        .foregroundStyle(GuideTheme.onChrome)
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
        .listRowInsets(EdgeInsets(top: 12, leading: 18, bottom: 2, trailing: 18))

      // MARK: Sources
      Section {
        purpleNavLink(destination: SourceListView()) {
          HStack(spacing: 12) {
            settingsIcon(systemName: "antenna.radiowaves.left.and.right")
            Text("Sources")
              .foregroundStyle(GuideTheme.onChrome)
            Spacer()
            Text("\(registry.enabledSources.count)")
              .font(.subheadline)
              .foregroundStyle(GuideTheme.onChromeDim)
          }
          .padding(.vertical, 2)
        }
        .listRowBackground(GuideTheme.chromeColumn)
      } header: {
        sectionHeader("Sources")
      }

      // MARK: Leagues
      Section {
        purpleNavLink(destination: LeagueOrderView()) {
          settingsRow(icon: "list.number", title: "Leagues", count: leagues.order.count)
        }
        .listRowBackground(GuideTheme.chromeColumn)
      } header: {
        sectionHeader("Guide")
      } footer: {
        sectionFooter("Order the leagues the way you want the guide listed, and hide the ones you don't watch.")
      }

      // MARK: Display
      Section {
        Toggle(isOn: $miniTV.animation()) {
          HStack(spacing: 12) {
            settingsIcon(systemName: "tv")
            VStack(alignment: .leading, spacing: 3) {
              Text("Mini TV")
                .foregroundStyle(GuideTheme.onChrome)
              Text("When in landscape mode, the game will play on a miniature TV. If off, tilting the screen switches to full screen.")
                .font(.footnote)
                .foregroundStyle(GuideTheme.onChromeDim)
            }
          }
          .padding(.vertical, 2)
        }
        .tint(.accentColor)
        .listRowBackground(GuideTheme.chromeColumn)
        if miniTV {
          Picker(selection: $tvColorRaw) {
            ForEach(TVFrameStyle.allCases) { style in
              Text(style.displayName).tag(style.rawValue)
            }
          } label: {
            HStack(spacing: 12) {
              settingsIcon(systemName: "paintpalette.fill")
              Text("TV color")
                .foregroundStyle(GuideTheme.onChrome)
            }
          }
          .pickerStyle(.menu)
          .tint(GuideTheme.onChromeDim)
          .listRowBackground(GuideTheme.chromeColumn)
        }
      } header: {
        sectionHeader("Display")
      }

      // MARK: Debugging
      Section {
        Toggle(isOn: $debugScraping) {
          HStack(spacing: 12) {
            settingsIcon(systemName: "ladybug.fill")
            Text("Debugging mode")
              .foregroundStyle(GuideTheme.onChrome)
          }
        }
        .tint(.accentColor)
        .listRowBackground(GuideTheme.chromeColumn)
        purpleNavLink(destination: DiagnosticsView()) {
          HStack(spacing: 12) {
            settingsIcon(systemName: "wrench.and.screwdriver.fill")
            Text("Source Diagnostics")
              .foregroundStyle(GuideTheme.onChrome)
          }
          .padding(.vertical, 2)
        }
        .listRowBackground(GuideTheme.chromeColumn)
        purpleNavLink(destination: TraversalLogView()) {
          HStack(spacing: 12) {
            settingsIcon(systemName: "list.bullet.rectangle.fill")
            Text("Traversal Log")
              .foregroundStyle(GuideTheme.onChrome)
          }
          .padding(.vertical, 2)
        }
        .listRowBackground(GuideTheme.chromeColumn)
      } header: {
        sectionHeader("Debugging")
      } footer: {
        sectionFooter("Debugging mode shows the web view while finding a stream. When off, you'll just see a loading screen until playback starts.")
      }
    }
    .listStyle(.insetGrouped)
    .scrollContentBackground(.hidden)
    .background(GuideTheme.chromeHeader)
    .navigationTitle("")
    .navigationBarTitleDisplayMode(.inline)
    .darkNavigationBar()
  }

  // MARK: - Helpers

  /// Stylized settings glyph — a bare SF Symbol in the guide's amber/league
  /// color (no filled square), matching the channel icons in the TV guide.
  private func settingsIcon(systemName: String) -> some View {
    Image(systemName: systemName)
      .font(.system(size: 17, weight: .semibold))
      .foregroundStyle(GuideTheme.channelIcon)
      .frame(width: 30, height: 30)
  }

  private func settingsRow(icon: String, title: String, count: Int) -> some View {
    HStack(spacing: 12) {
      settingsIcon(systemName: icon)
      Text(title).foregroundStyle(GuideTheme.onChrome)
      Spacer()
      if count > 0 {
        Text("\(count)")
          .font(.subheadline)
          .foregroundStyle(GuideTheme.onChromeDim)
      }
    }
    .padding(.vertical, 2)
  }

  /// White section header on the dark-purple settings list.
  private func sectionHeader(_ text: String) -> some View {
    Text(text)
      .font(.footnote.weight(.semibold))
      .foregroundStyle(GuideTheme.onChrome)
  }

  /// Dimmed section footer on the dark-purple settings list.
  private func sectionFooter(_ text: String) -> some View {
    Text(text)
      .font(.footnote)
      .foregroundStyle(GuideTheme.onChromeDim)
  }
}

// MARK: - Source list page

/// Inline navigation page that lets the user switch sources or add a new one.
/// Pushed via NavigationLink from Settings; selecting a source pops back automatically.
/// The "Add Source" action shows an inline popup card overlay.
struct SourceListView: View {
  @Environment(SourceRegistry.self) private var registry
  @Environment(\.dismiss) private var dismiss
  /// When pushed from the empty "no sources" screen we open straight into the
  /// add dialog so the very first launch is one tap to a working source.
  var autoPresentAdd: Bool = false

  @State private var showEditor = false
  /// nil while adding a new source; set to the source being edited otherwise.
  @State private var editingSource: AnyStreamSource? = nil
  @State private var draftName = ""
  @State private var draftURL  = ""
  @State private var draftKind: StreamSourceKind = .website
  @State private var editorError: String? = nil
  /// True while a pasted Stremio add-on's manifest is being checked.
  @State private var validating = false
  /// ID of the source whose swipe actions are currently revealed. That row's
  /// background rounds its corners (Notes-style) while the rest of the list
  /// stays a continuous group. iOS 27+ only (uses `onPresentationChanged`).
  @State private var revealedSourceID: AnyStreamSource.ID? = nil

  var body: some View {
    ZStack {
      GuideTheme.background.ignoresSafeArea()
      List {
        Section {
          ForEach(registry.sources) { source in
            swipeableSourceRow(source)
          }
        } footer: {
          Text("Any enabled source may be used to find a stream when you tap a game. Add multiple to improve coverage — ESPN provides the game listings; sources serve the streams.")
            .font(.footnote)
            .foregroundStyle(GuideTheme.textDim)
        }
      }
      .listStyle(.insetGrouped)
      .scrollContentBackground(.hidden)
      .background(GuideTheme.background)

      // Dimming + popup card overlay (shared between Add and Edit).
      if showEditor {
        Color.black.opacity(0.4)
          .ignoresSafeArea()
          .onTapGesture { dismissEditor() }
          .transition(.opacity)

        AddSourcePopup(
          title: editingSource == nil ? "Add Source" : "Edit Source",
          actionLabel: editingSource == nil ? "Add" : "Save",
          name: $draftName,
          url: $draftURL,
          kind: $draftKind,
          errorMessage: editorError,
          isBusy: validating,
          onCancel: { dismissEditor() },
          onAdd: { Task { await commitEditor() } }
        )
        .padding(.horizontal, 24)
        .transition(.scale(scale: 0.9).combined(with: .opacity))
      }
    }
    .navigationTitle("Sources")
    .navigationBarTitleDisplayMode(.large)
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button { beginAdd() } label: {
          Label("Add", systemImage: "plus")
        }
      }
    }
    .animation(.spring(duration: 0.25), value: showEditor)
    .onAppear {
      if autoPresentAdd && registry.sources.isEmpty && !showEditor { beginAdd() }
    }
  }

  // Composes a source row with its background and trailing swipe actions.
  @ViewBuilder
  private func swipeableSourceRow(_ source: AnyStreamSource) -> some View {
    sourceRow(source)
      .listRowBackground(rowBackground(for: source))
      .swipeActions(edge: .trailing, allowsFullSwipe: false) {
        swipeButtons(source)
      }
  }

  // Swipe-left actions: Edit (name + URL) and Delete, mirroring the system
  // Notes-style trailing actions. Built-in sources can't be edited or removed.
  @ViewBuilder
  private func swipeButtons(_ source: AnyStreamSource) -> some View {
    if !source.isBuiltIn {
      Button(role: .destructive) {
        registry.removeSource(source)
      } label: {
        Label("Delete", systemImage: "trash")
      }
      Button { beginEdit(source) } label: {
        Label("Edit", systemImage: "pencil")
      }
      .tint(.blue)
    }
  }

  // The swiped row gets fully rounded corners so it reads as a lifted card;
  // every other row stays square, letting the list render as one continuous
  // group at rest.
  @ViewBuilder
  private func rowBackground(for source: AnyStreamSource) -> some View {
    if revealedSourceID == source.id {
      RoundedRectangle(cornerRadius: 10, style: .continuous).fill(GuideTheme.panel)
    } else {
      Rectangle().fill(GuideTheme.panel)
    }
  }

  private func sourceRow(_ source: AnyStreamSource) -> some View {
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 3) {
        Text(source.name)
          .font(.body.weight(.medium))
          .foregroundStyle(GuideTheme.text)
        HStack(spacing: 4) {
          if source.kind == .stremioAddon {
            Image(systemName: "puzzlepiece.extension.fill")
              .accessibilityLabel("Stremio add-on")
          }
          Text(source.baseURL.host ?? source.baseURL.absoluteString)
        }
        .font(.caption)
        .foregroundStyle(.blue)
      }
      Spacer()
      // v2.23 multi-toggle pool: each source has an independent enabled state.
      Toggle("", isOn: Binding(
        get: { registry.enabledSourceIDs.contains(source.id) },
        set: { isOn in
          if isOn { registry.enabledSourceIDs.insert(source.id) }
          else { registry.enabledSourceIDs.remove(source.id) }
        }
      ))
      .labelsHidden()
    }
  }

  private func beginAdd() {
    editingSource = nil
    draftName = ""
    draftURL  = ""
    draftKind = .website
    editorError = nil
    withAnimation(.spring(duration: 0.25)) { showEditor = true }
  }

  private func beginEdit(_ source: AnyStreamSource) {
    editingSource = source
    draftName = source.name
    draftURL  = source.kind == .stremioAddon
      ? source.baseURL.appending(path: "manifest.json").absoluteString
      : source.baseURL.absoluteString
    draftKind = source.kind
    editorError = nil
    withAnimation(.spring(duration: 0.25)) { showEditor = true }
  }

  private func dismissEditor() {
    showEditor = false
    editingSource = nil
    draftName = ""
    draftURL  = ""
    draftKind = .website
    editorError = nil
    validating = false
  }

  private func commitEditor() async {
    guard !validating else { return }
    let trimName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
    let trimURL  = draftURL.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimName.isEmpty else { editorError = "Please enter a name."; return }
    guard !trimURL.isEmpty  else { editorError = "Please enter a URL."; return }
    // A manifest/stremio:// URL is an add-on whatever the picker says.
    if AnyStreamSource.looksLikeStremioAddon(trimURL) { draftKind = .stremioAddon }
    if draftKind == .stremioAddon {
      // Check the add-on up front so a typo or a non-streaming add-on is
      // caught here, not as a silent "no streams" at play time.
      guard let base = StremioAddonSource.normalizedBaseURL(from: trimURL) else {
        editorError = "Invalid add-on URL."; return
      }
      validating = true
      let check = await StremioAddonSource(name: trimName, baseURL: base).checkManifest()
      validating = false
      if case .failure(let problem) = check {
        editorError = problem.message; return
      }
    }
    let ok: Bool
    if let editing = editingSource {
      ok = registry.updateSource(editing, name: trimName, urlString: trimURL, kind: draftKind)
    } else {
      ok = registry.addSource(name: trimName, urlString: trimURL, kind: draftKind)
    }
    if ok { dismissEditor() }
    else { editorError = "Invalid URL or source already exists." }
  }
}

// MARK: - Add Source popup card

private struct AddSourcePopup: View {
  var title: String = "Add Source"
  var actionLabel: String = "Add"
  @Binding var name: String
  @Binding var url: String
  @Binding var kind: StreamSourceKind
  let errorMessage: String?
  var isBusy: Bool = false
  let onCancel: () -> Void
  let onAdd: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      // Title
      Text(title)
        .font(.headline)
        .padding(.top, 20)
        .padding(.bottom, 12)

      Picker("Source type", selection: $kind) {
        Text("Website").tag(StreamSourceKind.website)
        Text("Stremio Add-on").tag(StreamSourceKind.stremioAddon)
      }
      .pickerStyle(.segmented)
      .padding(.horizontal, 4)
      .padding(.bottom, 12)

      // Fields
      VStack(spacing: 0) {
        TextField("Name (e.g. MyStreams)", text: $name)
          .autocorrectionDisabled()
          .padding(.horizontal, 16)
          .padding(.vertical, 13)
        Divider().padding(.leading, 16)
        TextField(kind == .stremioAddon
                  ? "Add-on URL (…/manifest.json)"
                  : "URL (e.g. https://example.com)", text: $url)
          .keyboardType(.URL)
          .autocorrectionDisabled()
          .textInputAutocapitalization(.never)
          .padding(.horizontal, 16)
          .padding(.vertical, 13)
      }
      .background(Color(.tertiarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
      .padding(.horizontal, 4)

      // Inline error
      if let err = errorMessage {
        Text(err)
          .font(.caption)
          .foregroundStyle(.red)
          .padding(.top, 8)
          .padding(.horizontal, 4)
      }

      // Divider + buttons
      Divider().padding(.top, errorMessage == nil ? 16 : 8)

      HStack(spacing: 0) {
        Button("Cancel") { onCancel() }
          .font(.body)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 14)

        Rectangle()
          .fill(Color(.separator))
          .frame(width: 0.5, height: 44)

        Button(isBusy ? "Checking…" : actionLabel) { onAdd() }
          .disabled(isBusy)
          .font(.body.bold())
          .foregroundStyle(.tint)
          .frame(maxWidth: .infinity)
          .padding(.vertical, 14)
      }
    }
    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 16))
  }
}

// MARK: - Shared settings styling

extension View {
  /// Common dark-purple, inset-grouped list chrome shared by every
  /// settings sub-page so they all match the Settings look: purple
  /// background, tinted nav bar, and a light (white) inline title.
  func darkSettingsList() -> some View {
    self
      .listStyle(.insetGrouped)
      .scrollContentBackground(.hidden)
      .background(GuideTheme.chromeHeader)
      .navigationBarTitleDisplayMode(.inline)
      .darkNavigationBar()
  }

  /// The guide's dark-purple chrome on the navigation bar, with light (white)
  /// title and buttons so they stay readable.
  func darkNavigationBar() -> some View {
    self
      .toolbarBackground(GuideTheme.chromeHeader, for: .navigationBar)
      .toolbarBackground(.visible, for: .navigationBar)
      .toolbarColorScheme(.dark, for: .navigationBar)
  }
}

/// A settings navigation row that draws its own light chevron (the
/// system disclosure indicator is dark gray and invisible on the indigo rows).
@ViewBuilder
func purpleNavLink<D: View, L: View>(
  destination: D,
  @ViewBuilder label: () -> L
) -> some View {
  ZStack {
    NavigationLink(destination: destination) { EmptyView() }
      .opacity(0)
    HStack(spacing: 8) {
      label()
      Spacer(minLength: 0)
      Image(systemName: "chevron.right")
        .font(.system(size: 13, weight: .semibold))
        .foregroundStyle(GuideTheme.onChromeDim)
    }
  }
}

// MARK: - Shared league icon

struct LeagueIcon: View {
  let league: SportLeague
  let size: CGFloat
  /// Whether to draw the tinted circle behind the logo/glyph.
  var showsBackground: Bool = true
  /// Tint for the SF Symbol fallback; defaults to the league accent color.
  var symbolColor: Color? = nil

  var body: some View {
    ZStack {
      if showsBackground {
        Circle()
          .fill(league.accentColor.opacity(0.12))
          .frame(width: size, height: size)
      }

      if league.logoNeedsLightBackdrop {
        RoundedRectangle(cornerRadius: size * 0.2)
          .fill(.white)
          .frame(width: size, height: size)
      }
      if let logoURL = league.leagueLogoURL {
        CachedAsyncImage(url: logoURL) { image in
          image.resizable().scaledToFit()
            .padding(showsBackground || league.logoNeedsLightBackdrop ? size * 0.12 : 0)
        } placeholder: {
          symbolFallback
        }
        .frame(width: size, height: size)
      } else {
        symbolFallback
      }
    }
    .frame(width: size, height: size)
  }

  /// Stylized SF Symbol fallback (a clean vector glyph rather than an emoji)
  /// used when a league has no official logo.
  private var symbolFallback: some View {
    Image(systemName: league.sfSymbol)
      .font(.system(size: size * 0.6, weight: .semibold))
      .foregroundStyle(symbolColor ?? league.accentColor)
  }
}

// MARK: - League order

/// The guide's league order, edited like a playlist: drag a row to reorder;
/// Edit reveals a minus on each row that hides the league (it moves to Hidden,
/// where it can be added back).
struct LeagueOrderView: View {
  @Environment(LeaguePreferences.self) private var leagues
  @State private var isEditing = false
  @State private var showHidden = false

  var body: some View {
    reorderableList
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button(isEditing ? "Done" : "Edit") { withAnimation { isEditing.toggle() } }
            .fontWeight(isEditing ? .semibold : .regular)
            .tint(GuideTheme.channelIcon)
        }
      }
      .navigationDestination(isPresented: $showHidden) { HiddenLeaguesView() }
      .navigationTitle("Leagues")
      .darkSettingsList()
  }

  /// iOS 27 reorders by dragging the row itself, so the handle can be ours
  /// (yellow, to match). Earlier systems need edit mode for `onMove`, whose
  /// handle is the system's gray one.
  @ViewBuilder
  private var reorderableList: some View {
    if #available(iOS 27, *) {
      // The row background goes on the reorderable content: the inner
      // modifier is lost when iOS 27 wraps each row for dragging.
      list { rows.reorderable().listRowBackground(GuideTheme.chromeColumn) }
        .reorderContainer(for: SportLeague.self) { difference in
          let moved = difference.sources.compactMap(SportLeague.init(rawValue:))
          switch difference.destination.position {
          case .before(let id): leagues.move(moved, before: SportLeague(rawValue: id))
          case .end: leagues.move(moved, before: nil)
          @unknown default: break
          }
        }
    } else {
      list { rows.onMove { leagues.move(fromOffsets: $0, toOffset: $1) }.deleteDisabled(true) }
        .environment(\.editMode, .constant(.active))
    }
  }

  private var rows: some DynamicViewContent {
    ForEach(leagues.order) { league in
      HStack(spacing: 14) {
        if isEditing {
          Button { withAnimation { leagues.hide(league) } } label: {
            Image(systemName: "minus.circle.fill")
              .font(.system(size: 20))
              .foregroundStyle(.white, .red)
          }
          .buttonStyle(.borderless)
          .accessibilityLabel("Hide")
          .transition(.move(edge: .leading).combined(with: .opacity))
        }
        LeagueIcon(league: league, size: 34, showsBackground: false, symbolColor: GuideTheme.channelIcon)
        Text(league.displayName)
          .font(.body.weight(.medium))
          .foregroundStyle(GuideTheme.onChrome)
        Spacer()
        if #available(iOS 27, *) {
          Image(systemName: "line.3.horizontal")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(GuideTheme.channelIcon)
            .accessibilityHidden(true)
        }
      }
      .padding(.vertical, 2)
      .accessibilityElement(children: .contain)
      .accessibilityLabel(league.displayName)
      .listRowBackground(GuideTheme.chromeColumn)
    }
  }

  private func list<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
    List {
      Section {
        content()
      } footer: {
        Text("Drag to reorder. Leagues with a game on now are listed first, then the rest — both in this order.")
          .font(.footnote)
          .foregroundStyle(GuideTheme.onChromeDim)
      }

      Section {
        // A Button, not a NavigationLink: before iOS 27 the list is in edit
        // mode (for the drag handles), which disables links.
        Button { showHidden = true } label: {
          HStack(spacing: 14) {
            Image(systemName: "eye.slash")
              .font(.system(size: 17, weight: .semibold))
              .foregroundStyle(GuideTheme.channelIcon)
              .frame(width: 34)
            Text("Hidden").foregroundStyle(GuideTheme.onChrome)
            Spacer()
            if !leagues.hidden.isEmpty {
              Text("\(leagues.hidden.count)")
                .font(.subheadline)
                .foregroundStyle(GuideTheme.onChromeDim)
            }
            Image(systemName: "chevron.right")
              .font(.system(size: 13, weight: .semibold))
              .foregroundStyle(GuideTheme.onChromeDim)
          }
          .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .listRowBackground(GuideTheme.chromeColumn)
      }
    }
  }
}

/// Leagues taken off the guide; tap the plus to add one back (to the bottom
/// of the order).
struct HiddenLeaguesView: View {
  @Environment(LeaguePreferences.self) private var leagues

  var body: some View {
    List {
      Section {
        if leagues.hidden.isEmpty {
          Text("No hidden leagues. Leagues you remove from your list show up here.")
            .font(.subheadline)
            .foregroundStyle(GuideTheme.onChromeDim)
            .listRowBackground(GuideTheme.chromeColumn)
        }
        ForEach(leagues.hidden) { league in
          HStack(spacing: 14) {
            Button { withAnimation { leagues.show(league) } } label: {
              Image(systemName: "plus.circle.fill")
                .font(.system(size: 20))
                .foregroundStyle(.white, .green)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Show \(league.displayName)")
            LeagueIcon(league: league, size: 34, showsBackground: false, symbolColor: GuideTheme.channelIcon)
            Text(league.displayName)
              .font(.body.weight(.medium))
              .foregroundStyle(GuideTheme.onChrome)
          }
          .padding(.vertical, 2)
          .listRowBackground(GuideTheme.chromeColumn)
        }
      } footer: {
        Text("Hidden leagues don't appear in the guide. Added leagues go to the bottom of your order.")
          .font(.footnote)
          .foregroundStyle(GuideTheme.onChromeDim)
      }
    }
    .navigationTitle("Hidden")
    .darkSettingsList()
  }
}

