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

    public static let maxDownloadBytes: Int = 10 * 1024 * 1024
    private static let maxSourceImageDimension: Int = 8192
    private static let maxSourcePixelCount: Int = 33_554_432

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
    private final class DiskIOExecutor: Sendable {
        private let queue = DispatchQueue(label: "Vela.thumbnail-disk-io", qos: .utility)
        private let generation = Mutex<UInt64>(0)

        func setGeneration(_ value: UInt64) {
            generation.withLock { $0 = value }
        }

        func matchesGeneration(_ expected: UInt64) -> Bool {
            generation.withLock { $0 == expected }
        }

        func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
            await withCheckedContinuation { continuation in
                queue.async {
                    continuation.resume(returning: work())
                }
            }
        }

        func sync<T>(_ work: () -> T) -> T {
            queue.sync(execute: work)
        }
    }

    private let diskExecutor = DiskIOExecutor()
    private var writesSinceLastTrim = 0
    private var estimatedDiskBytes: Int?
    private var cacheGeneration: UInt64 = 0
    private final class ImageRequest: Sendable {
        let id: UUID
        let startedAsPrefetch: Bool
        private let taskBox = Mutex<Task<CGImage?, Never>?>(nil)
        private struct DemandState {
            var consumers: Set<UUID> = []
            var cancelledOnZeroDemand = false
        }
        private let demandState = Mutex(DemandState())

        init(id: UUID = UUID(), startedAsPrefetch: Bool) {
            self.id = id
            self.startedAsPrefetch = startedAsPrefetch
        }

        func setTask(_ task: Task<CGImage?, Never>) {
            taskBox.withLock { $0 = task }
        }

        func cancel() {
            let task = taskBox.withLock { $0 }
            task?.cancel()
        }

        var hasDemand: Bool { demandState.withLock { !$0.consumers.isEmpty } }
        var wasCancelledOnZeroDemand: Bool { demandState.withLock { $0.cancelledOnZeroDemand } }

        func result(prefetch: Bool, isolation: isolated (any Actor)? = #isolation) async -> CGImage? {
            guard let task = taskBox.withLock({ $0 }) else { return nil }
            if prefetch {
                guard !wasCancelledOnZeroDemand else { return nil }
                return await task.value
            }
            let consumerID = UUID()
            let joined = demandState.withLock { state -> Bool in
                guard !state.cancelledOnZeroDemand else { return false }
                state.consumers.insert(consumerID)
                return true
            }
            guard joined else { return nil }
            defer { _ = demandState.withLock { $0.consumers.remove(consumerID) } }
            return await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                let shouldCancel = self.demandState.withLock { state -> Bool in
                    state.consumers.remove(consumerID)
                    guard !self.startedAsPrefetch && state.consumers.isEmpty else {
                        return false
                    }
                    state.cancelledOnZeroDemand = true
                    return true
                }
                if shouldCancel {
                    self.cancel()
                }
            }
        }
    }
    private final class InFlightDownload: Sendable {
        let id: UUID
        let task: Task<Data?, Never>
        private struct State {
            var holders: Set<UUID>
            var cancelled = false
        }
        private let state: Mutex<State>

        init(id: UUID = UUID(), task: Task<Data?, Never>, initialHolderID: UUID) {
            self.id = id
            self.task = task
            self.state = Mutex(State(holders: [initialHolderID]))
        }

        func addHolderIfActive(_ holderID: UUID) -> Bool {
            guard !task.isCancelled else { return false }
            return state.withLock {
                guard !$0.cancelled else { return false }
                $0.holders.insert(holderID)
                return true
            }
        }

        /// Removes `holderID` if still present and marks cancelled when the last holder drops,
        /// returning `true` only on that single last-holder transition.
        func removeHolder(_ holderID: UUID) -> Bool {
            state.withLock {
                guard $0.holders.remove(holderID) != nil, $0.holders.isEmpty else {
                    return false
                }
                $0.cancelled = true
                return true
            }
        }

        var hasHolders: Bool {
            state.withLock { !$0.holders.isEmpty }
        }
    }
    private var inFlight: [String: ImageRequest] = [:]
    private var inFlightDownloads: [String: InFlightDownload] = [:]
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
            self.session = URLSession(configuration: Self.makeDefaultSessionConfiguration())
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

    internal static func makeDefaultSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 30
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return config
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
        if currentMemoryLimit == 0 {
            memoryCache.removeAll()
            memoryCacheBytes = 0
            return
        }
        while memoryCacheBytes > currentMemoryLimit || memoryCache.count > maxMemoryEntries {
            guard let victim = memoryCache.min(by: { $0.value.lastAccess < $1.value.lastAccess }) else { break }
            memoryCacheBytes -= victim.value.cost
            memoryCache.removeValue(forKey: victim.key)
        }
    }

    public func image(for url: URL, maxPixelSize: Int = 720) async -> CGImage? {
        await image(for: url, maxPixelSize: maxPixelSize, prefetch: false, allowPrefetchRetry: true)
    }

    private func shouldDecode(_ key: String, generation: UInt64) -> Bool {
        !Task.isCancelled && generation == cacheGeneration &&
            (pressure == .normal || inFlight[key]?.hasDemand == true)
    }

    private func clearInFlightIfMatching(memoryKey: String, request: ImageRequest) {
        if inFlight[memoryKey] === request {
            inFlight.removeValue(forKey: memoryKey)
        }
    }

    private static func isAllowedThumbnailURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host,
              !host.isEmpty else {
            return false
        }
        return true
    }

    private func image(
        for url: URL,
        maxPixelSize: Int,
        prefetch: Bool,
        allowPrefetchRetry: Bool = true
    ) async -> CGImage? {
        guard !Task.isCancelled,
              Self.isAllowedThumbnailURL(url),
              !prefetch || pressure == .normal else {
            return nil
        }
        let clampedMaxPixelSize = max(1, maxPixelSize)
        let generation = cacheGeneration
        let memoryKey = Self.memoryCacheKey(for: url, maxPixelSize: clampedMaxPixelSize)
        if let cached = cachedImage(for: memoryKey) { return cached }

        if let request = inFlight[memoryKey], !request.wasCancelledOnZeroDemand {
            let existingResult = await request.result(prefetch: prefetch)
            guard cacheGeneration == generation, !Task.isCancelled else { return nil }
            if let existingResult {
                if !prefetch || pressure == .normal {
                    cacheImage(existingResult, for: memoryKey)
                }
                return existingResult
            }
            if !prefetch && allowPrefetchRetry && (request.startedAsPrefetch || request.wasCancelledOnZeroDemand) {
                return await image(for: url, maxPixelSize: clampedMaxPixelSize, prefetch: false, allowPrefetchRetry: false)
            }
            return nil
        }

        let diskKey = Self.diskCacheKey(for: url)
        let diskURL = diskDirectory.appendingPathComponent(diskKey)
        let executor = diskExecutor
        let request = ImageRequest(startedAsPrefetch: prefetch)

        let task = Task<CGImage?, Never> {
            defer {
                self.clearInFlightIfMatching(memoryKey: memoryKey, request: request)
            }
            guard self.shouldDecode(memoryKey, generation: generation) else { return nil }

            if let diskData = await executor.run({ Self.readDiskData(at: diskURL) }),
               diskData.count <= Self.maxDownloadBytes,
               let decoded = await Self.downsampleOffActor(data: diskData, maxPixelSize: clampedMaxPixelSize) {
                guard !Task.isCancelled, self.cacheGeneration == generation else { return nil }
                await executor.run {
                    guard executor.matchesGeneration(generation) else { return }
                    Self.touchDiskFile(at: diskURL)
                }
                return decoded
            }

            let acquisition = await self.acquireDownload(for: url, diskKey: diskKey, generation: generation)
            defer {
                self.releaseDownloadHolder(diskKey: diskKey, downloadID: acquisition.download.id, holderID: acquisition.holderID)
            }
            guard let data = acquisition.data,
                  self.shouldDecode(memoryKey, generation: generation) else {
                return nil
            }

            guard let decoded = await Self.downsampleOffActor(data: data, maxPixelSize: clampedMaxPixelSize),
                  self.shouldDecode(memoryKey, generation: generation) else {
                return nil
            }

            await self.persistOriginalDataToDisk(data, at: diskURL, expectedGeneration: generation)
            return decoded
        }

        request.setTask(task)
        inFlight[memoryKey] = request
        let result = await request.result(prefetch: prefetch)
        guard cacheGeneration == generation, !Task.isCancelled else { return nil }
        if let result, !prefetch || pressure == .normal {
            cacheImage(result, for: memoryKey)
        }
        return result
    }

    public func prefetch(urls: [URL], maxPixelSize: Int = 720) {
        guard pressure == .normal, currentMemoryLimit > 0 else { return }
        let clampedMaxPixelSize = max(1, maxPixelSize)
        let generation = cacheGeneration
        for url in urls.prefix(16) {
            guard Self.isAllowedThumbnailURL(url) else { continue }
            guard prefetchTasks.count < maxPrefetchTasks else { break }
            let key = Self.memoryCacheKey(for: url, maxPixelSize: clampedMaxPixelSize)
            if memoryCache[key] != nil || inFlight[key] != nil || prefetchTasks[key] != nil { continue }
            let prefetchID = UUID()
            let task = Task(priority: .utility) {
                defer {
                    if self.prefetchTasks[key]?.id == prefetchID {
                        self.prefetchTasks.removeValue(forKey: key)
                    }
                }
                guard !Task.isCancelled, self.cacheGeneration == generation, self.pressure == .normal else { return }
                _ = await self.image(for: url, maxPixelSize: clampedMaxPixelSize, prefetch: true, allowPrefetchRetry: false)
            }
            prefetchTasks[key] = (id: prefetchID, task: task)
        }
    }

    public func clearAll() {
        cacheGeneration &+= 1
        diskExecutor.setGeneration(cacheGeneration)
        memoryCache.removeAll()
        memoryCacheBytes = 0
        memoryAccessTick = 0
        for entry in prefetchTasks.values {
            entry.task.cancel()
        }
        prefetchTasks.removeAll()
        for request in inFlight.values {
            request.cancel()
        }
        inFlight.removeAll()
        for entry in inFlightDownloads.values {
            entry.task.cancel()
        }
        inFlightDownloads.removeAll()
        writesSinceLastTrim = 0
        estimatedDiskBytes = 0
        let dir = diskDirectory
        diskExecutor.sync {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    public func diskCacheUsage() async -> Int {
        let dir = diskDirectory
        return await diskExecutor.run {
            Self.computeDiskCacheUsage(in: dir)
        }
    }

    @discardableResult
    public func trimDiskCacheIfNeeded() async -> Int {
        let generation = cacheGeneration
        let dir = diskDirectory
        let limit = maxDiskBytes
        let remaining = await diskExecutor.run {
            Self.performDiskTrim(in: dir, maxDiskBytes: limit)
        }
        if cacheGeneration == generation {
            estimatedDiskBytes = remaining
        }
        return remaining
    }

    private func acquireDownload(
        for url: URL,
        diskKey: String,
        generation: UInt64
    ) async -> (download: InFlightDownload, holderID: UUID, data: Data?) {
        let holderID = UUID()
        let entry: InFlightDownload
        if let existing = inFlightDownloads[diskKey], existing.addHolderIfActive(holderID) {
            entry = existing
        } else {
            let downloadID = UUID()
            let session = self.session
            let downloadTask = Task<Data?, Never> {
                let fetched = await Self.fetchDataOffActor(session: session, url: url)
                if fetched == nil,
                   self.inFlightDownloads[diskKey]?.id == downloadID {
                    self.inFlightDownloads.removeValue(forKey: diskKey)
                }
                return fetched
            }
            let created = InFlightDownload(id: downloadID, task: downloadTask, initialHolderID: holderID)
            inFlightDownloads[diskKey] = created
            entry = created
        }

        let result = await withTaskCancellationHandler {
            await entry.task.value
        } onCancel: {
            if entry.removeHolder(holderID) {
                entry.task.cancel()
            }
        }
        guard !Task.isCancelled, cacheGeneration == generation else {
            return (entry, holderID, nil)
        }
        return (entry, holderID, result)
    }

    private func releaseDownloadHolder(diskKey: String, downloadID: UUID, holderID: UUID) {
        guard let entry = inFlightDownloads[diskKey], entry.id == downloadID else { return }
        _ = entry.removeHolder(holderID)
        if !entry.hasHolders {
            inFlightDownloads.removeValue(forKey: diskKey)
        }
    }

    private func persistOriginalDataToDisk(_ data: Data, at diskURL: URL, expectedGeneration: UInt64) async {
        guard cacheGeneration == expectedGeneration, maxDiskBytes > 0, data.count <= maxDiskBytes else { return }
        let dir = diskDirectory
        let limit = maxDiskBytes
        let executor = diskExecutor
        let writeOutcome = await executor.run { () -> (written: Bool, previousSize: Int) in
            guard executor.matchesGeneration(expectedGeneration) else {
                return (false, 0)
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let previousSize = (try? diskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            guard (try? data.write(to: diskURL, options: .atomic)) != nil else {
                return (false, previousSize)
            }
            Self.touchDiskFile(at: diskURL)
            return (true, previousSize)
        }

        guard writeOutcome.written, cacheGeneration == expectedGeneration else { return }

        let needsTrim: Bool
        if let currentEstimate = estimatedDiskBytes {
            let updatedEstimate = max(0, currentEstimate - writeOutcome.previousSize) + data.count
            estimatedDiskBytes = updatedEstimate
            writesSinceLastTrim += 1
            if updatedEstimate > limit || writesSinceLastTrim >= trimWriteInterval {
                writesSinceLastTrim = 0
                needsTrim = true
            } else {
                needsTrim = false
            }
        } else {
            writesSinceLastTrim = 0
            needsTrim = true
        }

        if needsTrim {
            let remaining = await executor.run { () -> Int? in
                guard executor.matchesGeneration(expectedGeneration) else { return nil }
                return Self.performDiskTrim(in: dir, maxDiskBytes: limit)
            }
            if let remaining, cacheGeneration == expectedGeneration {
                estimatedDiskBytes = remaining
            }
        }
    }

    private nonisolated static func fetchDataOffActor(session: URLSession, url: URL) async -> Data? {
        guard !Task.isCancelled, isAllowedThumbnailURL(url) else { return nil }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        guard let (data, response) = try? await session.data(for: request),
              !Task.isCancelled,
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              http.url.map(isAllowedThumbnailURL) ?? true else {
            return nil
        }
        if http.expectedContentLength > Int64(maxDownloadBytes) || data.count > maxDownloadBytes || data.isEmpty {
            return nil
        }
        if let rawContentType = http.value(forHTTPHeaderField: "Content-Type")?
            .split(separator: ";")
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
           !rawContentType.isEmpty,
           !rawContentType.hasPrefix("image/") {
            return nil
        }
        return data
    }

    private nonisolated static func downsampleOffActor(data: Data, maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled else { return nil }
        let decodeTask = Task.detached(priority: .utility) { () -> CGImage? in
            guard !Task.isCancelled else { return nil }
            return Self.downsample(data: data, maxPixelSize: maxPixelSize)
        }
        return await withTaskCancellationHandler {
            await decodeTask.value
        } onCancel: {
            decodeTask.cancel()
        }
    }

    private nonisolated static func computeDiskCacheUsage(in diskDirectory: URL) -> Int {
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

    private nonisolated static func performDiskTrim(in diskDirectory: URL, maxDiskBytes: Int) -> Int {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: diskDirectory,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else {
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
        return totalBytes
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
        guard data.count <= maxDownloadBytes else { return nil }
        let clampedMaxPixelSize = max(1, maxPixelSize)
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0,
              width <= maxSourceImageDimension,
              height <= maxSourceImageDimension else {
            return nil
        }
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        guard !overflow, pixelCount <= maxSourcePixelCount else {
            return nil
        }
        let downsampleOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: clampedMaxPixelSize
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
