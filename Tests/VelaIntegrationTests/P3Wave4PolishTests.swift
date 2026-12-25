import AppKit
import Foundation
import Observation
import Synchronization
import Testing
@testable import VelaCore
@testable import VelaPlayback
@testable import VelaState

private final class P3StubImageProtocol: URLProtocol {
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "p3-images.vela.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else { return }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "image/png"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.png)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite @MainActor
struct P3Wave4PolishTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("vela-p3-wave4-\(UUID().uuidString)")

    @Test("WatchDetails.preservingOmittedPresentation preserves provenance flags when reusing previous fields")
    func preservingOmittedPresentationPreservesProvenanceFlags() {
        let previousExplicit = WatchDetails(
            videoId: "vid1",
            title: "Original",
            descriptionText: "",
            channelName: "One",
            channelId: "UC1",
            commentsCountText: "0",
            descriptionWasPresent: true,
            commentsAvailabilityKnown: true
        )
        let partialOmitted = WatchDetails(
            videoId: "vid1",
            title: "",
            descriptionText: "",
            channelName: "",
            descriptionWasPresent: false,
            commentsAvailabilityKnown: false
        )
        let mergedExplicit = partialOmitted.preservingOmittedPresentation(from: previousExplicit, previousChannelId: "UC1")
        #expect(mergedExplicit.title == "Original")
        #expect(mergedExplicit.descriptionText == "")
        #expect(mergedExplicit.descriptionWasPresent == true)
        #expect(mergedExplicit.commentsCountText == "0")
        #expect(mergedExplicit.commentsAvailabilityKnown == true)
        #expect(mergedExplicit.hasKnownCommentsAvailability)

        let previousLegacy = WatchDetails(
            videoId: "vid2",
            title: "Legacy",
            descriptionText: "Body",
            channelName: "Two",
            channelId: "UC2",
            commentsContinuation: "root"
        )
        let partialLegacyOmitted = WatchDetails(
            videoId: "vid2",
            title: "",
            descriptionText: "",
            channelName: "",
            descriptionWasPresent: false,
            commentsAvailabilityKnown: false
        )
        let mergedLegacy = partialLegacyOmitted.preservingOmittedPresentation(from: previousLegacy, previousChannelId: "UC2")
        #expect(mergedLegacy.descriptionText == "Body")
        #expect(mergedLegacy.descriptionWasPresent == nil)
        #expect(mergedLegacy.commentsContinuation == "root")
        #expect(mergedLegacy.commentsAvailabilityKnown == nil)
        #expect(mergedLegacy.hasKnownCommentsAvailability)
    }

    @Test("ThumbnailPipeline zero memory limit fast-path clears cached bitmaps immediately")
    func thumbnailPipelineCriticalPressureFastPathClearsMemoryCache() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.protocolClasses = [P3StubImageProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let pipeline = ThumbnailPipeline(
            session: session,
            diskDirectory: root.appendingPathComponent("thumbs"),
            maxDiskBytes: 1024 * 1024,
            memoryBudgetBytes: 1024 * 1024
        )
        let imageURL = try #require(URL(string: "https://p3-images.vela.test/sample.png"))
        let loaded = await pipeline.image(for: imageURL, maxPixelSize: 64)
        #expect(loaded != nil)
        let before = await pipeline.memoryCacheUsage
        #expect(before.count == 1 && before.bytes > 0)

        await pipeline.receiveMemoryPressure(.critical, revision: 1)
        let after = await pipeline.memoryCacheUsage
        #expect(after.limit == 0)
        #expect(after.count == 0)
        #expect(after.bytes == 0)
    }

    @Test("AuthSessionManager.syncSessionCookies updates credentials before firing onAccountWillChange")
    func syncSessionCookiesUpdatesCredentialsBeforeAccountWillChange() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let innerTube = MockInnerTubeService()
        let cookieA = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "SAPISID",
            .value: "account-a"
        ]))
        let cookieB = try #require(HTTPCookie(properties: [
            .domain: ".youtube.com",
            .path: "/",
            .name: "SAPISID",
            .value: "account-b"
        ]))
        let store = InMemoryCookieStore(cookies: [cookieA])
        let auth = AuthSessionManager(
            innerTube: innerTube,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs,
            cookieStore: store
        )
        await auth.restoreSession()
        let namespaceA = auth.credentials.cacheNamespace

        var observedNamespaceInCallback: String?
        auth.onAccountWillChange = {
            observedNamespaceInCallback = auth.credentials.cacheNamespace
        }
        store.cookies = [cookieB]
        let syncResult = await auth.syncSessionCookies()
        #expect(syncResult == .accountChanged)
        #expect(observedNamespaceInCallback != nil)
        #expect(observedNamespaceInCallback != namespaceA)
        #expect(observedNamespaceInCallback == auth.credentials.cacheNamespace)
    }

    @Test("AppState.isActiveFeedRefreshing observes fresh FeedStore insertions and PiP tracks LRU access")
    func activeFeedRefreshingObservationAndPiPLRU() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let engine = MockPlaybackEngine()
        let auth = MockAuthSession(snapshotCache: snapshots, thumbnailPipeline: thumbs)
        let appState = AppState(
            innerTube: service,
            playerEngine: engine,
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        let observationNotified = Mutex(false)
        withObservationTracking {
            _ = appState.isActiveFeedRefreshing
        } onChange: {
            observationNotified.withLock { $0 = true }
        }
        let homeStore = appState.feedStore(for: .home)
        #expect(observationNotified.withLock { $0 })
        #expect(homeStore.source == .home)

        let v1 = VideoItem(id: "vid_1", title: "One", channelName: "C1")
        appState.openVideo(v1)
        let tab1 = try #require(appState.activeVideoTab)
        engine.currentTime = 42
        appState.selectBrowseTab()

        appState.togglePictureInPicture()
        #expect(engine.enterPictureInPictureCallCount == 1)
        #expect(appState.pictureInPictureTabID == tab1.id)

        // Open 14 more tabs so we hit maxOpenVideoTabs (15), then restore tab1 from PiP so it becomes MRU.
        for i in 2...15 {
            _ = appState.openVideoInBackgroundTab(VideoItem(id: "vid_\(i)", title: "V\(i)", channelName: "C"))
        }
        appState.restoreFromPictureInPicture()
        #expect(appState.activeVideoTabID == tab1.id)
        #expect(appState.openVideoTabs.count == 15)

        let vid2ID = try #require(appState.openVideoTabs.first(where: { $0.video.id == "vid_2" })?.id)
        let vid15ID = try #require(appState.openVideoTabs.first(where: { $0.video.id == "vid_15" })?.id)
        appState.selectVideoTab(vid15ID, autoStartIfIdle: false)
        _ = appState.openVideoInBackgroundTab(VideoItem(id: "vid_16", title: "V16", channelName: "C"))
        #expect(appState.openVideoTabs.contains(where: { $0.id == tab1.id }))
        #expect(!appState.openVideoTabs.contains(where: { $0.id == vid2ID }))
    }

    @Test("Search history removal before disk merge matches case-insensitively and loadSidebarMetadata batches unsubscribed IDs")
    func searchHistoryCaseInsensitiveMergeAndSidebarUnsubscribedBatch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let snapshots = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let thumbs = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let service = MockInnerTubeService()
        let creds = AuthCredentials(cookieHeader: "SAPISID=p3-test", sapisid: "p3-test")
        let namespace = try #require(creds.cacheNamespace)
        await snapshots.save(SearchHistory(queries: ["SwiftUI", "macOS"]), key: "search_history", namespace: namespace)
        await snapshots.save(
            [
                ChannelSummary(id: "UC1", title: "Keep"),
                ChannelSummary(id: "UC2", title: "Drop2"),
                ChannelSummary(id: "UC3", title: "Drop3")
            ],
            key: "subscribed_channels",
            namespace: namespace
        )

        let auth = MockAuthSession(
            credentials: AuthCredentials(cookieHeader: ""),
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )
        let appState = AppState(
            innerTube: service,
            playerEngine: MockPlaybackEngine(),
            auth: auth,
            snapshotCache: snapshots,
            thumbnailPipeline: thumbs
        )

        auth.credentials = creds
        await service.setSubscriptionPageHandler {
            SubscriptionPage(
                channels: [ChannelSummary(id: "UC1", title: "Keep")],
                unsubscribedIDs: ["UC2", "UC3"],
                isComplete: false
            )
        }

        // Remove lowercase "swiftui" while disk merge is pending for mixed-case "SwiftUI".
        appState.removeSearchHistoryItem("swiftui")
        await appState.bootstrap()

        #expect(appState.searchHistory.queries == ["macOS"])
        #expect(appState.subscribedChannels.map(\.id) == ["UC1"])

        let tab2 = appState.openVideoInBackgroundTab(
            VideoItem(id: "vid_uc2", title: "Video 2", channelName: "Drop2", channelId: "UC2")
        )
        let watch2 = appState.watchStore(for: tab2)
        appState.updateSubscriptionStatus(channelId: "UC2", subscribed: true)
        try #require(appState.subscribedChannels.contains(where: { $0.id == "UC2" }))
        try #require(watch2.isSubscribed)

        await appState.loadSidebarMetadata(force: true)
        #expect(appState.subscribedChannels.map(\.id) == ["UC1"])
        #expect(!watch2.isSubscribed)
    }
}

@MainActor
private final class InMemoryCookieStore: CookieStoreProviding {
    var cookies: [HTTPCookie]

    init(cookies: [HTTPCookie]) {
        self.cookies = cookies
    }

    func allCookies() async -> [HTTPCookie] {
        cookies
    }

    func deleteCookie(_ cookie: HTTPCookie) async {
        cookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain }
    }
}
