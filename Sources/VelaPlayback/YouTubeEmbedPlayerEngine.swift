import AppKit
import Foundation
import MediaPlayer
import Observation
import WebKit

private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    weak var delegate: WKScriptMessageHandler?

    init(delegate: WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

@MainActor
@Observable
public final class YouTubeEmbedPlayerEngine: NSObject, VideoPlaybackEngine, WKScriptMessageHandler, WKNavigationDelegate {
    public private(set) var state: PlaybackState = .idle
    public private(set) var mode: PlaybackMode = .minimalFallback
    public private(set) var currentVideoId: String?
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var playbackRate: Double = 1.0
    public private(set) var isMuted: Bool = false

    private var currentTitle: String = ""
    private var currentChannelName: String = ""
    private var pendingStartSeconds: TimeInterval = 0
    private var didAutoFallbackForCurrentVideo = false

    @ObservationIgnored
    private var _webView: WKWebView?

    @ObservationIgnored
    private var remoteTargetsConfigured = false

    public var webView: WKWebView {
        if let existing = _webView {
            return existing
        }
        let created = createReusableWebView()
        _webView = created
        return created
    }

    public override init() {
        super.init()
    }

    private func createReusableWebView() -> WKWebView {
        let contentController = WKUserContentController()
        let weakHandler = WeakScriptMessageHandler(delegate: self)
        contentController.add(weakHandler, name: "velaPlayer")

        let earlyStyleScript = WKUserScript(
            source: Self.earlyStyleUserScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
        contentController.addUserScript(earlyStyleScript)

        let bridgeScript = WKUserScript(
            source: Self.playerBridgeUserScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(bridgeScript)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = contentController
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.preferences.isElementFullscreenEnabled = true
        config.applicationNameForUserAgent = "Version/27.0 Safari/605.1.15"

        let wv = WKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 540), configuration: config)
        wv.navigationDelegate = self
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .black
        return wv
    }

    // MARK: - Playback Controls

    public func load(videoId: String, title: String, channelName: String, startSeconds: TimeInterval = 0) {
        configureRemoteCommandCenterIfNeeded()

        if currentVideoId == videoId, state == .playing || state == .paused || state == .buffering {
            if startSeconds > 0 {
                seek(to: startSeconds)
            }
            return
        }

        currentVideoId = videoId
        currentTitle = title
        currentChannelName = channelName
        pendingStartSeconds = max(0, startSeconds)
        currentTime = pendingStartSeconds
        duration = 0
        playbackRate = 1.0
        didAutoFallbackForCurrentVideo = false
        state = .loading
        mode = .minimalFallback
        updateNowPlayingInfo()

        loadDirectWatchRequest(videoId: videoId, startSeconds: pendingStartSeconds)
    }

    private func loadDirectWatchRequest(videoId: String, startSeconds: TimeInterval) {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        var items = [URLQueryItem(name: "v", value: videoId)]
        let start = Int(startSeconds)
        if start > 0 {
            items.append(URLQueryItem(name: "t", value: "\(start)s"))
        }
        components.queryItems = items

        if let url = components.url {
            var request = URLRequest(url: url)
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            webView.load(request)
        }
    }

    private func loadEmbedRequest(videoId: String, startSeconds: TimeInterval) {
        var components = URLComponents(string: "https://www.youtube.com/embed/\(videoId)")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "autoplay", value: "1"),
            URLQueryItem(name: "rel", value: "0"),
            URLQueryItem(name: "playsinline", value: "1"),
            URLQueryItem(name: "iv_load_policy", value: "3")
        ]
        let start = Int(startSeconds)
        if start > 0 {
            items.append(URLQueryItem(name: "start", value: "\(start)"))
        }
        components.queryItems = items

        if let url = components.url {
            var request = URLRequest(url: url)
            request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
            webView.load(request)
        }
    }

    public func switchToEmbedMode() {
        guard let videoId = currentVideoId else { return }
        mode = .embed
        state = .loading
        let start = currentTime > 1 ? currentTime : pendingStartSeconds
        loadEmbedRequest(videoId: videoId, startSeconds: start)
    }

    public func switchToMinimalFallback() {
        guard let videoId = currentVideoId else { return }
        mode = .minimalFallback
        state = .loading
        let start = currentTime > 1 ? currentTime : pendingStartSeconds
        loadDirectWatchRequest(videoId: videoId, startSeconds: start)
    }

    public func play() {
        runJS("window.velaPlay && window.velaPlay();")
    }

    public func pause() {
        runJS("window.velaPause && window.velaPause();")
    }

    public func togglePlayPause() {
        runJS("window.velaTogglePlay && window.velaTogglePlay();")
    }

    public func seek(to seconds: TimeInterval) {
        let clamped = max(0, seconds)
        currentTime = clamped
        runJS("window.velaSeek && window.velaSeek(\(clamped));")
        updateNowPlayingInfo()
    }

    public func seekBy(_ delta: TimeInterval) {
        runJS("window.velaSeekBy && window.velaSeekBy(\(delta));")
    }

    public func setPlaybackRate(_ rate: Double) {
        playbackRate = rate
        runJS("window.velaSetRate && window.velaSetRate(\(rate));")
        updateNowPlayingInfo()
    }

    public func toggleMute() {
        isMuted.toggle()
        runJS("window.velaToggleMute && window.velaToggleMute();")
    }

    public func stop() {
        currentVideoId = nil
        currentTitle = ""
        currentChannelName = ""
        currentTime = 0
        duration = 0
        state = .idle
        didAutoFallbackForCurrentVideo = false
        clearNowPlayingInfo()

        if let wv = _webView {
            wv.evaluateJavaScript("window.velaStop && window.velaStop();", completionHandler: nil)
            wv.load(URLRequest(url: URL(string: "about:blank")!))
        }
    }

    private func runJS(_ script: String) {
        _webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard let payload = message.body as? [String: Any],
              let type = payload["type"] as? String else {
            return
        }
        let durationVal = (payload["duration"] as? NSNumber)?.doubleValue
        let timeVal = (payload["time"] as? NSNumber)?.doubleValue
        let stateCode = (payload["state"] as? NSNumber)?.intValue
        let errorCode = (payload["code"] as? NSNumber)?.intValue
        let mutedVal = (payload["muted"] as? NSNumber)?.boolValue
        let rateVal = (payload["rate"] as? NSNumber)?.doubleValue

        handlePlayerEvent(
            type: type,
            duration: durationVal,
            time: timeVal,
            stateCode: stateCode,
            errorCode: errorCode,
            muted: mutedVal,
            rate: rateVal
        )
    }

    private func handlePlayerEvent(
        type: String,
        duration: Double?,
        time: Double?,
        stateCode: Int?,
        errorCode: Int?,
        muted: Bool?,
        rate: Double?
    ) {
        if let duration, duration > 0 {
            self.duration = duration
        }
        if let time, time >= 0 {
            self.currentTime = time
        }
        if let muted {
            self.isMuted = muted
        }
        if let rate, rate > 0 {
            self.playbackRate = rate
        }

        switch type {
        case "ready":
            updateNowPlayingInfo()

        case "timeUpdate":
            updateNowPlayingInfo()

        case "state":
            guard let stateCode else { return }
            switch stateCode {
            case 1:
                state = .playing
            case 2:
                state = .paused
            case 3:
                state = .buffering
            case 0:
                state = .ended
            case -1, 5:
                if state == .idle {
                    state = .loading
                }
            default:
                break
            }
            updateNowPlayingInfo()

        case "embedBlocked":
            if mode == .embed && !didAutoFallbackForCurrentVideo {
                didAutoFallbackForCurrentVideo = true
                switchToMinimalFallback()
            }

        case "error":
            guard let errorCode else { return }
            if (errorCode == 101 || errorCode == 150 || errorCode == 153),
               mode == .embed,
               !didAutoFallbackForCurrentVideo {
                didAutoFallbackForCurrentVideo = true
                switchToMinimalFallback()
            } else {
                state = .error("Код ошибки плеера: \(errorCode)")
            }

        default:
            break
        }
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        if navigationAction.targetFrame?.isMainFrame == false {
            decisionHandler(.allow)
            return
        }

        guard let url = navigationAction.request.url else {
            decisionHandler(.cancel)
            return
        }

        if url.absoluteString == "about:blank" {
            decisionHandler(.allow)
            return
        }

        if navigationAction.navigationType == .linkActivated {
            NSWorkspace.shared.open(url)
            decisionHandler(.cancel)
            return
        }

        decisionHandler(.allow)
    }

    // MARK: - Media Keys & Now Playing

    private func configureRemoteCommandCenterIfNeeded() {
        guard !remoteTargetsConfigured else { return }
        remoteTargetsConfigured = true

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = posEvent.positionTime
            Task { @MainActor [weak self] in self?.seek(to: target) }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard currentVideoId != nil else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentTitle,
            MPMediaItemPropertyArtist: currentChannelName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPNowPlayingInfoPropertyPlaybackRate: state == .playing ? playbackRate : 0.0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func clearNowPlayingInfo() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Player Isolation & Bridge Scripts

    private static let sharedPlayerCSS = """
    (function() {
      var host = window.location.hostname.toLowerCase();
      if (!host.includes('youtube.com')) return null;
      var path = window.location.pathname;
      if (path.startsWith('/embed/')) {
        return `
          html, body {
            margin: 0 !important;
            padding: 0 !important;
            background: #000 !important;
            overflow: hidden !important;
          }
          .ytp-pause-overlay,
          .ytp-endscreen-content,
          .ytp-ce-element,
          .ytp-cards-teaser,
          .ytp-show-cards-title,
          .ytp-impression-link {
            display: none !important;
          }
        `;
      }
      if (path === '/watch') {
        return `
          #masthead-container, #secondary, #below, ytd-mini-guide-renderer,
          tp-yt-app-drawer, #guide, ytd-merch-shelf-renderer, #chat, ytd-comments,
          ytd-watch-next-secondary-results-renderer,
          .ytp-endscreen-content, .ytp-ce-element, .ytp-pause-overlay,
          .ytp-autonav-endscreen-countdown-overlay, .ytp-miniplayer-button, .ytp-size-button {
            display: none !important;
          }
          html, body, ytd-app {
            background: #000 !important;
            margin: 0 !important;
            padding: 0 !important;
            overflow: hidden !important;
          }
          #movie_player {
            position: fixed !important;
            top: 0 !important;
            left: 0 !important;
            width: 100vw !important;
            height: 100vh !important;
            max-width: 100vw !important;
            max-height: 100vh !important;
            z-index: 2147483647 !important;
            background: #000 !important;
          }
          #movie_player .html5-video-container {
            position: absolute !important;
            top: 0 !important;
            left: 0 !important;
            width: 100% !important;
            height: 100% !important;
          }
          #movie_player video.html5-main-video {
            position: absolute !important;
            top: 0 !important;
            left: 0 !important;
            width: 100% !important;
            height: 100% !important;
            object-fit: contain !important;
          }
        `;
      }
      return null;
    })()
    """

    private static let earlyStyleUserScript = """
    (function() {
      var css = \(sharedPlayerCSS);
      if (!css) return;

      function ensureStyle() {
        if (document.getElementById('vela-player-style')) return true;
        var target = document.head || document.documentElement;
        if (!target) return false;
        var style = document.createElement('style');
        style.id = 'vela-player-style';
        style.textContent = css;
        target.appendChild(style);
        return true;
      }

      if (!ensureStyle()) {
        document.addEventListener('readystatechange', ensureStyle);
        document.addEventListener('DOMContentLoaded', ensureStyle);
      }
    })();
    """

    private static let playerBridgeUserScript = """
    (function() {
      var host = window.location.hostname.toLowerCase();
      if (!host.includes('youtube.com')) return;

      var path = window.location.pathname;
      var isEmbed = path.startsWith('/embed/');
      var isWatch = (path === '/watch');
      if (!isEmbed && !isWatch) return;

      function post(msg) {
        try { window.webkit.messageHandlers.velaPlayer.postMessage(msg); } catch (_) {}
      }

      if (!document.getElementById('vela-player-style')) {
        var css = \(sharedPlayerCSS);
        var target = document.head || document.documentElement;
        if (css && target) {
          var style = document.createElement('style');
          style.id = 'vela-player-style';
          style.textContent = css;
          target.appendChild(style);
        }
      }

      function getPlayer() {
        return document.getElementById('movie_player');
      }

      function getVideo() {
        return document.querySelector('#movie_player video') || document.querySelector('video');
      }

      var embedBlockedSent = false;
      function checkEmbedError() {
        if (!isEmbed || embedBlockedSent) return;
        var err = document.querySelector('.ytp-error .ytp-error-content-wrap');
        var hasOverlayErr = err && err.offsetParent !== null && (err.textContent || '').trim().length > 0;
        var bodyText = (document.body && document.body.innerText) || '';
        var hasErrorCode = bodyText.includes('Error code:');
        if (hasOverlayErr || hasErrorCode) {
          embedBlockedSent = true;
          post({ type: 'embedBlocked' });
        }
      }

      var timeIntervalStarted = false;
      function attachVideoHooks() {
        checkEmbedError();

        var v = getVideo();
        if (!v || v.dataset.velaHooked) return;
        v.dataset.velaHooked = '1';

        if (isWatch) {
          window.dispatchEvent(new Event('resize'));
          setTimeout(function() {
            window.dispatchEvent(new Event('resize'));
          }, 350);
          if (v.paused && !v.ended && v.currentTime < 0.5 && !v.dataset.velaAutoplayed) {
            v.dataset.velaAutoplayed = '1';
            v.play().catch(function() {});
          }
        }

        post({
          type: 'ready',
          duration: v.duration || 0,
          rate: v.playbackRate || 1,
          muted: !!v.muted
        });
        if (!v.paused) {
          post({ type: 'state', state: 1, time: v.currentTime || 0, duration: v.duration || 0 });
        }

        v.addEventListener('play', function() {
          post({ type: 'state', state: 1, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('pause', function() {
          post({ type: 'state', state: 2, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('waiting', function() {
          post({ type: 'state', state: 3, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('ended', function() {
          post({ type: 'state', state: 0, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('ratechange', function() {
          post({ type: 'ready', rate: v.playbackRate || 1, muted: !!v.muted, duration: v.duration || 0 });
        });
        v.addEventListener('volumechange', function() {
          post({ type: 'ready', muted: !!v.muted, duration: v.duration || 0 });
        });

        if (!timeIntervalStarted) {
          timeIntervalStarted = true;
          setInterval(function() {
            var vid = getVideo();
            if (vid && !vid.paused) {
              post({ type: 'timeUpdate', time: vid.currentTime || 0, duration: vid.duration || 0 });
            }
          }, 1000);
        }
      }

      window.velaPlay = function() {
        var p = getPlayer();
        if (p && typeof p.playVideo === 'function') { p.playVideo(); return; }
        var v = getVideo();
        if (v) v.play();
      };

      window.velaPause = function() {
        var p = getPlayer();
        if (p && typeof p.pauseVideo === 'function') { p.pauseVideo(); return; }
        var v = getVideo();
        if (v) v.pause();
      };

      window.velaTogglePlay = function() {
        var v = getVideo();
        if (!v) return;
        if (v.paused) window.velaPlay();
        else window.velaPause();
      };

      window.velaSeek = function(sec) {
        var p = getPlayer();
        if (p && typeof p.seekTo === 'function') { p.seekTo(sec, true); return; }
        var v = getVideo();
        if (v) v.currentTime = sec;
      };

      window.velaSeekBy = function(delta) {
        var v = getVideo();
        if (!v) return;
        var target = Math.max(0, (v.currentTime || 0) + delta);
        window.velaSeek(target);
        post({ type: 'timeUpdate', time: target, duration: v.duration || 0 });
      };

      window.velaSetRate = function(rate) {
        var p = getPlayer();
        if (p && typeof p.setPlaybackRate === 'function') p.setPlaybackRate(rate);
        var v = getVideo();
        if (v) v.playbackRate = rate;
      };

      window.velaToggleMute = function() {
        var p = getPlayer();
        var v = getVideo();
        if (p && typeof p.isMuted === 'function' && typeof p.mute === 'function' && typeof p.unMute === 'function') {
          if (p.isMuted()) { p.unMute(); post({ type: 'ready', muted: false }); }
          else { p.mute(); post({ type: 'ready', muted: true }); }
          return;
        }
        if (v) {
          v.muted = !v.muted;
          post({ type: 'ready', muted: !!v.muted });
        }
      };

      window.velaStop = function() {
        var v = getVideo();
        if (v) v.pause();
      };

      var observer = new MutationObserver(attachVideoHooks);
      observer.observe(document.documentElement, { childList: true, subtree: true, attributes: true });
      attachVideoHooks();
    })();
    """
}
