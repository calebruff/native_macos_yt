import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import VelaCore

private final class StubURLProtocol: URLProtocol {
    final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let lock = NSLock()
        private var responses: [URL: (data: Data, statusCode: Int)] = [:]
        private var hits: [URL: Int] = [:]

        func register(url: URL, data: Data, statusCode: Int = 200) {
            lock.lock()
            defer { lock.unlock() }
            responses[url] = (data, statusCode)
            hits[url] = 0
        }

        func clear(urls: [URL]) {
            lock.lock()
            defer { lock.unlock() }
            for url in urls {
                responses.removeValue(forKey: url)
                hits.removeValue(forKey: url)
            }
        }

        func handle(_ url: URL) -> (data: Data, statusCode: Int)? {
            lock.lock()
            defer { lock.unlock() }
            hits[url, default: 0] += 1
            return responses[url]
        }

        func hitCount(for url: URL) -> Int {
            lock.lock()
            defer { lock.unlock() }
            return hits[url, default: 0]
        }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "thumbs.vela.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let entry = Registry.shared.handle(url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.fileDoesNotExist))
            return
        }

        let response = HTTPURLResponse(
            url: url,
            statusCode: entry.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "image/png"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: entry.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite("ThumbnailPipeline")
struct ThumbnailPipelineTests {
    private static func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vela-thumb-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static func makeStubSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        return URLSession(configuration: config)
    }

    private static func makePNGData(width: Int, height: Int, seed: UInt8) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            let step = UInt8(truncatingIfNeeded: (index / 4) &+ Int(seed) &* 37)
            bytes[index] = step &+ seed
            bytes[index + 1] = step ^ seed
            bytes[index + 2] = UInt8(truncatingIfNeeded: Int(seed) &* 13 &+ (index % 251))
            bytes[index + 3] = 255
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let cgImage = context.makeImage() else {
            throw NSError(domain: "ThumbnailPipelineTests", code: 1)
        }

        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else {
            throw NSError(domain: "ThumbnailPipelineTests", code: 2)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "ThumbnailPipelineTests", code: 3)
        }
        return data as Data
    }

    @Test("Stores one disk file per URL across different decode pixel sizes and deduplicates downloads")
    func deduplicatesDownloadAndDiskByURL() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let url = URL(string: "https://thumbs.vela.test/\(UUID().uuidString)/cover.png")!
        let pngData = try Self.makePNGData(width: 400, height: 400, seed: 7)
        StubURLProtocol.Registry.shared.register(url: url, data: pngData)
        defer { StubURLProtocol.Registry.shared.clear(urls: [url]) }

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: 512 * 1024,
            trimWriteInterval: 1
        )

        async let firstDecode = pipeline.image(for: url, maxPixelSize: 320)
        async let secondDecode = pipeline.image(for: url, maxPixelSize: 160)
        let (img320, img160) = await (firstDecode, secondDecode)

        #expect(img320 != nil)
        #expect(img160 != nil)
        #expect(img320?.width == 320)
        #expect(img160?.width == 160)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url) == 1)

        let diskFilesAfterFirstWave = try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        #expect(diskFilesAfterFirstWave.count == 1)

        let img96 = await pipeline.image(for: url, maxPixelSize: 96)
        #expect(img96?.width == 96)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url) == 1)

        let diskFilesAfterThirdDecode = try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        #expect(diskFilesAfterThirdDecode.count == 1)
    }

    @Test("Enforces disk byte quota with LRU eviction refreshed on disk hits")
    func enforcesDiskQuotaLRU() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let id = UUID().uuidString
        let url1 = URL(string: "https://thumbs.vela.test/\(id)/1.png")!
        let url2 = URL(string: "https://thumbs.vela.test/\(id)/2.png")!
        let url3 = URL(string: "https://thumbs.vela.test/\(id)/3.png")!

        let data1 = try Self.makePNGData(width: 96, height: 96, seed: 11)
        let data2 = try Self.makePNGData(width: 96, height: 96, seed: 29)
        let data3 = try Self.makePNGData(width: 96, height: 96, seed: 53)

        StubURLProtocol.Registry.shared.register(url: url1, data: data1)
        StubURLProtocol.Registry.shared.register(url: url2, data: data2)
        StubURLProtocol.Registry.shared.register(url: url3, data: data3)
        defer { StubURLProtocol.Registry.shared.clear(urls: [url1, url2, url3]) }

        let maxQuota = max(data1.count, data3.count) + min(data1.count, data3.count) + 512
        #expect(data1.count + data2.count + data3.count > maxQuota)

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: maxQuota,
            trimWriteInterval: 1
        )

        _ = await pipeline.image(for: url1, maxPixelSize: 96)
        try await Task.sleep(for: .milliseconds(35))
        _ = await pipeline.image(for: url2, maxPixelSize: 96)
        try await Task.sleep(for: .milliseconds(35))

        // Touch url1 via a different pixel size (disk hit, not memory hit), refreshing its LRU mtime.
        let url1DiskHit = await pipeline.image(for: url1, maxPixelSize: 48)
        #expect(url1DiskHit != nil)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url1) == 1)
        try await Task.sleep(for: .milliseconds(35))

        _ = await pipeline.image(for: url3, maxPixelSize: 96)

        let usage = await pipeline.diskCacheUsage()
        #expect(usage <= maxQuota)

        let remainingFiles = try FileManager.default.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        #expect(remainingFiles.count == 2)

        // url1 should still be cached on disk (no extra network fetch at a new pixel size).
        _ = await pipeline.image(for: url1, maxPixelSize: 64)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url1) == 1)

        // url2 should have been evicted as least recently used.
        _ = await pipeline.image(for: url2, maxPixelSize: 64)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url2) == 2)
    }

    @Test("Enforces disk byte quota across many short-lived pipeline instances")
    func enforcesQuotaAcrossShortProcessLaunches() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let id = UUID().uuidString
        let sampleData = try Self.makePNGData(width: 64, height: 64, seed: 1)
        let maxQuota = sampleData.count * 3
        var urls: [URL] = []

        for index in 1...20 {
            let url = URL(string: "https://thumbs.vela.test/\(id)/short-\(index).png")!
            let payload = try Self.makePNGData(width: 64, height: 64, seed: UInt8(truncatingIfNeeded: index))
            urls.append(url)
            StubURLProtocol.Registry.shared.register(url: url, data: payload)

            // Fresh instance on each launch with large trimWriteInterval (16):
            // quota must still be audited on first write of each short launch.
            let shortLivedPipeline = ThumbnailPipeline(
                session: Self.makeStubSession(),
                diskDirectory: tempDir,
                maxDiskBytes: maxQuota,
                trimWriteInterval: 16
            )
            _ = await shortLivedPipeline.image(for: url, maxPixelSize: 64)
            let usage = await shortLivedPipeline.diskCacheUsage()
            #expect(usage <= maxQuota)
        }
        StubURLProtocol.Registry.shared.clear(urls: urls)
    }

    @Test("clearAll cancels queued prefetch tasks so they cannot write back to disk", arguments: [false, true])
    func clearAllCancelsQueuedPrefetchesWithoutDiskLeak(queued: Bool) async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let id = UUID().uuidString
        let initialURL = URL(string: "https://thumbs.vela.test/\(id)/initial.png")!
        let sampleData = try Self.makePNGData(width: 64, height: 64, seed: 7)
        StubURLProtocol.Registry.shared.register(url: initialURL, data: sampleData)

        let queuedURLs = (0..<8).map { URL(string: "https://thumbs.vela.test/\(id)/queued-\($0).png")! }
        for (idx, url) in queuedURLs.enumerated() {
            let payload = try Self.makePNGData(width: 64, height: 64, seed: UInt8(20 + idx))
            StubURLProtocol.Registry.shared.register(url: url, data: payload)
        }
        defer { StubURLProtocol.Registry.shared.clear(urls: [initialURL] + queuedURLs) }

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: 2 * 1024 * 1024,
            trimWriteInterval: 1
        )

        let loaded = await pipeline.image(for: initialURL, maxPixelSize: 64)
        #expect(loaded != nil)
        #expect(await pipeline.diskCacheUsage() > 0)

        await pipeline.clearAll()
        #expect(await pipeline.diskCacheUsage() == 0)

        if queued {
            await pipeline.prefetchThenClearForTest(urls: queuedURLs)
        }
        try await Task.sleep(for: .milliseconds(160))
        #expect(await pipeline.diskCacheUsage() == 0)
    }

    @Test("Prefetch aligns with display-scaled card pixel size so image view hits memory cache without re-download")
    func prefetchMatchesScaledCardMemoryCacheKey() async throws {
        let tempDir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: tempDir) }

        #expect(ThumbnailPipeline.targetPixelSize(points: 640, displayScale: 1.0) == 640)
        #expect(ThumbnailPipeline.targetPixelSize(points: 640, displayScale: 2.0) == 1280)

        let id = UUID().uuidString
        let url = URL(string: "https://thumbs.vela.test/\(id)/scaled-prefetch.png")!
        let payload = try Self.makePNGData(width: 240, height: 135, seed: 42)
        StubURLProtocol.Registry.shared.register(url: url, data: payload)
        defer { StubURLProtocol.Registry.shared.clear(urls: [url]) }

        let pipeline = ThumbnailPipeline(
            session: Self.makeStubSession(),
            diskDirectory: tempDir,
            maxDiskBytes: 2 * 1024 * 1024,
            trimWriteInterval: 1
        )
        let targetPixels = await MainActor.run {
            ThumbnailPipeline.targetPixelSize(
                points: ThumbnailPipeline.defaultCardThumbnailPoints,
                displayScale: ThumbnailPipeline.defaultDisplayScale()
            )
        }

        await pipeline.prefetch(urls: [url], maxPixelSize: targetPixels)
        for _ in 0..<100 where StubURLProtocol.Registry.shared.hitCount(for: url) == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        let prefetched = await pipeline.image(for: url, maxPixelSize: targetPixels)
        #expect(prefetched != nil)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url) == 1)
    }

    @Test("Card and avatar dimensions retain one display pixel per rendered point")
    func displaySizedPreviews() {
        #expect(ThumbnailPipeline.defaultCardThumbnailPoints == 360)
        #expect(ThumbnailPipeline.targetPixelSize(points: ThumbnailPipeline.defaultCardThumbnailPoints, displayScale: 1) == 360)
        #expect(ThumbnailPipeline.targetPixelSize(points: ThumbnailPipeline.defaultCardThumbnailPoints, displayScale: 2) == 720)
        #expect(ThumbnailPipeline.targetPixelSize(points: 360, displayScale: 1.25) == 450)
        #expect(ThumbnailPipeline.avatarPixelSize(points: 32, displayScale: 2) == 64)
        #expect(ThumbnailPipeline.avatarPixelSize(points: 46, displayScale: 2) == 92)
        #expect(ThumbnailPipeline.avatarPixelSize(points: 46, displayScale: 3) == 138)
        #expect(ThumbnailPipeline.normalMemoryBudget(physicalMemory: 8 * 1024 * 1024 * 1024) == 32 * 1024 * 1024)
        #expect(ThumbnailPipeline.normalMemoryBudget(physicalMemory: 16 * 1024 * 1024 * 1024) == 48 * 1024 * 1024)
    }

    @Test("Retina grid decoding reduces decoded bytes on a large image without fetching it twice")
    func gridDecodeByteReduction() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = URL(string: "https://thumbs.vela.test/\(UUID().uuidString)/wide.png")!
        let data = try Self.makePNGData(width: 1280, height: 720, seed: 4)
        StubURLProtocol.Registry.shared.register(url: url, data: data)
        defer { StubURLProtocol.Registry.shared.clear(urls: [url]) }
        let pipeline = ThumbnailPipeline(session: Self.makeStubSession(), diskDirectory: dir)
        let old = try #require(await pipeline.image(for: url, maxPixelSize: 1280))
        let new = try #require(await pipeline.image(for: url, maxPixelSize: 720))
        let oldBytes = old.bytesPerRow * old.height
        let newBytes = new.bytesPerRow * new.height
        #expect(old.width == 1280)
        #expect(new.width == 720 && new.height == 405)
        #expect(newBytes < oldBytes / 2)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: url) == 1)
        print("Synthetic 1280px → 720px decoded bytes: \(oldBytes) → \(newBytes)")
    }

    @Test("Decoded cache respects LRU byte limit independently of the disk cache")
    func memoryBudgetLRU() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = UUID().uuidString
        let urls = (0..<3).map { URL(string: "https://thumbs.vela.test/\(base)/\($0).png")! }
        let data = try Self.makePNGData(width: 64, height: 64, seed: 8)
        for url in urls { StubURLProtocol.Registry.shared.register(url: url, data: data) }
        defer { StubURLProtocol.Registry.shared.clear(urls: urls) }
        let budget = 2 * 64 * 64 * 4
        let pipeline = ThumbnailPipeline(session: Self.makeStubSession(), diskDirectory: dir, memoryBudgetBytes: budget)
        let first = try #require(await pipeline.image(for: urls[0], maxPixelSize: 64))
        let second = try #require(await pipeline.image(for: urls[1], maxPixelSize: 64))
        let touched = try #require(await pipeline.image(for: urls[0], maxPixelSize: 64))
        #expect(touched === first)
        _ = try #require(await pipeline.image(for: urls[2], maxPixelSize: 64))
        let usage = await pipeline.memoryCacheUsage
        #expect(usage.count == 2 && usage.bytes <= budget)
        let stillCached = try #require(await pipeline.image(for: urls[0], maxPixelSize: 64))
        #expect(stillCached === first)
        let recovered = try #require(await pipeline.image(for: urls[1], maxPixelSize: 64))
        #expect(recovered !== second)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: urls[1]) == 1)
        #expect(await pipeline.memoryCacheUsage.bytes <= budget)
    }

    @Test("Pressure shrinks RAM, never erases disk, preserves demand loads, and ignores stale events")
    func adaptivePressureAndRecovery() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = UUID().uuidString
        let urls = (0..<4).map { URL(string: "https://thumbs.vela.test/\(base)/\($0).png")! }
        let data = try Self.makePNGData(width: 64, height: 64, seed: 9)
        for url in urls { StubURLProtocol.Registry.shared.register(url: url, data: data) }
        defer { StubURLProtocol.Registry.shared.clear(urls: urls) }
        let budget = 4 * 64 * 64 * 4
        let pipeline = ThumbnailPipeline(session: Self.makeStubSession(), diskDirectory: dir, memoryBudgetBytes: budget)
        for url in urls { _ = try #require(await pipeline.image(for: url, maxPixelSize: 64)) }
        let diskBefore = await pipeline.diskCacheUsage()
        #expect(await pipeline.memoryCacheUsage.count == 4)
        await pipeline.receiveMemoryPressure(.warning, revision: 2)
        let warning = await pipeline.memoryCacheUsage
        #expect(warning.limit == budget / 4 && warning.count == 1)
        await pipeline.receiveMemoryPressure(.normal, revision: 1)
        #expect(await pipeline.memoryCacheUsage.limit == budget / 4)
        await pipeline.receiveMemoryPressure(.critical, revision: 3)
        #expect(await pipeline.memoryCacheUsage.count == 0)
        #expect(await pipeline.memoryCacheUsage.bytes == 0)
        await pipeline.prefetch(urls: urls, maxPixelSize: 64)
        #expect(await pipeline.activePrefetchCount == 0)
        _ = try #require(await pipeline.image(for: urls[0], maxPixelSize: 64))
        #expect(await pipeline.memoryCacheUsage.count == 0)
        #expect(await pipeline.diskCacheUsage() == diskBefore)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: urls[0]) == 1)
        await pipeline.receiveMemoryPressure(.normal, revision: 4)
        _ = try #require(await pipeline.image(for: urls[0], maxPixelSize: 64))
        #expect(await pipeline.memoryCacheUsage.count == 1)
        #expect(await pipeline.memoryCacheUsage.limit == budget)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: urls[0]) == 1)
    }

    @Test("Prefetch is globally bounded and duplicate queued keys do not consume slots")
    func boundedPrefetchAndDeduplication() async throws {
        let dir = try Self.makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = UUID().uuidString
        let urls = (0..<12).map { URL(string: "https://thumbs.vela.test/\(base)/\($0).png")! }
        let data = try Self.makePNGData(width: 64, height: 64, seed: 10)
        for url in urls { StubURLProtocol.Registry.shared.register(url: url, data: data) }
        defer { StubURLProtocol.Registry.shared.clear(urls: urls) }
        let pipeline = ThumbnailPipeline(session: Self.makeStubSession(), diskDirectory: dir)
        let (initial, duplicate, filled) = await pipeline.prefetchCountsForTest(urls: urls)
        #expect(initial == 1 && duplicate == 1 && filled == 8)
        // The ninth image was not prefetched, but the on-demand path must never
        // be blocked by the prefetch budget.
        _ = try #require(await pipeline.image(for: urls[8], maxPixelSize: 64))
        for _ in 0..<100 where await pipeline.activePrefetchCount > 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await pipeline.activePrefetchCount == 0)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: urls[0]) == 1)
        #expect(StubURLProtocol.Registry.shared.hitCount(for: urls[8]) == 1)
    }

}

private extension ThumbnailPipeline {
    func prefetchCountsForTest(urls: [URL]) -> (Int, Int, Int) {
        prefetch(urls: [urls[0]], maxPixelSize: 64)
        let initial = activePrefetchCount
        prefetch(urls: [urls[0], urls[0], urls[0]], maxPixelSize: 64)
        let duplicate = activePrefetchCount
        prefetch(urls: urls, maxPixelSize: 64)
        return (initial, duplicate, activePrefetchCount)
    }

    func prefetchThenClearForTest(urls: [URL]) {
        prefetch(urls: urls)
        clearAll()
    }
}
