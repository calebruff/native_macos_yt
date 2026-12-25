import Foundation
import Observation
import Testing
@testable import VelaCore
@testable import VelaState

@Suite @MainActor
struct LibraryPresentationTests {
    private let service = MockInnerTubeService()
    private let item = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "UC1",
                                 channelAvatarURL: URL(string: "https://example.invalid/card"))

    @Test(arguments: [true, false])
    func confirmationFollowsOnlyTheEditedVideo(initiallySaved: Bool) async throws {
        let library = AccountLibrary()
        let membership = library.watchLater
        if initiallySaved { membership.seed(["A"]) }
        let watch = WatchStore(video: item, library: library, isSessionActive: { true })
        await watch.toggleWatchLater(using: service)
        let message = try #require(watch.actionMessage)
        #expect(message.contains(initiallySaved ? "Удалено" : "Добавлено"))
        membership.applyPage(["B"], at: membership.beginRead(), complete: false)
        #expect(watch.actionMessage == message)

        // Track just the label, without also observing the button.
        await confirmation("External changes refresh the visible confirmation") { changed in
            withObservationTracking {
                _ = watch.actionMessage
            } onChange: {
                changed()
            }
            membership.applyPage(initiallySaved ? ["A"] : [], at: membership.beginRead(), complete: true)
        }
        #expect(watch.actionMessage == nil)
        membership.observe("A", value: !initiallySaved, at: membership.beginRead())
        #expect(watch.actionMessage == nil)
        await watch.toggleWatchLater(using: service)
        #expect(await service.watchLaterActions.map(\.add) == [!initiallySaved, initiallySaved])
    }

    @Test(arguments: [true, false])
    func partialDetailsUseTheCorrectOwner(sameOwner: Bool) async throws {
        let watch = WatchStore(video: item)
        let avatar = try #require(URL(string: "https://example.invalid/details"))
        await service.setWatchDetailsHandler { id in
            // The first page gets its owner ID from the original card.
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", channelAvatarURL: avatar,
                         subscriberCountText: "42", isSubscribed: true)
        }
        await watch.loadDetails(using: service)
        let newID = sameOwner ? "UC1" : "UC2"
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Updated", channelName: "", channelId: newID)
        }
        await watch.reload(using: service)
        let details = try #require(watch.details)
        #expect(details.channelName == (sameOwner ? "One" : ""))
        #expect(details.channelAvatarURL == (sameOwner ? avatar : nil))
        #expect(details.subscriberCountText == (sameOwner ? "42" : nil))
        #expect(watch.activeChannelId == newID)
        #expect(watch.activeChannelName == details.channelName)
        #expect(watch.activeChannelAvatarURL == details.channelAvatarURL)
        #expect((watch.activeChannelSummary != nil) == sameOwner)
        #expect(watch.isSubscribed == sameOwner)
        await watch.toggleSubscribe(using: service)
        let sent = try #require(await service.subscriptionActions.last)
        #expect(sent.channelId == newID && sent.subscribe == !sameOwner)
    }

    @Test func ownerCorrectionOnFirstLoadRejectsOriginalCardAvatar() async {
        let watch = WatchStore(video: item)
        #expect(watch.activeChannelAvatarURL == item.channelAvatarURL)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "Two", channelId: "UC2")
        }
        await watch.loadDetails(using: service)
        #expect(watch.activeChannelSummary == ChannelSummary(id: "UC2", title: "Two"))
    }

    @Test(arguments: [true, false])
    func cancelledCardCannotPublishFailedOrPreviousSessionSave(changeAccount: Bool) async {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = SnapshotCache(directory: root.appendingPathComponent("cache"))
        let images = ThumbnailPipeline(diskDirectory: root.appendingPathComponent("images"))
        let auth = MockAuthSession(snapshotCache: cache, thumbnailPipeline: images)
        let app = AppState(innerTube: service, playerEngine: MockPlaybackEngine(), auth: auth,
                           snapshotCache: cache, thumbnailPipeline: images)
        let gate = AsyncGate()
        await service.setEditWatchLaterHandler { _, _ in
            await gate.arriveAndWaitForRelease()
            if !changeAccount { throw CancellationError() }
        }
        let saving = Task { await app.saveToWatchLater(videoId: "A") }
        await gate.waitUntilArrived()
        saving.cancel()
        if changeAccount {
            auth.credentials = AuthCredentials(cookieHeader: "SAPISID=second", sapisid: "second")
            await app.onAuthenticated()
        }
        await gate.release()
        await saving.value
        #expect(!app.isVideoInWatchLater("A"))
    }
}
