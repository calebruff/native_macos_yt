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
public final class YouTubeEmbedPlayerEngine: NSObject, VideoPlaybackEngine, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate {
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
    public private(set) var isAdBlockEnabled: Bool = true

    public var onRestoreFromPictureInPicture: (@MainActor () -> Void)?
    public var onPictureInPictureClosed: (@MainActor () -> Void)?
    public var onWebViewNavigationDidFinish: (@MainActor () -> Void)?
    public var onActiveVideoChanged: (@MainActor (_ videoId: String, _ title: String, _ channelName: String) -> Void)?

    private var pendingStartSeconds: TimeInterval = 0
    // WebKit may report zero before a resume request has taken effect.
    // Once playback advances or a seek is explicit, zero is a valid position.
    private var resumePosition: TimeInterval {
        currentTime <= 1 && pendingStartSeconds > 1 ? pendingStartSeconds : currentTime
    }
    private var pendingPlaybackRate: Double = 1.0
    private var pendingMuted: Bool = false
    private var hasAppliedPendingSessionSettings = true
    private var didAutoFallbackForCurrentVideo = false
    @ObservationIgnored private var processTerminationRetries = 0
    private static let maxProcessTerminationRetries = 2

    @ObservationIgnored
    private var _webView: PlayerWKWebView?

    @ObservationIgnored
    private var remoteTargetsConfigured = false

    @ObservationIgnored
    private nonisolated(unsafe) var remoteCommandTargets: (play: Any, pause: Any, toggle: Any, seek: Any)?

    @ObservationIgnored
    private var compiledAdBlockRuleList: WKContentRuleList?

    @ObservationIgnored
    private var adBlockCompileTask: Task<Void, Never>?

    @ObservationIgnored
    private var adBlockCompileGeneration: UInt64 = 0

    @ObservationIgnored
    private var pendingNavigation: WKNavigation?

    @ObservationIgnored
    private var activeNavigation: WKNavigation?

    @ObservationIgnored
    private var pendingReloadTask: Task<Void, Never>?

    @ObservationIgnored
    private let customRuleListStore: WKContentRuleListStore?

    @ObservationIgnored
    private lazy var pipController = PictureInPictureWindowController()

    deinit {
        if let tokens = remoteCommandTargets {
            let center = MPRemoteCommandCenter.shared()
            center.playCommand.removeTarget(tokens.play)
            center.pauseCommand.removeTarget(tokens.pause)
            center.togglePlayPauseCommand.removeTarget(tokens.toggle)
            center.changePlaybackPositionCommand.removeTarget(tokens.seek)
        }
    }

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

    public convenience override init() {
        self.init(ruleListStore: nil)
    }

    public init(ruleListStore: WKContentRuleListStore?) {
        self.customRuleListStore = ruleListStore
        super.init()
    }

    private func createReusableWebView() -> PlayerWKWebView {
        let contentController = WKUserContentController()
        let weakHandler = WeakScriptMessageHandler(delegate: self)
        contentController.add(weakHandler, name: "velaPlayer")

        rebuildUserScripts(on: contentController)
        if isAdBlockEnabled {
            if let compiled = compiledAdBlockRuleList {
                contentController.add(compiled)
            } else {
                compileAndAttachAdBlockRuleListIfNeeded()
            }
        }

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
        wv.uiDelegate = self
        wv.allowsMagnification = false
        wv.underPageBackgroundColor = .black
        return wv
    }

    private func rebuildUserScripts(on contentController: WKUserContentController) {
        contentController.removeAllUserScripts()
        contentController.addUserScript(
            WKUserScript(
                source: Self.earlyStyleUserScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: true
            )
        )
        if isAdBlockEnabled {
            contentController.addUserScript(
                WKUserScript(
                    source: YouTubeAdBlockRules.adBlockUserScript,
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
            )
        }
        contentController.addUserScript(
            WKUserScript(
                source: Self.playerBridgeUserScript,
                injectionTime: .atDocumentEnd,
                forMainFrameOnly: true
            )
        )
    }

    private func compileAndAttachAdBlockRuleListIfNeeded() {
        guard isAdBlockEnabled else { return }
        if let compiled = compiledAdBlockRuleList {
            if let controller = _webView?.configuration.userContentController {
                controller.removeAllContentRuleLists()
                controller.add(compiled)
            }
            return
        }
        guard adBlockCompileTask == nil else { return }
        guard let store = customRuleListStore ?? WKContentRuleListStore.default() else { return }
        let generation = adBlockCompileGeneration
        adBlockCompileTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.adBlockCompileTask = nil }
            let existing = try? await store.contentRuleList(forIdentifier: YouTubeAdBlockRules.ruleListIdentifier)
            let compiled: WKContentRuleList?
            if let existing {
                compiled = existing
            } else {
                compiled = try? await store.compileContentRuleList(
                    forIdentifier: YouTubeAdBlockRules.ruleListIdentifier,
                    encodedContentRuleList: YouTubeAdBlockRules.contentRuleListJSON
                )
            }
            guard !Task.isCancelled,
                  self.adBlockCompileGeneration == generation,
                  self.isAdBlockEnabled,
                  let compiled else { return }
            self.compiledAdBlockRuleList = compiled
            if let controller = self._webView?.configuration.userContentController {
                controller.removeAllContentRuleLists()
                controller.add(compiled)
            }
        }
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
        guard Self.isValidVideoId(videoId) else {
            stop()
            state = .error("Некорректный идентификатор видео")
            return
        }

        configureRemoteCommandCenterIfNeeded()

        let clampedStart = startSeconds.isFinite ? max(0, startSeconds) : 0
        let normalizedRate = (playbackRate.isFinite && playbackRate > 0) ? playbackRate : 1.0

        if currentVideoId == videoId, state == .playing || state == .paused || state == .buffering || state == .loading {
            if !title.isEmpty {
                currentTitle = title
            }
            if !channelName.isEmpty {
                currentChannelName = channelName
            }
            if state == .loading {
                pendingPlaybackRate = normalizedRate
                pendingMuted = isMuted
                hasAppliedPendingSessionSettings = false
                if abs(resumePosition - clampedStart) > 2 {
                    pendingStartSeconds = clampedStart
                    currentTime = clampedStart
                }
            } else if abs(currentTime - clampedStart) > 2 {
                seek(to: clampedStart)
            }
            if abs(self.playbackRate - normalizedRate) > 0.01 {
                setPlaybackRate(normalizedRate)
            }
            if self.isMuted != isMuted {
                setMuted(isMuted)
            }
            if mode != preferredMode {
                let targetStart = abs(resumePosition - clampedStart) > 2 ? clampedStart : resumePosition
                let start = prepareReload(
                    videoId: videoId,
                    targetMode: preferredMode,
                    startSeconds: targetStart,
                    playbackRate: normalizedRate,
                    isMuted: isMuted,
                    resetAutoFallback: false
                )
                if preferredMode == .embed {
                    loadEmbedRequest(videoId: videoId, startSeconds: start)
                } else {
                    loadDirectWatchRequest(videoId: videoId, startSeconds: start)
                }
            } else if state == .paused {
                play()
            }
            updateNowPlayingInfo()
            return
        }

        pendingReloadTask?.cancel()
        pendingReloadTask = nil
        processTerminationRetries = 0
        currentVideoId = videoId
        currentTitle = title
        currentChannelName = channelName
        pendingStartSeconds = clampedStart
        pendingPlaybackRate = normalizedRate
        pendingMuted = isMuted
        hasAppliedPendingSessionSettings = false
        currentTime = clampedStart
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

    public static let allowedMainFrameNavigationHosts: Set<String> = allowedYouTubeHosts.union([
        "consent.youtube.com",
        "consent.google.com",
        "accounts.google.com",
        "accounts.youtube.com"
    ])

    public static let allowedSubframeSchemes: Set<String> = [
        "https",
        "http",
        "about",
        "blob",
        "data"
    ]

    public static func isValidVideoId(_ videoId: String) -> Bool {
        guard !videoId.isEmpty, videoId.utf8.count <= 64 else { return false }
        for byte in videoId.utf8 {
            let isUpper = byte >= 65 && byte <= 90
            let isLower = byte >= 97 && byte <= 122
            let isDigit = byte >= 48 && byte <= 57
            let isDashOrUnderscore = byte == 45 || byte == 95
            if !(isUpper || isLower || isDigit || isDashOrUnderscore) {
                return false
            }
        }
        return true
    }

    public static func makeDirectWatchURL(videoId: String, startSeconds: TimeInterval = 0) -> URL? {
        guard isValidVideoId(videoId) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        components.path = "/watch"
        var items = [URLQueryItem(name: "v", value: videoId)]
        let start = clampedSeconds(startSeconds)
        if start > 0 {
            items.append(URLQueryItem(name: "t", value: "\(start)s"))
        }
        components.queryItems = items
        return components.url
    }

    public static func makeEmbedURL(videoId: String, startSeconds: TimeInterval = 0) -> URL? {
        guard isValidVideoId(videoId) else { return nil }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        components.path = "/embed/\(videoId)"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "autoplay", value: "1"),
            URLQueryItem(name: "rel", value: "0"),
            URLQueryItem(name: "playsinline", value: "1"),
            URLQueryItem(name: "iv_load_policy", value: "3")
        ]
        let start = clampedSeconds(startSeconds)
        if start > 0 {
            items.append(URLQueryItem(name: "start", value: "\(start)"))
        }
        components.queryItems = items
        return components.url
    }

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
        if url.absoluteString.lowercased() == "about:blank" {
            return true
        }
        guard let scheme = url.scheme?.lowercased(),
              scheme == "https",
              let host = url.host?.lowercased(),
              !host.isEmpty else {
            return false
        }
        return allowedMainFrameNavigationHosts.contains(host)
    }

    public static func isAllowedSubframeNavigationURL(_ url: URL?) -> Bool {
        guard let url, let scheme = url.scheme?.lowercased() else {
            return false
        }
        guard allowedSubframeSchemes.contains(scheme) else {
            return false
        }
        if scheme == "https" || scheme == "http" {
            guard let host = url.host, !host.isEmpty else {
                return false
            }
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

    private func performNavigation(_ request: URLRequest) {
        let wv = playerWebView
        wv.scrollableMenuRects = []
        pendingNavigation = nil
        activeNavigation = nil
        wv.evaluateJavaScript("window.__velaPageSuperseded = true; window.velaStop && window.velaStop();", completionHandler: nil)
        wv.stopLoading()
        let nav = wv.load(request)
        pendingNavigation = nav
        activeNavigation = nav
    }

    private func loadDirectWatchRequest(
        videoId: String,
        startSeconds: TimeInterval,
        reloadIgnoringCache: Bool = false
    ) {
        guard let url = Self.makeDirectWatchURL(videoId: videoId, startSeconds: startSeconds) else {
            state = .error("Некорректный идентификатор видео")
            return
        }
        let policy: URLRequest.CachePolicy = reloadIgnoringCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        var request = URLRequest(url: url, cachePolicy: policy)
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        performNavigation(request)
    }

    private func loadEmbedRequest(
        videoId: String,
        startSeconds: TimeInterval,
        reloadIgnoringCache: Bool = false
    ) {
        guard let url = Self.makeEmbedURL(videoId: videoId, startSeconds: startSeconds) else {
            state = .error("Некорректный идентификатор видео")
            return
        }
        let policy: URLRequest.CachePolicy = reloadIgnoringCache ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        var request = URLRequest(url: url, cachePolicy: policy)
        request.setValue("https://www.youtube.com/", forHTTPHeaderField: "Referer")
        performNavigation(request)
    }

    private func prepareReload(
        videoId: String,
        targetMode: PlaybackMode,
        startSeconds: TimeInterval,
        playbackRate targetRate: Double,
        isMuted targetMuted: Bool,
        resetAutoFallback: Bool
    ) -> TimeInterval {
        pendingReloadTask?.cancel()
        pendingReloadTask = nil

        let start = startSeconds.isFinite ? max(0, startSeconds) : 0
        let normalizedRate = (targetRate.isFinite && targetRate > 0) ? targetRate : 1.0
        mode = targetMode
        pendingStartSeconds = start
        pendingPlaybackRate = normalizedRate
        pendingMuted = targetMuted
        hasAppliedPendingSessionSettings = false
        if resetAutoFallback {
            didAutoFallbackForCurrentVideo = false
        }
        currentTime = start
        self.playbackRate = normalizedRate
        self.isMuted = targetMuted
        state = .loading
        _ = videoId
        return start
    }

    public func switchToEmbedMode() {
        guard let videoId = currentVideoId else { return }
        let start = prepareReload(
            videoId: videoId,
            targetMode: .embed,
            startSeconds: resumePosition,
            playbackRate: playbackRate,
            isMuted: isMuted,
            resetAutoFallback: false
        )
        loadEmbedRequest(videoId: videoId, startSeconds: start)
    }

    public func switchToMinimalFallback() {
        guard let videoId = currentVideoId else { return }
        let start = prepareReload(
            videoId: videoId,
            targetMode: .minimalFallback,
            startSeconds: resumePosition,
            playbackRate: playbackRate,
            isMuted: isMuted,
            resetAutoFallback: false
        )
        loadDirectWatchRequest(videoId: videoId, startSeconds: start)
    }

    public func setAdBlockEnabled(_ enabled: Bool) {
        let changed = (isAdBlockEnabled != enabled)
        isAdBlockEnabled = enabled
        if changed {
            adBlockCompileGeneration &+= 1
        }

        if let wv = _webView {
            if changed {
                rebuildUserScripts(on: wv.configuration.userContentController)
            }
            if enabled {
                compileAndAttachAdBlockRuleListIfNeeded()
            } else {
                adBlockCompileTask?.cancel()
                adBlockCompileTask = nil
                wv.configuration.userContentController.removeAllContentRuleLists()
            }
            wv.evaluateJavaScript("window.__velaAdBlockEnabled = \(enabled ? "true" : "false");", completionHandler: nil)
        } else if enabled {
            compileAndAttachAdBlockRuleListIfNeeded()
        } else {
            adBlockCompileTask?.cancel()
            adBlockCompileTask = nil
        }
    }

    public func reloadCurrentVideoPreservingPosition() {
        guard let videoId = currentVideoId else { return }
        let targetMode = mode
        let start = prepareReload(
            videoId: videoId,
            targetMode: targetMode,
            startSeconds: resumePosition,
            playbackRate: playbackRate,
            isMuted: isMuted,
            resetAutoFallback: true
        )

        if isAdBlockEnabled && compiledAdBlockRuleList == nil {
            compileAndAttachAdBlockRuleListIfNeeded()
            if let wv = _webView {
                wv.evaluateJavaScript("window.__velaPageSuperseded = true; window.velaStop && window.velaStop();", completionHandler: nil)
                wv.stopLoading()
            }
            if let compileTask = adBlockCompileTask {
                pendingReloadTask = Task { @MainActor [weak self] in
                    await compileTask.value
                    guard let self,
                          !Task.isCancelled,
                          self.currentVideoId == videoId else {
                        return
                    }
                    self.pendingReloadTask = nil
                    if self.mode == .embed {
                        self.loadEmbedRequest(videoId: videoId, startSeconds: start, reloadIgnoringCache: true)
                    } else {
                        self.loadDirectWatchRequest(videoId: videoId, startSeconds: start, reloadIgnoringCache: true)
                    }
                }
                return
            }
        }

        if targetMode == .embed {
            loadEmbedRequest(videoId: videoId, startSeconds: start, reloadIgnoringCache: true)
        } else {
            loadDirectWatchRequest(videoId: videoId, startSeconds: start, reloadIgnoringCache: true)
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
        let clamped = seconds.isFinite ? min(max(0, seconds), Self.maxSeekSeconds) : 0
        pendingStartSeconds = 0
        currentTime = clamped
        runJS("window.velaSeek && window.velaSeek(\(clamped));")
        updateNowPlayingInfo()
    }

    public func seekBy(_ delta: TimeInterval) {
        guard delta.isFinite else { return }
        runJS("window.velaSeekBy && window.velaSeekBy(\(delta));")
    }

    public func setPlaybackRate(_ rate: Double) {
        guard rate.isFinite else { return }
        let clampedRate = min(max(rate, 0.25), 4.0)
        playbackRate = clampedRate
        runJS("window.velaSetRate && window.velaSetRate(\(clampedRate));")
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
        if state == .playing || state == .loading || state == .buffering {
            runJS("window.velaWakePlayback && window.velaWakePlayback();")
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(180))
                guard let self,
                      self.state == .playing || self.state == .loading || self.state == .buffering else {
                    return
                }
                self.runJS("window.velaWakePlayback && window.velaWakePlayback();")
            }
        }
    }

    public func notifyPlayerResized() {
        runJS("window.dispatchEvent(new Event('resize'));")
        if state == .loading || state == .buffering {
            runJS("window.velaEnsurePlaybackStarted && window.velaEnsurePlaybackStarted();")
        }
    }

    public func notifyPlayerAttachedToWindow() {
        if state == .playing || state == .loading || state == .buffering {
            runJS("window.velaWakePlayback && window.velaWakePlayback();")
        }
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
        pendingReloadTask?.cancel()
        pendingReloadTask = nil
        pendingNavigation = nil
        activeNavigation = nil
        processTerminationRetries = 0
        pendingStartSeconds = 0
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
            wv.scrollableMenuRects = []
            wv.evaluateJavaScript("window.__velaPageSuperseded = true; window.velaStop && window.velaStop();", completionHandler: nil)
            wv.stopLoading()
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

    func shouldAcceptScriptMessage() -> Bool {
        pendingNavigation == nil
    }

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard shouldAcceptScriptMessage(),
              message.name == "velaPlayer",
              Self.isAllowedBridgeOrigin(
                protocol: message.frameInfo.securityOrigin.protocol,
                host: message.frameInfo.securityOrigin.host,
                isMainFrame: message.frameInfo.isMainFrame
              ),
              let payload = message.body as? [String: Any],
              let type = payload["type"] as? String else {
            return
        }
        if type == "scrollableMenus" {
            let rawRects = (payload["rects"] as? [[String: Any]]) ?? []
            let parsedRects: [CGRect] = rawRects.compactMap { item in
                guard let x = (item["x"] as? NSNumber)?.doubleValue,
                      let y = (item["y"] as? NSNumber)?.doubleValue,
                      let w = (item["width"] as? NSNumber)?.doubleValue,
                      let h = (item["height"] as? NSNumber)?.doubleValue,
                      x.isFinite, y.isFinite, w.isFinite, h.isFinite,
                      w > 0, h > 0 else {
                    return nil
                }
                return CGRect(x: x, y: y, width: w, height: h)
            }
            _webView?.scrollableMenuRects = parsedRects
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
        let errorMessage = payload["message"] as? String

        handlePlayerEvent(
            type: type,
            videoId: videoId,
            title: title,
            channelName: channelName,
            duration: durationVal,
            time: timeVal,
            stateCode: stateCode,
            errorCode: errorCode,
            errorMessage: errorMessage,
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
        errorMessage: String? = nil,
        muted: Bool? = nil,
        rate: Double? = nil
    ) {
        guard currentVideoId != nil else { return }

        if let incomingId = videoId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !incomingId.isEmpty {
            guard Self.isValidVideoId(incomingId) else {
                return
            }
            if incomingId != currentVideoId {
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
            if time > 1 {
                pendingStartSeconds = 0
                self.currentTime = time
            } else if pendingStartSeconds > 1 {
                self.currentTime = pendingStartSeconds
            } else {
                self.currentTime = time
            }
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
                processTerminationRetries = 0
                state = .playing
                applyPendingSessionSettingsIfNeeded()
            case 2:
                processTerminationRetries = 0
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

        case "watchError":
            let cleaned = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let cleaned, !cleaned.isEmpty {
                state = .error(cleaned)
            } else {
                state = .error("Не удалось загрузить видео")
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
        if abs(playbackRate - pendingPlaybackRate) > 0.01 || abs(pendingPlaybackRate - 1.0) > 0.01 {
            setPlaybackRate(pendingPlaybackRate)
        }
        if pendingMuted {
            setMuted(true)
        } else if isMuted {
            setMuted(false)
        }
    }

    // MARK: - WKNavigationDelegate

    internal static func navigationDecision(
        url: URL?,
        isMainFrame: Bool,
        isLinkActivated: Bool
    ) -> (policy: WKNavigationActionPolicy, shouldOpenExternally: Bool) {
        if !isMainFrame {
            return (isAllowedSubframeNavigationURL(url) ? .allow : .cancel, false)
        }

        guard let url else {
            return (.cancel, false)
        }

        if url.absoluteString.lowercased() == "about:blank" {
            return (.allow, false)
        }

        if isLinkActivated {
            return (.cancel, isAllowedExternalURL(url))
        }

        return (isAllowedMainFrameNavigationURL(url) ? .allow : .cancel, false)
    }

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let isMainFrame = navigationAction.targetFrame?.isMainFrame ?? true
        let decision = Self.navigationDecision(
            url: navigationAction.request.url,
            isMainFrame: isMainFrame,
            isLinkActivated: navigationAction.navigationType == .linkActivated
        )
        if decision.shouldOpenExternally, let url = navigationAction.request.url {
            NSWorkspace.shared.open(url)
        }
        decisionHandler(decision.policy)
    }

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, Self.isAllowedExternalURL(url) {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        _webView?.scrollableMenuRects = []
        if pendingNavigation === navigation {
            pendingNavigation = nil
        }
        if activeNavigation == nil && currentVideoId != nil {
            activeNavigation = navigation
        }
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
        handleNavigationFailure(navigation, error: error)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
        handleNavigationFailure(navigation, error: error)
    }

    private func handleNavigationFailure(_ navigation: WKNavigation?, error: any Error) {
        if pendingNavigation === navigation {
            pendingNavigation = nil
        }
        guard let navigation, activeNavigation === navigation else {
            return
        }
        activeNavigation = nil
        guard currentVideoId != nil else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        state = .error(error.localizedDescription)
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if pendingNavigation === navigation {
            pendingNavigation = nil
        }
        if activeNavigation === navigation {
            activeNavigation = nil
        }
        runJS("window.velaEnsurePlaybackStarted && window.velaEnsurePlaybackStarted();")
        if let host = webView.url?.host?.lowercased(), Self.allowedYouTubeHosts.contains(host) {
            onWebViewNavigationDidFinish?()
        }
    }

    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === _webView else { return }
        _webView?.scrollableMenuRects = []
        pendingNavigation = nil
        activeNavigation = nil

        guard currentVideoId != nil, state != .idle else {
            return
        }

        if processTerminationRetries < Self.maxProcessTerminationRetries {
            processTerminationRetries += 1
            reloadCurrentVideoPreservingPosition()
        } else {
            pendingReloadTask?.cancel()
            pendingReloadTask = nil
            state = .error("Процесс плеера неожиданно завершился")
        }
    }

    // MARK: - Media Keys & Now Playing

    private func configureRemoteCommandCenterIfNeeded() {
        guard !remoteTargetsConfigured else { return }
        remoteTargetsConfigured = true

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        let playToken = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.play() }
            return .success
        }

        center.pauseCommand.isEnabled = true
        let pauseToken = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.pause() }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        let toggleToken = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.togglePlayPause() }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        let seekToken = center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            let target = posEvent.positionTime
            Task { @MainActor [weak self] in self?.seek(to: target) }
            return .success
        }

        remoteCommandTargets = (playToken, pauseToken, toggleToken, seekToken)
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
          .ytp-autonav-endscreen-countdown-overlay, .ytp-miniplayer-button, .ytp-size-button,
          html ytd-masthead, html #panels, html ytd-watch-metadata,
          html ytd-video-primary-info-renderer, html ytd-video-secondary-info-renderer,
          html #watch-page-skeleton, html .watch-skeleton,
          html #masthead-skeleton, html .masthead-skeleton-icon,
          html #guide-skeleton, html #player-skeleton,
          html #info-skeleton, html #meta-skeleton, html #related-skeleton,
          html #watch-skeleton, html #home-page-skeleton, html #page-manager-skeleton,
          html yt-page-navigation-progress, html .skeleton-bg-color,
          html .text-shell, html [id$="-skeleton"] {
            display: none !important;
            visibility: hidden !important;
            opacity: 0 !important;
            pointer-events: none !important;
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

    static let earlyStyleUserScript = """
    (function() {
      var css = \(sharedPlayerCSS);
      if (!css) return;

      function ensureStyle() {
        var existing = document.getElementById('vela-player-style');
        if (existing) {
          if (document.head && existing.parentNode !== document.head) {
            document.head.appendChild(existing);
          }
          return true;
        }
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
      }
      document.addEventListener('DOMContentLoaded', ensureStyle);
    })();
    """

    static let playerBridgeUserScript = """
    (function() {
      var allowedHosts = ['youtube.com', 'www.youtube.com', 'm.youtube.com', 'youtube-nocookie.com', 'www.youtube-nocookie.com'];
      var host = window.location.hostname.toLowerCase();
      if (window.location.protocol !== 'https:' || allowedHosts.indexOf(host) === -1) return;

      var path = window.location.pathname;
      var isEmbed = path.startsWith('/embed/');
      var isWatch = (path === '/watch');
      if (!isEmbed && !isWatch) return;

      window.__velaPageSuperseded = false;
      window.__velaExplicitlyPaused = false;
      var observer = null;
      var observingPlayer = null;
      var timeInterval = null;
      var startupWatchdog = null;
      var mutationRafId = null;
      var mutationThrottleTimer = null;

      function teardownBridge() {
        window.__velaPageSuperseded = true;
        if (observer && typeof observer.disconnect === 'function') {
          try { observer.disconnect(); } catch (_) {}
        }
        observer = null;
        observingPlayer = null;
        if (timeInterval && typeof clearInterval === 'function') {
          try { clearInterval(timeInterval); } catch (_) {}
          timeInterval = null;
        }
        if (startupWatchdog && typeof clearInterval === 'function') {
          try { clearInterval(startupWatchdog); } catch (_) {}
          startupWatchdog = null;
        }
        if (mutationRafId && typeof cancelAnimationFrame === 'function') {
          try { cancelAnimationFrame(mutationRafId); } catch (_) {}
          mutationRafId = null;
        }
        if (mutationThrottleTimer && typeof clearTimeout === 'function') {
          try { clearTimeout(mutationThrottleTimer); } catch (_) {}
          mutationThrottleTimer = null;
        }
        if (menuSyncTimer && typeof clearTimeout === 'function') {
          try { clearTimeout(menuSyncTimer); } catch (_) {}
          menuSyncTimer = null;
        }
        if (menuSettleTimer1 && typeof clearTimeout === 'function') {
          try { clearTimeout(menuSettleTimer1); } catch (_) {}
          menuSettleTimer1 = null;
        }
        if (menuSettleTimer2 && typeof clearTimeout === 'function') {
          try { clearTimeout(menuSettleTimer2); } catch (_) {}
          menuSettleTimer2 = null;
        }
        if (typeof document.removeEventListener === 'function') {
          document.removeEventListener('pointerdown', markUserInteraction, true);
          document.removeEventListener('pointerup', markUserInteraction, true);
          document.removeEventListener('click', markUserInteraction, true);
          document.removeEventListener('keydown', markUserInteraction, true);
        }
      }

      window.addEventListener('pagehide', teardownBridge);

      var playbackProgressed = false;
      var userInteracted = false;
      var explicitlyPausedByBridge = false;
      function isUserPaused() {
        return !!(explicitlyPausedByBridge || window.__velaExplicitlyPaused);
      }
      var lastTrustedInteractionAt = 0;
      var startupDeadline = Date.now() + 10000;
      var lastKickAt = 0;
      var kickAttempts = 0;
      var lastObservedTime = -1;
      var stuckPlayingSince = 0;
      var stuckRecoveryAttempts = 0;

      function markUserInteraction(e) {
        if (window.__velaPageSuperseded) return;
        if (e && e.isTrusted) {
          userInteracted = true;
          lastTrustedInteractionAt = Date.now();
        }
      }
      document.addEventListener('pointerdown', markUserInteraction, true);
      document.addEventListener('pointerup', markUserInteraction, true);
      document.addEventListener('click', markUserInteraction, true);
      document.addEventListener('keydown', markUserInteraction, true);

      function getPlayer() {
        return document.getElementById('movie_player');
      }

      function getVideo() {
        return document.querySelector('#movie_player video') || document.querySelector('video');
      }

      function playVideoElement(v) {
        if (!v || typeof v.play !== 'function') return;
        try {
          var res = v.play();
          if (res && typeof res.catch === 'function') {
            res.catch(function() {});
          }
        } catch (_) {}
      }

      function getCurrentVideoId() {
        if (isWatch) {
          try {
            var watchParams = new URLSearchParams(window.location.search);
            var watchVideoId = watchParams.get('v');
            if (watchVideoId) return watchVideoId;
          } catch (_) {}
        }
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

      function getCurrentMetadata(expectedVideoId) {
        var title = '';
        var author = '';
        try {
          var p = getPlayer();
          if (p && typeof p.getVideoData === 'function') {
            var data = p.getVideoData();
            if (data && (!expectedVideoId || !data.video_id || String(data.video_id) === expectedVideoId)) {
              title = data.title || '';
              author = data.author || '';
            }
          }
        } catch (_) {}
        return { title: title, author: author };
      }

      function post(msg) {
        try {
          if (window.__velaPageSuperseded) return;
          if (msg && (msg.type === 'videoChanged' || msg.type === 'timeUpdate' || msg.type === 'ready' || msg.type === 'state') && isAdShowing()) {
            return;
          }
          if (msg && msg.type !== 'scrollableMenus' && !msg.videoId) {
            var vid = getCurrentVideoId();
            if (vid) msg.videoId = vid;
          }
          window.webkit.messageHandlers.velaPlayer.postMessage(msg);
        } catch (_) {}
      }

      function isAdShowing() {
        try {
          var p = getPlayer();
          if (p && p.classList && (p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting'))) {
            return true;
          }
          if (p && typeof p.getStatsForNerds === 'function') {
            var stats = p.getStatsForNerds();
            if (stats && typeof stats.debug_info === 'string' && stats.debug_info.indexOf('SSAP, AD') === 0) {
              return true;
            }
          }
        } catch (_) {}
        return false;
      }

      function markProgressIfAdvancing(v) {
        if (!v || v.paused || v.ended || v.seeking || v.readyState < 2 || isAdShowing()) return;
        var t = v.currentTime;
        if (typeof t !== 'number' || !isFinite(t)) return;
        var delta = lastObservedTime >= 0 ? (t - lastObservedTime) : 0;
        if (lastObservedTime >= 0 && delta >= 0.2 && delta < 3.0) {
          playbackProgressed = true;
          stuckPlayingSince = 0;
        }
        if (lastObservedTime < 0 || Math.abs(t - lastObservedTime) > 0.05) {
          lastObservedTime = t;
          stuckPlayingSince = 0;
        }
      }

      function kickStartPlayback(forceWake) {
        if (window.__velaPageSuperseded || isAdShowing()) return;
        if (!forceWake && (playbackProgressed || userInteracted || isUserPaused())) return;
        if (forceWake && isUserPaused()) return;

        var v = getVideo();
        if (!v || v.ended) return;

        markProgressIfAdvancing(v);
        if (!forceWake && playbackProgressed) return;

        var now = Date.now();
        if (!forceWake && (now - lastKickAt < 450 || kickAttempts >= 14)) return;

        var p = getPlayer();
        var pState = (p && typeof p.getPlayerState === 'function') ? p.getPlayerState() : null;

        if (v.paused) {
          if (!(v.readyState >= 1 || (p && typeof p.playVideo === 'function'))) return;
          lastKickAt = now;
          kickAttempts += 1;

          if (pState === 1 && p && typeof p.pauseVideo === 'function' && typeof p.playVideo === 'function') {
            playVideoElement(v);
            setTimeout(function() {
              if (v.paused && !v.ended && (forceWake || !userInteracted) && !isUserPaused() && !window.__velaPageSuperseded) {
                try { p.pauseVideo(); } catch (_) {}
                setTimeout(function() {
                  if (!v.ended && (forceWake || !userInteracted) && !isUserPaused() && !window.__velaPageSuperseded) {
                    try { p.playVideo(); } catch (_) {}
                    if (v.paused) playVideoElement(v);
                  }
                }, 80);
              }
            }, 160);
          } else if (p && typeof p.playVideo === 'function') {
            try { p.playVideo(); } catch (_) {}
            if (v.paused && v.readyState >= 2) {
              playVideoElement(v);
            }
          } else {
            playVideoElement(v);
          }
        } else if (v.readyState >= 2) {
          if (stuckPlayingSince === 0) {
            stuckPlayingSince = now;
          } else if (now - stuckPlayingSince >= 1500 && stuckRecoveryAttempts < 2) {
            stuckPlayingSince = now;
            stuckRecoveryAttempts += 1;
            lastKickAt = now;
            if (p && typeof p.pauseVideo === 'function' && typeof p.playVideo === 'function') {
              try { p.pauseVideo(); } catch (_) {}
              setTimeout(function() {
                if (!v.ended && (forceWake || !userInteracted) && !isUserPaused() && !window.__velaPageSuperseded) {
                  try { p.playVideo(); } catch (_) {}
                  playVideoElement(v);
                }
              }, 100);
            } else {
              try { v.pause(); } catch (_) {}
              setTimeout(function() {
                if (!v.ended && (forceWake || !userInteracted) && !isUserPaused() && !window.__velaPageSuperseded) {
                  playVideoElement(v);
                }
              }, 100);
            }
          }
        }
      }

      var lastReportedVideoId = '';
      var embedBlockedSent = false;
      var watchErrorSent = false;
      function reportVideoChangeIfNeeded() {
        if (window.__velaPageSuperseded) return;
        if (isAdShowing()) return;
        var vid = getCurrentVideoId();
        if (!vid || vid === lastReportedVideoId) return;
        var isInitialReport = (lastReportedVideoId === '');
        lastReportedVideoId = vid;
        watchErrorSent = false;
        if (!isInitialReport) {
          playbackProgressed = false;
          lastObservedTime = -1;
        }
        var meta = getCurrentMetadata(vid);
        var v = getVideo();
        var playerMatches = false;
        try {
          var p = getPlayer();
          var pData = p && typeof p.getVideoData === 'function' ? p.getVideoData() : null;
          playerMatches = !!(pData && pData.video_id && String(pData.video_id) === vid);
        } catch (_) {}
        var reportTime = (isInitialReport || playerMatches) && v && typeof v.currentTime === 'number' && isFinite(v.currentTime) ? v.currentTime : 0;
        var reportDuration = (isInitialReport || playerMatches) && v && typeof v.duration === 'number' && isFinite(v.duration) ? v.duration : 0;
        post({
          type: 'videoChanged',
          videoId: vid,
          title: meta.title,
          channelName: meta.author,
          time: reportTime,
          duration: reportDuration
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

      function checkEmbedError() {
        if (window.__velaPageSuperseded) return;
        if (isEmbed && !embedBlockedSent) {
          var errWrap = document.querySelector('.ytp-error .ytp-error-content-wrap');
          var errRoot = errWrap || document.querySelector('.ytp-error');
          if (!errRoot) return;
          var isVisible = true;
          if (errRoot.style && errRoot.style.display === 'none') {
            isVisible = false;
          } else if ('offsetParent' in errRoot && errRoot.offsetParent === null) {
            var style = typeof window.getComputedStyle === 'function' ? window.getComputedStyle(errRoot) : null;
            if (!style || style.display === 'none' || style.visibility === 'hidden') {
              isVisible = false;
            }
          }
          var errText = (errRoot.textContent || '').trim();
          if (isVisible && errText.length > 0) {
            embedBlockedSent = true;
            post({ type: 'embedBlocked' });
          }
          return;
        }
        if (isWatch && !watchErrorSent) {
          var watchErrRoot = document.querySelector('.ytp-error .ytp-error-content-wrap')
            || document.querySelector('.ytp-error')
            || document.querySelector('#error-screen yt-player-error-message-renderer');
          if (!watchErrRoot) return;
          var watchErrVisible = true;
          if (watchErrRoot.style && watchErrRoot.style.display === 'none') {
            watchErrVisible = false;
          } else if ('offsetParent' in watchErrRoot && watchErrRoot.offsetParent === null) {
            var watchStyle = typeof window.getComputedStyle === 'function' ? window.getComputedStyle(watchErrRoot) : null;
            if (!watchStyle || watchStyle.display === 'none' || watchStyle.visibility === 'hidden') {
              watchErrVisible = false;
            }
          }
          var watchErrText = (watchErrRoot.textContent || '').trim();
          if (watchErrVisible && watchErrText.length > 0) {
            watchErrorSent = true;
            post({ type: 'watchError', message: watchErrText });
          }
        }
      }

      function isElementVisible(el, style) {
        if (!el || !style) return false;
        if (style.display === 'none' || style.visibility === 'hidden') return false;
        var op = parseFloat(style.opacity);
        if (isFinite(op) && op <= 0.01) return false;
        return true;
      }

      function isVisibleScrollableInContainer(el, containerRect) {
        if (!el || typeof el.scrollHeight !== 'number' || typeof el.clientHeight !== 'number') return false;
        if (el.scrollHeight <= el.clientHeight + 2) return false;
        var style = typeof window.getComputedStyle === 'function' ? window.getComputedStyle(el) : null;
        if (!isElementVisible(el, style)) return false;
        var oy = String(style.overflowY || '').toLowerCase();
        var ov = String(style.overflow || '').toLowerCase();
        var scrollableOverflow = (
          oy.indexOf('auto') !== -1 || oy.indexOf('scroll') !== -1 || oy.indexOf('overlay') !== -1
          || ov.indexOf('auto') !== -1 || ov.indexOf('scroll') !== -1 || ov.indexOf('overlay') !== -1
        );
        if (!scrollableOverflow) return false;
        if (typeof el.getBoundingClientRect !== 'function') return false;
        var r = el.getBoundingClientRect();
        if (!r || r.width <= 2 || r.height <= 2) return false;
        return r.right > containerRect.left + 1
          && r.left < containerRect.right - 1
          && r.bottom > containerRect.top + 1
          && r.top < containerRect.bottom - 1;
      }

      function collectScrollableMenuRects() {
        var player = getPlayer();
        if (!player || typeof player.querySelectorAll !== 'function') return [];
        var nodes = player.querySelectorAll('.ytp-popup, .ytp-settings-menu, .ytp-contextmenu, .ytp-playlist-menu');
        if (!nodes || !nodes.length) return [];

        var seen = [];
        var rects = [];
        for (var i = 0; i < nodes.length; i++) {
          var popup = nodes[i];
          if (!popup || seen.indexOf(popup) !== -1) continue;
          seen.push(popup);

          if (popup.style && popup.style.display === 'none') continue;
          var popupStyle = typeof window.getComputedStyle === 'function' ? window.getComputedStyle(popup) : null;
          if (!isElementVisible(popup, popupStyle)) continue;
          if (typeof popup.getBoundingClientRect !== 'function') continue;

          var popupRect = popup.getBoundingClientRect();
          if (!popupRect || popupRect.width <= 2 || popupRect.height <= 2) continue;

          var hasScrollable = isVisibleScrollableInContainer(popup, popupRect);
          if (!hasScrollable && typeof popup.querySelectorAll === 'function') {
            var descendants = popup.querySelectorAll('*');
            for (var j = 0; j < descendants.length; j++) {
              if (isVisibleScrollableInContainer(descendants[j], popupRect)) {
                hasScrollable = true;
                break;
              }
            }
          }

          if (hasScrollable) {
            rects.push({
              x: Math.round(popupRect.left),
              y: Math.round(popupRect.top),
              width: Math.round(popupRect.width),
              height: Math.round(popupRect.height)
            });
          }
        }
        return rects;
      }

      var lastScrollableMenusKey = '';
      var menuSyncTimer = null;
      var menuSettleTimer1 = null;
      var menuSettleTimer2 = null;

      function syncScrollableMenus() {
        if (window.__velaPageSuperseded) return;
        var rects = collectScrollableMenuRects();
        var nextKey = JSON.stringify(rects);
        if (nextKey === lastScrollableMenusKey) return;
        lastScrollableMenusKey = nextKey;
        post({ type: 'scrollableMenus', rects: rects });
      }

      function scheduleScrollableMenuSync(includeSettle) {
        if (window.__velaPageSuperseded) return;
        if (!menuSyncTimer) {
          menuSyncTimer = setTimeout(function() {
            menuSyncTimer = null;
            syncScrollableMenus();
          }, 60);
        }
        if (includeSettle) {
          if (menuSettleTimer1 && typeof clearTimeout === 'function') clearTimeout(menuSettleTimer1);
          if (menuSettleTimer2 && typeof clearTimeout === 'function') clearTimeout(menuSettleTimer2);
          menuSettleTimer1 = setTimeout(function() {
            menuSettleTimer1 = null;
            syncScrollableMenus();
          }, 220);
          menuSettleTimer2 = setTimeout(function() {
            menuSettleTimer2 = null;
            syncScrollableMenus();
          }, 380);
        }
      }

      var timeIntervalStarted = false;
      function ensureMutationObserver() {
        if (window.__velaPageSuperseded || typeof MutationObserver !== 'function') return;
        var player = getPlayer();
        if (player) {
          if (observingPlayer === player && observer) return;
          if (observer && typeof observer.disconnect === 'function') {
            try { observer.disconnect(); } catch (_) {}
          }
          observer = new MutationObserver(scheduleAttachVideoHooks);
          observingPlayer = player;
          try {
            observer.observe(player, {
              childList: true,
              subtree: true,
              attributes: true,
              attributeFilter: ['class', 'style']
            });
          } catch (_) {}
          return;
        }
        if (!observer && document.documentElement) {
          observer = new MutationObserver(scheduleAttachVideoHooks);
          try {
            observer.observe(document.documentElement, { childList: true, subtree: true });
          } catch (_) {}
        }
      }

      function scheduleAttachVideoHooks() {
        if (window.__velaPageSuperseded) return;
        if (typeof requestAnimationFrame === 'function') {
          if (mutationRafId !== null) return;
          mutationRafId = requestAnimationFrame(function() {
            mutationRafId = null;
            if (!window.__velaPageSuperseded) attachVideoHooks();
          });
        } else {
          if (mutationThrottleTimer !== null) return;
          mutationThrottleTimer = setTimeout(function() {
            mutationThrottleTimer = null;
            if (!window.__velaPageSuperseded) attachVideoHooks();
          }, 50);
        }
      }

      function attachVideoHooks() {
        if (window.__velaPageSuperseded) return;
        ensureMutationObserver();
        scheduleScrollableMenuSync(false);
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
        v.addEventListener('loadeddata', function() {
          kickStartPlayback(false);
        });
        v.addEventListener('canplay', function() {
          kickStartPlayback(false);
        });
        v.addEventListener('play', function() {
          if (!window.__velaPageSuperseded && (Date.now() - lastTrustedInteractionAt <= 1500)) {
            explicitlyPausedByBridge = false;
            window.__velaExplicitlyPaused = false;
          }
          reportVideoChangeIfNeeded();
          post({ type: 'state', state: 1, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('playing', function() {
          if (!window.__velaPageSuperseded && (Date.now() - lastTrustedInteractionAt <= 1500)) {
            explicitlyPausedByBridge = false;
            window.__velaExplicitlyPaused = false;
          }
          reportVideoChangeIfNeeded();
          markProgressIfAdvancing(v);
          post({ type: 'state', state: 1, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('pause', function() {
          if (explicitlyPausedByBridge || window.__velaPageSuperseded || (Date.now() - lastTrustedInteractionAt <= 1500)) {
            window.__velaExplicitlyPaused = true;
          }
          post({ type: 'state', state: 2, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('waiting', function() {
          post({ type: 'state', state: 3, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('ended', function() {
          post({ type: 'state', state: 0, time: v.currentTime || 0, duration: v.duration || 0 });
        });
        v.addEventListener('timeupdate', function() {
          markProgressIfAdvancing(v);
        });
        v.addEventListener('ratechange', function() {
          post({ type: 'ready', rate: v.playbackRate || 1, muted: !!v.muted, duration: v.duration || 0 });
        });
        v.addEventListener('volumechange', function() {
          post({ type: 'ready', muted: !!v.muted, duration: v.duration || 0 });
        });

        kickStartPlayback(false);

        if (!timeIntervalStarted) {
          timeIntervalStarted = true;
          timeInterval = setInterval(function() {
            if (window.__velaPageSuperseded) return;
            reportVideoChangeIfNeeded();
            var vid = getVideo();
            if (vid && !vid.paused) {
              markProgressIfAdvancing(vid);
              post({ type: 'timeUpdate', time: vid.currentTime || 0, duration: vid.duration || 0 });
            }
          }, 1000);
        }
      }

      startupWatchdog = setInterval(function() {
        if (playbackProgressed || userInteracted || isUserPaused() || window.__velaPageSuperseded || Date.now() > startupDeadline) {
          if (startupWatchdog && typeof clearInterval === 'function') clearInterval(startupWatchdog);
          startupWatchdog = null;
          return;
        }
        kickStartPlayback(false);
      }, 350);

      document.addEventListener('visibilitychange', function() {
        if (document.visibilityState === 'visible' && !playbackProgressed) {
          kickStartPlayback(false);
        }
      });

      window.velaEnsurePlaybackStarted = function() {
        kickStartPlayback(false);
      };

      window.velaWakePlayback = function() {
        if (!window.__velaPageSuperseded && !isUserPaused()) {
          var v = getVideo();
          if (v && !v.ended && (v.paused || v.readyState >= 2)) {
            kickStartPlayback(true);
          }
        }
      };

      window.velaPlay = function() {
        explicitlyPausedByBridge = false;
        window.__velaExplicitlyPaused = false;
        userInteracted = false;
        var p = getPlayer();
        if (p && typeof p.playVideo === 'function') { p.playVideo(); return; }
        var v = getVideo();
        if (v) playVideoElement(v);
      };

      window.velaPause = function() {
        explicitlyPausedByBridge = true;
        window.__velaExplicitlyPaused = true;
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
        if (typeof sec !== 'number' || !isFinite(sec)) return;
        sec = Math.max(0, sec);
        var p = getPlayer();
        if (p && typeof p.seekTo === 'function') { p.seekTo(sec, true); return; }
        var v = getVideo();
        if (v) v.currentTime = sec;
      };

      window.velaSeekBy = function(delta) {
        if (typeof delta !== 'number' || !isFinite(delta)) return;
        var v = getVideo();
        if (!v) return;
        var rawDuration = (typeof v.duration === 'number' && isFinite(v.duration) && v.duration > 0) ? v.duration : null;
        var target = Math.max(0, (v.currentTime || 0) + delta);
        if (rawDuration !== null) target = Math.min(rawDuration, target);
        window.velaSeek(target);
        post({ type: 'timeUpdate', time: target, duration: rawDuration || 0 });
      };

      window.velaSetRate = function(rate) {
        if (typeof rate !== 'number' || !isFinite(rate)) return;
        rate = Math.min(4.0, Math.max(0.25, rate));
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
        explicitlyPausedByBridge = true;
        window.__velaExplicitlyPaused = true;
        teardownBridge();
        var v = getVideo();
        if (v) v.pause();
      };

      window.addEventListener('resize', function() {
        scheduleScrollableMenuSync(false);
      });
      document.addEventListener('click', function() {
        if (getPlayer()) scheduleScrollableMenuSync(true);
      }, true);
      document.addEventListener('pointerup', function() {
        if (getPlayer()) scheduleScrollableMenuSync(true);
      }, true);
      document.addEventListener('transitionend', function() {
        if (getPlayer()) scheduleScrollableMenuSync(true);
      }, true);
      window.velaSyncScrollableMenus = syncScrollableMenus;

      ensureMutationObserver();
      window.addEventListener('yt-navigate-finish', reportVideoChangeIfNeeded);
      window.addEventListener('popstate', reportVideoChangeIfNeeded);
      attachVideoHooks();
    })();
    """
}
