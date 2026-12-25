import Foundation

public enum YouTubeAdBlockRules: Sendable {
    public static let ruleListIdentifier = "app.vela.youtube-adblock.v3"

    /// Declarative WebKit content-blocker rules scoped exclusively to YouTube hosts.
    /// Intentionally avoids hiding `#player-ads` (bait element) and avoids blocking
    /// `api/stats/watchtime`, `api/stats/playback`, `api/stats/atr`, or desktop `c=WEB`
    /// `googlevideo.com/initplayback?...oad=` stream priming requests.
    public static let contentRuleListJSON: String = #"""
    [
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*doubleclick\\.net/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*googlesyndication\\.com/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*googleadservices\\.com/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*adtrafficquality\\.google/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*2mdn\\.net/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*youtube(-nocookie)?\\.com/pagead/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*youtube(-nocookie)?\\.com/api/stats/ads",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*youtube(-nocookie)?\\.com/ptracking",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*youtube(-nocookie)?\\.com/get_midroll_",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*googlevideo\\.com/pagead/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*googlevideo\\.com/ptracking",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": { "type": "block" }
      },
      {
        "trigger": {
          "url-filter": "^https?://([a-z0-9-]+\\.)*youtube(-nocookie)?\\.com/",
          "if-domain": ["*youtube.com", "*youtube-nocookie.com"]
        },
        "action": {
          "type": "css-display-none",
          "selector": ".ytp-ad-overlay-container, .ytp-ad-overlay-slot, .ytp-ad-message-container, .ytp-ad-action-interstitial, .ytp-ad-text-overlay, .ytp-ad-image-overlay, .ytp-ad-progress-list, .ytp-featured-product, ytd-ad-slot-renderer, ytd-in-feed-ad-layout-renderer, ytd-banner-promo-renderer, ytd-enforcement-message-view-model, ytd-action-companion-ad-renderer, ytd-companion-slot-renderer"
        }
      }
    ]
    """#

    /// Runtime `.atDocumentStart` scriptlets mirroring uBlock Origin's active YouTube rules:
    /// `json-prune` for `ytInitialPlayerResponse`, `JSON.parse`, `fetch`, and `XHR`;
    /// `bkaEnforcementMessageViewModel` pruning; `onAbnormalityDetected` promise neutralization;
    /// iframe bypass protection; and SSAP / `.ad-showing` fallback skip.
    public static let adBlockUserScript: String = #"""
    (function() {
      'use strict';

      var allowedHosts = [
        'youtube.com',
        'www.youtube.com',
        'm.youtube.com',
        'youtube-nocookie.com',
        'www.youtube-nocookie.com'
      ];
      var host = '';
      var proto = '';
      try {
        host = (window.location && window.location.hostname ? window.location.hostname : '').toLowerCase();
        proto = (window.location && window.location.protocol ? window.location.protocol : '').toLowerCase();
      } catch (_) {}
      if (proto !== 'https:' || allowedHosts.indexOf(host) === -1) return;

      if (window.__velaAdBlockInstalled) {
        window.__velaAdBlockEnabled = true;
        return;
      }
      window.__velaAdBlockInstalled = true;
      window.__velaAdBlockEnabled = true;

      var adMarkers = [
        'adPlacements',
        'playerAds',
        'adSlots',
        'adBreakHeartbeatParams',
        'bkaEnforcementMessageViewModel',
        'enforcementMessageViewModel',
        'adSlotRenderer',
        'adClientParams'
      ];

      function needsAdCheck(text) {
        if (typeof text !== 'string' || text.length === 0) return false;
        for (var i = 0; i < adMarkers.length; i++) {
          if (text.indexOf(adMarkers[i]) !== -1) return true;
        }
        return false;
      }

      function shouldInterceptURL(urlString) {
        if (typeof urlString !== 'string' || urlString.length === 0) return false;
        return urlString.indexOf('/youtubei/v1/player') !== -1
          || urlString.indexOf('/youtubei/v1/get_watch') !== -1
          || urlString.indexOf('/youtubei/v1/next') !== -1
          || urlString.indexOf('/youtubei/v1/navigation/resolve_url') !== -1
          || urlString.indexOf('/watch?') !== -1
          || urlString.indexOf('/playlist?') !== -1;
      }

      function isEnforcementAction(item) {
        if (!item || typeof item !== 'object') return false;
        if (item.bkaEnforcementMessageViewModel || item.enforcementMessageViewModel) return true;
        var popup = item.openPopupAction && item.openPopupAction.popup;
        if (!popup || typeof popup !== 'object') return false;
        var dialog = popup.confirmDialogRenderer || popup.dismissibleDialogRenderer || popup.mealbarPromoRenderer;
        if (dialog && (dialog.bkaEnforcementMessageViewModel || dialog.enforcementMessageViewModel)) return true;
        if (popup.command && (popup.command.bkaEnforcementMessageViewModel || popup.command.enforcementMessageViewModel)) return true;
        return false;
      }

      function isAdReelEntry(entry) {
        try {
          return !!(entry
            && entry.command
            && entry.command.reelWatchEndpoint
            && entry.command.reelWatchEndpoint.adClientParams
            && entry.command.reelWatchEndpoint.adClientParams.isAd);
        } catch (_) {
          return false;
        }
      }

      var containerKeys = [
        'playerResponse',
        'response',
        'endpoint',
        'watchEndpoint',
        'unserializedPrefetchData',
        'auxiliaryUi',
        'messageRenderers',
        'itemSectionRenderer',
        'contents',
        'items',
        'continuationItems',
        'entries',
        'onResponseReceivedActions',
        'onResponseReceivedEndpoints'
      ];

      function safeDelete(obj, prop) {
        if (!obj || typeof obj !== 'object') return;
        try {
          if (prop in obj) {
            delete obj[prop];
          }
        } catch (_) {}
      }

      function pruneNode(node, seen, depth) {
        if (!node || typeof node !== 'object' || depth > 12) return node;
        if (seen.has(node)) return node;
        seen.add(node);

        if (Array.isArray(node)) {
          for (var i = node.length - 1; i >= 0; i--) {
            var elem = null;
            try { elem = node[i]; } catch (_) {}
            if (elem && typeof elem === 'object') {
              var shouldRemove = false;
              try {
                shouldRemove = !!(elem.adSlotRenderer || isAdReelEntry(elem) || isEnforcementAction(elem));
              } catch (_) {}
              if (shouldRemove) {
                try { node.splice(i, 1); } catch (_) {}
                continue;
              }
              pruneNode(elem, seen, depth + 1);
            }
          }
          return node;
        }

        safeDelete(node, 'adPlacements');
        safeDelete(node, 'playerAds');
        safeDelete(node, 'adSlots');
        safeDelete(node, 'adBreakHeartbeatParams');
        safeDelete(node, 'bkaEnforcementMessageViewModel');
        safeDelete(node, 'enforcementMessageViewModel');

        try {
          if (node.auxiliaryUi && typeof node.auxiliaryUi === 'object' && node.auxiliaryUi.messageRenderers && typeof node.auxiliaryUi.messageRenderers === 'object') {
            safeDelete(node.auxiliaryUi.messageRenderers, 'bkaEnforcementMessageViewModel');
            safeDelete(node.auxiliaryUi.messageRenderers, 'enforcementMessageViewModel');
          }
        } catch (_) {}
        try {
          if (node.messageRenderers && typeof node.messageRenderers === 'object') {
            safeDelete(node.messageRenderers, 'bkaEnforcementMessageViewModel');
            safeDelete(node.messageRenderers, 'enforcementMessageViewModel');
          }
        } catch (_) {}

        for (var k = 0; k < containerKeys.length; k++) {
          var key = containerKeys[k];
          try {
            if (Object.prototype.hasOwnProperty.call(node, key)) {
              var child = node[key];
              if (child && typeof child === 'object') {
                pruneNode(child, seen, depth + 1);
              }
            }
          } catch (_) {}
        }
        return node;
      }

      function pruneAdFields(root) {
        if (!root || typeof root !== 'object') return root;
        var seen = typeof WeakSet === 'function' ? new WeakSet() : { has: function() { return false; }, add: function() {} };
        return pruneNode(root, seen, 0);
      }

      // 1. Intercept window.ytInitialPlayerResponse
      try {
        var existingInitialResponse = window.ytInitialPlayerResponse;
        if (existingInitialResponse && typeof existingInitialResponse === 'object' && window.__velaAdBlockEnabled) {
          pruneAdFields(existingInitialResponse);
        }
        var storedInitialPlayerResponse = existingInitialResponse;
        var descriptor = Object.getOwnPropertyDescriptor(window, 'ytInitialPlayerResponse');
        if (!descriptor || descriptor.configurable) {
          Object.defineProperty(window, 'ytInitialPlayerResponse', {
            configurable: true,
            enumerable: true,
            get: function() {
              return storedInitialPlayerResponse;
            },
            set: function(value) {
              if (window.__velaAdBlockEnabled && value && typeof value === 'object') {
                pruneAdFields(value);
              }
              storedInitialPlayerResponse = value;
            }
          });
        }
      } catch (_) {}

      // 2. Wrap JSON.parse per window realm
      var origJSONParse = JSON.parse;
      function makePatchedJSONParse(targetWindow) {
        if (!targetWindow || !targetWindow.JSON || typeof targetWindow.JSON.parse !== 'function') return null;
        if (targetWindow.__velaJSONParsePatched && typeof targetWindow.__velaPatchedJSONParse === 'function') {
          return targetWindow.__velaPatchedJSONParse;
        }
        var targetOrigJSONParse = targetWindow.JSON.parse;
        var wrappedJSONParse = function(text, reviver) {
          var result = targetOrigJSONParse.apply(this, arguments);
          if (window.__velaAdBlockEnabled && typeof text === 'string' && needsAdCheck(text) && result && typeof result === 'object') {
            pruneAdFields(result);
          }
          return result;
        };
        try {
          targetWindow.__velaJSONParsePatched = true;
          targetWindow.__velaPatchedJSONParse = wrappedJSONParse;
        } catch (_) {}
        return wrappedJSONParse;
      }

      var patchedJSONParse = makePatchedJSONParse(window);
      if (patchedJSONParse) {
        try {
          JSON.parse = patchedJSONParse;
        } catch (_) {}
      }

      // 3. Wrap window.fetch responses on matching YouTube endpoints using per-window receiver binding
      function wrapResponseObject(response) {
        if (!response || typeof response !== 'object') return response;
        try {
          var origJson = typeof response.json === 'function' ? response.json : null;
          if (origJson) {
            Object.defineProperty(response, 'json', {
              configurable: true,
              writable: true,
              value: function() {
                return origJson.apply(this, arguments).then(function(parsed) {
                  if (window.__velaAdBlockEnabled && parsed && typeof parsed === 'object') {
                    pruneAdFields(parsed);
                  }
                  return parsed;
                });
              }
            });
          }
          var origText = typeof response.text === 'function' ? response.text : null;
          if (origText) {
            Object.defineProperty(response, 'text', {
              configurable: true,
              writable: true,
              value: function() {
                return origText.apply(this, arguments).then(function(rawText) {
                  if (!window.__velaAdBlockEnabled || !needsAdCheck(rawText)) return rawText;
                  var trimmed = rawText.trimStart ? rawText.trimStart() : rawText;
                  var ch = trimmed.charCodeAt(0);
                  if (ch !== 123 && ch !== 91) return rawText;
                  try {
                    var parsed = origJSONParse(rawText);
                    if (parsed && typeof parsed === 'object') {
                      pruneAdFields(parsed);
                      return JSON.stringify(parsed);
                    }
                  } catch (_) {}
                  return rawText;
                });
              }
            });
          }
          var origClone = typeof response.clone === 'function' ? response.clone : null;
          if (origClone) {
            Object.defineProperty(response, 'clone', {
              configurable: true,
              writable: true,
              value: function() {
                return wrapResponseObject(origClone.apply(this, arguments));
              }
            });
          }
        } catch (_) {}
        return response;
      }

      function makePatchedFetch(targetWindow) {
        if (!targetWindow || typeof targetWindow.fetch !== 'function') return null;
        if (targetWindow.__velaFetchPatched && targetWindow.__velaPatchedFetch) {
          return targetWindow.__velaPatchedFetch;
        }
        var rawFetch = targetWindow.fetch;
        var wrappedFetch = function(input, init) {
          var reqURL = '';
          try {
            if (typeof input === 'string') reqURL = input;
            else if (input && typeof input.url === 'string') reqURL = input.url;
          } catch (_) {}

          var promise = rawFetch.apply(targetWindow, arguments);
          if (!window.__velaAdBlockEnabled) return promise;

          return promise.then(function(response) {
            if (!window.__velaAdBlockEnabled || !response) return response;
            var effectiveURL = response.url || reqURL;
            if (shouldInterceptURL(effectiveURL) || shouldInterceptURL(reqURL)) {
              return wrapResponseObject(response);
            }
            return response;
          });
        };
        try {
          targetWindow.__velaFetchPatched = true;
          targetWindow.__velaPatchedFetch = wrappedFetch;
        } catch (_) {}
        return wrappedFetch;
      }

      var patchedFetch = makePatchedFetch(window);
      if (patchedFetch) {
        try {
          window.fetch = patchedFetch;
        } catch (_) {}
      }

      // 4. Wrap XMLHttpRequest for matching YouTube endpoints
      if (typeof XMLHttpRequest !== 'undefined' && XMLHttpRequest.prototype) {
        try {
          var xhrURLs = typeof WeakMap === 'function' ? new WeakMap() : null;
          var origXHROpen = XMLHttpRequest.prototype.open;
          XMLHttpRequest.prototype.open = function(method, url) {
            if (xhrURLs) {
              try {
                xhrURLs.set(this, String(url || ''));
              } catch (_) {}
            }
            return origXHROpen.apply(this, arguments);
          };

          var origResponseTextDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'responseText');
          if (origResponseTextDesc && origResponseTextDesc.get && origResponseTextDesc.configurable) {
            var cachedXHRTexts = typeof WeakMap === 'function' ? new WeakMap() : null;
            Object.defineProperty(XMLHttpRequest.prototype, 'responseText', {
              configurable: true,
              get: function() {
                var rawText = origResponseTextDesc.get.call(this);
                if (!window.__velaAdBlockEnabled || !xhrURLs || !shouldInterceptURL(xhrURLs.get(this)) || !needsAdCheck(rawText)) {
                  return rawText;
                }
                if (cachedXHRTexts) {
                  var cached = cachedXHRTexts.get(this);
                  if (cached && cached.raw === rawText) return cached.pruned;
                }
                try {
                  var parsed = origJSONParse(rawText);
                  if (parsed && typeof parsed === 'object') {
                    pruneAdFields(parsed);
                    var pruned = JSON.stringify(parsed);
                    if (cachedXHRTexts) cachedXHRTexts.set(this, { raw: rawText, pruned: pruned });
                    return pruned;
                  }
                } catch (_) {}
                return rawText;
              }
            });
          }

          var origResponseDesc = Object.getOwnPropertyDescriptor(XMLHttpRequest.prototype, 'response');
          if (origResponseDesc && origResponseDesc.get && origResponseDesc.configurable) {
            var cachedXHRResponses = typeof WeakMap === 'function' ? new WeakMap() : null;
            var prunedXHRResponseObjects = typeof WeakSet === 'function' ? new WeakSet() : null;
            Object.defineProperty(XMLHttpRequest.prototype, 'response', {
              configurable: true,
              get: function() {
                var val = origResponseDesc.get.call(this);
                if (!window.__velaAdBlockEnabled || !xhrURLs || !shouldInterceptURL(xhrURLs.get(this))) {
                  return val;
                }
                if (typeof val === 'string') {
                  if (!needsAdCheck(val)) return val;
                  if (cachedXHRResponses) {
                    var cached = cachedXHRResponses.get(this);
                    if (cached && cached.raw === val) return cached.pruned;
                  }
                  try {
                    var parsedStr = origJSONParse(val);
                    if (parsedStr && typeof parsedStr === 'object') {
                      pruneAdFields(parsedStr);
                      var prunedStr = JSON.stringify(parsedStr);
                      if (cachedXHRResponses) cachedXHRResponses.set(this, { raw: val, pruned: prunedStr });
                      return prunedStr;
                    }
                  } catch (_) {}
                  return val;
                }
                if (val && typeof val === 'object' && this.responseType === 'json') {
                  if (!prunedXHRResponseObjects || !prunedXHRResponseObjects.has(val)) {
                    pruneAdFields(val);
                    if (prunedXHRResponseObjects) {
                      try { prunedXHRResponseObjects.add(val); } catch (_) {}
                    }
                  }
                }
                return val;
              }
            });
          }
        } catch (_) {}
      }

      // 5. Propagate patches into dynamically created blank/same-origin iframes (anti-bypass)
      if (typeof Node !== 'undefined' && Node.prototype && typeof Node.prototype.appendChild === 'function') {
        try {
          var origAppendChild = Node.prototype.appendChild;
          Node.prototype.appendChild = function(child) {
            var appended = origAppendChild.apply(this, arguments);
            if (!window.__velaAdBlockEnabled) return appended;
            try {
              if (child && child.tagName === 'IFRAME' && child.contentWindow) {
                var cw = child.contentWindow;
                var iframeJSONParse = makePatchedJSONParse(cw);
                if (iframeJSONParse) cw.JSON.parse = iframeJSONParse;
                var iframeFetch = makePatchedFetch(cw);
                if (iframeFetch) cw.fetch = iframeFetch;
              }
            } catch (_) {}
            return appended;
          };
        } catch (_) {}
      }

      // 6. Neutralize anti-adblock onAbnormalityDetected Promise callbacks (WeakMap-memoized, no Proxy overhead)
      if (typeof Promise !== 'undefined' && Promise.prototype && typeof Promise.prototype.then === 'function') {
        try {
          var origPromiseThen = Promise.prototype.then;
          var origFnToString = Function.prototype.toString;
          var abnormalityCbCache = typeof WeakMap === 'function' ? new WeakMap() : null;
          var noopCallback = function() {};

          function isAbnormalityCallback(fn) {
            if (abnormalityCbCache) {
              var cached = abnormalityCbCache.get(fn);
              if (cached !== undefined) return cached;
            }
            var matched = false;
            try {
              matched = origFnToString.call(fn).indexOf('onAbnormalityDetected') !== -1;
            } catch (_) {}
            if (abnormalityCbCache) {
              try { abnormalityCbCache.set(fn, matched); } catch (_) {}
            }
            return matched;
          }

          Promise.prototype.then = function(onFulfilled, onRejected) {
            if (window.__velaAdBlockEnabled && typeof onFulfilled === 'function' && isAbnormalityCallback(onFulfilled)) {
              return origPromiseThen.call(this, noopCallback, onRejected);
            }
            return origPromiseThen.call(this, onFulfilled, onRejected);
          };
        } catch (_) {}
      }

      // 7. Fallback skipper for SSAP / in-stream ads & anti-adblock enforcement dialog cleanup
      if (typeof document !== 'undefined') {
        var preAdState = null;

        function restorePreAdState(player, video) {
          if (!preAdState) return;
          var state = preAdState;
          preAdState = null;
          try {
            if (player) {
              if (state.muted) {
                if (typeof player.mute === 'function') player.mute();
              } else {
                if (typeof player.unMute === 'function') player.unMute();
              }
              if (state.rate > 0 && isFinite(state.rate) && typeof player.setPlaybackRate === 'function') {
                player.setPlaybackRate(state.rate);
              }
            }
            if (video) {
              video.muted = state.muted;
              if (state.rate > 0 && isFinite(state.rate)) {
                video.playbackRate = state.rate;
              }
              if (!state.wasPaused
                  && !window.__velaExplicitlyPaused
                  && !window.__velaPageSuperseded
                  && video.paused
                  && !video.ended) {
                var playResult = video.play();
                if (playResult && typeof playResult.catch === 'function') {
                  playResult.catch(function() {});
                }
              }
            }
          } catch (_) {}
        }

        function handleActiveAdFallback() {
          if (window.__velaPageSuperseded) {
            preAdState = null;
            return;
          }
          if (!window.__velaAdBlockEnabled) {
            if (preAdState) {
              var currentPlayer = document.getElementById('movie_player');
              var currentVideo = currentPlayer
                ? (currentPlayer.querySelector('video.html5-main-video') || currentPlayer.querySelector('video'))
                : null;
              restorePreAdState(currentPlayer, currentVideo);
            }
            return;
          }

          try {
            var enforcementNodes = document.querySelectorAll('ytd-enforcement-message-view-model');
            for (var e = 0; e < enforcementNodes.length; e++) {
              var dialog = enforcementNodes[e].closest('tp-yt-paper-dialog');
              if (dialog && dialog.parentNode) {
                dialog.parentNode.removeChild(dialog);
              } else if (enforcementNodes[e].parentNode) {
                enforcementNodes[e].parentNode.removeChild(enforcementNodes[e]);
              }
              var backdrop = document.querySelector('tp-yt-iron-overlay-backdrop');
              if (backdrop && backdrop.parentNode) {
                backdrop.parentNode.removeChild(backdrop);
              }
            }
          } catch (_) {}

          var player = document.getElementById('movie_player');
          if (!player) return;

          var isSSAP = false;
          try {
            var stats = typeof player.getStatsForNerds === 'function' ? player.getStatsForNerds() : null;
            if (stats && typeof stats.debug_info === 'string' && stats.debug_info.indexOf('SSAP, AD') === 0) {
              isSSAP = true;
            }
          } catch (_) {}

          if (isSSAP) {
            try {
              var progress = typeof player.getProgressState === 'function' ? player.getProgressState() : null;
              if (progress && progress.duration > 0 && typeof player.seekTo === 'function') {
                player.seekTo(progress.duration, true);
              }
            } catch (_) {}
          }

          var isAdClass = player.classList
            && (player.classList.contains('ad-showing') || player.classList.contains('ad-interrupting'));
          var video = player.querySelector('video.html5-main-video') || player.querySelector('video');

          if (isAdClass || isSSAP) {
            if (video && !preAdState) {
              var capturedMuted = !!video.muted;
              try {
                if (typeof player.isMuted === 'function') {
                  capturedMuted = !!player.isMuted();
                }
              } catch (_) {}
              var capturedRate = (video.playbackRate > 0 && isFinite(video.playbackRate)) ? video.playbackRate : 1.0;
              try {
                if (typeof player.getPlaybackRate === 'function') {
                  var pr = player.getPlaybackRate();
                  if (typeof pr === 'number' && isFinite(pr) && pr > 0) {
                    capturedRate = pr;
                  }
                }
              } catch (_) {}
              var playerState = null;
              try {
                if (typeof player.getPlayerState === 'function') {
                  playerState = player.getPlayerState();
                }
              } catch (_) {}
              var isPreRollLoading = video.currentTime === 0 && !window.__velaExplicitlyPaused && playerState !== 2;
              preAdState = {
                muted: capturedMuted,
                rate: capturedRate,
                wasPaused: !!window.__velaExplicitlyPaused || (!isPreRollLoading && !!video.paused)
              };
            }
            if (video) {
              try {
                if (typeof player.mute === 'function') player.mute();
              } catch (_) {}
              if (!video.muted) {
                try { video.muted = true; } catch (_) {}
              }
              if (!isSSAP) {
                if (isFinite(video.duration) && video.duration > 0 && video.currentTime < video.duration - 0.15) {
                  try {
                    video.currentTime = video.duration;
                  } catch (_) {}
                } else if (video.playbackRate < 8) {
                  try {
                    video.playbackRate = 16;
                  } catch (_) {}
                }
              }
            }

            var skipSelectors = [
              '.ytp-skip-ad-button',
              '.ytp-ad-skip-button',
              '.ytp-ad-skip-button-modern',
              '.ytp-ad-skip-button-slot button'
            ];
            for (var s = 0; s < skipSelectors.length; s++) {
              var skipBtn = document.querySelector(skipSelectors[s]);
              if (skipBtn && typeof skipBtn.click === 'function') {
                try {
                  skipBtn.click();
                } catch (_) {}
              }
            }
          } else if (preAdState && video) {
            restorePreAdState(player, video);
          }
        }

        function startFallbackObserver() {
          handleActiveAdFallback();
          if (typeof MutationObserver === 'function' && document.documentElement) {
            var adObserver = new MutationObserver(handleActiveAdFallback);
            adObserver.observe(document.documentElement, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['class']
            });
          }
          setInterval(handleActiveAdFallback, 250);
        }

        if (document.readyState === 'loading') {
          document.addEventListener('DOMContentLoaded', startFallbackObserver, { once: true });
        } else {
          startFallbackObserver();
        }
      }
    })();
    """#
}
