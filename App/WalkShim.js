  (function(){
    'use strict';
    var _r = {};

    function isStreamURL(u) {
      if (!u || typeof u !== 'string') return false;
      if (u.indexOf('blob:') === 0) return false;
      var l = u.toLowerCase().split('?')[0];
      // A real manifest extension is conclusive regardless of path.
      if (l.indexOf('.m3u8') !== -1) return true;
      if (l.indexOf('.mpd')  !== -1) return true;
      // v2.68: the weak path words below (/live/, /stream/, …) also appear
      // in JSON/data endpoints — bintv.net's homepage calls streamed.pk/api/
      // matches/live/popular-viewcount, which we mis-captured and autoplayed
      // as the stream. Reject anything that looks like an API/data/asset
      // request before applying the weak path heuristics.
      if (/\/api\/|\/ajax\/|viewcount|\.(?:json|js|css|png|jpe?g|gif|svg|webp|woff2?|ico|txt|xml)$/.test(l)) {
        return false;
      }
      var pathPatterns = ['/hls/', '/live/', '/stream/', '/chunklist', '/playlist',
                          '/manifest', '/index.m3u', '/master.m3u'];
      for (var i = 0; i < pathPatterns.length; i++) {
        if (l.indexOf(pathPatterns[i]) !== -1) return true;
      }
      return false;
    }

    function isAdHost(u) {
      try {
        var h = new URL(u, location.href).hostname.toLowerCase();
        var bad = ['doubleclick.net','googlesyndication.com','googleadservices.com',
                   'adservice.google.com','serving-sys.com','adnxs.com','criteo.com',
                   'scorecardresearch.com','pubmatic.com','openx.net'];
        for (var i = 0; i < bad.length; i++) {
          if (h === bad[i] || h.indexOf('.' + bad[i]) !== -1) return true;
        }
      } catch(e){}
      return false;
    }

    // Judge stream-ness on the string the page wrote (resolving first would
    // let a relative "img/x" inherit a /live/ page path), then post it
    // ABSOLUTE — the inline-script regexes pick up relative paths that Swift
    // can't resolve against the right frame.
    // URLs lifted from inline scripts/JSON keep their escapes ("…?t=1\u0026e=2",
    // "https:\/\/…"); left in, new URL() percent-encodes the backslash
    // (%5Cu0026) and the probe fetches a different, dead URL.
    function _capturedURL(url) {
      if (!url || typeof url !== 'string') return '';
      var raw = url.trim()
        .replace(/\\u0026/gi, '&').replace(/\\u002f/gi, '/').replace(/\\\//g, '/');
      if (!raw || /\s/.test(raw) || !isStreamURL(raw)) return '';
      var abs;
      try { abs = new URL(raw, location.href).href; } catch(e){ return ''; }
      if (!/^https?:/i.test(abs) || isAdHost(abs)) return '';
      return abs;
    }
    function report(url) {
      var abs = _capturedURL(url);
      if (!abs || _r[abs]) return;
      _r[abs] = 1;
      try { window.webkit.messageHandlers.streamURL.postMessage(abs); } catch(e){}
    }

    // v2.37: cross-origin iframe drill-down.
    // WKWebView's JS injection is blocked in cross-origin subframes, so
    // m3u8s born inside embed-host iframes (FileMoon, Doodstream, etc.)
    // are invisible to this shim. Surface those iframe URLs to native
    // through a separate channel; Coordinator navigates the top frame
    // into them so the shim runs same-origin and catches the stream.
    var _seenIframes = {};
    // Known embed/player hosts — used ONLY as a priority hint for which
    // iframe to drill into when there are multiple. Not a parser list.
    var _knownEmbedHosts = [
      'filemoon', 'doodstream', 'dood.', 'vidcloud', 'embed.tube',
      'watchsb', 'streamtape', 'vidsrc', 'vidplay', 'mixdrop',
      'streamwish', 'streamhg', 'streamhide', 'voe.sx', 'upstream',
      'fileone', 'streamlare', 'embedsito'
    ];

    function _iframePriorityScore(el) {
      // Lower = more eager. Heuristic order matches the plan.
      var hostMatch = 9999;
      try {
        var host = (new URL(el.src || el.getAttribute('src') || '', location.href)).host.toLowerCase();
        for (var i = 0; i < _knownEmbedHosts.length; i++) {
          if (host.indexOf(_knownEmbedHosts[i]) !== -1) { hostMatch = 100; break; }
        }
      } catch(e){}
      var ancestorBoost = 9999;
      var anc = el.parentElement;
      for (var lvl = 0; lvl < 4 && anc; lvl++) {
        var sig = ((anc.className || '') + ' ' + (anc.id || '')).toLowerCase();
        if (/player|video|stream|embed|frame/.test(sig)) { ancestorBoost = 50; break; }
        anc = anc.parentElement;
      }
      // Larger iframes are more likely to be the actual player.
      var sizePenalty = 9999;
      var w = parseInt(el.getAttribute('width') || el.clientWidth || 0, 10) || 0;
      var h = parseInt(el.getAttribute('height') || el.clientHeight || 0, 10) || 0;
      if (w * h > 0) sizePenalty = Math.max(0, 1000 - (w * h));
      return Math.min(hostMatch, ancestorBoost, sizePenalty, 500);
    }

    function reportIframe(srcRaw, el) {
      if (!srcRaw || typeof srcRaw !== 'string') return;
      var resolved;
      try {
        var parsed = new URL(srcRaw, location.href);
        resolved = parsed.href;
        if (!parsed.host || parsed.host === location.host) return;  // same-origin: shim already runs
        if (isAdHost(resolved)) return;
      } catch(e) { return; }
      if (_seenIframes[resolved]) return;
      _seenIframes[resolved] = 1;
      var score = el ? _iframePriorityScore(el) : 500;
      try {
        window.webkit.messageHandlers.streamIframe.postMessage(
          JSON.stringify({ url: resolved, score: score })
        );
      } catch(e){}
    }

    function harvestIframes() {
      var iframes = document.querySelectorAll('iframe[src]');
      for (var i = 0; i < iframes.length && i < 25; i++) {
        var f = iframes[i];
        reportIframe(f.src || f.getAttribute('src'), f);
      }
    }

    // v2.59: structural ground truth for a game/embed page (or a near-empty
    // interstitial like buffstreams.plus/index18: dom=16). Tells us whether
    // the player lives in an iframe, behind a play button, or hasn't rendered
    // yet. `game=1` marks a page the walk has arrived at — PlayerView arms
    // reveal-on-arrival only on those, never on a listing. Re-posted only
    // when the state changes, throttled.
    var _lastPageStatePostedAt = 0, _lastPageState = '';
    function probePageState() {
      if (window.top !== window) return;
      var now = Date.now();
      if (now - _lastPageStatePostedAt < 2500) return;
      var dom = 0;
      try { dom = document.querySelectorAll('*').length; } catch(e){}
      var arrived = _isArrivedPage();
      if (!arrived && dom >= 40) return;  // a listing page — nothing to report
      var ifh = [];
      try {
        var fs = document.querySelectorAll('iframe[src]');
        for (var i = 0; i < fs.length && i < 6; i++) {
          var h = '';
          try { h = (new URL(fs[i].src || fs[i].getAttribute('src') || '', location.href)).host; } catch(e){}
          if (h) ifh.push(h);
        }
      } catch(e){}
      var vids = 0, btns = 0;
      try { vids = document.querySelectorAll('video').length; } catch(e){}
      try { btns = document.querySelectorAll('[class*="play" i],[class*="watch" i],[id*="play" i],[aria-label*="play" i]').length; } catch(e){}
      var info = 'game=' + (arrived ? 1 : 0) + ' rs=' + document.readyState + ' dom=' + dom
               + ' iframes=' + ifh.length + ' vid=' + vids + ' playBtns=' + btns;
      if (ifh.length) info += ' ifh=' + ifh.join(',');
      // dom churns on live pages; compare everything else.
      var key = info.replace(/ dom=\d+/, '');
      if (key === _lastPageState) return;
      _lastPageState = key;
      _lastPageStatePostedAt = now;
      postWalkEvent('page_state', info);
    }

    // Network intercepts. Observe only — never take over a page's own
    // handler properties: redefining onreadystatechange on the request (as
    // this once did) shadowed the real one, so hls.js never heard its
    // playlist arrive and every XHR-based player died after its 60 s retries.
    var xhrOpen = XMLHttpRequest.prototype.open;
    var _observedXHRs = new WeakSet();
    XMLHttpRequest.prototype.open = function(m, u) {
      if (typeof u === 'string') report(u);
      var self = this;
      if (!_observedXHRs.has(self)) {
        _observedXHRs.add(self);
        self.addEventListener('loadend', function() {
          if (self.responseURL) report(self.responseURL);
        });
      }
      return xhrOpen.apply(this, arguments);
    };

    if (window.fetch) {
      var _f = window.fetch;
      window.fetch = function() {
        var arg = arguments[0];
        if (typeof arg === 'string') report(arg);
        else if (arg && typeof arg.url === 'string') report(arg.url);
        var p = _f.apply(this, arguments);
        if (p && typeof p.then === 'function') {
          p.then(function(resp) { if (resp && resp.url) report(resp.url); }).catch(function(){});
        }
        return p;
      };
    }

    var OrigWS = window.WebSocket;
    if (OrigWS) {
      window.WebSocket = function(url, proto) {
        report(url);
        var ws = proto ? new OrigWS(url, proto) : new OrigWS(url);
        ws.addEventListener('message', function(evt) {
          if (evt && typeof evt.data === 'string') report(evt.data);
        });
        return ws;
      };
      window.WebSocket.prototype = OrigWS.prototype;
      window.WebSocket.CONNECTING = OrigWS.CONNECTING;
      window.WebSocket.OPEN = OrigWS.OPEN;
      window.WebSocket.CLOSING = OrigWS.CLOSING;
      window.WebSocket.CLOSED = OrigWS.CLOSED;
    }

    // DOM element intercepts
    (function(){
      var desc = Object.getOwnPropertyDescriptor(HTMLVideoElement.prototype, 'src');
      if (desc && desc.set) {
        Object.defineProperty(HTMLVideoElement.prototype, 'src', {
          enumerable: desc.enumerable, configurable: desc.configurable,
          get: desc.get,
          set: function(val) { report(val); desc.set.call(this, val); }
        });
      }
    })();
    (function(){
      var desc = Object.getOwnPropertyDescriptor(HTMLSourceElement.prototype, 'src');
      if (desc && desc.set) {
        Object.defineProperty(HTMLSourceElement.prototype, 'src', {
          enumerable: desc.enumerable, configurable: desc.configurable,
          get: desc.get,
          set: function(val) { report(val); desc.set.call(this, val); }
        });
      }
    })();
    var origSetAttr = Element.prototype.setAttribute;
    Element.prototype.setAttribute = function(name, val) {
      if ((name === 'src' || name === 'data-src') &&
          (this.tagName === 'VIDEO' || this.tagName === 'SOURCE')) {
        report(val);
      }
      return origSetAttr.apply(this, arguments);
    };

    // Inline script + meta scanning (yt-dlp-style)
    function decodeAtob(str) {
      try { var d = atob(str); if (d.indexOf('http') === 0) return d; } catch(e){}
      return null;
    }
    // Inline scripts don't change once inserted; each is regex-scanned once.
    var _scannedScripts = new WeakSet();
    function scanScripts() {
      document.querySelectorAll('script:not([src])').forEach(function(s) {
        if (_scannedScripts.has(s)) return;
        _scannedScripts.add(s);
        var c = s.innerHTML.replace(/[\r\n\t]+/g, ' ');
        var urlMatches = c.match(/['"`]([^'"`\s]{10,}(?:\.m3u8|\.mpd)[^'"`\s]*?)['"`]/g) || [];
        urlMatches.forEach(function(m) {
          var url = m.replace(/^['"`]|['"`]$/g, '');
          if (url.indexOf('http') !== -1) report(url);
        });
        var rx1 = /['"]?(?:file|src)['"]?\s*:\s*['"]([^'"]{10,})['"]/g;
        var m;
        while ((m = rx1.exec(c)) !== null) { report(m[1]); }
        // yt-dlp pattern: flashvars file= parameter
        var rx2 = /flashvars=['"][^'"]*[?&]file=([^'"&]+)/g;
        while ((m = rx2.exec(c)) !== null) {
          try { report(decodeURIComponent(m[1])); } catch(e) { report(m[1]); }
        }
        var hlsLoad = c.match(/(?:loadSource|attachMedia|src)\s*\(\s*['"]([^'"]{10,})['"]/g) || [];
        hlsLoad.forEach(function(m) {
          var url = m.replace(/.*['"]([^'"]+)['"].*/, '$1');
          report(url);
        });
        var rx3 = /['"](?:url|source|stream|hls|hlsUrl|streamUrl|m3u8|manifestUrl|contentUrl)['"]\s*:\s*['"]([^'"]{10,})['"]/g;
        while ((m = rx3.exec(c)) !== null) { report(m[1]); }
        var b64 = c.match(/atob\s*\(\s*['"]([A-Za-z0-9+\/=]{20,})['"]\s*\)/g) || [];
        b64.forEach(function(match) {
          var inner = match.replace(/^atob\s*\(\s*['"]/, '').replace(/['"]\s*\)$/, '');
          var d = decodeAtob(inner);
          if (d) report(d);
        });
        var unescaped = c.replace(/\\u([0-9a-fA-F]{4})/g, function(_, h) {
          return String.fromCharCode(parseInt(h, 16));
        });
        if (unescaped !== c) {
          var escMatches = unescaped.match(/https?:\/\/[^\s'"<>]{10,}/g) || [];
          escMatches.forEach(function(u) { report(u); });
        }
      });

      // yt-dlp pattern: JSON-LD VideoObject schema
      document.querySelectorAll('script[type="application/ld+json"]').forEach(function(s) {
        try {
          var data = JSON.parse(s.innerHTML);
          var items = Array.isArray(data) ? data : [data];
          items.forEach(function(item) {
            if (!item) return;
            if (item['@type'] === 'VideoObject' || item['@type'] === 'BroadcastEvent') {
              if (item.contentUrl) report(item.contentUrl);
              if (item.embedUrl) report(item.embedUrl);
            }
          });
        } catch(e){}
      });

      // yt-dlp pattern: broadened og:video / twitter:player meta tags
      document.querySelectorAll(
        'meta[property="og:video"], meta[property="og:video:url"], ' +
        'meta[property="og:video:secure_url"], meta[name="twitter:player:stream"]'
      ).forEach(function(m) {
        var c = m.getAttribute('content');
        if (c) report(c);
      });
    }

    // v2.35: goal-directed traversal. At each page load the walk looks for a
    // URL naming the target game and navigates to it with location.href (a
    // guaranteed real navigation). A matched card or league category with no
    // such URL is reported to native (`target` MATCH / `cat_scan` clk=), which
    // clicks it through evaluateJavaScript — that carries the user activation
    // site click handlers need and timer-driven page script lacks. All .m3u8
    // capture stays in the intercept paths; the walk only drives the page
    // toward a state where streams emerge.
    var _maxWalkSteps = 4;
    var _walkSteps = 0;          // navigations started from this document
    var _navedURLs = [];
    var _navInFlightUntil = 0;
    // A target card was seen on this document (handed to native's
    // auto-follow) — never fall back to a league category from here.
    var _targetSeen = false;
    var _categoryHandedOff = false;
    var _followedCards = [];
    var _lastTargetPostedAt = 0;
    var _lastSlugDbgAt = 0;
    function _debug() { return !!(window.__sc_target && window.__sc_target.debug); }

    // The single place the walk navigates. Once per URL per document, and
    // never while an earlier hop is still loading — re-issuing location.href
    // interrupts the in-flight load ("frame load interrupted"), which never
    // commits and trips host fallback into switching/disabling the source.
    // The in-flight window expires so a hop native cancelled (ad pin) doesn't
    // freeze the walk on this page.
    function _navigate(abs, kind, label) {
      if (!abs || Date.now() < _navInFlightUntil || _walkSteps >= _maxWalkSteps) return false;
      try { if (_isPaywallPath(new URL(abs, location.href).pathname)) return false; } catch(e){}
      if (abs.split('#')[0] === location.href.split('#')[0] || _navedURLs.indexOf(abs) !== -1) return false;
      _navedURLs.push(abs);
      _walkSteps++;
      _navInFlightUntil = Date.now() + 8000;
      postWalkEvent(kind, (label ? label + ' ' : '') + 'nav→ ' + abs);
      try { location.href = abs; } catch(e){ _navInFlightUntil = 0; return false; }
      return true;
    }

    // v2.39: surface walk activity to native so PlayerView's verification
    // strip can show what's happening. Without this, walks are silent —
    // the user can't tell whether tryAdvance() fired, found a match,
    // clicked something, or struck out.
    var _lastNoMatchPosted = 0;
    function postWalkEvent(kind, info) {
      try {
        window.webkit.messageHandlers.streamWalk.postMessage(JSON.stringify({
          kind: kind,
          info: (info || '').slice(0, 160),
          time: Date.now()
        }));
      } catch(e){}
    }
    function postWalkPayload(kind, payload) {
      try {
        window.webkit.messageHandlers.streamWalk.postMessage(JSON.stringify({
          kind: kind,
          payload: payload,
          time: Date.now()
        }));
      } catch(e){}
    }

    // v2.40: harvest game-shaped cards from the current DOM so the user
    // can see what's actually on the page (rather than just "no match").
    // If their target game IS in the list but our exact matcher missed,
    // they can tap it manually. If it's NOT in the list, they know to
    // switch sources.
    var _gameLinePattern = /([A-Z][\w'.\-]+(?:\s[A-Z][\w'.\-]+){0,3})\s+(?:vs\.?|@|—|–)\s+([A-Z][\w'.\-]+(?:\s[A-Z][\w'.\-]+){0,3})/;
    var _lastDetectedSerialized = '';
    var _lastDetectedPostedAt = 0;
    // Returns the smallest "X vs Y" card matching the tapped game (or null),
    // so the scan's other steps reuse this pass instead of re-scanning.
    function harvestDetectedCards() {
      var now = Date.now();
      var found = [];
      var seen = {};
      var candidates;
      try {
        candidates = document.querySelectorAll(
          'a[href], button, [onclick], [data-match], [data-event], [data-game], ' +
          '[role="button"], ' +
          '[class*="match" i],[class*="game" i],[class*="card" i],[class*="event" i],' +
          '[class*="fixture" i]'
        );
      } catch(e) { return null; }
      // v2.54: does a detected pair match the tapped game (order-free)? The
      // detector reliably finds real "X vs Y" cards, so the walk's card match
      // IS this pass — no separate scan that could disagree with the strip.
      var tgt = window.__sc_target;
      var haveToks = _hasAnyToks('home') && _hasAnyToks('away');
      var targetEl = null, targetSize = Infinity, targetPair = '';
      var nPairs = 0, firstPair = '';
      var cap = Math.min(candidates.length, 1200);
      for (var i = 0; i < cap; i++) {
        var el = candidates[i];
        var blob = readableTextFromElement(el);
        if (!blob || blob.length < 8 || blob.length > 600) continue;
        var m = blob.match(_gameLinePattern);
        if (!m) continue;
        var pair = (m[1] + ' vs ' + m[2]).trim();
        nPairs++;
        if (!firstPair) firstPair = pair;
        if (haveToks && blob.length < targetSize) {
          var pl = (m[1] + ' ' + m[2]).toLowerCase();
          if (_sideHit(pl, 'home') && _sideHit(pl, 'away')) {
            targetEl = el; targetSize = blob.length; targetPair = pair;
          }
        }
        var key = pair.toLowerCase();
        if (!seen[key] && found.length < 12) {
          seen[key] = 1;
          found.push({ text: pair, blob: blob.slice(0, 140) });
        }
      }
      // v2.55: one short verdict line per 1.5 s. Native acts on it: MATCH →
      // auto-follow (a gesture-carrying click on the card); CLICKED-BUT-NO-NAV
      // (the card was already handed over and the page didn't move) counts
      // toward the dead-end strikes; ON-PAGE-NO-CARD = the match is page text
      // (title/heading), i.e. we've arrived and should look for the player.
      var clkEl = targetEl ? findClickableAncestor(targetEl) : null;
      var clickable = !!clkEl && _isReallyClickable(clkEl);
      if (clickable) _targetSeen = true;
      if (now - _lastTargetPostedAt > 1500) {
        _lastTargetPostedAt = now;
        var tgtStr = (tgt && tgt.home ? tgt.home : '?') + '|' + (tgt && tgt.away ? tgt.away : '?');
        if (targetEl && !clickable) {
          postWalkEvent('target', 'ON-PAGE-NO-CARD pair="' + targetPair + '"');
        } else if (targetEl) {
          var handedOver = _followedCards.indexOf(clkEl) !== -1;
          if (!handedOver) _followedCards.push(clkEl);
          postWalkEvent('target',
            (handedOver ? 'CLICKED-BUT-NO-NAV pair="' : 'MATCH pair="') + targetPair + '"');
        } else if (nPairs > 0) {
          postWalkEvent('target',
            'NO-MATCH tgt=' + tgtStr + ' pairs=' + nPairs + ' eg="' + firstPair + '"');
        } else {
          postWalkEvent('target', 'NO-PAIRS tgt=' + tgtStr + ' cands=' + candidates.length);
        }
      }
      if (found.length > 0) {
        var serialized = JSON.stringify(found);
        if (serialized !== _lastDetectedSerialized && now - _lastDetectedPostedAt >= 2000) {
          _lastDetectedSerialized = serialized;
          _lastDetectedPostedAt = now;
          postWalkPayload('detected_cards', found);
        }
      }
      return targetEl;
    }

    // v2.40: detect auth/login walls so the user knows why we can't
    // navigate further (streameast's SSO frame is the textbook case).
    var _authWallReported = false;
    function _isPremiumOnlyPage() {
      return _isArrivedPage() && !!document.querySelector('[data-state="gate"]') && !_freeServerHref();
    }
    function _isPaywallPath(path) {
      return /\/(buy-premium|premium|subscribe|subscription|pricing|checkout|upgrade)(\/|$)/i.test(path || '');
    }
    function detectAuthWall() {
      // v2.42: only the main frame's URL/title/DOM should drive the
      // auth-wall warning. A same-origin sub-frame whose URL happens
      // to contain "/auth" or whose host starts with "auth." would
      // otherwise post a false-positive warning while the actual
      // main-frame page renders games fine.
      if (window.top !== window) return;
      if (_authWallReported) return;
      // v2.71: don't judge a page mid-render — an SPA whose game cards
      // haven't painted yet looks empty/auth-ish. Wait for load to settle
      // (mirrors detectDeadPage) so a browsable SPA is never killed early.
      if (document.readyState !== 'complete') return;
      // v2.71: a /auth/login?to=/live/… wrapper is transitional, not a wall —
      // the walk unwraps it and navigates to the inner game URL, so don't
      // flag it terminal.
      // A paywall page is terminal even though its redirect= names the game:
      // following it back just lands on the same bounce (StreamEast's
      // /buy-premium/?from=stream&redirect=/soccer/<game>/ ping-pong).
      if (_isPaywallPath(location.pathname)) {
        _authWallReported = true;
        postWalkEvent('auth_wall', 'paywall: ' + location.pathname);
        return;
      }
      // A game page whose player is the paywall, with no free server left
      // to switch to (the walk tries free ones first): premium only.
      if (_isPremiumOnlyPage()) {
        _authWallReported = true;
        postWalkEvent('auth_wall', 'premium_only: ' + location.pathname);
        return;
      }
      if (_isAuthURL(location.href) && _unwrapAuthRedirect(location.href)) return;
      var title = (document.title || '').toLowerCase();
      var titleHints = ['sign in', 'log in', 'login', 'authentication required', 'access denied'];
      // v2.71: host/path-based auth detection (pathname only, via _isAuthURL)
      // so a benign ?redirect=/login or ?to=/live in the QUERY can't trip it —
      // that loose substring match was flagging browsable pages as login walls.
      var hostMatch = _isAuthURL(location.href);
      var titleMatch = titleHints.some(function(h){ return title.indexOf(h) !== -1; });
      // Also: very tiny DOM with no game-shaped content is suspicious.
      var domSize = 0;
      try { domSize = document.querySelectorAll('*').length; } catch(e){}
      var tinyAndEmpty = domSize < 50 && document.querySelectorAll('input[type="password"], input[name*="pass" i], input[id*="pass" i]').length > 0;
      if (hostMatch || titleMatch || tinyAndEmpty) {
        _authWallReported = true;
        var reason = hostMatch ? 'host: ' + (new URL(location.href)).host
                   : titleMatch ? 'title: ' + (document.title || '').slice(0, 60)
                   : 'password field detected';
        postWalkEvent('auth_wall', reason);
      }
    }

    // v2.69: detect terminal "this game/page is gone" pages so the walk
    // can abort fast instead of re-scanning a dead page until the budget
    // expires (crackstreams.ms returns "the page you're looking for
    // doesn't exist or the event has ended."). Mirrors detectAuthWall:
    // main frame only, fire once per page, gate on document.readyState
    // complete (so a mid-load empty body never trips it), and require a
    // SMALL DOM so the phrase appearing in a footer/FAQ of a real content
    // page can never be mistaken for a dead page.
    var _deadPageReported = false;
    function detectDeadPage() {
      if (window.top !== window) return;
      if (_deadPageReported) return;
      if (document.readyState !== 'complete') return;
      var domSize = 0;
      try { domSize = document.querySelectorAll('*').length; } catch(e){}
      if (domSize > 800) return;
      var body = '';
      try { body = (document.body && (document.body.innerText || document.body.textContent) || ''); } catch(e){}
      body = body.toLowerCase().replace(/[‘’]/g, "'");
      if (!body) return;
      // v2.71: Cloudflare rate-limit (error 1015 "you are being rate
      // limited") — we hammered the host (rapid re-tests / SSO popups).
      // Report it distinctly so it reads as "back off & retry," not a dead
      // page or a missing stream.
      var rlPhrases = ["you are being rate limited", "error 1015",
                       "used cloudflare to restrict access"];
      for (var r = 0; r < rlPhrases.length; r++) {
        if (body.indexOf(rlPhrases[r]) !== -1) {
          _deadPageReported = true;
          postWalkEvent('rate_limited', rlPhrases[r]);
          return;
        }
      }
      var phrases = [
        "page you're looking for doesn't exist",
        "page you are looking for doesn't exist",
        "the event has ended",
        "event has ended",
        "stream has ended",
        "page not found",
        "404 not found",
        "no longer available"
      ];
      for (var i = 0; i < phrases.length; i++) {
        if (body.indexOf(phrases[i]) !== -1) {
          _deadPageReported = true;
          postWalkEvent('dead_page', phrases[i]);
          return;
        }
      }
    }

    // v2.45: many modern JS frameworks (React, Vue, Svelte) attach
    // their click handlers via addEventListener for pointer/mouse
    // events rather than the inline onclick that .click() synthesizes.
    // robustClick dispatches the full pointer+mouse sequence so
    // framework-attached handlers receive the event. Wrapped in
    // try/catch so older WebKit without PointerEvent doesn't break.
    function robustClick(el) {
      if (!el) return;
      try { el.click(); } catch(e) {}
      try {
        var rect = el.getBoundingClientRect();
        var x = rect.left + Math.max(1, rect.width / 2);
        var y = rect.top + Math.max(1, rect.height / 2);
        var seq = ['pointerdown', 'mousedown', 'pointerup', 'mouseup', 'click'];
        for (var i = 0; i < seq.length; i++) {
          var type = seq[i];
          try {
            var ev;
            if (type.indexOf('pointer') === 0 && typeof PointerEvent === 'function') {
              ev = new PointerEvent(type, {
                bubbles: true, cancelable: true,
                clientX: x, clientY: y,
                pointerType: 'mouse'
              });
            } else if (type.indexOf('pointer') !== 0) {
              ev = new MouseEvent(type, {
                bubbles: true, cancelable: true, view: window,
                clientX: x, clientY: y
              });
            }
            if (ev) el.dispatchEvent(ev);
          } catch(e) {}
        }
      } catch(e) {}
    }

    // v2.41: walk up from a text-matched element to the nearest
    // actually clickable ancestor. Many SPA frameworks wrap
    // clickable cards around an inner text node (e.g. bintv's
    // <div class="match-card" onclick="..."><h2>X vs Y</h2></div>) —
    // matching the smallest text node and clicking it does nothing
    // because the onclick lives on a parent. Walking up to that
    // parent fixes a whole class of "matched the right card but
    // didn't navigate" failures.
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
      return el;  // fallback — original match
    }

    // v2.56: the click-but-no-nav fix. The walk reliably matches the
    // correct card, but robustClick on SPA cards / target="_blank"
    // anchors / window.open handlers frequently does NOT change the
    // URL — so we sit on Hop 1 forever. The cure: pull the real href
    // out of the matched element (self → descendant <a> → ancestor
    // <a>) and navigate straight to it with location.href, which
    // ALWAYS produces a real navigation regardless of framework or
    // popup-blocking. Only falls back to a synthetic click when there
    // is no usable href to follow.
    function _usableHref(h) {
      if (!h) return false;
      h = ('' + h).trim();
      if (!h || h === '#' || h === '/') return false;
      var low = h.toLowerCase();
      if (low.indexOf('javascript:') === 0 || low.indexOf('mailto:') === 0 ||
          low.indexOf('tel:') === 0 || low.indexOf('#') === 0) return false;
      if (_isShareLink(h)) return false;
      return true;
    }
    // v2.74: "share this page" links are never the next hop. On ntv.cx's watch
    // page the Facebook sharer (facebook.com/sharer/sharer.php?u=<this page>)
    // carries both team slugs in its query, so the slug scanner picked it as
    // THE game link and jumped off-site instead of drilling into the player.
    // Two generic signals: a social-network host, or a cross-site share/intent
    // URL whose query embeds the page we're on.
    function _isShareLink(h) {
      var _SOCIAL_HOSTS = ['facebook.com','fb.com','twitter.com','x.com','t.me','telegram.me',
        'telegram.org','wa.me','whatsapp.com','reddit.com','pinterest.com','linkedin.com',
        'tumblr.com','vk.com','instagram.com','tiktok.com','threads.net','bsky.app','line.me'];
      var u; try { u = new URL(h, location.href); } catch(e){ return false; }
      if (u.protocol !== 'http:' && u.protocol !== 'https:') return false;
      var host = u.hostname.toLowerCase();
      if (_sameBrand(u.host, location.host)) return false;
      for (var i = 0; i < _SOCIAL_HOSTS.length; i++) {
        var s = _SOCIAL_HOSTS[i];
        if (host === s || host.slice(-(s.length + 1)) === '.' + s) return true;
      }
      var path = u.pathname.toLowerCase();
      var shareish = ['share', 'intent', 'submit', 'sendmessage', 'bookmark'];
      var isShareish = false;
      for (var k = 0; k < shareish.length; k++) {
        if (path.indexOf(shareish[k]) !== -1) { isShareish = true; break; }
      }
      if (!isShareish) return false;
      var q = u.search + u.hash;
      try { q = decodeURIComponent(q); } catch(e){}
      q = q.toLowerCase();
      var herePath = location.pathname.toLowerCase();
      while (herePath.length > 1 && herePath.charAt(herePath.length - 1) === '/') herePath = herePath.slice(0, -1);
      return q.indexOf(location.host.toLowerCase() + herePath) !== -1;
    }
    // v2.71: auth/login URL detection + redirect-target unwrapping. The lists
    // below are substituted from Swift's URLClassifier when the shim loads
    // (StreamWebView.autoPlayAndInterceptJS), so the two can't drift.
    // A login wrapper like ppv.to/auth/login?to=/live/mlb/2026-06-27/sea-cle (or StreamEast's
    // auth.streamea.st/sso-frame.php?redirect=%2Fmlb%2F<slug>) carries the
    // game slug INSIDE a redirect param; without unwrapping, the team-token
    // matchers saw both teams in the href and navigated into the auth wall.
    var _AUTH_HOST_PREFIXES = __SC_AUTH_HOST_PREFIXES__;
    var _AUTH_PATH_FRAGS = __SC_AUTH_PATH_FRAGMENTS__;
    var _REDIRECT_PARAMS = __SC_REDIRECT_PARAMS__;
    function _isAuthURL(urlStr) {
      if (!urlStr) return false;
      var u;
      try { u = new URL(urlStr, location.href); }
      catch(e){
        var low = ('' + urlStr).toLowerCase();
        for (var i = 0; i < _AUTH_PATH_FRAGS.length; i++) if (low.indexOf(_AUTH_PATH_FRAGS[i]) !== -1) return true;
        return false;
      }
      var host = u.host.toLowerCase(), path = u.pathname.toLowerCase();
      for (var j = 0; j < _AUTH_HOST_PREFIXES.length; j++) if (host.indexOf(_AUTH_HOST_PREFIXES[j]) === 0) return true;
      for (var k = 0; k < _AUTH_PATH_FRAGS.length; k++) if (path.indexOf(_AUTH_PATH_FRAGS[k]) !== -1) return true;
      return false;
    }
    // If urlStr is an auth URL with a redirect param pointing at a non-auth
    // target, return that decoded inner URL (absolute). Else ''.
    function _unwrapAuthRedirect(urlStr) {
      var u;
      try { u = new URL(urlStr, location.href); } catch(e){ return ''; }
      if (!_isAuthURL(u.href)) return '';
      for (var i = 0; i < _REDIRECT_PARAMS.length; i++) {
        var v = null;
        try { v = u.searchParams.get(_REDIRECT_PARAMS[i]); } catch(e){}
        if (!v) continue;
        var inner;
        try { inner = new URL(v, location.href).href; } catch(e){ continue; }
        if (inner && !_isAuthURL(inner)) return inner;
      }
      return '';
    }
    // v2.72: a redirect-gateway wrapper carries the real game URL in a
    // redirect param — StreamEast's connect.php?redirect=%2Fmlb%2F<game>,
    // sso-frame.php?redirect=…, login?to=… . The GATEWAY is never the
    // destination (navigating into it hits Cloudflare 1015 / "Access denied"
    // and looks like a paywall); the inner value is. Return that inner ONLY
    // when it carries BOTH team tokens — so this is host/path-agnostic (any
    // gateway filename) yet can't unwrap a legit deep link that merely has an
    // unrelated url=/r= param. Token-aware, unlike _unwrapAuthRedirect.
    // Gateways nest: StreamEast's game page links
    // auth.streamea.st/login/?return_to=…/connect.php?redirect=%2Fnba%2F<game>.
    // One unwrap lands on connect.php — itself a gateway that still carries
    // both teams and bounces straight back to the game page — so the walk
    // used to jump into it, return, and jump again (4× a second), tripping
    // Cloudflare 1015. Follow the chain (bounded) to the innermost target.
    function _redirectInner(urlStr, depth) {
      depth = depth || 0;
      if (depth > 3) return '';
      var u;
      try { u = new URL(urlStr, location.href); } catch(e){ return ''; }
      for (var i = 0; i < _REDIRECT_PARAMS.length; i++) {
        var v = null;
        try { v = u.searchParams.get(_REDIRECT_PARAMS[i]); } catch(e){}
        if (!v) continue;
        var inner;
        try { inner = new URL(v, location.href).href; } catch(e){ continue; }
        if (inner && !_isAuthURL(inner) && _sideHit(inner, 'home') && _sideHit(inner, 'away')) {
          return _redirectInner(inner, depth + 1) || inner;
        }
      }
      return '';
    }
    // The URL we'd actually navigate to for this href: a redirect-gateway or
    // auth wrapper is unwrapped to its inner game URL; everything else
    // returned unchanged.
    function _effectiveHref(href) {
      var inner = '';
      try { inner = _redirectInner(href); } catch(e){}
      if (inner) return inner;
      try { inner = _unwrapAuthRedirect(href); } catch(e){}
      return inner || href;
    }
    // The string to run team-token tests against. A redirect-gateway wrapper
    // resolves to its inner game URL (slug in the PATH). For an auth URL: the
    // inner redirect target or '' for a bare auth URL — so tokens hidden in a
    // login URL's query never count. For a normal URL: the full href unchanged
    // (preserves sites that legitimately carry the slug in a query, e.g.
    // sources.bintvs.fun/?match=chicago-cubs-vs-...).
    function _hrefForTokenTest(href) {
      try {
        var gw = _redirectInner(href);
        if (gw) return gw.toLowerCase();
        var u = new URL(href, location.href);
        if (_isAuthURL(u.href)) {
          var inner = _unwrapAuthRedirect(u.href);
          return inner ? inner.toLowerCase() : '';
        }
        return u.href.toLowerCase();
      } catch(e) {
        return _isAuthURL(href) ? '' : ('' + href).toLowerCase();
      }
    }
    // v2.68: brand-base of a host ("crackstreams.ms"/"crackstreams.ws" →
    // "crackstreams"). Lets us recognize a site's own sibling mirror
    // domains as same-site instead of mistaking the hop for an ad.
    function _baseName(host) {
      var p = ('' + host).toLowerCase().split('.');
      return p.length >= 2 ? p[p.length - 2] : (p[0] || '');
    }
    function _sameBrand(a, b) {
      if (a === b) return true;
      var ba = _baseName(a);
      return ba.length >= 5 && ba === _baseName(b);
    }
    // v2.63: an href is only worth following if it stays on the same site
    // (v2.68: including a sibling mirror domain with the same brand base) OR
    // is a cross-origin URL naming BOTH teams (a genuine deep link, e.g.
    // embedindia.st/embed/mlb/.../wsh-ari). Cross-origin hrefs that don't
    // are betting/affiliate ads (ntv.cx cards wrap a playonrain → rainbet
    // link) — one shared word like "united" must not let them through.
    // Exposed to popupRedirectJS / clickFirstMatching so every script judges
    // links the same way.
    function _navHrefOK(href) {
      if (!href) return false;
      var u; try { u = new URL(href, location.href); } catch(e){ return true; }
      // v2.71: an auth/login URL is never a valid nav target on its own. If it
      // wraps a redirect to a real game path we'll have unwrapped it at the
      // navigation site; a bare auth URL is rejected here so a same-site
      // /auth/login can't slip through the _sameBrand gate below.
      if (_isAuthURL(u.href) && !_unwrapAuthRedirect(u.href)) return false;
      // The paid tier is never the way to a free stream (StreamEast's "NBA"
      // nav pill and "Go ad-free" promo both lead to /buy-premium/).
      if (_isPaywallPath(u.pathname)) return false;
      if (_sameBrand(u.host, location.host)) return true;
      return _hrefHasTeamToken(href);
    }
    try { Object.defineProperty(window, '__sc_navHrefOK', { value: _navHrefOK }); } catch(e){}
    // v2.68: an href that carries BOTH teams is the real game deep link
    // (e.g. /watch/kobra/los-angeles-sparks-vs-portland-fire-…), not a
    // generic same-site nav link (a "kobra server" tile → /matches/kobra).
    function _hrefHasTeamToken(h) {
      if (!h) return false;
      if (!_hasAnyToks('home') || !_hasAnyToks('away')) return false;
      var low = _hrefForTokenTest(h);  // v2.71: auth wrappers → inner game URL / ''
      return !!low && _sideHit(low, 'home') && _sideHit(low, 'away');
    }
    // v2.58: is there a followable link on this node or around it — itself,
    // or any anchor in its subtree or an ancestor's (up to 6 levels)? Catches
    // the card layout where the "X vs Y" text and the real "Watch" link are
    // SIBLINGS inside a card container.
    function _hasNavHref(el) {
      for (var n = el, lvl = 0; n && lvl < 6; n = n.parentElement, lvl++) {
        if (n.tagName === 'A' && _followable(n.getAttribute('href'))) return true;
        var as = n.querySelectorAll ? n.querySelectorAll('a[href]') : [];
        for (var i = 0; i < as.length; i++) if (_followable(as[i].getAttribute('href'))) return true;
      }
      return false;
    }
    function _followable(h) { return _usableHref(h) && _navHrefOK(h); }
    // v2.59: is this node something a click could actually act on? A
    // page's <h1>/<title> can contain "Atlanta Braves vs Toronto Blue
    // Jays" (because we're already ON the game page) — matching it as a
    // "card" and clicking it does nothing forever (CLICKED-BUT-NO-NAV).
    // Only treat a match as a clickable card if it's a real link/button
    // or carries a usable href; otherwise we've ARRIVED and should look
    // for the player instead of clicking text.
    function _isReallyClickable(node) {
      if (!node) return false;
      if (node.tagName === 'A' || node.tagName === 'BUTTON') return true;
      if (node.hasAttribute && (node.hasAttribute('onclick') || node.getAttribute('role') === 'button')) return true;
      return _hasNavHref(node);
    }
    function readableTextFromElement(el) {
      if (!el) return '';
      var parts = [];
      var t = '';
      try { t = (el.innerText || el.textContent || '').replace(/\s+/g,' ').trim(); } catch(e){}
      if (t) parts.push(t);
      if (el.getAttribute) {
        var aria = el.getAttribute('aria-label');
        if (aria) parts.push(aria);
        var title = el.getAttribute('title');
        if (title) parts.push(title);
        var dm = el.getAttribute('data-match');
        if (dm) parts.push(dm);
        // v2.50: include href (and common JS-card equivalents) so team
        // names that live ONLY in the URL slug (e.g. <a href="/mlb/
        // milwaukee-brewers-vs-chicago-cubs/">MIL @ CHC</a>) get matched.
        // Sites that render with abbreviations but route via team-slug
        // URLs were stuck at Hop 1 because the shim's text-only blob
        // couldn't see "milwaukee-brewers"/"chicago-cubs" in the href.
        var hrefAttrs = ['href', 'data-href', 'data-url', 'data-link'];
        for (var hi = 0; hi < hrefAttrs.length; hi++) {
          var hv = el.getAttribute(hrefAttrs[hi]);
          if (hv) parts.push(hv);
        }
      }
      // v2.44: many sites render score cards with team LOGOS only —
      // full team names live in <img alt="…">. Without this we'd
      // miss "Cleveland Cavaliers" on streameast (visible text:
      // "Cavaliers 104 110 Knicks"). Mirrors what WebViewScraper's
      // listing-time readableTextFor does already.
      if (el.querySelectorAll) {
        try {
          var imgs = el.querySelectorAll('img[alt]');
          for (var ii = 0; ii < imgs.length && ii < 4; ii++) {
            var altTxt = imgs[ii].getAttribute('alt');
            if (altTxt) parts.push(altTxt);
          }
        } catch(e){}
      }
      var out = parts.join(' | ');
      if (out.length > 600) out = out.slice(0, 600);
      // Strip diacritics (preserving case so the capital-letter game-line
      // regex still fires): "Türkiye"→"Turkiye", "Atlético"→"Atletico". The
      // `_gameLinePattern` token class is ascii-only ([A-Z][\w…]), so an
      // accented name would never parse as a team and the card would be
      // dropped before matching ran.
      try { out = out.normalize('NFD').replace(/[\u0300-\u036f]/g, ''); } catch(e){}
      return out;
    }

    // v2.43: side-channel stats so tryAdvance can post a scan event.
    // v2.44: rejSample is the longest blob the matcher rejected — shown
    // to the user when matched=0 so we can see what we're scanning.
    // v2.53: nHome/nAway count elements containing ONLY one team's
    // tokens — distinguishes "team names not in DOM at all" from "both
    // teams in DOM but never co-located in the same wrapper element".
    // v2.65: shared team-token model. __sc_target carries, per side, long
    // tokens (homeTok/awayTok, ≥4 chars — full slug words + nicknames) and
    // short abbreviations (homeAbbr/awayAbbr, e.g. "wsh"/"ari"). Long tokens
    // match as plain substrings; abbreviations match ONLY as a bounded slug
    // segment (delimited by non-alphanumerics) so "ari" can't fire inside
    // "marina" or a date. This unifies what every matcher below considers a
    // "team hit", and is what lets abbreviation-routed URLs (ppv.to's
    // /live/mlb/2026-06-07/wsh-ari) resolve to the right game.
    // The explicit lists come from TeamAliasIndex, which already drops words
    // several teams share. Slug words are only a fallback for a target with
    // no list, and even then never a shared city/qualifier word — "york" or
    // "united" would match half the listing.
    var _SHARED_WORDS = ['york', 'angeles', 'francisco', 'diego', 'antonio', 'vegas',
      'jersey', 'orleans', 'city', 'united', 'real', 'state', 'saint', 'manchester',
      'inter', 'athletic', 'sporting', 'north', 'south', 'west', 'east'];
    function _longToks(side) {
      var tg = window.__sc_target; if (!tg) return [];
      var t = [];
      (tg[side + 'Tok'] || []).forEach(function(e){
        e = ('' + e).toLowerCase(); if (e.length >= 4) t.push(e);
      });
      if (t.length) return t;
      var slug = (tg[side] || '').toLowerCase();
      if (slug.length >= 4) t.push(slug);
      slug.split('-').forEach(function(w){
        if (w.length >= 4 && t.indexOf(w) === -1 && _SHARED_WORDS.indexOf(w) === -1) t.push(w);
      });
      return t;
    }
    function _abbrToks(side) {
      var tg = window.__sc_target; if (!tg) return [];
      var ab = tg[side + 'Abbr'] || [];
      var t = [];
      for (var i = 0; i < ab.length; i++) {
        var a = ('' + ab[i]).toLowerCase();
        if (a.length >= 2 && a.length <= 3) t.push(a);
      }
      return t;
    }
    function _isWordChar(c) { return c >= 'a' && c <= 'z' || c >= '0' && c <= '9'; }
    // Bounded substring search: true iff `needle` appears in `hay` delimited
    // by a non-word char (or string edge) on both sides.
    function _boundedHit(hay, needle) {
      var idx = hay.indexOf(needle);
      while (idx !== -1) {
        var before = idx === 0 ? '' : hay.charAt(idx - 1);
        var after = hay.charAt(idx + needle.length);
        if ((!before || !_isWordChar(before)) && (!after || !_isWordChar(after))) return true;
        idx = hay.indexOf(needle, idx + 1);
      }
      return false;
    }
    // Lowercase AND strip diacritics so on-page text like "Türkiye",
    // "Atlético", or "São Paulo" matches the ascii-folded target tokens the
    // Swift side ships ("turkiye", "atletico", "sao paulo"). Without this the
    // text matchers silently miss every accented team name.
    function _fold(s) {
      s = '' + s;
      try { s = s.normalize('NFD').replace(/[\u0300-\u036f]/g, ''); } catch(e){}
      return s.toLowerCase();
    }
    // Does `blob` (already lowercased or not) mention this side's team?
    function _sideHit(blob, side) {
      var low = _fold(blob);
      var longs = _longToks(side);
      for (var i = 0; i < longs.length; i++) if (low.indexOf(longs[i]) !== -1) return true;
      var abbrs = _abbrToks(side);
      for (var j = 0; j < abbrs.length; j++) if (_boundedHit(low, abbrs[j])) return true;
      return false;
    }
    function _hasAnyToks(side) {
      return _longToks(side).length > 0 || _abbrToks(side).length > 0;
    }

    var _scanStats = { candidates: 0, matched: 0, nHome: 0, nAway: 0, sample: '', rejSample: '' };

    function selectTargetGameElement() {
      _scanStats = { candidates: 0, matched: 0, nHome: 0, nAway: 0, sample: '', rejSample: '' };
      if (!window.__sc_target) return null;
      if (!_hasAnyToks('home') || !_hasAnyToks('away')) return null;
      function bothPresent(text) {
        return _sideHit(text, 'home') && _sideHit(text, 'away');
      }
      var candidates;
      try {
        candidates = document.querySelectorAll(
          'a[href], button, [onclick], [data-match], [data-event], ' +
          '[data-game], [data-id], [role="button"], ' +
          '[class*="match" i],[class*="game" i],[class*="card" i],[class*="event" i]'
        );
      } catch(e) { return null; }
      _scanStats.candidates = candidates.length;
      var smallest = null, smallestSize = Infinity;
      var longestRej = 0;
      var cap = Math.min(candidates.length, 3000);
      for (var i = 0; i < cap; i++) {
        var el = candidates[i];
        var blob = readableTextFromElement(el);
        if (!blob || blob.length < 6 || blob.length > 1200) continue;
        if (!bothPresent(blob)) {
          // v2.44: track the longest rejected blob so the user can see
          // what content the matcher is rejecting. Diagnostic only —
          // does not affect matching logic.
          if (blob.length > longestRej) {
            longestRej = blob.length;
            _scanStats.rejSample = blob.slice(0, 80);
          }
          continue;
        }
        _scanStats.matched++;
        if (blob.length < smallestSize) {
          smallestSize = blob.length;
          smallest = el;
          // capture a short sample of the smallest matching blob
          _scanStats.sample = blob.slice(0, 80);
        }
      }
      // v2.41: clicking the smallest text-matched element often fails
      // because the onclick is on a wrapping ancestor. Walk up.
      return findClickableAncestor(smallest);
    }

    // v2.52: element-walk fallback for sites whose card text lives in
    // attributes (aria-label, img alt, title, data-match) rather than
    // textContent. Earlier v2.51's text-node tree-walk reported
    // cands=0 across Streameast/CrackStreams/bintv — proof the team
    // names weren't in text nodes at all. This walker visits every
    // element (capped) and uses the same `readableTextFromElement`
    // blob harvestDetectedCards uses, so anything visible to the
    // user-facing "Found on this page" detector is also visible here.
    // Smallest matching blob wins; findClickableAncestor handles the
    // common wrapping-onclick case.
    function findTargetByTreeWalk() {
      _scanStats = { candidates: 0, matched: 0, nHome: 0, nAway: 0, sample: '', rejSample: '' };
      if (!window.__sc_target) return null;
      if (!_hasAnyToks('home') || !_hasAnyToks('away')) return null;
      var allEls;
      try { allEls = document.querySelectorAll('*'); } catch(e) { return null; }
      var cap = Math.min(allEls.length, 5000);
      _scanStats.candidates = cap;
      var bestEl = null, bestSize = Infinity;
      var longestRej = 0;
      for (var i = 0; i < cap; i++) {
        var el = allEls[i];
        // Skip elements that won't ever be clickable wrappers.
        var tag = (el.tagName || '').toLowerCase();
        if (tag === 'script' || tag === 'style' || tag === 'meta' ||
            tag === 'link' || tag === 'head' || tag === 'html' ||
            tag === 'body' || tag === 'svg' || tag === 'path') continue;
        var blob = readableTextFromElement(el).toLowerCase();
        if (blob.length < 6 || blob.length > 1200) continue;
        var hh = _sideHit(blob, 'home'), aa = _sideHit(blob, 'away');
        if (hh && aa) {
          _scanStats.matched++;
          if (blob.length < bestSize) {
            bestSize = blob.length;
            bestEl = el;
            _scanStats.sample = blob.slice(0, 80);
          }
        } else {
          // v2.53: track elements that mention exactly one team. Lets
          // us distinguish "team names absent from DOM" (both = 0)
          // from "teams present but never co-located" (one > 0, both = 0).
          if (hh && !aa) _scanStats.nHome++;
          if (aa && !hh) _scanStats.nAway++;
          if (blob.length > longestRej) {
            longestRej = blob.length;
            _scanStats.rejSample = blob.slice(0, 80);
          }
        }
      }
      return findClickableAncestor(bestEl);
    }

    // v2.59: slug-href matcher — the strongest, most reliable signal.
    // These sites route by team slug: the real game page is
    // /mlb/atlanta-braves-toronto-blue-jays/1310742, i.e. BOTH teams are
    // encoded in the URL. The text detector only matches visible "X vs Y"
    // strings, so on an interstitial (buffstreams' /index18) it latches
    // onto the page TITLE — a no-op link — and never follows the actual
    // anchor whose href carries the slug. This scans every <a href> and
    // returns the one whose URL contains tokens from BOTH teams. Because
    // it returns a real anchor, the walk navigates to its href directly.
    var _slugScanStats = { anchors: 0, matched: 0, href: '', nHome: 0, nAway: 0, sample: '' };
    function findTargetByHrefSlug() {
      _slugScanStats = { anchors: 0, matched: 0, href: '', nHome: 0, nAway: 0, sample: '' };
      if (!window.__sc_target) return null;
      if (!_hasAnyToks('home') || !_hasAnyToks('away')) return null;
      var as;
      try { as = document.querySelectorAll('a[href]'); } catch(e) { return null; }
      _slugScanStats.anchors = as.length;
      var best = null, bestScore = 0;
      var _curNoHash = location.href.split('#')[0];
      var cap = Math.min(as.length, 2000);
      for (var i = 0; i < cap; i++) {
        var href = '';
        try { href = as[i].getAttribute('href') || ''; } catch(e){}
        if (!_usableHref(href) || _hasPaidClass(as[i])) continue;
        // Skip anchors that resolve to the page we're already on. On a game
        // page that's an interstitial of "Watch on X" links, the self-link
        // carries both team slugs too — picking it would no-op the nav and
        // strand us here instead of following a real next-hop (the embed).
        var _abs = href;
        try { _abs = new URL(href, location.href).href; } catch(e){}
        if (_abs.split('#')[0] === _curNoHash) continue;
        // v2.71: test tokens against the EFFECTIVE href — an auth wrapper
        // resolves to its inner game URL (slug in the path), and a bare auth
        // URL yields '' so a login link's redirect param can't score as a hit.
        var low = _hrefForTokenTest(href);
        if (!low) continue;
        // v2.65: match home + away via long tokens (substring) or
        // abbreviations (bounded). Score prefers abbreviation hits since a
        // URL carrying both team abbreviations is an unambiguous deep link.
        var hh = _sideHit(low, 'home'), aa = _sideHit(low, 'away');
        if (hh) _slugScanStats.nHome++;
        if (aa) _slugScanStats.nAway++;
        // Capture a sample of an anchor that hit at least one side, so the
        // diagnostic can show what the slug scanner is actually seeing.
        if ((hh || aa) && !_slugScanStats.sample) {
          _slugScanStats.sample = (hh ? 'H' : '') + (aa ? 'A' : '') + ':' + low.slice(0, 70);
        }
        if (hh && aa) {
          var score = 2;
          if (_abbrToks('home').some(function(a){ return _boundedHit(low, a); })) score++;
          if (_abbrToks('away').some(function(a){ return _boundedHit(low, a); })) score++;
          if (score > bestScore) { bestScore = score; best = as[i]; }
        }
      }
      if (best) {
        _slugScanStats.matched = 1;
        try { _slugScanStats.href = (best.getAttribute('href') || '').slice(0, 80); } catch(e){}
      }
      return best;
    }

    // v2.68: ntv.cx-style SPA cards route via JS, so the real game URL
    // (/watch/kobra/chicago-cubs-vs-san-francisco-giants-2469363) is NOT a
    // plain <a href> — the slug-anchor scan finds nothing and we end up
    // clicking a DIV that never navigates (CLICKED-BUT-NO-NAV → dead end).
    // This harvests any URL/path carrying BOTH team slugs out of element
    // attributes (href / data-* / onclick) AND the raw page HTML, so we can
    // navigate straight to the game even when it's only referenced in JS.
    var _routedScanStats = { source: '', url: '' };
    var _STATIC_ASSET = /\.(png|jpe?g|gif|webp|avif|svg|ico|css|m?js|json|xml|txt|woff2?|ttf|otf|mp4|webm)$/i;
    function _extractTargetURLFrom(text, skip) {
      if (!text) return '';
      // Match on the ORIGINAL text (case-insensitive) so the returned URL
      // keeps its real casing — _sideHit lowercases internally for the test.
      var matches = ('' + text).match(/(https?:\/\/[^\s"'`()<>]+|\/[a-z0-9][a-z0-9._~\/-]+)/gi);
      if (!matches) return '';
      var curr = location.href.split('#')[0].toLowerCase();
      for (var k = 0; k < matches.length; k++) {
        var cand = matches[k];
        if (_isShareLink(cand)) continue;  // v2.74: sharer URLs in raw HTML
        // A thumbnail named after the matchup (StreamEast's
        // /images/tv-channels/…-vanderbilt-…-at-florida-…png) isn't a page.
        if (_STATIC_ASSET.test(cand.split(/[?#]/)[0])) continue;
        // v2.71: unwrap a login wrapper (…/auth/login?to=/live/…/sea-cle) to
        // its inner game URL, and never return a bare auth URL — team tokens
        // in a redirect param must not pass as the game deep link.
        var eff = _effectiveHref(cand);
        if (_isAuthURL(eff)) continue;
        if (!(_sideHit(eff, 'home') && _sideHit(eff, 'away'))) continue;
        // v2.68: skip a self-referential match. The current page URL itself
        // carries both team slugs (sources.bintvs.fun/?match=chicago-cubs-
        // vs-san-francisco-giants); returning it would just no-op the nav
        // (same URL) and stall — keep scanning for the NEXT hop (the embed).
        var abs = eff;
        try { abs = new URL(eff, location.href).href.split('#')[0].toLowerCase(); } catch(e){}
        if (abs === curr || (skip && skip.indexOf(abs) !== -1) || _isServerTabOfCurrent(abs)) continue;
        return eff;
      }
      return '';
    }
    function findRoutedGameURL() {
      _routedScanStats = { source: '', url: '' };
      if (!window.__sc_target) return '';
      if (!_hasAnyToks('home') || !_hasAnyToks('away')) return '';
      var els;
      try { els = document.querySelectorAll('[href],[data-href],[data-url],[data-link],[data-slug],[onclick]'); }
      catch(e){ els = []; }
      var attrs = ['href','data-href','data-url','data-link','data-slug','onclick'];
      var cap = Math.min(els.length, 3000);
      // Paid-server entries' URLs, so the raw-HTML pass can't pick them either.
      var paid = [];
      for (var i = 0; i < cap; i++) {
        if (!_hasPaidClass(els[i])) continue;
        var ph = _absURL(els[i].getAttribute('href') || '');
        if (ph) paid.push(ph.split('#')[0].toLowerCase());
      }
      for (i = 0; i < cap; i++) {
        if (_hasPaidClass(els[i])) continue;
        for (var j = 0; j < attrs.length; j++) {
          var v = els[i].getAttribute && els[i].getAttribute(attrs[j]);
          var hit = _extractTargetURLFrom(v);
          if (hit) { _routedScanStats = { source: attrs[j], url: hit }; return hit; }
        }
      }
      // Last resort: scan the serialized HTML (catches slugs only present
      // in inline JSON / script state used to build the route).
      try {
        var hit2 = _extractTargetURLFrom(document.body && document.body.innerHTML, paid);
        if (hit2) { _routedScanStats = { source: 'html', url: hit2 }; return hit2; }
      } catch(e){}
      return '';
    }

    // League raw-value → URL/text hints for category-link traversal.
    // Used when no game match is found and we're still at depth 0.
    var _leagueHints = {
      nba: ['nba','basketball'], wnba: ['wnba'],
      ncaab: ['ncaab','college-basket','mens-college-basket'],
      nfl: ['nfl','football'], ncaaf: ['ncaaf','college-football'],
      mlb: ['mlb','baseball'], nhl: ['nhl','hockey'],
      premierLeague: ['premier','epl','soccer','football'],
      laLiga: ['laliga','la-liga','spanish','soccer'],
      serieA: ['serie','italian','soccer'],
      bundesliga: ['bundesliga','german','soccer'],
      ligue1: ['ligue','french','soccer'],
      eredivisie: ['eredivisie','dutch','soccer'],
      mls: ['mls','soccer','football'],
      ligaMx: ['liga-mx','ligamx','mexican','soccer'],
      championsLeague: ['champions','ucl','soccer'],
      europaLeague: ['europa','uel','soccer'],
      soccer: ['soccer','football'],
      f1: ['f1','formula','motor','racing'],
      nascar: ['nascar','motor','racing'],
      mma: ['mma','ufc','fight'],
      ufc: ['ufc','mma','fight'],
      boxing: ['boxing','fight'],
      cricket: ['cricket','ipl'],
      iihf: ['hockey','ice-hockey','iihf']
    };

    // v2.45: side-channel stats for the category-link branch so
    // tryAdvance can post a cat_scan event mirroring the page-1
    // scan event. Lets us see in real time whether findCategoryLink
    // is matching a card (and which one) — diagnosing the
    // "category landing never advances" failure mode.
    var _catScanStats = { cands: 0, matched: 0, clicked: '', rejSample: '' };

    // v2.62: every league keyword we recognize, used to detect (and
    // reject) multi-league nav/footer blobs. crackstreams' header text
    // "NFL NBA MLB NHL MMA Boxing NCAA WWE MethStreams" contains "mlb"
    // and is short — the old first-match category finder picked it and
    // clicked a menu that goes nowhere, instead of the dedicated "MLB
    // Streams" card. Counting distinct leagues lets us throw those out.
    var _allLeagueWords = ['nfl','nba','wnba','mlb','nhl','ncaab','ncaaf','ncaa',
      'ufc','mma','boxing','wwe','f1','formula','nascar','soccer','football',
      'baseball','basketball','hockey','cricket','premier','laliga','bundesliga',
      'ligue','eredivisie','mls','tennis','golf','rugby'];
    function _countLeagueWords(blob) {
      var c = 0;
      for (var i = 0; i < _allLeagueWords.length; i++) {
        if (blob.indexOf(_allLeagueWords[i]) !== -1) c++;
      }
      return c;
    }

    // v2.62: score-based category finder. Picks the single, specific
    // league card (e.g. "MLB Streams") rather than the first element
    // that merely contains the league name. Strongly prefers a usable
    // href whose URL carries the league key, rejects blobs mentioning
    // several leagues (nav bars / footers), and favors short labels.
    function findCategoryLink(leagueRawValue) {
      _catScanStats = { cands: 0, matched: 0, clicked: '', rejSample: '' };
      var keys = _leagueHints[leagueRawValue] || [];
      if (!keys.length) return null;
      var els;
      try {
        els = document.querySelectorAll(
          'a[href], button, [onclick], [data-href], [role="button"], ' +
          '[class*="card" i], [class*="link" i]'
        );
      } catch(e) { return null; }
      _catScanStats.cands = els.length;
      var cap = Math.min(els.length, 800);
      var longestRej = 0;
      var best = null, bestScore = -1, bestText = '';
      for (var i = 0; i < cap; i++) {
        var el = els[i];
        var href = '';
        try { href = (el.getAttribute && (el.getAttribute('href') || el.getAttribute('data-href'))) || ''; } catch(e){}
        var txt = (el.innerText || el.textContent || '');
        var blob = (txt + ' ' + href).toLowerCase();
        if (blob.length < 3 || blob.length > 200) continue;
        var hit = false;
        for (var k = 0; k < keys.length; k++) {
          if (blob.indexOf(keys[k]) !== -1) { hit = true; break; }
        }
        if (!hit) {
          if (blob.length > longestRej) { longestRej = blob.length; _catScanStats.rejSample = blob.slice(0, 80); }
          continue;
        }
        // Reject multi-league nav/footer blobs (lists many leagues).
        if (_countLeagueWords(blob) >= 3) continue;
        var hrefLow = href.toLowerCase();
        if (href && !_navHrefOK(href)) continue;  // paywall / account / off-site
        if (_isGatedControl(el)) continue;
        // v2.65: reject INDIVIDUAL GAME links. On abbreviation-routed sites
        // every game card's href carries the league key (/live/mlb/<date>/
        // <teams>), so the old finder happily scored a specific game (the
        // featured Red Sox–Yankees card) as the "MLB category" and followed
        // the wrong game. A real category/listing link is not a single game:
        // it has no "X vs Y" text and no date segment in its URL.
        if (_gameLinePattern.test(txt)) {
          _catScanStats.rejSample = 'game-text:' + txt.trim().slice(0, 60);
          continue;
        }
        if (/\d{4}-\d{2}-\d{2}/.test(hrefLow) || /\/\d{8}(\/|$)/.test(hrefLow)) {
          _catScanStats.rejSample = 'game-date:' + hrefLow.slice(0, 60);
          continue;
        }
        var score = 0;
        for (var k2 = 0; k2 < keys.length; k2++) {
          if (hrefLow.indexOf(keys[k2]) !== -1) { score += 100; break; }
        }
        score += Math.max(0, 60 - txt.trim().length);  // prefer short labels
        if (_usableHref(href)) score += 25;
        if (score > bestScore) {
          bestScore = score; best = el; bestText = (txt.trim() || href).slice(0, 80);
        }
      }
      if (best) {
        _catScanStats.matched = 1;
        _catScanStats.clicked = bestText;
        return findClickableAncestor(best);
      }
      return null;
    }

    function _absURL(h) { try { return new URL(h, location.href).href; } catch(e){ return ''; } }

    // Has the walk arrived — the URL names both teams (a game page), or it's
    // an embed page (an attempt can deep-link straight to the player)?
    function _isArrivedPage() {
      if (/embed/i.test(location.pathname)) return true;
      return _hasAnyToks('home') && _hasAnyToks('away') &&
             _sideHit(location.href, 'home') && _sideHit(location.href, 'away');
    }

    // On a page that already names both teams, a same-host link differing only
    // by a trailing server number (/<game>/ vs /<game>/1) is a server tab of
    // this game, not a next hop. Following tabs ping-pongs /<game>/ ⇄
    // /<game>/1 (each page links the other) until native aborts on nav_loop,
    // before the page's own player can start. Paid → free switches go through
    // _freeServerHref, which doesn't use this.
    function _gamePathKey(u) {
      return u.pathname.toLowerCase().replace(/\/+$/, '').replace(/\/\d{1,3}$/, '');
    }
    // The game's free server pages (sibling tabs, paid ones excluded), for
    // native's player recovery to switch to.
    function _freeServerURLs() {
      var out = [];
      if (!_isArrivedPage()) return out;
      var as = document.querySelectorAll('a[href]');
      for (var i = 0; i < as.length && i < 600; i++) {
        if (_isGatedControl(as[i])) continue;
        var abs = _absURL(as[i].getAttribute('href') || '');
        if (!abs) continue;
        try {
          var u = new URL(abs);
          if (u.host !== location.host || u.pathname === location.pathname) continue;
          if (_gamePathKey(u) !== _gamePathKey(location)) continue;
          if (!/\/\d{1,3}\/?$/.test(u.pathname)) continue;
        } catch(e) { continue; }
        if (out.indexOf(abs) === -1) out.push(abs);
      }
      return out;
    }
    try { Object.defineProperty(window, '__sc_freeServers', { value: _freeServerURLs }); } catch(e){}
    function _isServerTabOfCurrent(abs) {
      if (/embed/i.test(location.pathname) || !_isArrivedPage()) return false;
      try {
        var u = new URL(abs, location.href);
        return u.host === location.host && _gamePathKey(u) === _gamePathKey(location);
      } catch(e) { return false; }
    }

    // Paid-server markers. A server list renders free entries as `X` and paid
    // ones as `X-pro` / `X-premium` / … (StreamEast: stream-alt-item vs
    // stream-alt-item-pro), and a paywalled player root carries
    // data-state="gate". Checks the element and its wrapper.
    var _PAID_CLASS = /(^|[_-])(pro|premium|vip|paid|locked)$/i;
    function _classTokens(el) {
      var c = el && el.getAttribute ? (el.getAttribute('class') || '') : '';
      return c.split(/\s+/).filter(Boolean);
    }
    function _hasPaidClass(el) {
      for (var n = el, i = 0; n && i < 2; n = n.parentElement, i++) {
        if (_classTokens(n).some(function(c){ return _PAID_CLASS.test(c); })) return true;
      }
      return false;
    }
    // A control that leads to a paywall or account flow, never the free stream.
    var _ACCOUNT_WORDS = /\b(premium|pro|vip|log ?in|sign ?(in|up)|subscribe|register|buy|upgrade|unlock)\b/i;
    function _isGatedControl(el) {
      if (_hasPaidClass(el)) return true;
      if (el.closest && el.closest('[data-state="gate"]')) return true;
      var label = (el.textContent || '').slice(0, 120) + ' ' +
                  (el.getAttribute('aria-label') || '') + ' ' + (el.getAttribute('class') || '');
      return _ACCOUNT_WORDS.test(label);
    }
    // On a page whose player is the paywall, the first free sibling of a paid
    // server entry (same class minus the paid suffix) is the stream to open.
    function _freeServerHref() {
      if (!document.querySelector('[data-state="gate"]')) return '';
      var as = document.querySelectorAll('a[href]');
      for (var i = 0; i < as.length && i < 600; i++) {
        var stems = [];
        _classTokens(as[i]).forEach(function(c){
          var m = c.match(/^(.+?)[_-](pro|premium|vip|paid|locked)$/i);
          if (m) stems.push(m[1]);
        });
        for (var k = 0; k < stems.length; k++) {
          var sibs;
          try { sibs = document.querySelectorAll('a[href].' + CSS.escape(stems[k])); } catch(e){ continue; }
          for (var j = 0; j < sibs.length; j++) {
            var h = sibs[j].getAttribute('href');
            if (_hasPaidClass(sibs[j]) || !_followable(h)) continue;
            var abs = _absURL(h);
            if (abs && abs.split('#')[0] !== location.href.split('#')[0] &&
                _navedURLs.indexOf(abs) === -1) return abs;
          }
        }
      }
      return '';
    }

    // Listings that render only the first games of each sport and load the
    // rest from a "Load more" button (StreamEast: .m-show-more, carrying the
    // hidden games' ids and search text in data-*, rewritten to what's still
    // hidden after each batch of 30). The control whose data names our game.
    var _loadMorePresses = 0;
    function _loadMoreForTarget() {
      if (_loadMorePresses >= 8 || !_hasAnyToks('home') || !_hasAnyToks('away')) return null;
      var els = document.querySelectorAll('button, a, [role="button"]');
      for (var i = 0; i < els.length && i < 3000; i++) {
        var el = els[i];
        var label = (el.textContent || '') + ' ' + (el.getAttribute('aria-label') || '') + ' ' +
                    (el.getAttribute('class') || '');
        if (!/(load|show|view|see)[\s_-]*more/i.test(label)) continue;
        if (el.disabled || el.getAttribute('data-loading') === '1' || _isGatedControl(el)) continue;
        // Both teams in ONE entry: the data lists every hidden game, so a
        // whole-blob test would pair one game's home with another's away.
        var entries = [];
        for (var k = 0; k < el.attributes.length; k++) {
          var a = el.attributes[k];
          if (a.name.indexOf('data-') !== 0) continue;
          var list = null;
          try { list = JSON.parse(a.value); } catch(e){}
          if (Array.isArray(list)) entries = entries.concat(list.map(String));
          else entries.push(a.value);
        }
        for (var m = 0; m < entries.length; m++) {
          if (_sideHit(entries[m], 'home') && _sideHit(entries[m], 'away')) return el;
        }
      }
      return null;
    }

    // The walk's step for this scan (main frame). Priority: a free server when
    // this page is a paywalled one → an anchor naming both teams → a JS-routed
    // game URL. A matched card, or failing that a league category, is left to
    // native, which clicks it with user activation (`target` / `cat_scan`).
    function tryAdvance(slugAnchor, card) {
      if (Date.now() < _navInFlightUntil) return;
      if (_isPaywallPath(location.pathname)) return;  // terminal: detectAuthWall reports it
      if (_navigate(_freeServerHref(), 'routed', '(free-server)')) return;
      if (_debug() && Date.now() - _lastSlugDbgAt > 1500) {
        _lastSlugDbgAt = Date.now();
        postWalkEvent('scan', 'SLUG a=' + _slugScanStats.anchors +
          ' nH=' + _slugScanStats.nHome + ' nA=' + _slugScanStats.nAway +
          ' m=' + _slugScanStats.matched + ' s="' + _slugScanStats.sample + '"');
      }
      // v2.70: an anchor carrying BOTH team names in its URL is the single
      // most reliable "this is the game" signal — navigate to it directly.
      // v2.71: to its EFFECTIVE href, so a …/auth/login?to=/live/… wrapper
      // lands on the inner game page instead of the login wall.
      if (slugAnchor) {
        _targetSeen = true;
        var h = slugAnchor.getAttribute('href') || '';
        var slugAbs = _absURL(_effectiveHref(h));
        if (_navHrefOK(h) && !_isServerTabOfCurrent(slugAbs) && _navigate(slugAbs, 'slug')) return;
      }
      // v2.68: no slug anchor — recover a JS-routed game URL from attributes
      // or the HTML. This is what reaches ntv.cx's /watch/<server>/<home-vs-
      // away> page (its cards have no <a href> for the game).
      var routed = '';
      try { routed = findRoutedGameURL(); } catch(e){}
      if (routed && _navigate(_absURL(routed), 'routed', '(' + _routedScanStats.source + ')')) return;
      if (card) { _targetSeen = true; return; }
      // The game is only in a "Load more" control's data (it isn't rendered
      // yet): press it; the next scan finds the new card's link.
      var more = _loadMoreForTarget();
      if (more) {
        _targetSeen = true;
        _loadMorePresses++;
        postWalkEvent('load_more', (more.getAttribute('aria-label') || more.textContent || '').trim().slice(0, 60));
        try { more.click(); } catch(e){}
        return;
      }
      // No game on this page: from the landing page only, hand the league's
      // category link to native. v2.68: never from a page that already names
      // both teams (sources.bintvs.fun/?match=…) — its stream options just
      // haven't rendered, and jumping to …/?cat=Baseball navigates BACKWARDS
      // into an endless ping-pong.
      // Only once the page has finished loading: mid-load, the game cards
      // haven't rendered yet, so "not here" is premature (StreamEast's
      // homepage jumped to its NBA pill 0.5 s in, with 1 candidate parsed).
      if (!_targetSeen && !_categoryHandedOff && _walkSteps === 0 && !_isArrivedPage() &&
          document.readyState === 'complete' &&
          window.__sc_target && window.__sc_target.league) {
        // v2.51: a card naming both teams outside the class-selected
        // candidates still means the game is here.
        var tw = null;
        try { tw = findTargetByTreeWalk(); } catch(e){}
        if (tw) { _targetSeen = true; return; }
        var catNode = findCategoryLink(window.__sc_target.league);
        var catInfo = 'cat_cands=' + _catScanStats.cands + ' cat_matched=' + _catScanStats.matched;
        if (catNode && _catScanStats.clicked) {
          _categoryHandedOff = true;
          postWalkEvent('cat_scan', catInfo + ' clk="' + _catScanStats.clicked + '"');
          return;
        }
        if (_debug()) {
          postWalkEvent('cat_scan', catInfo +
            (_catScanStats.rejSample ? ' rej="' + _catScanStats.rejSample + '"' : ''));
        }
      }
      if (!_debug()) return;
      // v2.43: per-scan diagnostic when the walk took no step: candidates
      // queried, how many named both teams (h/a = one team only — names
      // present but split across wrappers), and the smallest match or the
      // longest rejected blob.
      var domSize = 0;
      try { domSize = document.querySelectorAll('*').length; } catch(e){}
      var info = 'dom=' + domSize + ' cands=' + _scanStats.candidates + ' matched=' + _scanStats.matched;
      if (_scanStats.nHome || _scanStats.nAway) info += ' h=' + _scanStats.nHome + ' a=' + _scanStats.nAway;
      if (_scanStats.matched > 0 && _scanStats.sample) info += ' sample="' + _scanStats.sample + '"';
      if (_scanStats.matched === 0 && _scanStats.rejSample) info += ' rej="' + _scanStats.rejSample + '"';
      postWalkEvent('scan', info);
    }

    // v2.72: the truest success signal — the embed's OWN <video> is actually
    // playing. Runs in every frame (incl. the cross-origin embed), so when the
    // real player starts (auto, or after a real tap), its frame reports it.
    // This is what lets us treat the WebView as the player instead of needing
    // to extract a URL — immune to signed/expiring/gated tokens because the
    // real browser already did the work. Re-arms if it pauses.
    var _videoPlayingReported = false;
    // v2.62: once a real video is playing, the walk must STOP poking the page.
    // Continuing to run tryAdvance + the mirror/source/"watch" click loop on a
    // PLAYING page hits a server-switcher or reloads the player a few seconds
    // in — which is exactly why playback "stops after a few seconds" in-app but
    // never in a plain browser (a browser doesn't click anything). Sticky: a
    // buffering pause must not un-halt and resume the clicking.
    var _walkHalted = false;
    function _isWalkHalted() { return _walkHalted || window.__sc_stopWalk === true; }
    // The page decrypts its stream with a browser DRM key (EME — StreamEast's
    // NBA feed is clearkey-encrypted NBA.com HLS). A captured URL of such a
    // stream can't play outside the page, and committing it tore down the
    // page's working player — so tell native to leave playback to the page.
    // 'encrypted' doesn't bubble; a capture listener still sees it.
    var _drmReported = false;
    document.addEventListener('encrypted', function(e) {
      if (_drmReported) return;
      _drmReported = true;
      postWalkEvent('page_drm', (e && e.initDataType) || '');
    }, true);

    // Tells native which frame holds the player (often a cross-origin embed),
    // so a tap-to-start player can be pressed there with a real gesture
    // (StreamWebView.pressPlay) instead of revealing the page to the user.
    var _playerFrameReported = false;
    function reportPlayerFrame() {
      if (_playerFrameReported) return;
      var has = document.querySelector('video');
      for (var i = 0; !has && i < _playerControlSelectors.length; i++) {
        try { has = document.querySelector(_playerControlSelectors[i]); } catch(e){}
      }
      if (!has) return;
      _playerFrameReported = true;
      postWalkEvent('player_frame', location.host || '');
    }

    function reportVideoPlayback() {
      var playing = null;
      try {
        var vs = document.querySelectorAll('video');
        for (var i = 0; i < vs.length; i++) {
          var v = vs[i];
          if (!v.paused && !v.ended && v.readyState >= 3 &&
              v.currentTime > 0.3 && (v.videoWidth || 0) > 0) { playing = v; break; }
        }
      } catch(e){}
      if (playing) { _walkHalted = true; }
      if (playing && !_videoPlayingReported) {
        _videoPlayingReported = true;
        // Players start muted so browsers allow autoplay (StreamEast on iOS);
        // our WebView allows sound without a tap, so give the game its audio —
        // once per document, so a later mute by the user sticks.
        if (!_playedHere && playing.muted) { try { playing.muted = false; } catch(e){} }
        _playedHere = true;
        postWalkEvent('video_playing', location.host || '');
      } else if (!playing) {
        _videoPlayingReported = false;
      }
    }

    // The site's own player replaced the video with its error screen
    // (StreamEast: "This stream is not available right now." + Try again).
    // Native recovers the way a person would — reload, or another free
    // server. Only judged on a page that played or is the game/embed page,
    // never while a video is playing, once per document.
    var _playedHere = false;
    var _playerErrorReported = false;
    var _lastErrorCheckAt = 0;
    var _PLAYER_ERROR = /not available right now|stream (is )?(currently )?(not available|unavailable|offline)|(video|stream|playback|media) (error|failed|could not be (loaded|played))|something went wrong|(cannot|can't|unable to) play/i;
    var _NOT_STARTED = /(event|stream|match|game) (has not|hasn't|not) started/i;
    function _isPlayerErrorText(t) { return _PLAYER_ERROR.test(t) || _NOT_STARTED.test(t); }
    function _playerErrorText() {
      var vs = document.querySelectorAll('video');
      for (var i = 0; i < vs.length; i++) {
        if (!vs[i].paused && !vs[i].ended && vs[i].readyState >= 3) return '';
      }
      var els = document.querySelectorAll('div, p, span, h1, h2, h3, h4, strong');
      for (var j = 0; j < els.length && j < 4000; j++) {
        var el = els[j];
        if (el.children.length > 2) continue;
        var t = (el.textContent || '').trim();
        if (!t || t.length > 160 || !_isPlayerErrorText(t)) continue;
        // The message itself, not a wrapper that also holds its button.
        var inner = false;
        for (var k = 0; k < el.children.length; k++) {
          if (_isPlayerErrorText(el.children[k].textContent || '')) { inner = true; break; }
        }
        if (inner) continue;
        if (!el.getClientRects().length || el.offsetWidth === 0) continue;
        return t;
      }
      return '';
    }
    // Native asks on returning to a channel: an error that appeared while
    // the screen was away (events are dropped off-screen) still gets recovered.
    try {
      Object.defineProperty(window, '__sc_playerErrorText', {
        value: function() { return (_playedHere || _isArrivedPage()) ? _playerErrorText() : ''; }
      });
    } catch(e){}
    function reportPlayerError() {
      if (_playerErrorReported || (!_playedHere && !_isArrivedPage())) return;
      if (Date.now() - _lastErrorCheckAt < 3000) return;
      _lastErrorCheckAt = Date.now();
      var t = _playerErrorText();
      if (!t) return;
      _playerErrorReported = true;
      postWalkEvent('player_error', (_NOT_STARTED.test(t) ? 'not_started: ' : '') + t.slice(0, 100));
    }

    // Player controls worth a synthetic press. A lazy player that mints its
    // stream URL only on a press often responds to the full pointer sequence.
    var _playerControlSelectors = [
      '.vjs-big-play-button', '.jw-icon-display', '.jw-display-icon-display',
      '.plyr__control--overlaid', '[data-plyr="play"]',
      '.fp-play', '.fp-ui', '[class*="flowplayer"]',
      '.play-btn', '.play_btn', '.btn-play', '.btn-stream',
      '#play', '#playBtn', '#play-btn',
      '[class*="play-button"]', '[class*="PlayButton"]',
      'button[class*="play"]', '[aria-label*="Play"]'
    ];
    // Broad "watch / source / mirror" matches are only safe inside the
    // matched game card — page-wide they hit server switchers and ads.
    var _cardLinkSelectors = [
      '[class*="watch"]', '[id*="watch"]',
      '[class*="source"]', '[class*="mirror"]', '[class*="stream-source"]'
    ];
    var _pressedControls = new WeakSet();
    // The element around the page's player (or its main content), so control
    // presses stay away from ad widgets elsewhere on the page.
    function _playerRegion() {
      var n = document.querySelector('video') ||
              document.querySelector('[class*="player" i], [id*="player" i]') ||
              document.querySelector('iframe[src]');
      if (!n) return document.querySelector('main, [role="main"]');
      for (var i = 0; i < 3 && n.parentElement && n.parentElement !== document.body; i++) n = n.parentElement;
      return n;
    }
    function pressPlayerControls(card) {
      var scope = card || _playerRegion();
      if (!scope) return;
      var sels = card ? _playerControlSelectors.concat(_cardLinkSelectors) : _playerControlSelectors;
      var queued = [];
      sels.forEach(function(sel) {
        try {
          scope.querySelectorAll(sel).forEach(function(el) {
            if (_pressedControls.has(el) || queued.indexOf(el) !== -1) return;
            // A source marking the stream "NO iOS" won't play here.
            var noIOS = false;
            for (var anc = el, i = 0; i < 6 && anc; i++, anc = anc.parentElement) {
              var t = (anc.textContent || '').toUpperCase().replace(/\s+/g, '');
              if (t.indexOf('NOIOS') !== -1 || t.indexOf('NO-IOS') !== -1) { noIOS = true; break; }
            }
            if (noIOS || _isGatedControl(el)) { _pressedControls.add(el); return; }
            queued.push(el);
          });
        } catch(e){}
      });
      // Staggered so one press can take effect before the next; each re-checks
      // the halt because playback may have started meanwhile.
      queued.forEach(function(el, i) {
        setTimeout(function() {
          if (_isWalkHalted() || _pressedControls.has(el) || !el.isConnected) return;
          _pressedControls.add(el);
          try { robustClick(el); } catch(e){}
        }, i * 2500);
      });
    }

    function scan() {
      document.querySelectorAll('video, source').forEach(function(el) {
        [el.src, el.currentSrc, el.getAttribute('src'), el.dataset && el.dataset.src].forEach(function(s) {
          if (s) report(s);
        });
      });
      // Nudge a paused player to start — only until playback has begun. After
      // that a pause is the user's (or a stall), and play() would fight them.
      if (!_isWalkHalted()) {
        document.querySelectorAll('video').forEach(function(v) {
          if (v.paused) v.play().catch(function(){});
        });
      }
      try { reportVideoPlayback(); } catch(e){}
      try { reportPlayerError(); } catch(e){}
      try { reportPlayerFrame(); } catch(e){}
      // v2.72: subframes (the many ad iframes these pages spawn) do ONLY the
      // cheap capture/playback essentials above. Everything below — inline-
      // script regex scans, cross-origin iframe harvest, full-DOM card
      // matching, control presses, and a getComputedStyle overlay hide — is
      // heavy and main-frame-only; running it per ad iframe accumulated into
      // a whole-app main-thread freeze.
      if (window.top !== window) return;
      // v2.62: stream is playing (this frame saw its own <video>, or native
      // set window.__sc_stopWalk after a video_playing/commit elsewhere) —
      // stop ALL walking/clicking/navigation so we don't disrupt playback.
      if (_isWalkHalted()) return;
      scanScripts();
      try { harvestIframes(); } catch(e){}
      try { probePageState(); } catch(e){}
      // One DOM pass each per scan: the detector's matching card (also feeds
      // the "Found on this page" strip), the slug anchor, and — when the
      // detector saw no "X vs Y" card — the token matcher's card.
      var pairCard = null, slugAnchor = null, card = null;
      try { pairCard = harvestDetectedCards(); } catch(e){}
      try { slugAnchor = findTargetByHrefSlug(); } catch(e){}
      try { card = pairCard ? findClickableAncestor(pairCard) : selectTargetGameElement(); } catch(e){}
      try { tryAdvance(slugAnchor, card); } catch(e){}
      try { detectAuthWall(); } catch(e){}
      try { detectDeadPage(); } catch(e){}
      if (Date.now() >= _navInFlightUntil) pressPlayerControls(card);

      try {
        // v2.72: narrowed from querySelectorAll('*'). getComputedStyle on
        // every element forces a synchronous style/layout flush per node — the
        // single biggest freeze contributor when run each scan. Limit to block
        // containers (where pop-over ad overlays live) and cap the count.
        var _ov = document.querySelectorAll('div,ins,aside,section');
        var _ovCap = Math.min(_ov.length, 400);
        for (var _i = 0; _i < _ovCap; _i++) {
          var _el = _ov[_i];
          var _s = window.getComputedStyle(_el);
          var _z = parseInt(_s.zIndex) || 0;
          if ((_s.position === 'fixed' || _s.position === 'absolute') && _z > 999) {
            _el.style.display = 'none';
          }
        }
      } catch(e){}
    }

    // v2.72: coalesce mutation storms. Live players and ad animations fire
    // DOM mutations many times/sec, in every frame; running the heavy scan()
    // synchronously per mutation flooded the main thread (via streamWalk
    // messages → @State churn + TraversalLog appends) and hung the WHOLE app
    // UI intermittently. Debounce to ≤1 scan / 600 ms, and drop attribute
    // observation — childList+subtree still catches new streams/iframes/cards;
    // attribute ticks (progress bars, timers) only cause churn.
    var _scanScheduled = false;
    function scheduleScan() {
      if (_scanScheduled) return;
      _scanScheduled = true;
      setTimeout(function() { _scanScheduled = false; try { scan(); } catch(e){} }, 600);
    }
    new MutationObserver(function(mutations) {
      scheduleScan();
      mutations.forEach(function(mut) {
        mut.addedNodes.forEach(function(node) {
          if (node.tagName === 'IFRAME') {
            var src = node.src || node.getAttribute('src') || '';
            if (src) {
              // v2.37: cross-origin iframe → drill-down candidate.
              // Same-origin (and non-iframe stream URLs from the
              // existing intercept paths) keep flowing through report().
              reportIframe(src, node);
              report(src);  // also fall through in case the src is itself a stream URL
            }
          }
          if (node.tagName === 'SCRIPT' && !node.src) {
            setTimeout(scanScripts, 200);
          }
        });
      });
    }).observe(document.documentElement || document, {childList: true, subtree: true});

    // v2.53: late scans cover SPA hydration that lands after the
    // existing 18 s schedule and doesn't trigger a MutationObserver
    // event the shim catches (Shadow DOM, framework batched commits,
    // route-change-only renders). Cheap insurance since each scan is
    // bounded.
    [100, 500, 1000, 2000, 3000, 5000, 8000, 12000, 18000,
     25000, 40000, 60000].forEach(function(t) {
      setTimeout(scan, t);
    });

    // v2.74: fixture-test hook. Only defined when a test harness sets
    // window.__sc_testHarness before this script runs — never on real
    // pages (sites could fingerprint it). nextHop() mirrors tryAdvance's
    // priority (free server → slug anchor → JS-routed URL) without navigating.
    if (window.__sc_testHarness === true && window.top === window) {
      window.__sc_debug = {
        slugLink: function() {
          var a = findTargetByHrefSlug();
          if (!a) return '';
          var h = a.getAttribute('href') || '';
          return _navHrefOK(h) ? _absURL(_effectiveHref(h)) : '';
        },
        routedURL: function() { var r = findRoutedGameURL(); return r ? _absURL(r) : ''; },
        nextHop: function() {
          if (_isPaywallPath(location.pathname)) return '';
          var f = _freeServerHref();
          if (f) return f;
          var s = window.__sc_debug.slugLink();
          if (s && s.split('#')[0] !== location.href.split('#')[0] && !_isServerTabOfCurrent(s)) return s;
          return window.__sc_debug.routedURL();
        },
        isShareLink: function(h) { return _isShareLink(h); },
        capturedURL: function(u) { return _capturedURL(u); },
        loadMore: function() {
          var el = _loadMoreForTarget();
          return el ? (el.getAttribute('aria-label') || el.textContent || '').trim() : '';
        },
        playerErrorText: function() { return _playerErrorText(); },
        drmReported: function() { return _drmReported; },
        premiumOnly: function() { return _isPremiumOnlyPage(); },
        navHrefOK: function(h) { return _navHrefOK(h); },
        isStreamURL: function(u) { return isStreamURL(u); }
      };
    }
  })();
