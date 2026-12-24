import AppKit
import CryptoKit
import Foundation
import Dispatch
import ImageIO
import Synchronization

// Dispatch delivers pressure events on a private serial queue. The sequence
// prevents an older event from arriving at the actor after a newer one.
private final class ThumbnailMemoryPressureMonitor: @unchecked Sendable {
    private let source: any DispatchSourceMemoryPressure
    private var revision: UInt64 = 0

    init(onEvent: @escaping @Sendable (ThumbnailPipeline.MemoryPressure, UInt64) -> Void) {
        source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.normal, .warning, .critical],
            queue: DispatchQueue(label: "Vela.thumbnail-memory-pressure", qos: .utility)
        )
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let event = self.source.data
            let level: ThumbnailPipeline.MemoryPressure
            if event.contains(.critical) {
                level = .critical
            } else if event.contains(.warning) {
                level = .warning
            } else if event.contains(.normal) {
                level = .normal
            } else {
                return
            }
            self.revision &+= 1
            onEvent(level, self.revision)
        }
        source.activate()
    }

    deinit { source.cancel() }
}

public actor ThumbnailPipeline {
    public static let shared: ThumbnailPipeline = {
        let pipeline = ThumbnailPipeline()
        Task { await pipeline.startMemoryPressureMonitoring() }
        return pipeline
    }()

    // Shared cap for the 275–360 pt video and playlist grids. Using the
    // upper bound also keeps the prefetch and displayed-image keys identical.
    public static let defaultCardThumbnailPoints: Int = 360

    public static func targetPixelSize(points: Int, displayScale: CGFloat) -> Int {
        max(120, Int(ceil(Double(points) * Double(max(1.0, displayScale)))))
    }

    public static func avatarPixelSize(points: CGFloat, displayScale: CGFloat) -> Int {
        // The old path multiplied by the backing scale twice (2x on Retina).
        // Keep a small minimum for legibility and reuse on lower-DPI screens.
        max(64, Int(ceil(points * max(1.0, displayScale))))
    }

    internal enum MemoryPressure: Sendable { case normal, warning, critical }

    internal static func normalMemoryBudget(physicalMemory: UInt64) -> Int {
        physicalMemory <= 8 * 1024 * 1024 * 1024 ? 32 * 1024 * 1024 : 48 * 1024 * 1024
    }

    private struct MemoryEntry {
        let image: CGImage
        let cost: Int
        var lastAccess: UInt64
    }

    @MainActor
    public static func defaultDisplayScale() -> CGFloat {
        max(1.0, NSScreen.main?.backingScaleFactor ?? NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
    }

    private var memoryCache: [String: MemoryEntry] = [:]
    private var memoryCacheBytes = 0
    private var memoryAccessTick: UInt64 = 0
    private let normalMemoryLimit: Int
    private var currentMemoryLimit: Int
    private let maxMemoryEntries = 240
    private var pressure: MemoryPressure = .normal
    private var lastPressureRevision: UInt64 = 0
    private var pressureMonitor: ThumbnailMemoryPressureMonitor?
    private let session: URLSession
    private let diskDirectory: URL
    private let maxDiskBytes: Int
    private let trimWriteInterval: Int
    private var writesSinceLastTrim = 0
    private var estimatedDiskBytes: Int?
    private var cacheGeneration: UInt64 = 0
    private final class ImageRequest: Sendable {
        let task: Task<CGImage?, Never>
        // Cancellation can run off-actor while the shared task is suspended.
        // Drop demand synchronously, before a racing response can start decoding.
        private let consumers = Mutex<Set<UUID>>([])

        init(task: Task<CGImage?, Never>) { self.task = task }

        var hasDemand: Bool { consumers.withLock { !$0.isEmpty } }

        func result(prefetch: Bool, isolation: isolated (any Actor)? = #isolation) async -> CGImage? {
            if prefetch { return await task.value }
            let id = UUID()
            consumers.withLock { _ = $0.insert(id) }
            defer { consumers.withLock { _ = $0.remove(id) } }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                self.consumers.withLock { _ = $0.remove(id) }
            }
        }
    }
    private var inFlight: [String: ImageRequest] = [:]
    private var inFlightDownloads: [String: Task<Data?, Never>] = [:]
    private var prefetchTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]
    private let maxPrefetchTasks = 8

    public init(
        session: URLSession? = nil,
        diskDirectory: URL? = nil,
        maxDiskBytes: Int = 80 * 1024 * 1024,
        trimWriteInterval: Int = 16,
        memoryBudgetBytes: Int? = nil
    ) {
        let budget = max(0, memoryBudgetBytes ?? Self.normalMemoryBudget(physicalMemory: ProcessInfo.processInfo.physicalMemory))
        normalMemoryLimit = budget
        currentMemoryLimit = budget

        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.httpMaximumConnectionsPerHost = 8
            config.timeoutIntervalForRequest = 12
            self.session = URLSession(configuration: config)
        }

        if let diskDirectory {
            self.diskDirectory = diskDirectory
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.diskDirectory = cachesBase.appendingPathComponent("VelaThumbnails", isDirectory: true)
        }

        self.maxDiskBytes = max(0, maxDiskBytes)
        self.trimWriteInterval = max(1, trimWriteInterval)
        try? FileManager.default.createDirectory(at: self.diskDirectory, withIntermediateDirectories: true)
    }

    private func startMemoryPressureMonitoring() {
        guard pressureMonitor == nil else { return }
        pressureMonitor = ThumbnailMemoryPressureMonitor { [weak self] level, revision in
            Task { await self?.receiveMemoryPressure(level, revision: revision) }
        }
    }

    internal func receiveMemoryPressure(_ level: MemoryPressure, revision: UInt64) {
        guard revision > lastPressureRevision else { return }
        lastPressureRevision = revision
        pressure = level
        switch level {
        case .normal: currentMemoryLimit = normalMemoryLimit
        case .warning: currentMemoryLimit = normalMemoryLimit / 4
        case .critical: currentMemoryLimit = 0
        }
        trimMemoryCache()
    }

    internal var memoryCacheUsage: (bytes: Int, count: Int, limit: Int) {
        (memoryCacheBytes, memoryCache.count, currentMemoryLimit)
    }

    internal var activePrefetchCount: Int { prefetchTasks.count }

    private func cachedImage(for key: String) -> CGImage? {
        guard var entry = memoryCache[key] else { return nil }
        memoryAccessTick &+= 1
        entry.lastAccess = memoryAccessTick
        memoryCache[key] = entry
        return entry.image
    }

    private func cacheImage(_ image: CGImage, for key: String) {
        let (cost, overflow) = image.bytesPerRow.multipliedReportingOverflow(by: image.height)
        guard !overflow, cost > 0, cost <= currentMemoryLimit else { return }
        if let existing = memoryCache.removeValue(forKey: key) {
            memoryCacheBytes -= existing.cost
        }
        memoryAccessTick &+= 1
        memoryCache[key] = MemoryEntry(image: image, cost: cost, lastAccess: memoryAccessTick)
        memoryCacheBytes += cost
        trimMemoryCache()
    }

    private func trimMemoryCache() {
        while memoryCacheBytes > currentMemoryLimit || memoryCache.count > maxMemoryEntries {
            guard let victim = memoryCache.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { break }
            memoryCacheBytes -= victim.value.cost
            memoryCache.removeValue(forKey: victim.key)
        }
    }

    public func image(for url: URL, maxPixelSize: Int = 720) async -> CGImage? {
        await image(for: url, maxPixelSize: maxPixelSize, prefetch: false)
    }

    private func shouldDecode(_ key: String, generation: UInt64) -> Bool {
        !Task.isCancelled && generation == cacheGeneration &&
            (pressure == .normal || inFlight[key]?.hasDemand == true)
    }

    private func image(for url: URL, maxPixelSize: Int, prefetch: Bool) async -> CGImage? {
        guard !Task.isCancelled, !prefetch || pressure == .normal else { return nil }
        let generation = cacheGeneration
        let memoryKey = Self.memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        if let cached = cachedImage(for: memoryKey) { return cached }

        if let request = inFlight[memoryKey] {
            let existingResult = await request.result(prefetch: prefetch)
            guard cacheGeneration == generation, !Task.isCancelled else { return nil }
            if let existingResult, !prefetch || pressure == .normal {
                cacheImage(existingResult, for: memoryKey)
            }
            return existingResult
        }

        let diskKey = Self.diskCacheKey(for: url)
        let diskURL = diskDirectory.appendingPathComponent(diskKey)

        let task = Task<CGImage?, Never> {
            guard self.shouldDecode(memoryKey, generation: generation) else { return nil }
            if let diskData = Self.readDiskData(at: diskURL),
               let decoded = Self.downsample(data: diskData, maxPixelSize: maxPixelSize) {
                guard !Task.isCancelled, self.cacheGeneration == generation else { return nil }
                Self.touchDiskFile(at: diskURL)
                return decoded
            }

            guard let data = await self.downloadOriginalData(for: url, diskKey: diskKey, generation: generation),
                  self.shouldDecode(memoryKey, generation: generation),
                  let decoded = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                return nil
            }

            guard self.shouldDecode(memoryKey, generation: generation) else { return nil }
            self.persistOriginalDataToDisk(data, at: diskURL, expectedGeneration: generation)
            return decoded
        }

        let request = ImageRequest(task: task)
        inFlight[memoryKey] = request
        let result = await request.result(prefetch: prefetch)
        guard cacheGeneration == generation else { return nil }
        inFlight[memoryKey] = nil

        guard !Task.isCancelled else { return nil }
        if let result, !prefetch || pressure == .normal {
            cacheImage(result, for: memoryKey)
        }
        return result
    }

    public func prefetch(urls: [URL], maxPixelSize: Int = 720) {
        guard pressure == .normal, currentMemoryLimit > 0 else { return }
        let generation = cacheGeneration
        for url in urls.prefix(16) {
            guard prefetchTasks.count < maxPrefetchTasks else { break }
            let key = Self.memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
            if memoryCache[key] != nil || inFlight[key] != nil || prefetchTasks[key] != nil { continue }
            let prefetchID = UUID()
            let task = Task(priority: .utility) {
                defer {
                    if self.prefetchTasks[key]?.id == prefetchID {
                        self.prefetchTasks.removeValue(forKey: key)
                    }
                }
                guard !Task.isCancelled, self.cacheGeneration == generation, self.pressure == .normal else { return }
                _ = await self.image(for: url, maxPixelSize: maxPixelSize, prefetch: true)
            }
            prefetchTasks[key] = (id: prefetchID, task: task)
        }
    }

    public func clearAll() {
        cacheGeneration &+= 1
        memoryCache.removeAll()
        memoryCacheBytes = 0
        memoryAccessTick = 0
        for entry in prefetchTasks.values {
            entry.task.cancel()
        }
        prefetchTasks.removeAll()
        for request in inFlight.values {
            request.task.cancel()
        }
        inFlight.removeAll()
        for task in inFlightDownloads.values {
            task.cancel()
        }
        inFlightDownloads.removeAll()
        writesSinceLastTrim = 0
        estimatedDiskBytes = 0
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    public func diskCacheUsage() -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }

        var total = 0
        for fileURL in entries {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            total += size
        }
        return total
    }

    @discardableResult
    public func trimDiskCacheIfNeeded() -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
            estimatedDiskBytes = 0
            return 0
        }

        struct DiskEntry {
            let url: URL
            let size: Int
            let modifiedAt: Date
        }

        var files: [DiskEntry] = []
        var totalBytes = 0

        for fileURL in entries {
            guard let values = try? fileURL.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            let modified = values.contentModificationDate ?? .distantPast
            files.append(DiskEntry(url: fileURL, size: size, modifiedAt: modified))
            totalBytes += size
        }

        guard totalBytes > maxDiskBytes else {
            estimatedDiskBytes = totalBytes
            return totalBytes
        }

        files.sort {
            if $0.modifiedAt != $1.modifiedAt {
                return $0.modifiedAt < $1.modifiedAt
            }
            return $0.url.lastPathComponent < $1.url.lastPathComponent
        }

        for entry in files {
            guard totalBytes > maxDiskBytes else { break }
            if (try? FileManager.default.removeItem(at: entry.url)) != nil {
                totalBytes -= entry.size
            }
        }
        estimatedDiskBytes = totalBytes
        return totalBytes
    }

    private func downloadOriginalData(for url: URL, diskKey: String, generation: UInt64) async -> Data? {
        if let existing = inFlightDownloads[diskKey] {
            let data = await existing.value
            guard !Task.isCancelled, cacheGeneration == generation else { return nil }
            return data
        }

        let downloadTask = Task<Data?, Never> { [session] in
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode) else {
                return nil
            }
            return data
        }

        inFlightDownloads[diskKey] = downloadTask
        let result = await downloadTask.value
        guard cacheGeneration == generation else { return nil }
        inFlightDownloads[diskKey] = nil
        return result
    }

    private func persistOriginalDataToDisk(_ data: Data, at diskURL: URL, expectedGeneration: UInt64) {
        guard cacheGeneration == expectedGeneration, maxDiskBytes > 0, data.count <= maxDiskBytes else { return }
        let previousSize = (try? diskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if (try? data.write(to: diskURL, options: .atomic)) != nil {
            Self.touchDiskFile(at: diskURL)
            if let currentEstimate = estimatedDiskBytes {
                let updatedEstimate = max(0, currentEstimate - previousSize) + data.count
                estimatedDiskBytes = updatedEstimate
                writesSinceLastTrim += 1
                if updatedEstimate > maxDiskBytes || writesSinceLastTrim >= trimWriteInterval {
                    writesSinceLastTrim = 0
                    trimDiskCacheIfNeeded()
                }
            } else {
                writesSinceLastTrim = 0
                trimDiskCacheIfNeeded()
            }
        }
    }

    private nonisolated static func readDiskData(at diskURL: URL) -> Data? {
        try? Data(contentsOf: diskURL)
    }

    private nonisolated static func touchDiskFile(at diskURL: URL) {
        try? FileManager.default.setAttributes(
            [.modificationDate: Date()],
            ofItemAtPath: diskURL.path
        )
    }

    private static func downsample(data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, downsampleOptions as CFDictionary)
    }

    private static func memoryCacheKey(for url: URL, maxPixelSize: Int) -> String {
        sha256Hex("\(url.absoluteString)|\(maxPixelSize)")
    }

    private static func diskCacheKey(for url: URL) -> String {
        sha256Hex(url.absoluteString)
    }

    private static func sha256Hex(_ input: String) -> String {
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
