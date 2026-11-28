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
    public private(set) var mode: PlaybackMode = .embed
    public private(set) var currentVideoId: String?
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var playbackRate: Double = 1.0
    public private(set) var isMuted: Bool = false

    private var currentTitle: String = ""
    private var currentChannelName: String = ""
    private var pendingStartSeconds: TimeInterval = 0
    private var isEmbedShellReady = false

    @ObservationIgnored
    private var _webView: WKWebView?

    @ObservationIgnored
    private var remoteTargetsConfigured = false

    private static let safariUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/27.0 Safari/605.1.15"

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

        let fallbackScript = WKUserScript(
            source: Self.minimalFallbackUserScript,
            injectionTime: .atDocumentEnd,
            forMainFrameOnly: true
        )
        contentController.addUserScript(fallbackScript)

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        config.userContentController = contentController
        config.mediaTypesRequiringUserActionForPlayback = []
        config.allowsAirPlayForMediaPlayback = true
        config.preferences.isElementFullscreenEnabled = true

        let wv = WKWebView(frame: .zero, configuration: config)
        wv.customUserAgent = Self.safariUserAgent
        wv.navigationDelegate = self
        wv.allowsMagnification = false
        wv.wantsLayer = true
        wv.layer?.backgroundColor = NSColor.black.cgColor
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
        state = .loading
        mode = .embed
        updateNowPlayingInfo()

        let view = webView
        if isEmbedShellReady {
            let escaped = Self.jsEscaped(videoId)
            view.evaluateJavaScript("window.velaLoad('\(escaped)', \(Int(pendingStartSeconds)));") { [weak self] _, error in
                guard let self, error != nil else { return }
                Task { @MainActor in
                    self.loadEmbedShell(videoId: videoId, startSeconds: self.pendingStartSeconds)
                }
            }
        } else {
            loadEmbedShell(videoId: videoId, startSeconds: pendingStartSeconds)
        }
    }

    private func loadEmbedShell(videoId: String, startSeconds: TimeInterval) {
        isEmbedShellReady = false
        let html = Self.embedHTML(videoId: videoId, startSeconds: Int(startSeconds))
        let baseURL = URL(string: "https://www.youtube.com")!
        webView.loadHTMLString(html, baseURL: baseURL)
    }

    public func switchToMinimalFallback() {
        guard let videoId = currentVideoId else { return }
        mode = .minimalFallback
        isEmbedShellReady = false
        state = .loading

        var components = URLComponents(string: "https://www.youtube.com/watch")!
        var items = [URLQueryItem(name: "v", value: videoId)]
        let start = Int(currentTime > 1 ? currentTime : pendingStartSeconds)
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
        isEmbedShellReady = false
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
            if mode == .embed {
                isEmbedShellReady = true
            }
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

        case "error":
            guard let errorCode else { return }
            // 101 / 150: uploader disabled embedding. 153: embed configuration/referrer error.
            if (errorCode == 101 || errorCode == 150 || errorCode == 153) && mode == .embed {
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

        let host = url.host?.lowercased() ?? ""
        let isYouTubeHost = host == "www.youtube.com" || host == "youtube.com" || host == "m.youtube.com"
        if isYouTubeHost && (url.path == "/" || url.path == "/watch" || url.path.hasPrefix("/embed/")) {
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

    // MARK: - HTML & JS Payloads

    private static func jsEscaped(_ string: String) -> String {
        string
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func embedHTML(videoId: String, startSeconds: Int) -> String {
        let escapedID = jsEscaped(videoId)
        return """
        <!DOCTYPE html>
        <html>
        <head>
          <meta charset="utf-8">
          <meta name="referrer" content="strict-origin-when-cross-origin">
          <style>
            html, body {
              margin: 0;
              padding: 0;
              width: 100%;
              height: 100%;
              background: #000000;
              overflow: hidden;
            }
            #player {
              width: 100%;
              height: 100%;
            }
          </style>
        </head>
        <body>
          <div id="player"></div>
          <script src="https://www.youtube.com/iframe_api"></script>
          <script>
            var player = null;
            var currentId = '\(escapedID)';
            var initialStart = \(startSeconds);
            var ticker = null;

            function post(msg) {
              try {
                window.webkit.messageHandlers.velaPlayer.postMessage(msg);
              } catch (_) {}
            }

            function startTicker() {
              if (ticker) return;
              ticker = setInterval(function() {
                if (!player || typeof player.getPlayerState !== 'function') return;
                if (player.getPlayerState() === 1) {
                  post({
                    type: 'timeUpdate',
                    time: player.getCurrentTime() || 0,
                    duration: player.getDuration() || 0
                  });
                }
              }, 1000);
            }

            function onYouTubeIframeAPIReady() {
              player = new YT.Player('player', {
                videoId: currentId,
                host: 'https://www.youtube.com',
                playerVars: {
                  autoplay: 1,
                  enablejsapi: 1,
                  rel: 0,
                  modestbranding: 1,
                  playsinline: 1,
                  iv_load_policy: 3,
                  origin: 'https://www.youtube.com',
                  start: initialStart
                },
                events: {
                  onReady: function(event) {
                    startTicker();
                    post({
                      type: 'ready',
                      duration: event.target.getDuration() || 0,
                      rate: event.target.getPlaybackRate() || 1,
                      muted: event.target.isMuted ? event.target.isMuted() : false
                    });
                  },
                  onStateChange: function(event) {
                    post({
                      type: 'state',
                      state: event.data,
                      time: player.getCurrentTime ? (player.getCurrentTime() || 0) : 0,
                      duration: player.getDuration ? (player.getDuration() || 0) : 0
                    });
                  },
                  onError: function(event) {
                    post({ type: 'error', code: event.data });
                  }
                }
              });
            }

            window.velaLoad = function(videoId, startSec) {
              currentId = videoId;
              if (player && typeof player.loadVideoById === 'function') {
                player.loadVideoById({ videoId: videoId, startSeconds: startSec || 0 });
              }
            };

            window.velaPlay = function() {
              if (player && typeof player.playVideo === 'function') player.playVideo();
            };

            window.velaPause = function() {
              if (player && typeof player.pauseVideo === 'function') player.pauseVideo();
            };

            window.velaTogglePlay = function() {
              if (!player || typeof player.getPlayerState !== 'function') return;
              if (player.getPlayerState() === 1) player.pauseVideo();
              else player.playVideo();
            };

            window.velaSeek = function(sec) {
              if (player && typeof player.seekTo === 'function') player.seekTo(sec, true);
            };

            window.velaSeekBy = function(delta) {
              if (!player || typeof player.getCurrentTime !== 'function') return;
              var target = Math.max(0, (player.getCurrentTime() || 0) + delta);
              player.seekTo(target, true);
              post({ type: 'timeUpdate', time: target, duration: player.getDuration() || 0 });
            };

            window.velaSetRate = function(rate) {
              if (player && typeof player.setPlaybackRate === 'function') player.setPlaybackRate(rate);
            };

            window.velaToggleMute = function() {
              if (!player) return;
              if (player.isMuted && player.isMuted()) {
                player.unMute();
                post({ type: 'ready', muted: false });
              } else if (player.mute) {
                player.mute();
                post({ type: 'ready', muted: true });
              }
            };

            window.velaStop = function() {
              if (ticker) { clearInterval(ticker); ticker = null; }
              if (player && typeof player.stopVideo === 'function') player.stopVideo();
            };
          </script>
        </body>
        </html>
        """
    }

    private static let minimalFallbackUserScript = """
    (function() {
      if (!window.location.hostname.includes('youtube.com') || window.location.pathname !== '/watch') {
        return;
      }

      function post(msg) {
        try { window.webkit.messageHandlers.velaPlayer.postMessage(msg); } catch (_) {}
      }

      var style = document.createElement('style');
      style.id = 'vela-minimal-watch-style';
      style.textContent = `
        #masthead-container, #secondary, #below, ytd-mini-guide-renderer,
        tp-yt-app-drawer, #guide, ytd-merch-shelf-renderer, #chat, ytd-comments,
        .ytp-endscreen-content, .ytp-ce-element, .ytp-pause-overlay {
          display: none !important;
        }
        html, body, ytd-app {
          background: #000 !important;
          overflow: hidden !important;
        }
        ytd-watch-flexy, #primary, #primary-inner, #player,
        #player-container-outer, #player-container-inner, #player-container, #movie_player {
          position: fixed !important;
          inset: 0 !important;
          width: 100vw !important;
          height: 100vh !important;
          max-width: 100vw !important;
          max-height: 100vh !important;
          margin: 0 !important;
          padding: 0 !important;
          z-index: 99999 !important;
          background: #000 !important;
        }
        video.html5-main-video {
          width: 100% !important;
          height: 100% !important;
          object-fit: contain !important;
        }
      `;
      (document.head || document.documentElement).appendChild(style);

      function getVideo() {
        return document.querySelector('#movie_player video') || document.querySelector('video');
      }

      function attachVideoHooks() {
        var v = getVideo();
        if (!v || v.dataset.velaHooked) return;
        v.dataset.velaHooked = '1';

        post({ type: 'ready', duration: v.duration || 0, rate: v.playbackRate || 1, muted: v.muted });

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

        setInterval(function() {
          if (!v.paused) {
            post({ type: 'timeUpdate', time: v.currentTime || 0, duration: v.duration || 0 });
          }
        }, 1000);
      }

      window.velaPlay = function() { var v = getVideo(); if (v) v.play(); };
      window.velaPause = function() { var v = getVideo(); if (v) v.pause(); };
      window.velaTogglePlay = function() {
        var v = getVideo();
        if (!v) return;
        if (v.paused) v.play(); else v.pause();
      };
      window.velaSeek = function(sec) { var v = getVideo(); if (v) v.currentTime = sec; };
      window.velaSeekBy = function(delta) {
        var v = getVideo();
        if (v) v.currentTime = Math.max(0, (v.currentTime || 0) + delta);
      };
      window.velaSetRate = function(rate) { var v = getVideo(); if (v) v.playbackRate = rate; };
      window.velaToggleMute = function() { var v = getVideo(); if (v) v.muted = !v.muted; };
      window.velaStop = function() { var v = getVideo(); if (v) v.pause(); };

      var observer = new MutationObserver(attachVideoHooks);
      observer.observe(document.documentElement, { childList: true, subtree: true });
      attachVideoHooks();
    })();
    """
}
