import Foundation
import Testing
@testable import VelaCore
@testable import VelaState

@Suite @MainActor
struct WatchLifecycleTests {
    private let service = MockInnerTubeService()
    private let video = VideoItem(id: "A", title: "Alpha", channelName: "One", channelId: "UC1")

    @Test(arguments: [true, false], [true, false])
    func replacementOwnsDetailsUntilItFinishes(oldFirst: Bool, cancellationError: Bool) async {
        let store = WatchStore(video: video)
        let stale = AsyncGate()
        let fresh = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await stale.arriveAndWaitForRelease()
            if cancellationError { throw CancellationError() }
            return WatchDetails(videoId: id, title: "Old", channelName: "One", isSavedToWatchLater: false)
        }
        let leaving = Task { await store.loadDetails(using: service) }
        await stale.waitUntilArrived()
        leaving.cancel()
        #expect(!store.isLoadingDetails)
        await service.setWatchDetailsHandler { id in
            await fresh.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Fresh", channelName: "One", isSavedToWatchLater: true)
        }
        let returning = Task { await store.loadDetails(using: service) }
        await fresh.waitUntilArrived()
        if oldFirst {
            await stale.release()
            await leaving.value
            #expect(store.isLoadingDetails && store.details == nil && store.detailsError == nil)
        }
        await fresh.release()
        await returning.value
        if !oldFirst {
            await stale.release()
            await leaving.value
        }
        #expect(!store.isLoadingDetails && store.detailsError == nil)
        #expect(store.details?.title == "Fresh" && store.isSavedToWatchLater)
        await store.toggleWatchLater(using: service)
        #expect(await service.watchLaterActions.map(\.add) == [false])
    }

    @Test(arguments: [true, false])
    func overlappingAppearancesKeepOneLiveDetailsRead(cancelFirst: Bool) async {
        let store = WatchStore(video: video)
        let gate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await gate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "First", channelName: "One", isSavedToWatchLater: true)
        }
        let first = Task { await store.loadDetails(using: service) }
        await gate.waitUntilArrived()
        await service.setWatchDetailsHandler { _ in
            Issue.record("A second appearance must join the live request")
            throw URLError(.badServerResponse)
        }
        // Enter the second appearance before SwiftUI cancels the outgoing one.
        let second = Task.immediate { @MainActor in await store.loadDetails(using: service) }
        if cancelFirst { first.cancel() } else { second.cancel() }
        #expect(store.isLoadingDetails)
        await gate.release()
        await first.value
        await second.value
        #expect(store.details?.title == "First" && store.isSavedToWatchLater)
        #expect(!store.isLoadingDetails && store.detailsError == nil)
    }

    @Test func lastReaderCancellationAndRetargetRejectBothLateResults() async {
        let library = AccountLibrary(namespace: "session")
        let store = WatchStore(video: video, library: library, isSessionActive: { true })
        let firstGate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await firstGate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Old", channelName: "One", isLiked: true)
        }
        let first = Task { await store.loadDetails(using: service) }
        await firstGate.waitUntilArrived()
        let second = Task.immediate { @MainActor in await store.loadDetails(using: service) }
        first.cancel()
        second.cancel()
        #expect(!store.isLoadingDetails)
        let secondGate = AsyncGate()
        await service.setWatchDetailsHandler { id in
            await secondGate.arriveAndWaitForRelease()
            return WatchDetails(videoId: id, title: "Replaced", channelName: "One", isSavedToWatchLater: true)
        }
        let third = Task { await store.loadDetails(using: service) }
        await secondGate.waitUntilArrived()
        store.retarget(to: VideoItem(id: "B", title: "Beta", channelName: "Two"))
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Beta", channelName: "Two", isSavedToWatchLater: true)
        }
        await store.loadDetails(using: service)
        await secondGate.release()
        await third.value
        await firstGate.release()
        await first.value
        await second.value
        #expect(store.details?.videoId == "B" && store.detailsError == nil)
        #expect(library.likes.ids.isEmpty && library.watchLater.ids == ["B"])
    }

    @Test(arguments: [true, false])
    func cancelledCommentsCannotUnlockOrReplaceNewReader(oldFirst: Bool) async {
        let store = WatchStore(video: video)
        await service.setWatchDetailsHandler { id in
            WatchDetails(videoId: id, title: "Alpha", channelName: "One", commentsContinuation: "start")
        }
        await store.loadDetails(using: service)
        let stale = AsyncGate()
        let fresh = AsyncGate()
        await service.setCommentsHandler { _ in
            await stale.arriveAndWaitForRelease()
            throw URLError(.timedOut)
        }
        let first = Task { await store.loadInitialCommentsIfNeeded(using: service) }
        await stale.waitUntilArrived()
        first.cancel()
        #expect(!store.isLoadingComments && store.commentsContinuation == "start")
        await service.setCommentsHandler { token in
            #expect(token == "start")
            await fresh.arriveAndWaitForRelease()
            return CommentsPage(items: [
                CommentItem(id: "new", authorName: "One", publishedText: "", contentText: "OK")
            ], continuation: "next")
        }
        let second = Task { await store.loadInitialCommentsIfNeeded(using: service) }
        await fresh.waitUntilArrived()
        let third = Task.immediate { @MainActor in await store.loadInitialCommentsIfNeeded(using: service) }
        second.cancel()
        #expect(store.isLoadingComments)
        if oldFirst {
            await stale.release()
            await first.value
            #expect(store.isLoadingComments && store.commentsError == nil)
        }
        await fresh.release()
        await second.value
        await third.value
        if !oldFirst {
            await stale.release()
            await first.value
        }
        #expect(!store.isLoadingComments && !store.isLoadingMoreComments)
        #expect(store.comments.map(\.id) == ["new"] && store.commentsError == nil)
        #expect(store.commentsContinuation == "next")
    }
}
