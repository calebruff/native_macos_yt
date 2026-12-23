import AppKit
import CryptoKit
import Foundation
import ImageIO

private final class CGImageBox: NSObject {
    let image: CGImage
    init(_ image: CGImage) {
        self.image = image
    }
}

public actor ThumbnailPipeline {
    public static let shared = ThumbnailPipeline()
    public static let defaultCardThumbnailPoints: Int = 640

    public static func targetPixelSize(points: Int, displayScale: CGFloat) -> Int {
        max(120, Int(Double(points) * Double(max(1.0, displayScale))))
    }

    @MainActor
    public static func defaultDisplayScale() -> CGFloat {
        max(1.0, NSScreen.main?.backingScaleFactor ?? NSScreen.screens.map(\.backingScaleFactor).max() ?? 2.0)
    }

    private let memoryCache = NSCache<NSString, CGImageBox>()
    private let session: URLSession
    private let diskDirectory: URL
    private let maxDiskBytes: Int
    private let trimWriteInterval: Int
    private var writesSinceLastTrim = 0
    private var estimatedDiskBytes: Int?
    private var cacheGeneration: UInt64 = 0
    private var inFlight: [String: Task<CGImage?, Never>] = [:]
    private var inFlightDownloads: [String: Task<Data?, Never>] = [:]
    private var prefetchTasks: [UUID: Task<Void, Never>] = [:]

    public init(
        session: URLSession? = nil,
        diskDirectory: URL? = nil,
        maxDiskBytes: Int = 80 * 1024 * 1024,
        trimWriteInterval: Int = 16
    ) {
        memoryCache.countLimit = 240
        memoryCache.totalCostLimit = 48 * 1024 * 1024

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

    public func image(for url: URL, maxPixelSize: Int = 720) async -> CGImage? {
        let generation = cacheGeneration
        let memoryKey = Self.memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
        if let cached = memoryCache.object(forKey: memoryKey as NSString) {
            return cached.image
        }

        if let existingTask = inFlight[memoryKey] {
            let existingResult = await existingTask.value
            guard cacheGeneration == generation, !Task.isCancelled else { return nil }
            return existingResult
        }

        let diskKey = Self.diskCacheKey(for: url)
        let diskURL = diskDirectory.appendingPathComponent(diskKey)

        let task = Task<CGImage?, Never> {
            guard !Task.isCancelled, self.cacheGeneration == generation else { return nil }
            if let diskData = Self.readDiskData(at: diskURL),
               let decoded = Self.downsample(data: diskData, maxPixelSize: maxPixelSize) {
                guard !Task.isCancelled, self.cacheGeneration == generation else { return nil }
                Self.touchDiskFile(at: diskURL)
                return decoded
            }

            guard let data = await self.downloadOriginalData(for: url, diskKey: diskKey, generation: generation),
                  !Task.isCancelled,
                  self.cacheGeneration == generation,
                  let decoded = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                return nil
            }

            self.persistOriginalDataToDisk(data, at: diskURL, expectedGeneration: generation)
            return decoded
        }

        inFlight[memoryKey] = task
        let result = await task.value
        guard cacheGeneration == generation else { return nil }
        inFlight[memoryKey] = nil

        if let result, !Task.isCancelled {
            let cost = result.bytesPerRow * result.height
            memoryCache.setObject(CGImageBox(result), forKey: memoryKey as NSString, cost: cost)
        }
        return result
    }

    public func prefetch(urls: [URL], maxPixelSize: Int = 720) {
        let generation = cacheGeneration
        for url in urls.prefix(16) {
            let key = Self.memoryCacheKey(for: url, maxPixelSize: maxPixelSize)
            if memoryCache.object(forKey: key as NSString) != nil || inFlight[key] != nil {
                continue
            }
            let prefetchID = UUID()
            let task = Task(priority: .utility) {
                defer { self.prefetchTasks.removeValue(forKey: prefetchID) }
                guard !Task.isCancelled, self.cacheGeneration == generation else { return }
                _ = await self.image(for: url, maxPixelSize: maxPixelSize)
            }
            prefetchTasks[prefetchID] = task
        }
    }

    public func clearAll() {
        cacheGeneration &+= 1
        memoryCache.removeAllObjects()
        for task in prefetchTasks.values {
            task.cancel()
        }
        prefetchTasks.removeAll()
        for task in inFlight.values {
            task.cancel()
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
