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

    public func save<T: Codable & Sendable>(_ value: T, key: String, namespace: String? = nil) {
        let targetDir = targetDirectory(for: namespace)
        try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let url = targetDir.appendingPathComponent("\(sanitize(key)).json")
        guard let data = try? encoder.encode(value) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func load<T: Codable & Sendable>(_ type: T.Type, key: String, namespace: String? = nil) -> T? {
        let targetDir = targetDirectory(for: namespace)
        let url = targetDir.appendingPathComponent("\(sanitize(key)).json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(T.self, from: data)
    }

    @discardableResult
    public func update<T: Codable & Sendable>(
        _ type: T.Type,
        key: String,
        namespace: String? = nil,
        transform: @Sendable (T?) -> T
    ) -> T {
        let current = load(type, key: key, namespace: namespace)
        let updated = transform(current)
        save(updated, key: key, namespace: namespace)
        return updated
    }

    public func clear(namespace: String) {
        guard !namespace.isEmpty else { return }
        let targetDir = targetDirectory(for: namespace)
        try? FileManager.default.removeItem(at: targetDir)
    }

    public func clearAll() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func targetDirectory(for namespace: String?) -> URL {
        guard let namespace, !namespace.isEmpty else {
            return directory
        }
        return directory.appendingPathComponent(sanitize(namespace), isDirectory: true)
    }

    private func sanitize(_ component: String) -> String {
        component
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
    }
}
