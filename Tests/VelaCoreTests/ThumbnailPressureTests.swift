import CoreGraphics
import Foundation
import Testing
@testable import VelaCore

// An in-flight response can be released *after* a deterministic pressure change.
private final class HeldImageProtocol: URLProtocol {
    static let started = DispatchSemaphore(value: 0)
    static let release = DispatchSemaphore(value: 0)
    static let joined = DispatchSemaphore(value: 0)
    static func waitUntilJoined() -> Bool { joined.wait(timeout: .now() + 3) == .success }
    static func waitUntilStarted() -> Bool { started.wait(timeout: .now() + 3) == .success }
    static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "images.vela.test" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let url = request.url else { return }
        if url.lastPathComponent == "queued" {
            Self.started.signal()
            guard Self.release.wait(timeout: .now() + 5) == .success else {
                client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
                return
            }
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.png)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite(.serialized)
struct ThumbnailPressureTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let visible = URL(string: "https://images.vela.test/visible")!
    private let queued = URL(string: "https://images.vela.test/queued")!

    private func makePipeline(_ budget: Int, disk: Int = 1024) -> ThumbnailPipeline {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.protocolClasses = [HeldImageProtocol.self]
        return ThumbnailPipeline(session: URLSession(configuration: config), diskDirectory: root,
            maxDiskBytes: disk, memoryBudgetBytes: budget)
    }

    private func applyWhileDownloading(_ pipeline: ThumbnailPipeline, _ level: ThumbnailPipeline.MemoryPressure) async throws {
        await pipeline.prefetch(urls: [queued], maxPixelSize: 64)
        let started = await Task.detached { HeldImageProtocol.waitUntilStarted() }.value
        try #require(started)
        await pipeline.receiveMemoryPressure(level, revision: 1)
        HeldImageProtocol.release.signal()
        for _ in 0..<500 {
            if await pipeline.activePrefetchCount == 0 { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("Prefetch did not finish")
    }

    @Test func warningKeepsDemandedImageOverPendingPrefetch() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let sizing = makePipeline(4096, disk: 0)
        let sample = try #require(await sizing.image(for: visible, maxPixelSize: 64))
        let cost = sample.bytesPerRow * sample.height
        let pipeline = makePipeline(4 * cost, disk: 0)
        let first = try #require(await pipeline.image(for: visible, maxPixelSize: 64))
        let cached = try #require(await pipeline.image(for: visible, maxPixelSize: 64))
        try #require(first === cached)
        try await applyWhileDownloading(pipeline, .warning)
        let usage = await pipeline.memoryCacheUsage
        try #require(usage.limit == cost && usage.bytes == cost && usage.count == 1)
        let second = try #require(await pipeline.image(for: visible, maxPixelSize: 64))
        #expect(first === second)
    }

    @Test func criticalStopsSpeculativeDecodeAfterDownload() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = makePipeline(4096)
        try await applyWhileDownloading(pipeline, .critical)
        let usage = await pipeline.memoryCacheUsage
        #expect(usage.bytes == 0 && usage.count == 0)
        // In this implementation persistence is downstream of successful decode.
        let diskBytes = await pipeline.diskCacheUsage()
        #expect(diskBytes == 0)
    }

    @Test func visibleImageAdoptsInFlightPrefetchDuringPressure() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = makePipeline(4096)
        await pipeline.prefetch(urls: [queued], maxPixelSize: 64)
        let started = await Task.detached { HeldImageProtocol.waitUntilStarted() }.value
        try #require(started)
        let image = await pipeline.joinHeldDownload(queued)
        #expect(image != nil)
        #expect(await pipeline.memoryCacheUsage.bytes == 0)
        #expect(await pipeline.diskCacheUsage() == HeldImageProtocol.png.count)
    }

    @Test(arguments: [0, 1, 2])
    func pressureOnlyHonorsUncancelledConsumers(liveCount: Int) async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = makePipeline(4096)
        let url = queued
        await pipeline.prefetch(urls: [url], maxPixelSize: 64)
        let started = await Task.detached { HeldImageProtocol.waitUntilStarted() }.value
        try #require(started)
        let rows = (0..<2).map { _ in Task { await pipeline.joinImage(url) } }
        for _ in rows {
            let ready = await Task.detached { HeldImageProtocol.waitUntilJoined() }.value
            try #require(ready)
        }
        for row in rows.dropFirst(liveCount) { row.cancel() }
        await pipeline.receiveMemoryPressure(.critical, revision: 1)
        HeldImageProtocol.release.signal()
        for (index, row) in rows.enumerated() {
            let image = await row.value
            #expect((image != nil) == (index < liveCount))
        }
        #expect(await pipeline.diskCacheUsage() == (liveCount == 0 ? 0 : HeldImageProtocol.png.count))
        #expect(await pipeline.memoryCacheUsage.bytes == 0)
    }

    @Test func criticalPreventsNewPrefetchButAllowsDemand() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let pipeline = makePipeline(4096)
        await pipeline.receiveMemoryPressure(.critical, revision: 1)
        await pipeline.prefetch(urls: [visible])
        #expect(await pipeline.activePrefetchCount == 0)
        #expect(await pipeline.diskCacheUsage() == 0)
        let loaded = await pipeline.image(for: visible, maxPixelSize: 64)
        #expect(loaded != nil)
        #expect(await pipeline.diskCacheUsage() == HeldImageProtocol.png.count)
        #expect(await pipeline.memoryCacheUsage.bytes == 0)
    }
}

private extension ThumbnailPipeline {
    func joinImage(_ url: URL) async -> CGImage? {
        // Actor isolation keeps the signal behind the registration of this row.
        Task { signalJoined() }
        return await image(for: url, maxPixelSize: 64)
    }

    func signalJoined() {
        HeldImageProtocol.joined.signal()
    }

    func joinHeldDownload(_ url: URL) async -> CGImage? {
        // This task inherits the actor. It can only release the response once
        // the visible request below has joined the pending download and yielded.
        Task {
            receiveMemoryPressure(.critical, revision: 1)
            HeldImageProtocol.release.signal()
        }
        return await image(for: url, maxPixelSize: 64)
    }
}
