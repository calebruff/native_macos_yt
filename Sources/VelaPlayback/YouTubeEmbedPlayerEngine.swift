import AppKit
import Foundation
import MediaPlayer
import Observation
import VelaCore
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
    public private(set) var currentTitle: String = ""
    public private(set) var currentChannelName: String = ""
    public private(set) var currentTime: TimeInterval = 0
    public private(set) var duration: TimeInterval = 0
    public private(set) var playbackRate: Double = 1.0
    public private(set) var isMuted: Bool = false
    public private(set) var isPictureInPictureActive = false

    public var onRestoreFromPictureInPicture: (@MainActor () -> Void)?
    public var onPictureInPictureClosed: (@MainActor () -> Void)?
    public var onWebViewNavigationDidFinish: (@MainActor () -> Void)?
    public var onActiveVideoChanged: (@MainActor (_ videoId: String, _ title: String, _ channelName: String) -> Void)?

    private var pendingStartSeconds: TimeInterval = 0
    private var pendingPlaybackRate: Double = 1.0
    private var pendingMuted: Bool = false
    private var hasAppliedPendingSessionSettings = true
    private var didAutoFallbackForCurrentVideo = false

    @ObservationIgnored
    private var _webView: PlayerWKWebView?

    @ObservationIgnored
    private var remoteTargetsConfigured = false

    @ObservationIgnored
    private lazy var pipController = PictureInPictureWindowController()

    public var webView: WKWebView {
        playerWebView
    }

    private var playerWebView: PlayerWKWebView {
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

    private func createReusableWebView() -> PlayerWKWebView {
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
        config.applicationNameForUserAgent = BrowserUserAgent.safariApplicationName()

        let wv = PlayerWKWebView(frame: NSRect(x: 0, y: 0, width: 960, height: 540), configuration: config)
        wv.navigationDelegate = self
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .black
        return wv
    }

    // MARK: - Playback Controls

    public func load(videoId: String, title: String, channelName: String, startSeconds: TimeInterval = 0) {
        load(
            videoId: videoId,
            title: title,
            channelName: channelName,
            startSeconds: startSeconds,
            playbackRate: 1.0,
            isMuted: false,
            preferredMode: .minimalFallback
        )
    }

    public func load(
        videoId: String,
        title: String,
        channelName: String,
        startSeconds: TimeInterval,
        playbackRate: Double,
        isMuted: Bool,
        preferredMode: PlaybackMode
    ) {
        configureRemoteCommandCenterIfNeeded()

        let normalizedRate = (playbackRate.isFinite && playbackRate > 0) ? playbackRate : 1.0

        if currentVideoId == videoId, state == .playing || state == .paused || state == .buffering || state == .loading {
            if !title.isEmpty {
                currentTitle = title
            }
            if !channelName.isEmpty {
                currentChannelName = channelName
            }
            if startSeconds > 0 && abs(currentTime - startSeconds) > 2 {
                seek(to: startSeconds)
            }
            if abs(self.playbackRate - normalizedRate) > 0.01 {
                setPlaybackRate(normalizedRate)
            }
            if self.isMuted != isMuted {
                setMuted(isMuted)
            }
            if mode != preferredMode {
                mode = preferredMode
                state = .loading
                pendingStartSeconds = currentTime
                pendingPlaybackRate = normalizedRate
                pendingMuted = isMuted
                hasAppliedPendingSessionSettings = false
                if preferredMode == .embed {
                    loadEmbedRequest(videoId: videoId, startSeconds: pendingStartSeconds)
                } else {
                    loadDirectWatchRequest(videoId: videoId, startSeconds: pendingStartSeconds)
                }
            } else if state == .paused {
                play()
            }
            updateNowPlayingInfo()
            return
        }

        currentVideoId = videoId
        currentTitle = title
        currentChannelName = channelName
        pendingStartSeconds = max(0, startSeconds)
        pendingPlaybackRate = normalizedRate
        pendingMuted = isMuted
        hasAppliedPendingSessionSettings = false
        currentTime = pendingStartSeconds
        duration = 0
        self.playbackRate = normalizedRate
        self.isMuted = isMuted
        didAutoFallbackForCurrentVideo = false
        state = .loading
        mode = preferredMode
        updateNowPlayingInfo()

        if preferredMode == .embed {
            loadEmbedRequest(videoId: videoId, startSeconds: pendingStartSeconds)
        } else {
            loadDirectWatchRequest(videoId: videoId, startSeconds: pendingStartSeconds)
        }
    }

    private static let maxSeekSeconds: TimeInterval = 31_536_000

    public static let allowedYouTubeHosts: Set<String> = [
        "youtube.com",
        "www.youtube.com",
        "m.youtube.com",
        "youtube-nocookie.com",
        "www.youtube-nocookie.com"
    ]

    public static func isAllowedBridgeOrigin(
        protocol scheme: String,
        host: String,
        isMainFrame: Bool
    ) -> Bool {
        isMainFrame
            && scheme.lowercased() == "https"
            && allowedYouTubeHosts.contains(host.lowercased())
    }

    public static func isAllowedExternalURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    public static func isAllowedMainFrameNavigationURL(_ url: URL) -> Bool {
        if url.absoluteString == "about:blank" {
            return true
        }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private static func clampedSeconds(_ seconds: TimeInterval) -> Int {
        guard seconds.isFinite else { return 0 }
        let clamped = min(max(0, seconds), maxSeekSeconds)
        return Int(clamped.rounded(.down))
    }

    public func updateNowPlayingMetadata(videoId: String, title: String, channelName: String) {
        guard currentVideoId == videoId else { return }
        if !title.isEmpty {
            currentTitle = title
        }
        if !channelName.isEmpty {
            currentChannelName = channelName
        }
        if isPictureInPictureActive {
            pipController.updateTitle(currentTitle)
        }
        updateNowPlayingInfo()
    }

    private func loadDirectWatchRequest(videoId: String, startSeconds: TimeInterval) {
        var components = URLComponents(string: "https://www.youtube.com/watch")!
        var items = [URLQueryItem(name: "v", value: videoId)]
        let start = Self.clampedSeconds(startSeconds)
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
        let start = Self.clampedSeconds(startSeconds)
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
        let clamped = seconds.isFinite ? min(max(0, seconds), Self.maxSeekSeconds) : 0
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
        setMuted(!isMuted)
    }

    public func setMuted(_ muted: Bool) {
        isMuted = muted
        runJS("window.velaSetMuted && window.velaSetMuted(\(muted ? "true" : "false"));")
    }

    public func notifyPlayerReattached() {
        dispatchDelayedResize()
    }

    public func enterPictureInPicture() {
        guard currentVideoId != nil, !isPictureInPictureActive else { return }
        pipController.onRestoreRequested = { [weak self] in
            guard let self else { return }
            self.pipController.activateMainAppWindow()
            if let handler = self.onRestoreFromPictureInPicture {
                handler()
            } else {
                self.exitPictureInPicture()
            }
        }
        pipController.onCloseRequested = { [weak self] in
            guard let self else { return }
            if let handler = self.onPictureInPictureClosed {
                handler()
            } else {
                self.exitPictureInPicture()
            }
        }
        pipController.onDidResize = { [weak self] in
            self?.runJS("window.dispatchEvent(new Event('resize'));")
        }

        isPictureInPictureActive = true
        playerWebView.isInPictureInPicture = true
        pipController.show(webView: playerWebView, title: currentTitle)
        dispatchDelayedResize()
    }

    public func exitPictureInPicture() {
        guard isPictureInPictureActive else { return }
        isPictureInPictureActive = false
        _webView?.isInPictureInPicture = false
        pipController.hide()
        dispatchDelayedResize()
    }

    public func togglePictureInPicture() {
        if isPictureInPictureActive {
            exitPictureInPicture()
        } else {
            enterPictureInPicture()
        }
    }

    public func stop() {
        if isPictureInPictureActive {
            isPictureInPictureActive = false
            _webView?.isInPictureInPicture = false
            pipController.hide()
        }
        currentVideoId = nil
        currentTitle = ""
        currentChannelName = ""
        currentTime = 0
        duration = 0
        playbackRate = 1.0
        isMuted = false
        pendingPlaybackRate = 1.0
        pendingMuted = false
        hasAppliedPendingSessionSettings = true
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

    private func dispatchDelayedResize() {
        runJS("window.dispatchEvent(new Event('resize'));")
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            self?.runJS("window.dispatchEvent(new Event('resize'));")
        }
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == "velaPlayer",
              Self.isAllowedBridgeOrigin(
                protocol: message.frameInfo.securityOrigin.protocol,
                host: message.frameInfo.securityOrigin.host,
                isMainFrame: message.frameInfo.isMainFrame
              ),
              let payload = message.body as? [String: Any],
              let type = payload["type"] as? String else {
            return
        }
        let videoId = payload["videoId"] as? String
        let title = payload["title"] as? String
        let channelName = payload["channelName"] as? String
        let durationVal = (payload["duration"] as? NSNumber)?.doubleValue
        let timeVal = (payload["time"] as? NSNumber)?.doubleValue
        let stateCode = (payload["state"] as? NSNumber)?.intValue
        let errorCode = (payload["code"] as? NSNumber)?.intValue
        let mutedVal = (payload["muted"] as? NSNumber)?.boolValue
        let rateVal = (payload["rate"] as? NSNumber)?.doubleValue

        handlePlayerEvent(
            type: type,
            videoId: videoId,
            title: title,
            channelName: channelName,
            duration: durationVal,
            time: timeVal,
            stateCode: stateCode,
            errorCode: errorCode,
            muted: mutedVal,
            rate: rateVal
        )
    }

    func handlePlayerEvent(
        type: String,
        videoId: String? = nil,
        title: String? = nil,
        channelName: String? = nil,
        duration: Double? = nil,
        time: Double? = nil,
        stateCode: Int? = nil,
        errorCode: Int? = nil,
        muted: Bool? = nil,
        rate: Double? = nil
    ) {
        guard currentVideoId != nil else { return }

        if let incomingId = videoId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingId.isEmpty,
           incomingId != currentVideoId {
            currentVideoId = incomingId
            currentTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            currentChannelName = channelName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            pendingStartSeconds = 0
            didAutoFallbackForCurrentVideo = false
            self.currentTime = (time?.isFinite == true && (time ?? -1) >= 0) ? (time ?? 0) : 0
            self.duration = (duration?.isFinite == true && (duration ?? -1) > 0) ? (duration ?? 0) : 0
            updateNowPlayingInfo()
            onActiveVideoChanged?(incomingId, currentTitle, currentChannelName)
        } else {
            var metadataUpdated = false
            if let cleanTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cleanTitle.isEmpty,
               currentTitle.isEmpty {
                currentTitle = cleanTitle
                metadataUpdated = true
            }
            if let cleanChannel = channelName?.trimmingCharacters(in: .whitespacesAndNewlines),
               !cleanChannel.isEmpty,
               currentChannelName.isEmpty {
                currentChannelName = cleanChannel
                metadataUpdated = true
            }
            if metadataUpdated, let activeId = currentVideoId {
                onActiveVideoChanged?(activeId, currentTitle, currentChannelName)
            }
        }

        if let duration, duration.isFinite, duration > 0 {
            self.duration = duration
        }
        if let time, time.isFinite, time >= 0 {
            self.currentTime = time
        }
        if let muted {
            self.isMuted = muted
        }
        if let rate, rate.isFinite, rate > 0 {
            self.playbackRate = rate
        }

        switch type {
        case "videoChanged", "ready", "timeUpdate":
            if isPictureInPictureActive {
                pipController.updateTitle(currentTitle)
            }
            updateNowPlayingInfo()

        case "state":
            guard let stateCode else { return }
            switch stateCode {
            case 1:
                state = .playing
                applyPendingSessionSettingsIfNeeded()
            case 2:
                state = .paused
                applyPendingSessionSettingsIfNeeded()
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

    private func applyPendingSessionSettingsIfNeeded() {
        guard !hasAppliedPendingSessionSettings else { return }
        hasAppliedPendingSessionSettings = true
        if abs(pendingPlaybackRate - 1.0) > 0.01 {
            setPlaybackRate(pendingPlaybackRate)
        }
        if pendingMuted {
            setMuted(true)
        } else if isMuted {
            setMuted(false)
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
            if Self.isAllowedExternalURL(url) {
                NSWorkspace.shared.open(url)
            }
            decisionHandler(.cancel)
            return
        }

        decisionHandler(Self.isAllowedMainFrameNavigationURL(url) ? .allow : .cancel)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if let host = webView.url?.host?.lowercased(), Self.allowedYouTubeHosts.contains(host) {
            onWebViewNavigationDidFinish?()
        }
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
      var allowedHosts = ['youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtube-nocookie.com', 'www.youtube-nocookie.com'];
      var host = window.location.hostname.toLowerCase();
      if (window.location.protocol !== 'https:' || allowedHosts.indexOf(host) === -1) return null;
      var path = window.location.pathname;
      if (path.startsWith('/embed/')) {
        return `
          html, body {
            margin: 0 !important;
            padding: 0 !important;
            min-width: 0 !important;
            min-height: 0 !important;
            background: #000 !important;
            overflow: hidden !important;
          }
          #movie_player,
          #movie_player .html5-video-container,
          #movie_player video.html5-main-video {
            min-width: 0 !important;
            min-height: 0 !important;
          }
          .ytp-pause-overlay,
          .ytp-endscreen-content,
          .ytp-ce-element,
          .ytp-cards-teaser,
          .ytp-show-cards-title,
          .ytp-impression-link {
            display: none !important;
          }
          @media (max-width: 240px) {
            .ytp-chrome-top,
            .ytp-gradient-top,
            .ytp-watermark,
            .ytp-bezel-text-wrapper {
              display: none !important;
            }
          }
          @media (max-width: 210px) {
            .ytp-chrome-bottom,
            .ytp-gradient-bottom {
              display: none !important;
            }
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
            min-width: 0 !important;
            min-height: 0 !important;
            overflow: hidden !important;
          }
          #movie_player {
            position: fixed !important;
            top: 0 !important;
            left: 0 !important;
            width: 100vw !important;
            height: 100vh !important;
            min-width: 0 !important;
            min-height: 0 !important;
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
            min-width: 0 !important;
            min-height: 0 !important;
          }
          #movie_player video.html5-main-video {
            position: absolute !important;
            top: 0 !important;
            left: 0 !important;
            width: 100% !important;
            height: 100% !important;
            min-width: 0 !important;
            min-height: 0 !important;
            object-fit: contain !important;
          }
          @media (max-width: 240px) {
            .ytp-chrome-top,
            .ytp-gradient-top,
            .ytp-watermark,
            .ytp-bezel-text-wrapper {
              display: none !important;
            }
          }
          @media (max-width: 210px) {
            .ytp-chrome-bottom,
            .ytp-gradient-bottom {
              display: none !important;
            }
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
      var allowedHosts = ['youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtube-nocookie.com', 'www.youtube-nocookie.com'];
      var host = window.location.hostname.toLowerCase();
      if (window.location.protocol !== 'https:' || allowedHosts.indexOf(host) === -1) return;

      var path = window.location.pathname;
      var isEmbed = path.startsWith('/embed/');
      var isWatch = (path === '/watch');
      if (!isEmbed && !isWatch) return;

      function getPlayer() {
        return document.getElementById('movie_player');
      }

      function getVideo() {
        return document.querySelector('#movie_player video') || document.querySelector('video');
      }

      function getCurrentVideoId() {
        try {
          var p = getPlayer();
          if (p && typeof p.getVideoData === 'function') {
            var data = p.getVideoData();
            if (data && data.video_id) return String(data.video_id);
          }
        } catch (_) {}
        try {
          var params = new URLSearchParams(window.location.search);
          var qv = params.get('v');
          if (qv) return qv;
        } catch (_) {}
        if (window.location.pathname.indexOf('/embed/') === 0) {
          var seg = window.location.pathname.slice('/embed/'.length).split('/')[0];
          if (seg) return seg;
        }
        return '';
      }

      function getCurrentMetadata() {
        var title = '';
        var author = '';
        try {
          var p = getPlayer();
          if (p && typeof p.getVideoData === 'function') {
            var data = p.getVideoData();
            if (data) {
              title = data.title || '';
              author = data.author || '';
            }
          }
        } catch (_) {}
        return { title: title, author: author };
      }

      function post(msg) {
        try {
          if (msg && !msg.videoId) {
            var vid = getCurrentVideoId();
            if (vid) msg.videoId = vid;
          }
          window.webkit.messageHandlers.velaPlayer.postMessage(msg);
        } catch (_) {}
      }

      var lastReportedVideoId = '';
      function reportVideoChangeIfNeeded() {
        var vid = getCurrentVideoId();
        if (!vid || vid === lastReportedVideoId) return;
        lastReportedVideoId = vid;
        var meta = getCurrentMetadata();
        var v = getVideo();
        post({
          type: 'videoChanged',
          videoId: vid,
          title: meta.title,
          channelName: meta.author,
          time: (v && typeof v.currentTime === 'number') ? v.currentTime : 0,
          duration: (v && typeof v.duration === 'number') ? v.duration : 0
        });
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
        reportVideoChangeIfNeeded();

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

        v.addEventListener('loadedmetadata', function() {
          reportVideoChangeIfNeeded();
        });
        v.addEventListener('play', function() {
          reportVideoChangeIfNeeded();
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
            reportVideoChangeIfNeeded();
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

      window.velaSetMuted = function(muted) {
        var p = getPlayer();
        var v = getVideo();
        if (p && typeof p.mute === 'function' && typeof p.unMute === 'function') {
          if (muted) { p.mute(); } else { p.unMute(); }
        }
        if (v) {
          v.muted = !!muted;
        }
        post({ type: 'ready', muted: !!muted });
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
      window.addEventListener('yt-navigate-finish', reportVideoChangeIfNeeded);
      window.addEventListener('popstate', reportVideoChangeIfNeeded);
      attachVideoHooks();
    })();
    """
}
