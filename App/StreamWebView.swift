import SwiftUI
import WebKit
import AVKit

// MARK: - WebKit stream view with m3u8 interception

/// v2.40: thin bridge so PlayerView can drive the underlying WKWebView
/// (e.g. dispatch a click via evaluateJavaScript when the user taps a
/// detected card). Holds the WKWebView weakly so the proxy doesn't
/// extend its lifetime.
final class StreamWebViewBridge: ObservableObject {
  weak var webView: WKWebView?
  /// v2.71: lets PlayerView's AVPlayer watchdog tell the coordinator to hand
  /// playback to the in-WebView player when a committed stream fails/stalls.
  weak var coordinator: StreamWebView.Coordinator?

  /// Find a clickable element on the page whose readable text contains
  /// `pair` and navigate to it. Used both when the user taps an alternative
  /// game in the "Detected on this page" strip and (auto-follow) when the
  /// shim names a matched card/category. This call runs via
  /// evaluateJavaScript, so it carries WebKit user activation that the
  /// in-page timer walk lacks.
  ///
  /// v2.63: this path used to ONLY synthesize a click and hope the site's
  /// handler navigated. On sites whose card click is a same-page JS action
  /// with no reachable <a href> (ntv.cx), that produced CLICKED-BUT-NO-NAV
  /// forever. Now it mirrors the in-page `clickOrNavigate`: first dig out a
  /// real destination URL (the element, a descendant <a>, a data-url/href
  /// attribute, or a sibling <a> in the card container) and drive
  /// `location.href` straight to it — a guaranteed navigation regardless of
  /// framework or popup-blocking — and only fall back to a synthetic click
  /// when no usable href exists anywhere near the match. Posts an
  /// `auto_nav` diagnostic naming what it found so failures are visible in
  /// the traversal log instead of silent.
  func clickFirstMatching(_ pair: String) {
    guard let webView else { return }
    // v2.68: collapse interior whitespace to single spaces BEFORE escaping.
    // Category labels arrive as multi-line text ("WNBA Streams\nClick to view
    // all games"); a raw newline inside the single-quoted JS string literal
    // below is a syntax error that silently aborts the whole click — which is
    // exactly why the WNBA-streams card was identified but never followed.
    let normalized = pair
      .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    let escaped = normalized
      .replacingOccurrences(of: "\\", with: "\\\\")
      .replacingOccurrences(of: "'", with: "\\'")
    let js = """
    (function(){
      function report(info){
        try { window.webkit.messageHandlers.streamWalk.postMessage(JSON.stringify({
          kind: 'auto_nav', info: ('' + info).slice(0,160), time: Date.now()
        })); } catch(e){}
      }
      var t = '\(escaped)'.toLowerCase();
      // Team tokens from the pair we're following, used to prefer the card's
      // game deep link over a generic link. Must be built AFTER `t` is
      // assigned — referencing it earlier hit the hoisted-but-undefined `t`
      // and threw, aborting the whole click.
      var toks = [];
      t.replace(/\\bvs\\b|@|—|–/g, ' ').split(/\\s+/).forEach(function(w){
        if (w.length >= 4) toks.push(w);
      });
      // The walk's link rule (WalkShim _navHrefOK): same site, or a
      // cross-origin deep link naming both teams — never a betting/affiliate
      // ad (playonrain → rainbet). Same host only if the shim isn't loaded.
      function navHrefOK(href){
        if (window.__sc_navHrefOK) return window.__sc_navHrefOK(href);
        try { return new URL(href, location.href).host === location.host; } catch(e){ return false; }
      }
      function usableHref(h){
        if (!h) return false;
        h = ('' + h).trim();
        if (!h || h === '#' || h === '/') return false;
        var low = h.toLowerCase();
        if (low.indexOf('javascript:') === 0 || low.indexOf('mailto:') === 0 ||
            low.indexOf('tel:') === 0 || low.indexOf('#') === 0) return false;
        return navHrefOK(h);
      }
      // Pull a navigable URL from common attributes on a single element.
      function hrefAttr(el){
        if (!el || !el.getAttribute) return '';
        var keys = ['href','data-href','data-url','data-link'];
        for (var i = 0; i < keys.length; i++){
          var v = el.getAttribute(keys[i]);
          if (usableHref(v)) return v;
        }
        return '';
      }
      // v2.68: does this href carry a team token (i.e. it's the actual game
      // deep link, not a generic nav link)?
      function hrefHasToken(h){
        if (!h) return false;
        var low = ('' + h).toLowerCase();
        for (var i = 0; i < toks.length; i++){ if (low.indexOf(toks[i]) !== -1) return true; }
        return false;
      }
      // Best usable href in a subtree. v2.68: prefer one carrying a team
      // token (the real game deep link, e.g. /watch/kobra/los-angeles-sparks-
      // vs-portland-fire-2469363) over a generic same-site link (the "kobra
      // server" selector → /matches/kobra). Returning the first usable anchor
      // is what sent us to the server-list page instead of the game.
      function bestHrefIn(scope){
        try {
          var as = scope.querySelectorAll && scope.querySelectorAll(
            'a[href],[data-href],[data-url],[data-link]');
          if (as){
            var fallback = '';
            for (var i = 0; i < as.length; i++){
              var h = hrefAttr(as[i]); if (!h) continue;
              if (hrefHasToken(h)) return h;
              if (!fallback) fallback = h;
            }
            return fallback;
          }
        } catch(e){}
        return '';
      }
      // Self → climb ancestors, searching each subtree (catches sibling
      // "Watch" links inside the same card container). v2.68: a first pass
      // prefers a team-token deep link anywhere in scope before falling back
      // to the first usable href.
      function findNavHref(el){
        if (!el) return '';
        var n = el, lvl = 0;
        while (n && lvl < 6){
          var ht = hrefAttr(n); if (ht && hrefHasToken(ht)) return ht;
          var hst = bestHrefIn(n); if (hst && hrefHasToken(hst)) return hst;
          n = n.parentElement; lvl++;
        }
        var h0 = hrefAttr(el); if (h0) return h0;
        n = el; lvl = 0;
        while (n && lvl < 6){
          var ha = hrefAttr(n); if (ha) return ha;
          var hs = bestHrefIn(n); if (hs) return hs;
          n = n.parentElement; lvl++;
        }
        return '';
      }
      function findClickableAncestor(el) {
        if (!el) return null;
        var n = el;
        for (var lvl = 0; lvl < 6 && n; lvl++) {
          if (n.tagName === 'A' || n.tagName === 'BUTTON') return n;
          if (n.hasAttribute && (
                n.hasAttribute('onclick') ||
                n.hasAttribute('data-match') ||
                n.hasAttribute('data-event') ||
                n.hasAttribute('data-game') ||
                n.hasAttribute('data-id') ||
                n.getAttribute('role') === 'button'
              )) return n;
          n = n.parentElement;
        }
        return el;
      }
      // v2.45: dispatch full pointer+mouse sequence — frameworks listening
      // via addEventListener catch these where .click() alone misses.
      function robustClick(el) {
        if (!el) return;
        try { el.click(); } catch(e) {}
        try {
          var rect = el.getBoundingClientRect();
          var x = rect.left + Math.max(1, rect.width / 2);
          var y = rect.top + Math.max(1, rect.height / 2);
          var seq = ['pointerdown','mousedown','pointerup','mouseup','click'];
          for (var i = 0; i < seq.length; i++) {
            var type = seq[i];
            try {
              var ev;
              if (type.indexOf('pointer') === 0 && typeof PointerEvent === 'function') {
                ev = new PointerEvent(type, {bubbles:true, cancelable:true, clientX:x, clientY:y, pointerType:'mouse'});
              } else if (type.indexOf('pointer') !== 0) {
                ev = new MouseEvent(type, {bubbles:true, cancelable:true, view:window, clientX:x, clientY:y});
              }
              if (ev) el.dispatchEvent(ev);
            } catch(e){}
          }
        } catch(e){}
      }
      // v2.68: is the label a game pair ("X vs Y") rather than a category
      // ("WNBA Streams")? For a game we must NOT force-navigate to a link
      // that doesn't carry the team slug.
      var isPair = /(^|\\s)vs(\\s|$)|@|—|–/.test(t);
      // v2.69: does the element's text identify the target? The exact
      // contiguous phrase ("france vs iraq") is the strongest signal, but a
      // source frequently lists the same game in the OTHER order ("Iraq vs
      // France") or with a different separator ("France - Iraq", "France @
      // Iraq"). Our canonical pair string then never appears verbatim, so the
      // in-page walk identifies the card (it matches teams as independent
      // tokens) yet this click executor couldn't re-find it — the
      // CLICKED-BUT-NO-NAV / no-match dead-end. For a pair, fall back to an
      // order-independent match requiring every team token to be present.
      // The length cap keeps the order-independent path scoped to a single
      // game card: a card's text is short ("Iraq vs France 0-0 8' LIVE"),
      // whereas a multi-game container would collect both tokens from
      // different cards and match falsely.
      function labelMatches(b){
        if (b.indexOf(t) !== -1) return true;
        if (isPair && toks.length >= 2 && b.length <= 160){
          for (var k = 0; k < toks.length; k++){
            if (b.indexOf(toks[k]) === -1) return false;
          }
          return true;
        }
        return false;
      }
      var sel = 'a[href],button,[onclick],[data-match],[data-event],[data-game],' +
                '[role="button"],[class*="card" i],[class*="match" i],[class*="game" i]';
      var els = document.querySelectorAll(sel);
      var firstMatch = null;
      for (var i = 0; i < els.length && i < 2000; i++) {
        var e = els[i];
        var b = ((e.innerText || e.textContent || '') + ' ' +
                 (e.getAttribute && (e.getAttribute('aria-label') || '')) + ' ' +
                 (e.getAttribute && (e.getAttribute('title') || '')))
                .replace(/\\s+/g, ' ').toLowerCase();
        if (!labelMatches(b)) continue;
        if (!firstMatch) firstMatch = e;
        // Prefer a real destination URL. v2.68: but for a game card, only
        // FOLLOW a link that carries the team slug (the real /watch/<server>/
        // <home-vs-away> URL). Forcing location.href to the first generic
        // same-site link — a "kobra server" tile → /matches/kobra — hijacks
        // the page before the card's own onclick can route to the game, and
        // strands us on a server-list page. A non-pair (category) follow may
        // use any same-site link.
        var href = findNavHref(e);
        if (href && (!isPair || hrefHasToken(href))) {
          var abs = href;
          try { abs = new URL(href, location.href).href; } catch(err){}
          if (abs && abs.split('#')[0] !== location.href.split('#')[0]) {
            report('nav→ ' + abs);
            try { location.href = abs; return true; } catch(err){}
          }
        }
      }
      // No team-token deep link found. Click the matched card and let the
      // site's own handler route to the game, rather than jumping to a
      // generic link. Skip an <a> whose href is an off-site ad.
      if (firstMatch) {
        var target = findClickableAncestor(firstMatch);
        if (target && target.tagName === 'A') {
          var rawHref = target.getAttribute('href');
          if (rawHref && !navHrefOK(rawHref)) {
            report('skip-ad ' + ('' + rawHref).slice(0,60));
            return false;
          }
        }
        // v2.68: dump the card's structure so a JS-routed card (no <a href>
        // for the game) shows us how it encodes the link instead of leaving
        // us guessing after a silent CLICKED-BUT-NO-NAV.
        try {
          var parts = ['tag=' + (target && target.tagName)];
          if (target && target.className) parts.push('cls=' + ('' + target.className).slice(0, 50));
          ['onclick','data-href','data-url','data-link','data-slug','data-id'].forEach(function(k){
            var dv = target && target.getAttribute && target.getAttribute(k);
            if (dv) parts.push(k + '=' + ('' + dv).slice(0, 50));
          });
          var inner = target && target.querySelectorAll && target.querySelectorAll('a[href]');
          if (inner && inner.length) {
            var hh = [];
            for (var z = 0; z < inner.length && z < 4; z++) hh.push((inner[z].getAttribute('href') || '').slice(0, 40));
            parts.push('a=' + hh.join('|'));
          }
          report('click ' + parts.join(' '));
        } catch(e){ report('click ' + (target && target.tagName ? target.tagName : '?') + ' no-token-href'); }
        robustClick(target);
        return true;
      }
      report('no-match "' + t.slice(0,60) + '"');
      return false;
    })();
    """
    webView.evaluateJavaScript(js, completionHandler: nil)
  }
}

struct StreamWebView: UIViewRepresentable {
  let url: URL
  let ruleList: WKContentRuleList?
  /// v2.71: the source this attempt belongs to, so the coordinator can apply
  /// (and the app can learn) this source's real-stream host "style".
  var sourceID: String = ""
  /// v2.73: third param is the URL of the frame that captured the stream
  /// (the embed iframe) — the Referer gated CDNs expect; nil for main frame.
  var onStreamURLFound: ((URL, [HTTPCookie], URL?) -> Void)? = nil
  /// v2.48: fires for every captured stream URL after AVPlayer's
  /// isPlayable probe finishes, regardless of outcome. PlayerView
  /// records this in the TraversalLog so probe failures are visible
  /// in Settings → Traversal Log during iterative testing.
  /// Arguments: url, playable, live. Committing is the coordinator's call
  /// (it alone applies the live gate and host preference).
  var onStreamProbed: ((URL, Bool, Bool) -> Void)? = nil
  /// Fired when the coordinator hands playback to the embed's own player
  /// because AVPlayer's probe rejected the captured stream (e.g. a
  /// session-gated CDN). PlayerView reveals the WebView as the player.
  var onProbeRejected: (() -> Void)? = nil
  /// v2.38: fired on every top-frame navigation commit (initial load,
  /// iframe-drill navigations, redirect chains). Used by PlayerView to
  /// build the breadcrumb the user sees in verification mode.
  var onNavigation: ((URL) -> Void)? = nil
  /// v2.39: walk activity from the JS-shim — clicked element text,
  /// "no match" notices, category-link picks. PlayerView surfaces the
  /// most recent in the navStrip so the user can see what the walk is
  /// actually doing.
  var onWalkEvent: ((WalkEvent) -> Void)? = nil
  /// v2.39: fired when the WebView's provisional navigation is cancelled
  /// (frame load interrupted, sinkhole MIME, etc.) and host-fallback
  /// couldn't find a working variant. PlayerView shows this inline.
  var onLoadFailed: ((URL, String) -> Void)? = nil
  /// v2.41: fired when the WebView commits a top-frame navigation
  /// where the host or path *changed* — distinct from onNavigation
  /// which fires on every commit including redirects to the same
  /// effective page. PlayerView uses this to reset per-page state
  /// (detected cards, auth-wall warnings, stale walk events).
  var onPageChanged: ((URL) -> Void)? = nil
  /// v2.40: optional proxy that gets assigned the WKWebView in
  /// makeUIView so callers (PlayerView) can dispatch follow-up
  /// commands like clicking an alternative card the user tapped.
  var bridge: StreamWebViewBridge? = nil
  /// v2.31 retained: when set, the JS-shim scopes mirror-clicking to the
  /// card whose innerText matches both team slugs. The one v2.31 idea
  /// kept because it directly matches the user's mental model and is tiny.
  var targetGame: Game? = nil
  /// Debug Mode: the walk posts its per-scan diagnostics.
  var debugWalk: Bool = false

  /// v2.39: parsed walk event from the JS-shim's streamWalk channel.
  struct WalkEvent: Equatable {
    let kind: String   // "clicked" | "category_click" | "no_match" | "click_failed"
                       // | "auth_wall" | "detected_cards" (payload version)
    let info: String
    let at: Date
    /// v2.40: parsed payload for detected_cards events (one entry per
    /// game-shaped card the shim spotted on the current page).
    let detectedCards: [DetectedCard]
    init(kind: String, info: String, at: Date,
         detectedCards: [DetectedCard] = []) {
      self.kind = kind
      self.info = info
      self.at = at
      self.detectedCards = detectedCards
    }
  }

  /// v2.40: a single card we detected on the page. `text` is the
  /// canonical "Home vs Away" pair; `blob` is the readable text we
  /// pulled from the element (truncated). PlayerView lets the user
  /// tap one to dispatch a click through evaluateJavaScript.
  struct DetectedCard: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let blob: String
  }

  /// The mobile-Safari UA every request we make (page loads, probes, AVPlayer)
  /// presents, so sites and CDNs see one consistent browser.
  static var safariUserAgent: String { HTTP.safariUserAgent }

  func makeCoordinator() -> Coordinator {
    Coordinator(
      onStreamURLFound: onStreamURLFound,
      onStreamProbed: onStreamProbed,
      onProbeRejected: onProbeRejected,
      onNavigation: onNavigation,
      onWalkEvent: onWalkEvent,
      onLoadFailed: onLoadFailed,
      onPageChanged: onPageChanged
    )
  }

  func makeUIView(context: Context) -> WKWebView {
    let config = WKWebViewConfiguration()
    config.allowsInlineMediaPlayback = true
    config.allowsPictureInPictureMediaPlayback = true
    config.mediaTypesRequiringUserActionForPlayback = []
    // v2.71: embed players (buffstreams) use the JS Fullscreen API
    // (element.requestFullscreen()), which WKWebView gates behind this
    // preference — it defaults to false, so the full-screen button blacked
    // out. Enabling it lets WebKit present the player full screen.
    config.preferences.isElementFullscreenEnabled = true
    if let ruleList { config.userContentController.add(ruleList) }

    let proxy = WeakScriptProxy(delegate: context.coordinator)
    config.userContentController.add(proxy, name: "streamURL")
    // v2.37: cross-origin iframes get a separate channel so the
    // Coordinator can decide to drill into them (navigate top-level)
    // instead of treating their URL as a stream URL.
    let iframeProxy = WeakScriptProxy(delegate: context.coordinator)
    config.userContentController.add(iframeProxy, name: "streamIframe")
    // v2.39: walk-activity events for verification-mode visibility.
    let walkProxy = WeakScriptProxy(delegate: context.coordinator)
    config.userContentController.add(walkProxy, name: "streamWalk")

    // v2.57: the walk needs popups REDIRECTED, not suppressed. Many
    // stream-site game cards have no <a href> — their onclick calls
    // window.open(gameURL). Suppressing window.open turned that into a
    // no-op, so we clicked the right card and went nowhere
    // (CLICKED-BUT-NO-NAV). Redirecting window.open into a same-frame
    // navigation lets the walk follow those cards. (The risk is an ad popup
    // hijacking the frame, but a dropped navigation guarantees failure, so
    // redirect wins.)
    let popupJS = Self.popupRedirectJS
    config.userContentController.addUserScript(WKUserScript(
      source: popupJS, injectionTime: .atDocumentStart, forMainFrameOnly: false
    ))
    config.userContentController.addUserScript(WKUserScript(
      source: Self.slugConfigJS(for: targetGame, debug: debugWalk),
      injectionTime: .atDocumentStart, forMainFrameOnly: false
    ))
    config.userContentController.addUserScript(WKUserScript(
      source: Self.autoPlayAndInterceptJS,
      injectionTime: .atDocumentStart, forMainFrameOnly: false
    ))
    // v2.71: embed players live in nested iframes; when one lacks
    // `allowfullscreen`/`allow="fullscreen"`, tapping the video's full-screen
    // button blacks out in WKWebView (buffstreams symptom). Grant fullscreen to
    // every iframe and re-apply as the DOM mutates. Runs in sub-frames too.
    config.userContentController.addUserScript(WKUserScript(
      source: Self.iframeFullscreenJS,
      injectionTime: .atDocumentEnd, forMainFrameOnly: false
    ))

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.uiDelegate = context.coordinator
    webView.navigationDelegate = context.coordinator
    webView.scrollView.contentInsetAdjustmentBehavior = .never
    webView.backgroundColor = .black
    webView.isOpaque = false
    context.coordinator.webView = webView
    context.coordinator.sourceHost = url.host
    context.coordinator.targetTokens = Self.slugTokens(for: targetGame)
    if let g = targetGame {
      context.coordinator.targetHomeTokens = Self.slugTokens(forTeam: g.homeTeam)
      context.coordinator.targetAwayTokens = Self.slugTokens(forTeam: g.awayTeam)
    }
    // v2.71: snapshot this source's learned real-stream host "style" so the
    // coordinator can reject hosts confirmed wrong and prefer hosts that played.
    context.coordinator.sourceID = sourceID
    context.coordinator.knownGoodDomains = StreamHostMemory.shared.goodDomains(for: sourceID)
    let mt = Self.matchTokens(for: targetGame)
    context.coordinator.targetLongTokens = mt.long
    context.coordinator.targetAbbrTokens = mt.abbr
    // v2.40: expose the WebView to the bridge so PlayerView can
    // dispatch evaluateJavaScript commands (detected-card taps).
    bridge?.webView = webView
    // v2.71: expose the coordinator so the AVPlayer watchdog can engage
    // WebView-player mode for gated streams AVPlayer can't play.
    bridge?.coordinator = context.coordinator

    var request = URLRequest(url: url)
    request.setValue(Self.safariUserAgent, forHTTPHeaderField: "User-Agent")
    let referer = url.scheme.map { "\($0)://\(url.host ?? "")" } ?? "https://example.com"
    request.setValue(referer, forHTTPHeaderField: "Referer")
    context.coordinator.initialRequest = request
    webView.load(request)
    return webView
  }

  func updateUIView(_ uiView: WKWebView, context: Context) {}

  // MARK: JS Payloads

  // v2.63: window.open is used two ways on these sites: (1) legit game
  // cards whose onclick calls window.open(gameURL) — we WANT to follow
  // those — and (2) ad/scam popups (buffstreams' game page opens
  // therestgroup.com → awarnets.com "Hacker is tracking you"). Only a
  // destination the walk itself would follow (WalkShim's _navHrefOK: same
  // site, or a deep link naming both teams) replaces the page; everything
  // else is dropped, keeping us on the source page. alert/confirm/prompt
  // are neutralized so scam dialogs can't block the walk.
  static let popupRedirectJS = """
    window.alert = function(){};
    window.confirm = function(){return false;};
    window.prompt = function(){return '';};
    window.open = function(url){
      if (!url || typeof url !== 'string') return null;
      var abs;
      try { abs = new URL(url, window.location.href).href; } catch(e){ return null; }
      if (abs.indexOf('http') !== 0) return null;
      var ok = window.__sc_navHrefOK ? window.__sc_navHrefOK(abs)
                                     : new URL(abs).host === location.host;
      if (ok) window.location.href = abs;
      return null;
    };
  """

  /// v2.71: grant fullscreen to every iframe so a nested embed player's
  /// full-screen button works instead of blacking out (buffstreams).
  static let iframeFullscreenJS = """
    (function(){
      function grant(){
        try {
          var f = document.querySelectorAll('iframe');
          for (var i = 0; i < f.length; i++) {
            try {
              f[i].setAttribute('allowfullscreen', '');
              f[i].setAttribute('webkitallowfullscreen', '');
              var a = f[i].getAttribute('allow') || '';
              if (a.indexOf('fullscreen') === -1) f[i].setAttribute('allow', a ? (a + '; fullscreen') : 'fullscreen');
            } catch(e){}
          }
        } catch(e){}
      }
      grant();
      // Debounced: ad-heavy pages mutate many times a second.
      var pending = false;
      try {
        new MutationObserver(function(){
          if (pending) return;
          pending = true;
          setTimeout(function(){ pending = false; grant(); }, 300);
        }).observe(document.documentElement || document, { childList: true, subtree: true });
      } catch(e){}
    })();
    """

  static func teamSlug(_ s: String) -> String {
    let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive],
                           locale: .current)
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789- ")
    let scalars = folded.unicodeScalars.filter { allowed.contains($0) }
    let stripped = String(String.UnicodeScalarView(scalars))
    let collapsed = stripped.replacingOccurrences(of: "[ ]+", with: "-",
                                                  options: .regularExpression)
    return collapsed
      .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
      .replacingOccurrences(of: "'", with: "\\'")
  }

  /// Team-name tokens (≥4 chars) used natively to recognize cross-site
  /// deep links to the tapped game (vs. cross-site ad redirects).
  static func slugTokens(for game: Game?) -> [String] {
    guard let g = game else { return [] }
    return Array(Set(slugTokens(forTeam: g.homeTeam) + slugTokens(forTeam: g.awayTeam)))
  }

  /// One team's substring-safe tokens — the same list the shim matches with.
  /// They come from TeamAliasIndex, which drops words several teams share
  /// (cities like "york", qualifiers like "united"), so a URL carrying one
  /// really names this team. Phrase tokens ("houston astros") are added in
  /// slug form too ("houston-astros"), the way URLs spell them.
  static func slugTokens(forTeam team: String) -> [String] {
    var toks = Set<String>()
    for t in TeamAliasIndex.shared.tokens(forTeam: team).long {
      let low = t.lowercased()
      toks.insert(low)
      if low.contains(" ") { toks.insert(low.replacingOccurrences(of: " ", with: "-")) }
    }
    return Array(toks)
  }

  /// v2.71: tokens used to judge whether a captured stream URL has anything in
  /// common with the game the user tapped. `long` match as substrings; `abbr`
  /// (2–3 char codes like "ger"/"par") match only as bounded slug segments so
  /// they can't false-positive inside an unrelated URL. A stream URL carrying
  /// one of these is almost certainly the right game's; one carrying NONE
  /// (ppv.to's `netanyahu…/index.m3u8`) is suspect and shouldn't be committed
  /// eagerly over a token-bearing capture.
  static func matchTokens(for game: Game?) -> (long: [String], abbr: [String]) {
    guard let g = game else { return ([], []) }
    var abbr = Set<String>()
    for team in [g.homeTeam, g.awayTeam] {
      for x in TeamAliasIndex.shared.tokens(forTeam: team).abbr where x.count >= 2 { abbr.insert(x.lowercased()) }
    }
    return (slugTokens(for: g), Array(abbr))
  }

  /// Renders a `[String]` as a JS array literal with single-quoted, escaped
  /// elements: `["a","b'c"]` → `['a','b\'c']`.
  private static func jsArray(_ items: [String]) -> String {
    let inner = items
      .map { "'" + $0.replacingOccurrences(of: "\\", with: "\\\\")
                     .replacingOccurrences(of: "'", with: "\\'") + "'" }
      .joined(separator: ",")
    return "[\(inner)]"
  }

  /// Sets `window.__sc_target` for the shim's walk routine; a nil game →
  /// `__sc_target = null` → the walk has nothing to look for and only
  /// captures. `league` lets findCategoryLink pick the league's category link
  /// when the game isn't on the landing page.
  /// v2.65: per side, `homeTok`/`awayTok` are long tokens matched as
  /// substrings (nicknames, full names); `homeAbbr`/`awayAbbr` are 2–3 char
  /// abbreviations (e.g. "wsh"/"ari") matched only as bounded slug segments —
  /// what lets the walk recognize `…/wsh-ari` as Nationals-vs-Diamondbacks.
  /// `debug` turns on the walk's per-scan diagnostics (Debug Mode only; they
  /// cost a full-DOM count and a message per scan).
  static func slugConfigJS(for game: Game?, debug: Bool = false) -> String {
    guard let g = game else { return "window.__sc_target = null;" }
    let h = teamSlug(g.homeTeam)
    let a = teamSlug(g.awayTeam)
    let l = g.league.rawValue.replacingOccurrences(of: "'", with: "\\'")
    let homeAbbr = TeamAliasIndex.shared.tokens(forTeam: g.homeTeam).abbr
    let awayAbbr = TeamAliasIndex.shared.tokens(forTeam: g.awayTeam).abbr
    return """
    window.__sc_target = {home: '\(h)', away: '\(a)', league: '\(l)', \
    homeTok: \(jsArray(slugTokens(forTeam: g.homeTeam))), awayTok: \(jsArray(slugTokens(forTeam: g.awayTeam))), \
    homeAbbr: \(jsArray(homeAbbr)), awayAbbr: \(jsArray(awayAbbr)), debug: \(debug)};
    """
  }

  /// The in-page walk + stream-interception shim (WalkShim.js): URL posting,
  /// yt-dlp-style extraction patterns (og:video / JSON-LD VideoObject /
  /// JW Player flashvars), inline ad-host reject, and the target-game walk.
  /// URLClassifier's auth/redirect lists are substituted into its
  /// `__SC_…__` placeholders so the JS and Swift classifiers stay identical.
  static let autoPlayAndInterceptJS: String = {
    guard let url = Bundle(for: StreamWebView.Coordinator.self).url(forResource: "WalkShim", withExtension: "js"),
          let s = try? String(contentsOf: url, encoding: .utf8) else {
      assertionFailure("WalkShim.js missing from bundle")
      return ""
    }
    let js = s
      .replacingOccurrences(of: "__SC_AUTH_HOST_PREFIXES__", with: jsArray(URLClassifier.authHostPrefixes))
      .replacingOccurrences(of: "__SC_AUTH_PATH_FRAGMENTS__", with: jsArray(URLClassifier.authPathFragments))
      .replacingOccurrences(of: "__SC_REDIRECT_PARAMS__", with: jsArray(URLClassifier.redirectParams))
    assert(!js.contains("__SC_"), "WalkShim.js has an unsubstituted placeholder")
    return js
  }()

  // MARK: Coordinator (simple — first playable URL wins)

  final class Coordinator: NSObject, WKUIDelegate, WKNavigationDelegate, WKScriptMessageHandler {
    let onStreamURLFound: ((URL, [HTTPCookie], URL?) -> Void)?
    /// v2.48: fires after each probePlayability finishes so PlayerView
    /// can log the result to the TraversalLog.
    let onStreamProbed: ((URL, Bool, Bool) -> Void)?
    let onProbeRejected: (() -> Void)?
    /// v2.38: invoked from `webView(_:didCommit:)` so PlayerView can
    /// render the navigation breadcrumb.
    let onNavigation: ((URL) -> Void)?
    /// v2.39: walk-activity events from the JS-shim.
    let onWalkEvent: ((StreamWebView.WalkEvent) -> Void)?
    /// v2.39: fired when provisional navigation fails AND host-fallback
    /// couldn't recover. PlayerView shows it inline in navStrip.
    let onLoadFailed: ((URL, String) -> Void)?
    /// v2.41: fires on each commit whose host or path differs from the
    /// previous commit — signals "the page actually changed" so per-
    /// page UI state (detected cards, auth-wall warning) can reset.
    let onPageChanged: ((URL) -> Void)?
    /// v2.41: last URL whose commit we forwarded as a page change.
    private var lastCommittedKey: String?
    private var found = false
    private var seenURLs = Set<String>()
    private var firstObservedURL: URL?
    /// v2.72: URLs that passed live-stream verification — the only ones we'll
    /// ever commit, including via the 6 s fallback path.
    private var verifiedLiveURLs = Set<String>()
    /// v2.73: stream URL → URL of the (i)frame whose JS captured it. Used as
    /// the Referer for probing and playback; referer-gated CDNs only accept
    /// the embed frame's URL, not the top page's.
    private var captureFrameURLs: [String: URL] = [:]
    /// Captured manifests AVPlayer's probe rejected this attempt.
    private var rejectedProbes = 0
    /// v2.71: once AVPlayer has proven it can't play a captured stream (the
    /// probe rejected it, or PlayerView's watchdog saw it fail/stall), the
    /// embed's own in-WebView player takes over. We then stop cancelling the
    /// embed's manifest/segment loads (so its player can fetch the gated
    /// stream the browser handles the headers for) and reload once so a player
    /// whose manifest we already cancelled gets a clean start.
    var playerModeEngaged = false
    /// The frame whose own <video> reported playing — often a cross-origin
    /// embed the main frame's script can't reach.
    private var playingFrame: WKFrameInfo?
    /// The latest frame that has a video or play button (`player_frame`).
    private var playerFrame: WKFrameInfo?

    /// Presses play in the player's frame. evaluateJavaScript runs as a user
    /// gesture, which is what a tap-to-start player waits for — so the
    /// loading screen can stay up instead of showing the site's page.
    func pressPlay() async {
      guard let webView, let frame = playerFrame ?? playingFrame else { return }
      let js = """
        (function(){
          var v = document.querySelector('video');
          if (v) { try { v.play(); } catch(e){} }
          var sels = ['.vjs-big-play-button', '.jw-icon-display', '.jw-display-icon-display',
                      '.plyr__control--overlaid', '[data-plyr="play"]', '.fp-play',
                      '[class*="play-button"]', 'button[class*="play"]', '[aria-label*="Play"]'];
          for (var i = 0; i < sels.length; i++) {
            var el = document.querySelector(sels[i]);
            if (el) { el.click(); return true; }
          }
          return !!v;
        })()
        """
      _ = try? await webView.evaluateJavaScript(js, in: frame, contentWorld: .page)
    }

    /// Moves the site's playing video into (or back out of) Picture in
    /// Picture. iOS doesn't do this for inline web video when the app leaves
    /// the foreground, as it does for AVPlayer, so PlayerView asks.
    /// Returns whether a video took the request; nil when no frame has
    /// reported a playing video.
    @discardableResult
    func setPictureInPicture(_ on: Bool) async -> Bool? {
      guard let webView, let frame = playingFrame else { return nil }
      let mode = on ? "picture-in-picture" : "inline"
      let js = """
        (function(){
          var vs = document.querySelectorAll('video');
          for (var i = 0; i < vs.length; i++) {
            var v = vs[i];
            if (!v.webkitSupportsPresentationMode || !v.webkitSupportsPresentationMode('\(mode)')) continue;
            if (\(on) ? (!v.paused && v.webkitPresentationMode === 'inline')
                       : v.webkitPresentationMode === 'picture-in-picture') {
              v.webkitSetPresentationMode('\(mode)'); return true;
            }
          }
          return false;
        })()
        """
      // evaluateJavaScript runs as a user gesture, which WebKit requires
      // before a video may change presentation mode.
      return (try? await webView.evaluateJavaScript(js, in: frame, contentWorld: .page)) as? Bool ?? false
    }

    // MARK: Video takeover

    /// Makes the site's playing video the whole view: the video (and, when it
    /// lives in an embed, that embed's iframe in the page) is pinned to fill
    /// the viewport and everything else is hidden, so the app's own controls
    /// drive it instead of the site's. The video keeps playing in the page —
    /// encrypted/DRM streams (StreamEast) can't be handed to AVPlayer.
    func takeOverVideo() async -> Bool {
      guard let webView, let frame = playingFrame else { return false }
      guard (try? await webView.evaluateJavaScript(Self.focusJS(selector: "video"), in: frame,
                                                   contentWorld: .page)) as? Bool == true else { return false }
      if !frame.isMainFrame {
        let host = frame.securityOrigin.host
        let js = Self.focusJS(selector: "iframe", host: host)
        _ = try? await webView.evaluateJavaScript(js, in: nil, contentWorld: .page)
      }
      return true
    }

    /// Runs `body` with `v` bound to the taken-over video, in its frame.
    func withVideo(_ body: String) async -> Any? {
      guard let webView, let frame = playingFrame else { return nil }
      let js = "(function(){ var v = document.querySelector('video.__sc_focus'); if (!v) return null; \(body) })()"
      return try? await webView.evaluateJavaScript(js, in: frame, contentWorld: .page)
    }

    /// Pins the element matching `selector` (an iframe: the one from `host`)
    /// over the viewport and hides the rest of the page. Fixed positioning is
    /// relative to the nearest transformed ancestor, so ancestors' transforms
    /// are cleared on the way up.
    static func focusJS(selector: String, host: String = "") -> String {
      """
      (function(){
        var sel = '\(selector)', host = '\(host)';
        var els = [].slice.call(document.querySelectorAll(sel));
        var el = null;
        if (sel === 'video') {
          el = els.filter(function(v){ return !v.paused; })
                  .sort(function(a, b){ return b.videoWidth * b.videoHeight - a.videoWidth * a.videoHeight; })[0] || els[0];
        } else {
          el = els.filter(function(f){
            try { return new URL(f.src, location.href).host === host; } catch(e) { return false; }
          })[0];
        }
        if (!el) return false;
        el.classList.add('__sc_focus');
        if (sel === 'video') { el.controls = false; el.removeAttribute('controls'); }
        for (var n = el.parentElement; n; n = n.parentElement) {
          n.style.setProperty('transform', 'none', 'important');
          n.style.setProperty('filter', 'none', 'important');
          n.style.setProperty('contain', 'none', 'important');
        }
        if (!document.getElementById('__sc_takeover')) {
          var st = document.createElement('style');
          st.id = '__sc_takeover';
          st.textContent =
            'html,body{background:#000!important;overflow:hidden!important}' +
            'body *{visibility:hidden!important;pointer-events:none!important}' +
            sel + '.__sc_focus{visibility:visible!important;position:fixed!important;left:0!important;' +
            'top:0!important;width:100vw!important;height:100vh!important;max-width:none!important;' +
            'max-height:none!important;margin:0!important;border:0!important;object-fit:contain!important;' +
            'z-index:2147483647!important;background:#000!important}';
          (document.head || document.documentElement).appendChild(st);
        }
        return true;
      })()
      """
    }

    func engagePlayerMode(reload: Bool = true) {
      if playerModeEngaged { return }
      playerModeEngaged = true
      // v2.72: reload only when we're recovering from an AVPlayer failure (the
      // embed's manifest may have been cancelled). When the page is already
      // showing/playing (reveal-on-arrival, video_playing), DON'T reload —
      // that would restart a working player.
      if reload {
        DispatchQueue.main.async { [weak self] in self?.webView?.reload() }
      } else {
        framePlayer()
      }
    }

    /// When the site's page itself is the player, the stage shows the page as
    /// laid out for a phone — the player often sits below the fold under
    /// headers and ads (simulator, mybuffstreams 2026-11-21). Scroll the
    /// largest video/iframe into the middle of the view.
    func framePlayer() {
      webView?.evaluateJavaScript(Self.framePlayerJS, completionHandler: nil)
    }

    private static let framePlayerJS = """
      (function(){
        var best = null, area = 0;
        var els = document.querySelectorAll('video, iframe');
        for (var i = 0; i < els.length; i++) {
          var r = els[i].getBoundingClientRect();
          if (r.width < 200 || r.height < 120) continue;
          if (r.width * r.height > area) { area = r.width * r.height; best = els[i]; }
        }
        if (!best) return;
        var r = best.getBoundingClientRect();
        if (r.top < 0 || r.bottom > window.innerHeight) best.scrollIntoView({ block: 'center' });
      })();
      """
    weak var webView: WKWebView?
    // v2.37: cross-origin iframe drill-down state. When the JS-shim
    // reports an iframe URL via the streamIframe channel, we navigate
    // the top WebView into it so the shim runs same-origin and catches
    // the m3u8 emitted by the embed-host player. Bounded by maxHops.
    private var iframeHops = 0
    private static let maxIframeHops = 2
    private var visitedIframeURLs = Set<String>()
    /// Best (lowest-score) iframe URL we've seen for the current page.
    private var pendingBestIframe: (url: URL, score: Int)?
    /// Deadline by which we'll commit to the best iframe candidate.
    /// Allows accumulating a few candidates before picking the smallest-
    /// scoring one. 750ms is enough for fast pages, short enough not
    /// to feel laggy.
    private var iframeCommitTask: Task<Void, Never>?

    // v2.63: navigation pinning. The streamer's own pages are the only
    // place we expect to legitimately land (the stream is an iframe on a
    // source-site game page). Page-initiated top-frame redirects/popups to
    // OTHER sites are ads/scams (therestgroup.com → awarnets.com). We pin
    // to `sourceHost`, allow cross-site loads only when WE initiate them
    // (iframe drill, host fallback) or the URL carries a team token, and
    // cancel everything else at the top frame.
    var sourceHost: String?
    var targetTokens: [String] = []
    /// v2.74: per-team tokens for `isMirrorGameHop` (needs BOTH sides).
    var targetHomeTokens: [String] = []
    var targetAwayTokens: [String] = []
    /// v2.71: this source's learned real-stream host "style" (registrable
    /// domains). Snapshot from StreamHostMemory at WebView creation.
    var sourceID: String = ""
    var knownGoodDomains: Set<String> = []
    /// v2.71: target-game tokens for judging stream-URL relatedness (see
    /// StreamWebView.matchTokens). A captured manifest carrying one of these is
    /// trusted as the right game's; one carrying none is held back.
    var targetLongTokens: [String] = []
    var targetAbbrTokens: [String] = []
    /// Does this stream URL carry any token of the game the user tapped?
    func streamCarriesToken(_ url: URL) -> Bool {
      let s = url.absoluteString.lowercased()
      for t in targetLongTokens where !t.isEmpty && s.contains(t) { return true }
      for a in targetAbbrTokens where boundedHit(s, a) { return true }
      return false
    }
    private func boundedHit(_ hay: String, _ needle: String) -> Bool {
      guard needle.count >= 2 else { return false }
      func isWord(_ c: Character) -> Bool { c.isLetter || c.isNumber }
      var from = hay.startIndex
      while let r = hay.range(of: needle, range: from..<hay.endIndex) {
        let beforeOK = r.lowerBound == hay.startIndex || !isWord(hay[hay.index(before: r.lowerBound)])
        let afterOK = r.upperBound == hay.endIndex || !isWord(hay[r.upperBound])
        if beforeOK && afterOK { return true }
        from = r.upperBound
      }
      return false
    }
    /// A live manifest from an unknown host carrying no game token, held back
    /// 3 s in case a known-good-host or token-bearing capture lands first.
    /// Committed by `deferTask` if nothing better arrives.
    private var deferredCandidate: URL?
    private var deferTask: Task<Void, Never>?
    private func isKnownGoodHost(_ host: String?) -> Bool {
      guard let host, !host.isEmpty else { return false }
      return knownGoodDomains.contains(registrableSuffix(host))
    }
    private func deferUnknownCandidate(_ url: URL) {
      if deferredCandidate == nil { deferredCandidate = url }
      guard deferTask == nil else { return }
      deferTask = Task { [weak self] in
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        await MainActor.run {
          guard let self, !self.found, let u = self.deferredCandidate else { return }
          self.commitURL(u)
        }
      }
    }
    private var intendedLoadURLs = Set<String>()
    /// v2.71: short-lived auxiliary WebViews hosting an SSO popup (e.g.
    /// StreamEast's auth.streamea.st first-party cookie handshake). Retained so
    /// WebKit keeps loading them; auto-retired after the handshake window.
    private var ssoPopups: [WKWebView] = []
    /// v2.71: auth hosts we've already spawned an SSO popup for this attempt.
    /// A page that calls window.open(auth…) on a loop would otherwise spawn a
    /// popup per call and hammer the auth host into Cloudflare rate-limiting
    /// (error 1015). One handshake per host is all we ever need.
    private var ssoPopupHosts = Set<String>()

    func noteIntendedLoad(_ url: URL) { intendedLoadURLs.insert(url.absoluteString) }

    private func registrableSuffix(_ host: String) -> String {
      StreamHostMemory.registrableDomain(host) ?? host.lowercased()
    }
    /// The brand label immediately left of the TLD ("crackstreams.ms" and
    /// "crackstreams.ws" both → "crackstreams").
    private func brandBase(_ host: String) -> String {
      let parts = host.lowercased().split(separator: ".")
      guard parts.count >= 2 else { return host.lowercased() }
      return String(parts[parts.count - 2])
    }
    private func sameSite(_ a: String?, _ b: String?) -> Bool {
      guard let a, let b else { return false }
      if registrableSuffix(a) == registrableSuffix(b) { return true }
      // v2.68: these aggregators spread the same listing across sibling
      // mirror domains (crackstreams.ms ↔ crackstreams.ws) and link between
      // them. Treat a shared, distinctive brand base as the same site so the
      // mirror hop isn't rejected as a cross-site ad — which stranded the
      // walk on the landing page, never reaching the game listing.
      let base = brandBase(a)
      return base.count >= 5 && base == brandBase(b)
    }
    private func carriesTargetToken(_ url: URL) -> Bool {
      guard !targetTokens.isEmpty else { return false }
      let low = url.absoluteString.lowercased()
      return targetTokens.contains { low.contains($0) }
    }
    /// Should this top-frame destination be allowed? Same-site as the
    /// source (or the page we're currently on), or a load we initiated.
    /// `carriesTargetToken` was removed: team names appearing in a URL
    /// is not a reliable signal that the destination is the same streaming
    /// service — it was allowing navigation to entirely different sites
    /// (e.g. buffstreams.plus → thestreameast.one).
    private func isAllowedTopNav(_ url: URL, current: URL?) -> Bool {
      if intendedLoadURLs.contains(url.absoluteString) { return true }
      if sourceHost == nil { return true }  // not yet pinned
      if sameSite(url.host, sourceHost) { return true }
      if sameSite(url.host, current?.host) { return true }
      if isMirrorGameHop(url, current: current) { return true }
      return false
    }

    /// v2.74: a game page's "Watch" button that hops to the site's own
    /// LOOKALIKE mirror domain for the same game — streameasto.cx/live/mlb/…/
    /// houston-astros-vs-chicago-white-sox → streamseaste.cx/live/mlb/…/<same
    /// slug>. The pin above treated it as an ad hijack and the walk died on the
    /// game page. This is deliberately narrower than the team-token rule that
    /// c906f4c removed (it let buffstreams.plus → thestreameast.one through):
    /// the destination must name BOTH teams AND its brand label must be a
    /// near-spelling of the source's or current page's brand (bigram Dice
    /// ≥ 0.7: streameasto/streamseaste 0.76; buffstreams/thestreameast 0.45).
    private func isMirrorGameHop(_ url: URL, current: URL?) -> Bool {
      guard let host = url.host, namesBothTeams(url) else { return false }
      let brand = brandBase(host)
      guard brand.count >= 5 else { return false }
      for other in [sourceHost, current?.host].compactMap({ $0 }) {
        let otherBrand = brandBase(other)
        if otherBrand.count >= 5, StringSimilarity.dice(brand, otherBrand) >= 0.7 { return true }
      }
      return false
    }

    private func namesBothTeams(_ url: URL) -> Bool {
      guard !targetHomeTokens.isEmpty, !targetAwayTokens.isEmpty else { return false }
      let low = url.absoluteString.lowercased()
      return targetHomeTokens.contains { low.contains($0) } && targetAwayTokens.contains { low.contains($0) }
    }

    /// Has the walk reached the player — an embed page (the attempt may
    /// deep-link straight to one) or a game page naming both teams?
    private func isGameOrEmbedPage(_ url: URL?) -> Bool {
      guard let url else { return false }
      return url.path.lowercased().contains("embed") || namesBothTeams(url)
    }

    /// v2.71: is this blocked popup actually the site's own SSO cookie
    /// bootstrap (not an ad)? True when it's an auth URL that bounces back to
    /// the source — a `redirect`/`to`/… param resolving to the source host, or
    /// a `domain=<sourceHost>` hint (StreamEast: auth.streamea.st/sso-frame.php
    /// ?domain=v2.streameast.ga&redirect=%2Fmlb%2F<game>). These popups exist
    /// to set a FIRST-PARTY cookie the embedded sso-frame iframe can't (ITP),
    /// so letting the popup run is the only way the handshake completes.
    private func isSSOPopup(_ url: URL, current: URL?) -> Bool {
      guard URLClassifier.isAuthURL(url) else { return false }
      let base = current ?? webView?.url
      if let inner = URLClassifier.unwrapRedirect(url, base: base),
         sameSite(inner.host, sourceHost) { return true }
      if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
         let domain = comps.queryItems?.first(where: { $0.name.lowercased() == "domain" })?.value,
         sameSite(domain, sourceHost) { return true }
      return false
    }

    init(onStreamURLFound: ((URL, [HTTPCookie], URL?) -> Void)?,
         onStreamProbed: ((URL, Bool, Bool) -> Void)? = nil,
         onProbeRejected: (() -> Void)? = nil,
         onNavigation: ((URL) -> Void)? = nil,
         onWalkEvent: ((StreamWebView.WalkEvent) -> Void)? = nil,
         onLoadFailed: ((URL, String) -> Void)? = nil,
         onPageChanged: ((URL) -> Void)? = nil) {
      self.onStreamURLFound = onStreamURLFound
      self.onStreamProbed = onStreamProbed
      self.onProbeRejected = onProbeRejected
      self.onNavigation = onNavigation
      self.onWalkEvent = onWalkEvent
      self.onLoadFailed = onLoadFailed
      self.onPageChanged = onPageChanged
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
      switch message.name {
      case "streamIframe":
        // v2.37: JSON payload {url, score}. Coordinator decides
        // whether and when to navigate the top WebView into it.
        handleIframeCandidate(message.body)
      case "streamWalk":
        // v2.39: JSON payload {kind, info, time}. Coordinator forwards
        // to PlayerView for navStrip display.
        if let s = message.body as? String {
          if s.contains("\"video_playing\"") { playingFrame = message.frameInfo }
          if s.contains("\"player_frame\"") { playerFrame = message.frameInfo }
        }
        handleWalkEvent(message.body)
      case "streamURL":
        fallthrough
      default:
        guard let urlString = message.body as? String,
              let url = URL(string: urlString) else { return }
        report(url, frameURL: Self.frameURL(from: message.frameInfo))
      }
    }

    /// v2.73: the URL of the frame that posted a capture. Main frame → nil
    /// (webView.url covers it); an iframe's URL is what a referer-gated CDN
    /// expects. Falls back to the frame's security origin when the request
    /// URL is unavailable.
    private static func frameURL(from frame: WKFrameInfo) -> URL? {
      guard !frame.isMainFrame else { return nil }
      if let u = frame.request.url, let scheme = u.scheme?.lowercased(),
         scheme == "http" || scheme == "https" {
        return u
      }
      let origin = frame.securityOrigin
      guard origin.protocol.lowercased().hasPrefix("http"), !origin.host.isEmpty else { return nil }
      var s = "\(origin.protocol)://\(origin.host)"
      if origin.port != 0 { s += ":\(origin.port)" }
      return URL(string: s + "/")
    }

    // v2.39/v2.40: parse + forward a walk event.
    private func handleWalkEvent(_ body: Any) {
      guard let s = body as? String,
            let data = s.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let kind = json["kind"] as? String else { return }
      let info = (json["info"] as? String) ?? ""
      var detected: [StreamWebView.DetectedCard] = []
      // v2.40: detected_cards events carry a payload array
      if kind == "detected_cards",
         let raw = json["payload"] as? [[String: Any]] {
        for entry in raw {
          guard let text = entry["text"] as? String, !text.isEmpty else { continue }
          let blob = (entry["blob"] as? String) ?? ""
          detected.append(StreamWebView.DetectedCard(text: text, blob: blob))
        }
      }
      let event = StreamWebView.WalkEvent(
        kind: kind, info: info, at: Date(), detectedCards: detected
      )
      DispatchQueue.main.async { self.onWalkEvent?(event) }
    }

    // v2.37: receive cross-origin iframe candidates. Collect for a
    // short window, then drill into the best (lowest-score) one by
    // navigating the top WebView there with parent as Referer.
    private func handleIframeCandidate(_ body: Any) {
      guard !found, iframeHops < Self.maxIframeHops else { return }
      guard let s = body as? String,
            let data = s.data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let urlStr = json["url"] as? String,
            let url = URL(string: urlStr) else { return }
      // v2.41: skip auth/SSO iframes. v2.37's drill-down was navigating
      // INTO streameast's auth.streamea.st/sso-frame.php iframe and
      // abandoning the actual game listing on the parent page. An SSO
      // frame is never going to give us a stream.
      if URLClassifier.isAuthURL(url) { return }
      let host = (url.host ?? "").lowercased()
      // v2.68: don't drill into ad iframes. After we've reached the real
      // embed (embed.st/.../ppv-san-francisco-giants-vs-chicago-cubs/1, which
      // carries both team names) its page is littered with cross-origin ad
      // frames (ndcertainlywhen.com/?tid=…, playonrain.com). Drilling the top
      // frame into one — via an "intended load" that bypasses the popup
      // guard — is exactly how we ended up stranded on an ad, searching
      // forever. A cross-origin iframe is only a real stream embed if it
      // carries a team token or is same-site as the page we're on now.
      let currentHost = webView?.url?.host
      if !sameSite(host, currentHost),
         !sameSite(host, sourceHost),
         !carriesTargetToken(url) {
        let event = StreamWebView.WalkEvent(
          kind: "iframe_skipped", info: host, at: Date(), detectedCards: []
        )
        DispatchQueue.main.async { self.onWalkEvent?(event) }
        return
      }
      let score = (json["score"] as? Int) ?? 500
      if visitedIframeURLs.contains(urlStr) { return }  // don't loop
      // Track best; if first candidate, schedule a commit after a
      // short window so we accumulate alternatives before deciding.
      if pendingBestIframe == nil || score < (pendingBestIframe?.score ?? Int.max) {
        pendingBestIframe = (url, score)
      }
      if iframeCommitTask == nil {
        iframeCommitTask = Task { [weak self] in
          try? await Task.sleep(nanoseconds: 750_000_000)
          await MainActor.run { self?.commitPendingIframe() }
        }
      }
    }

    private func commitPendingIframe() {
      defer { pendingBestIframe = nil; iframeCommitTask = nil }
      guard !found,
            iframeHops < Self.maxIframeHops,
            let pick = pendingBestIframe,
            let webView else { return }
      // Skip if we already navigated to this URL.
      if webView.url?.absoluteString == pick.url.absoluteString { return }
      iframeHops += 1
      visitedIframeURLs.insert(pick.url.absoluteString)
      var request = URLRequest(url: pick.url)
      request.setValue(StreamWebView.safariUserAgent, forHTTPHeaderField: "User-Agent")
      if let parent = webView.url?.absoluteString {
        request.setValue(parent, forHTTPHeaderField: "Referer")
        // Many embed hosts gate on Origin too.
        if let scheme = webView.url?.scheme, let host = webView.url?.host {
          request.setValue("\(scheme)://\(host)", forHTTPHeaderField: "Origin")
        }
      }
      noteIntendedLoad(pick.url)  // cross-host embed drill is intentional
      webView.load(request)
    }

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
      // v2.57: follow new-window / target="_blank" requests in the same
      // web view (many game cards' onclick is window.open(gameURL)).
      // v2.63: but ONLY when the destination stays on the source site or
      // carries a team token — a cross-site, token-less new window is an
      // ad/scam popup (buffstreams → therestgroup → awarnets), and loading
      // it would yank us off the game page. Drop those and stay put.
      if let url = navigationAction.request.url,
         isAllowedTopNav(url, current: webView.url) {
        noteIntendedLoad(url)
        webView.load(URLRequest(url: url))
      } else if let url = navigationAction.request.url, isSSOPopup(url, current: webView.url) {
        // v2.71: one SSO handshake per auth host. A page that loops
        // window.open(auth…) would otherwise spawn a popup per call and hammer
        // the auth host into Cloudflare rate-limiting (error 1015).
        let authHost = url.host ?? url.absoluteString
        guard ssoPopupHosts.insert(authHost).inserted else { return nil }
        // Let the site's own SSO popup run in a short-lived auxiliary WebView
        // that SHARES this one's data store (so the first-party auth cookie
        // lands in the shared jar and the embedded player can use it). WebKit
        // auto-loads navigationAction.request into the returned view; we don't
        // set our navigation delegate on it (that would pin it to the source
        // host and break the auth redirect). Retired after 12 s.
        let popup = WKWebView(frame: .zero, configuration: configuration)
        ssoPopups.append(popup)
        let event = StreamWebView.WalkEvent(
          kind: "sso_popup", info: url.host ?? url.absoluteString,
          at: Date(), detectedCards: []
        )
        DispatchQueue.main.async { self.onWalkEvent?(event) }
        Task { [weak self, weak popup] in
          try? await Task.sleep(nanoseconds: 12_000_000_000)
          await MainActor.run {
            guard let self, let popup else { return }
            self.ssoPopups.removeAll { $0 === popup }
          }
        }
        return popup
      } else if let url = navigationAction.request.url {
        let event = StreamWebView.WalkEvent(
          kind: "popup_blocked", info: url.host ?? url.absoluteString,
          at: Date(), detectedCards: []
        )
        DispatchQueue.main.async { self.onWalkEvent?(event) }
      }
      return nil
    }

    // v2.63: auto-dismiss native JS dialogs. Scam ad frames spam
    // alert()/confirm()/prompt() ("(17) System notification") to coerce
    // taps; popupRedirectJS neutralizes the in-page ones, but anything
    // that still reaches WebKit's native panel we silently dismiss
    // (cancel/empty) so the user is never blocked or tricked.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
      completionHandler()
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
      completionHandler(false)
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
      completionHandler(nil)
    }

    // v2.38: fire onNavigation on every top-frame commit so the
    // breadcrumb in PlayerView reflects what we've navigated through
    // (initial load, iframe drill-down hops, redirects).
    // v2.41: additionally fire onPageChanged when the host or path
    // differs from the previous commit — used by PlayerView to reset
    // per-page state (detected cards, auth-wall flag, stale walk
    // events) so different pages' data don't overlap on one screen.
    /// v2.74: WebContent-process crash recovery. When the page's web process
    /// dies (memory-heavy ad pages get jetsammed on device; a broken simulator
    /// runtime can crash it at launch) WebKit leaves a blank view and our shim
    /// is gone — the attempt used to sit silent until the 30 s budget expired.
    /// Reload the last committed page (or the attempt's first request) up to
    /// `maxContentCrashReloads` times, then tell PlayerView to move on.
    var initialRequest: URLRequest?
    private var lastCommittedURL: URL?
    private var contentCrashes = 0
    private let maxContentCrashReloads = 2
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
      contentCrashes += 1
      let reloadURL = lastCommittedURL ?? initialRequest?.url
      let giveUp = contentCrashes > maxContentCrashReloads || reloadURL == nil
      let event = StreamWebView.WalkEvent(
        kind: giveUp ? "webcontent_dead" : "webcontent_crashed",
        info: "#\(contentCrashes) \(reloadURL?.host ?? "?")",
        at: Date(), detectedCards: []
      )
      DispatchQueue.main.async { self.onWalkEvent?(event) }
      guard !giveUp, let reloadURL else { return }
      if let initial = initialRequest, initial.url == reloadURL {
        webView.load(initial)
      } else {
        noteIntendedLoad(reloadURL)
        webView.load(URLRequest(url: reloadURL))
      }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
      guard let url = webView.url else { return }
      lastCommittedURL = url
      DispatchQueue.main.async { self.onNavigation?(url) }
      let key = (url.host ?? "") + url.path
      if lastCommittedKey != key {
        lastCommittedKey = key
        DispatchQueue.main.async { self.onPageChanged?(url) }
      }
    }

    // Host-fallback retry when the WebView's provisional navigation fails
    // because the host is unreachable (TLD seizure, sinkhole, etc.) — a
    // sibling domain (e.g. v2.streameast.gd, .net, .app) may be live. Reuses
    // the same HostFallback already powering WebViewScraper's listing-
    // time DNS-failure recovery.
    private var hostFallbackAttempted = false
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
      let nsErr = error as NSError
      // v2.68: a cancelled/interrupted provisional load is almost always
      // self-inflicted — we started a new in-app navigation (e.g. to a
      // recovered /watch/<game> URL) while a prior load was still in flight,
      // or a redirect superseded it. It is NOT a host/DNS failure, so do not
      // run HostFallback. Just let the new load proceed.
      let isCancelled = nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled
      let isFrameInterrupted = nsErr.domain == "WebKitErrorDomain" && nsErr.code == 102
      if isCancelled || isFrameInterrupted { return }
      // Only an unresolvable/unreachable host justifies trying a sibling
      // domain. A TLS error or timeout means the host exists, so a "working"
      // variant would more likely be a squatted lookalike.
      let hostUnreachable = nsErr.domain == NSURLErrorDomain && [
        NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed, NSURLErrorCannotConnectToHost,
      ].contains(nsErr.code)
      guard !hostFallbackAttempted, hostUnreachable else {
        DispatchQueue.main.async {
          if let u = webView.url ?? URL(string: "about:blank") {
            self.onLoadFailed?(u, nsErr.localizedDescription)
          }
        }
        return
      }
      // Pull the URL from the failing request when available; the
      // userInfo NSErrorFailingURL key carries it even when webView.url
      // hasn't updated yet.
      let failingURL: URL? = (nsErr.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
                          ?? (nsErr.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
                          ?? webView.url
      guard let url = failingURL else {
        DispatchQueue.main.async {
          self.onLoadFailed?(URL(string: "about:blank")!, nsErr.localizedDescription)
        }
        return
      }
      hostFallbackAttempted = true
      Task { @MainActor in
        if let fallback = await HostFallback.shared.tryVariants(of: url) {
          var req = URLRequest(url: fallback)
          req.setValue(StreamWebView.safariUserAgent, forHTTPHeaderField: "User-Agent")
          // For this load only: the source keeps its saved URL (HostFallback).
          self.sourceHost = fallback.host ?? self.sourceHost
          self.noteIntendedLoad(fallback)
          webView.load(req)
        } else {
          self.onLoadFailed?(url, nsErr.localizedDescription)
        }
      }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
      if let url = action.request.url {
        // v2.69: only a DIRECT manifest request is the stream — match on the
        // path, not the whole URL. Embed/redirect wrappers carry the real
        // manifest inside their query string
        // (bintv-nett.blogspot.com/?src=…%2Fmaster.m3u8&title=…); the old
        // whole-URL `contains(".m3u8")` mistook that wrapper for the stream,
        // cancelled its load, and handed AVPlayer an HTML page (black screen).
        // Letting the wrapper load lets its player fetch the actual manifest,
        // whose own request — path ending in .m3u8/.mpd — we catch here next.
        let p = url.path.lowercased()
        if p.contains(".m3u8") || p.contains(".mpd") {
          // v2.71: in WebView-player mode let the embed's own player load the
          // manifest (and its segments) so it can play a stream AVPlayer can't.
          if playerModeEngaged { decisionHandler(.allow); return }
          if !found { report(url, frameURL: Self.frameURL(from: action.sourceFrame)) }
          decisionHandler(.cancel); return
        }
        // v2.69 (unwrap): the wrapper carries the real manifest inside its
        // query (bintv-nett.blogspot.com/?src=…%2Fmaster.m3u8). Its nested
        // player frequently won't self-start headlessly, so the manifest
        // request never fires on its own. Pull the embedded manifest out and
        // report it directly. We don't cancel — the wrapper still loads as a
        // fallback in case the extracted URL is locked and its player ends up
        // fetching a playable variant we can catch above.
        if !found, let inner = Self.embeddedManifestURL(in: url) {
          report(inner, frameURL: Self.frameURL(from: action.sourceFrame))
        }
      }
      // v2.63: pin the top frame to the source site. Cross-site top-frame
      // navigations — link taps on ads, location.href/meta-refresh/
      // <a target=_top> redirects — are the popup/scam hijacks
      // (therestgroup.com → awarnets.com). popupRedirectJS only covers
      // window.open; this catches the rest. We never block self-initiated
      // loads (intendedLoadURLs), same-site hops, or mirror game hops.
      // Subframes are not pinned: an embed's own server switch navigates its
      // iframe to another host.
      if let url = action.request.url,
         action.targetFrame?.isMainFrame == true,
         !isAllowedTopNav(url, current: webView.url) {
        let event = StreamWebView.WalkEvent(
          kind: "popup_blocked", info: url.host ?? url.absoluteString,
          at: Date(), detectedCards: []
        )
        DispatchQueue.main.async { self.onWalkEvent?(event) }
        decisionHandler(.cancel); return
      }
      decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
      let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
      let streamMimes = ["application/x-mpegurl", "application/vnd.apple.mpegurl",
                         "application/dash+xml", "video/mp2t"]
      let isStreamMime = streamMimes.contains(where: { mime.contains($0) })
      let url = navigationResponse.response.url
      let urlStr = url?.absoluteString.lowercased() ?? ""
      let isStreamURL = urlStr.contains(".m3u8") || urlStr.contains(".mpd")
      if (isStreamMime || (mime.contains("octet-stream") && isStreamURL)), let url {
        // v2.71: in WebView-player mode, let the embed player consume the
        // stream response instead of cancelling it to hand to AVPlayer.
        if playerModeEngaged { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        if !found { report(url) }
        return
      }
      decisionHandler(.allow)
    }

    private func report(_ url: URL, frameURL: URL? = nil) {
      guard !found, !playerModeEngaged else { return }
      // v2.74: never treat the page we're ON as its own stream. The shim's weak
      // path heuristic (`/live/`, `/stream/`) matches game-page URLs on sites
      // that route games under those paths (streameasto.cx/live/mlb/<game>),
      // so the page got probed, parsed as "playable" (non-manifests always
      // pass probePlayability) and burned a liveness check as `not-live`.
      // Real manifest paths are exempt: during a direct top-level .m3u8 load
      // webView.url already reports the (provisional) manifest URL.
      let lowPath = url.path.lowercased()
      if !lowPath.contains(".m3u8"), !lowPath.contains(".mpd") {
        for page in [webView?.url, frameURL].compactMap({ $0 }) where Self.samePage(url, page) { return }
      }
      let key = url.absoluteString
      guard seenURLs.insert(key).inserted else { return }
      // v2.73: remember which FRAME captured this URL. Gated stream chains
      // (mybuffstreams.plus page → gooz.aapmains.net embed →
      // chatgpt.hereisman.net playlist) 403 every Referer except the embed
      // iframe's own URL, so probing/playing with the top page's URL fails a
      // stream AVPlayer can actually play.
      if let frameURL { captureFrameURLs[key] = frameURL }
      if firstObservedURL == nil {
        firstObservedURL = url
        Task { [weak self] in
          try? await Task.sleep(nanoseconds: 6_000_000_000)
          await MainActor.run { self?.commitFallbackIfNeeded() }
        }
      }
      // v2.48: capture referer + cookies up-front on the main thread,
      // hand them to probePlayability so the probe runs under the same
      // request conditions PlayerView's AVPlayer will use. Without this,
      // embed-host manifests that require Referer/cookies get falsely
      // rejected as unplayable, delaying playback to the 6 s fallback.
      // v2.73: prefer the capturing frame's URL — the embed iframe is what
      // the CDN's Referer gate expects, not the top page.
      let referer = frameURL ?? webView?.url
      let cookieStore = webView?.configuration.websiteDataStore.httpCookieStore
      let onProbed = self.onStreamProbed
      let onProbeRejected = self.onProbeRejected
      Task { [weak self] in
        let cookies: [HTTPCookie] = await {
          guard let cookieStore else { return [] }
          return await withCheckedContinuation { (cont: CheckedContinuation<[HTTPCookie], Never>) in
            DispatchQueue.main.async {
              cookieStore.getAllCookies { cont.resume(returning: $0) }
            }
          }
        }()
        let playable = await Self.probePlayability(url, referer: referer, cookies: cookies)
        // v2.72: verify it's actually a LIVE, currently-reachable stream before
        // we'd ever commit it. This is host-agnostic — the core defense against
        // takedown-evading aggregators whose endpoints rotate/die constantly and
        // whose pages serve filler/ad/VOD loops we used to commit by mistake.
        let live = playable ? await StreamLiveness.isLive(url, referer: referer, cookies: cookies) : false
        await MainActor.run {
          onProbed?(url, playable, live)
          guard let self else { return }
          // v2.72: NO host-identity rejection. These CDNs rotate to evade
          // takedowns, so a host is never reliably "bad" — and "Didn't" feedback
          // often meant wrong CONTENT, not a bad host, which poisoned the legit
          // ppv CDN (indianservers.st). Liveness verification below is the real,
          // host-agnostic trust signal; we lean on it instead.
          guard !self.found else { return }
          guard playable else {
            // v2.71: AVPlayer can't open it, so the embed's own player has to
            // play it — but engaging stops all further capture. One rejection
            // is trusted only where the player lives (a game/embed page or
            // frame); elsewhere it may be an ad preroll, so wait for a second.
            self.rejectedProbes += 1
            if self.rejectedProbes >= 2 || self.iframeHops > 0
                || self.isGameOrEmbedPage(self.webView?.url) || self.isGameOrEmbedPage(frameURL) {
              self.engagePlayerMode()
              onProbeRejected?()
            }
            return
          }
          // v2.72: strict live gate — these are all live games, so a finite/VOD
          // playlist, or one whose first segment won't load (dead/gated CDN), is
          // NOT the stream we want. Reject and keep scanning rather than commit.
          guard live else {
            self.onWalkEvent?(WalkEvent(
              kind: "stream_rejected", info: "not-live " + (url.host ?? ""),
              at: Date(), detectedCards: []
            ))
            return
          }
          self.verifiedLiveURLs.insert(url.absoluteString)
          // v2.71: among live candidates, prefer the one related to what the
          // user wanted. Commit immediately on a known-good host OR a URL
          // carrying a target-game token; otherwise hold an unknown host back
          // briefly so a related/known-good live capture can win the race.
          if self.isKnownGoodHost(url.host) || self.streamCarriesToken(url) {
            self.commitURL(url)
          } else {
            self.deferUnknownCandidate(url)
          }
        }
      }
    }

    /// Same document, ignoring fragment, query and a trailing slash.
    private static func samePage(_ a: URL, _ b: URL) -> Bool {
      func key(_ u: URL) -> String {
        var path = u.path
        while path.hasSuffix("/") { path.removeLast() }
        return (u.host ?? "").lowercased() + path
      }
      return key(a) == key(b)
    }

    private func commitFallbackIfNeeded() {
      guard !found, let url = firstObservedURL else { return }
      // v2.72: only ever commit a stream we verified is live + reachable (a
      // probe-rejected URL never is).
      guard verifiedLiveURLs.contains(url.absoluteString) else { return }
      commitURL(url)
    }

    private func commitURL(_ url: URL) {
      found = true
      let frameReferer = captureFrameURLs[url.absoluteString]
      if let store = webView?.configuration.websiteDataStore.httpCookieStore {
        store.getAllCookies { cookies in
          DispatchQueue.main.async { self.onStreamURLFound?(url, cookies, frameReferer) }
        }
      } else {
        DispatchQueue.main.async { self.onStreamURLFound?(url, [], frameReferer) }
      }
    }

    /// v2.69: extract the real media manifest a wrapper/embed URL carries in
    /// its (often multiply percent-encoded) query string. Returns nil when the
    /// URL is itself a direct manifest, or when no embedded manifest is found.
    /// Players like bintv chain several redirect hops —
    /// `…blogspot.com/?src=…%2F%3Fq%3D…%2Fmaster.m3u8` — so we decode a few
    /// passes and take the innermost (last) manifest URL, which is the real one
    /// (the outer layers only contain ".m3u8" because they wrap it).
    static func embeddedManifestURL(in url: URL) -> URL? {
      let path = url.path.lowercased()
      if path.contains(".m3u8") || path.contains(".mpd") { return nil }
      let whole = url.absoluteString.lowercased()
      guard whole.contains(".m3u8") || whole.contains(".mpd") else { return nil }
      var s = url.absoluteString
      for _ in 0..<3 {
        guard let decoded = s.removingPercentEncoding, decoded != s else { break }
        s = decoded
      }
      let pattern = #"https?://[^\s"'<>&]+\.(?:m3u8|mpd)(?:\?[^\s"'<>&]*)?"#
      guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
      let range = NSRange(s.startIndex..., in: s)
      let matches = regex.matches(in: s, range: range)
      for m in matches.reversed() {
        guard let r = Range(m.range, in: s) else { continue }
        let candidate = String(s[r])
        guard let inner = URL(string: candidate),
              inner.absoluteString != url.absoluteString else { continue }
        let ip = inner.path.lowercased()
        if ip.contains(".m3u8") || ip.contains(".mpd") { return inner }
      }
      return nil
    }

    private static func probePlayability(_ url: URL,
                                         referer: URL? = nil,
                                         cookies: [HTTPCookie] = []) async -> Bool {
      let lower = url.absoluteString.lowercased()
      let isManifest = lower.contains(".m3u8") || lower.contains(".mpd")
      guard isManifest else { return true }
      // v2.48: match the headers PlayerView.makePlayer sets on real
      // playback so the probe accurately predicts AVPlayer success.
      var headers = HTTPCookie.requestHeaderFields(with: cookies)
      headers["User-Agent"] = StreamWebView.safariUserAgent
      if let referer {
        headers["Referer"] = referer.absoluteString
        headers["Origin"]  = (referer.scheme ?? "https") + "://" + (referer.host ?? "")
      }
      let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
      return await withTaskGroup(of: Bool.self) { group in
        group.addTask { (try? await asset.load(.isPlayable)) ?? false }
        group.addTask {
          try? await Task.sleep(nanoseconds: 4_000_000_000)
          return false
        }
        let result = await group.next() ?? false
        group.cancelAll()
        return result
      }
    }
  }
}

final class WeakScriptProxy: NSObject, WKScriptMessageHandler {
  weak var delegate: WKScriptMessageHandler?
  init(delegate: WKScriptMessageHandler) { self.delegate = delegate }
  func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
    delegate?.userContentController(controller, didReceive: message)
  }
}
