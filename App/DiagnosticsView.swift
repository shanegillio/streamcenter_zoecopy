import SwiftUI

/// Read-only view that exposes the scraper's raw output for the selected source.
/// Lets us (and the user) diagnose why a source fails: are no links being
/// scraped (Cloudflare / JS-render issue)? Are links scraped but failing to
/// classify? Etc. Pushed from Settings → Source Diagnostics.
struct DiagnosticsView: View {
  @Environment(SourceRegistry.self) private var registry
  @State private var isRunning = false
  @State private var refreshKey = 0

  private var source: AnyStreamSource { registry.selectedSource }

  var body: some View {
    List {
      Section {
        sourceHeader
        Button {
          Task { await rerunScrape() }
        } label: {
          HStack {
            if isRunning {
              ProgressView().scaleEffect(0.8)
              Text("Re-running scrape…")
            } else {
              Image(systemName: "arrow.clockwise")
              Text("Re-run Scrape")
            }
          }
        }
        .disabled(isRunning)
      } header: {
        Text("Source")
      } footer: {
        Text("Re-running refreshes today's games, which scrapes each enabled source's homepage. Each scrape is recorded below.")
      }

      let scrapes = registry.recentScrapes(for: source.id)
      if !scrapes.isEmpty {
        Section("Recent Scrapes") {
          ForEach(Array(scrapes.enumerated()), id: \.offset) { _, diag in
            scrapeRow(diag)
          }
        }
      }

      let links = registry.lastLinks(for: source.id)
      if !links.isEmpty {
        Section {
          ForEach(Array(links.enumerated()), id: \.offset) { _, link in
            linkRow(link)
          }
        } header: {
          HStack {
            Text("Last Extracted Links")
            Spacer()
            Text("\(links.count)").font(.caption).foregroundStyle(.secondary)
          }
        } footer: {
          Text("Every anchor + countdown card the scraper extracted from the most recent scrape.")
        }
      } else if !scrapes.isEmpty {
        Section {
          Label("No links extracted on the last successful scrape", systemImage: "exclamationmark.triangle")
            .foregroundStyle(.orange)
        }
      }
    }
    .id(refreshKey)
    .listStyle(.insetGrouped)
    .navigationTitle("Diagnostics")
    .navigationBarTitleDisplayMode(.large)
    .task {
      // First open: if we have no record yet for this source, run once.
      if registry.recentScrapes(for: source.id).isEmpty {
        await rerunScrape()
      }
    }
  }

  // MARK: - Subviews

  private var sourceHeader: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(source.name).font(.body.weight(.semibold))
      Text(source.baseURL.absoluteString)
        .font(.caption)
        .foregroundStyle(.blue)
        .lineLimit(1)
        .truncationMode(.middle)
    }
    .padding(.vertical, 2)
  }

  @ViewBuilder
  private func scrapeRow(_ diag: ScrapeDiagnostic) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack {
        reasonBadge(diag.reason)
        Spacer()
        Text("\(diag.durationMs) ms")
          .font(.caption.monospacedDigit())
          .foregroundStyle(.secondary)
      }
      Text(diag.url.absoluteString)
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .truncationMode(.middle)
      if let title = diag.pageTitle, !title.isEmpty {
        Text("title: \(title)")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
          .truncationMode(.tail)
      }
      if let meta = diag.metaDescription, !meta.isEmpty {
        Text("meta: \(meta)")
          .font(.caption2)
          .foregroundStyle(.tertiary)
          .lineLimit(2)
          .truncationMode(.tail)
      }
      if let finalURL = diag.finalURL,
         finalURL.host?.lowercased() != diag.url.host?.lowercased() {
        Text("→ \(finalURL.absoluteString)")
          .font(.caption2.monospaced())
          .foregroundStyle(.orange)
          .lineLimit(1)
          .truncationMode(.middle)
      }
      if !diag.observedAPIUrls.isEmpty {
        Text("observed \(diag.observedAPIUrls.count) API call\(diag.observedAPIUrls.count == 1 ? "" : "s")")
          .font(.caption2)
          .foregroundStyle(.purple)
      }
      HStack(spacing: 6) {
        Image(systemName: "link")
        Text("\(diag.linkCount) link\(diag.linkCount == 1 ? "" : "s")")
        Spacer()
        Text(Self.timeFmt.string(from: diag.timestamp))
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
      if let msg = diag.errorMessage {
        Text(msg)
          .font(.caption2)
          .foregroundStyle(.red)
          .lineLimit(3)
      }
    }
    .padding(.vertical, 2)
  }

  private func reasonBadge(_ reason: ScrapeFinishReason) -> some View {
    let (label, color): (String, Color) = {
      switch reason {
      case .success:           return ("SUCCESS", .green)
      case .noLinks:           return ("NO LINKS", .orange)
      case .timeout:           return ("TIMEOUT", .red)
      case .navError:          return ("NAV ERROR", .red)
      case .provisionalError:  return ("PROV ERROR", .red)
      case .jsError:           return ("JS ERROR", .red)
      }
    }()
    return Text(label)
      .font(.caption2.weight(.bold))
      .padding(.horizontal, 6)
      .padding(.vertical, 2)
      .background(color.opacity(0.15), in: Capsule())
      .foregroundStyle(color)
  }

  @ViewBuilder
  private func linkRow(_ link: ScrapedLink) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(link.href)
        .font(.caption.monospaced())
        .lineLimit(1)
        .truncationMode(.middle)
        .foregroundStyle(.blue)
      if !link.text.isEmpty {
        Text(link.text)
          .font(.caption)
          .lineLimit(2)
          .foregroundStyle(.primary)
      }
      if !link.status.isEmpty {
        Text("status: \(link.status)")
          .font(.caption2)
          .foregroundStyle(.orange)
          .lineLimit(1)
      }
    }
    .padding(.vertical, 2)
  }

  // MARK: - Actions

  private func rerunScrape() async {
    isRunning = true
    defer {
      isRunning = false
      refreshKey += 1
    }
    // Re-run the canonical orchestrator; each source's homepage scrape
    // records fresh diagnostics.
    _ = await ScheduleAggregator.shared.todaysGames(forceRefresh: true)
  }

  private static let timeFmt: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return f
  }()
}
