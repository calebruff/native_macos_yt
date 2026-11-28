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

    private let memoryCache = NSCache<NSString, CGImageBox>()
    private let session: URLSession
    private let diskDirectory: URL
    private var inFlight: [String: Task<CGImage?, Never>] = [:]

    public init() {
        memoryCache.countLimit = 240
        memoryCache.totalCostLimit = 48 * 1024 * 1024

        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 8
        config.timeoutIntervalForRequest = 12
        self.session = URLSession(configuration: config)

        let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        self.diskDirectory = cachesBase.appendingPathComponent("VelaThumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
    }

    public func image(for url: URL, maxPixelSize: Int = 720) async -> CGImage? {
        let cacheKey = Self.cacheKey(for: url, maxPixelSize: maxPixelSize)
        if let cached = memoryCache.object(forKey: cacheKey as NSString) {
            return cached.image
        }

        if let existingTask = inFlight[cacheKey] {
            return await existingTask.value
        }

        let task = Task<CGImage?, Never> { [diskDirectory, session] in
            let diskURL = diskDirectory.appendingPathComponent(cacheKey)
            if let diskData = try? Data(contentsOf: diskURL),
               let decoded = Self.downsample(data: diskData, maxPixelSize: maxPixelSize) {
                return decoded
            }

            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let decoded = Self.downsample(data: data, maxPixelSize: maxPixelSize) else {
                return nil
            }

            try? data.write(to: diskURL, options: .atomic)
            return decoded
        }

        inFlight[cacheKey] = task
        let result = await task.value
        inFlight[cacheKey] = nil

        if let result {
            let cost = result.bytesPerRow * result.height
            memoryCache.setObject(CGImageBox(result), forKey: cacheKey as NSString, cost: cost)
        }
        return result
    }

    public func prefetch(urls: [URL], maxPixelSize: Int = 720) {
        for url in urls.prefix(16) {
            let key = Self.cacheKey(for: url, maxPixelSize: maxPixelSize)
            if memoryCache.object(forKey: key as NSString) != nil || inFlight[key] != nil {
                continue
            }
            Task(priority: .utility) {
                _ = await self.image(for: url, maxPixelSize: maxPixelSize)
            }
        }
    }

    public func clearAll() {
        memoryCache.removeAllObjects()
        for task in inFlight.values {
            task.cancel()
        }
        inFlight.removeAll()
        try? FileManager.default.removeItem(at: diskDirectory)
        try? FileManager.default.createDirectory(at: diskDirectory, withIntermediateDirectories: true)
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

    private static func cacheKey(for url: URL, maxPixelSize: Int) -> String {
        let input = "\(url.absoluteString)|\(maxPixelSize)"
        let digest = SHA256.hash(data: Data(input.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
