import Foundation

public actor SnapshotCache {
    public static let shared = SnapshotCache()

    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            self.directory = cachesBase.appendingPathComponent("VelaSnapshots", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
    }

    public func save<T: Codable & Sendable>(_ value: T, key: String) {
        let sanitized = key.replacingOccurrences(of: "/", with: "_")
        let url = directory.appendingPathComponent("\(sanitized).json")
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func load<T: Codable & Sendable>(_ type: T.Type, key: String) -> T? {
        let sanitized = key.replacingOccurrences(of: "/", with: "_")
        let url = directory.appendingPathComponent("\(sanitized).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    public func clearAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
