import Darwin
import Foundation

public actor SnapshotCache {
    public static let shared = SnapshotCache()

    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(directory: URL? = nil) {
        let baseDirectory: URL
        if let directory {
            baseDirectory = directory.standardizedFileURL
        } else {
            let cachesBase = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            baseDirectory = cachesBase.appendingPathComponent("VelaSnapshots", isDirectory: true).standardizedFileURL
        }
        self.directory = baseDirectory
        Self.ensurePrivateDirectory(at: baseDirectory)
    }

    public func save<T: Codable & Sendable>(_ value: T, key: String, namespace: String? = nil) {
        guard let paths = resolvedPaths(forKey: key, namespace: namespace),
              let data = try? encoder.encode(value) else {
            return
        }
        Self.ensurePrivateDirectory(at: directory)
        if paths.directory != directory {
            Self.ensurePrivateDirectory(at: paths.directory)
        }
        Self.writePrivateFileAtomically(data, to: paths.fileURL, in: paths.directory)
    }

    public func load<T: Codable & Sendable>(_ type: T.Type, key: String, namespace: String? = nil) -> T? {
        guard let paths = resolvedPaths(forKey: key, namespace: namespace),
              let data = try? Data(contentsOf: paths.fileURL) else {
            return nil
        }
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
        guard let targetDir = targetDirectory(for: namespace),
              isStrictChild(targetDir, of: directory) else {
            return
        }
        try? FileManager.default.removeItem(at: targetDir)
    }

    public func clearAll() {
        try? FileManager.default.removeItem(at: directory)
        Self.ensurePrivateDirectory(at: directory)
    }

    private func resolvedPaths(forKey key: String, namespace: String?) -> (directory: URL, fileURL: URL)? {
        guard let safeKey = sanitize(key),
              let targetDir = targetDirectory(for: namespace) else {
            return nil
        }
        let candidate = targetDir.appendingPathComponent("\(safeKey).json", isDirectory: false)
        guard isStrictChild(candidate, of: targetDir),
              isStrictChild(candidate, of: directory) else {
            return nil
        }
        return (targetDir, candidate)
    }

    private func targetDirectory(for namespace: String?) -> URL? {
        guard let namespace else {
            return directory
        }
        guard let safeNamespace = sanitize(namespace) else {
            return nil
        }
        let candidate = directory.appendingPathComponent(safeNamespace, isDirectory: true)
        guard isStrictChild(candidate, of: directory) else {
            return nil
        }
        return candidate
    }

    private func sanitize(_ component: String) -> String? {
        guard !component.isEmpty, component.utf8.count <= 200 else {
            return nil
        }
        guard component.unicodeScalars.allSatisfy({ scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "_"
                || scalar == "-"
        }) else {
            return nil
        }
        return component
    }

    private func isStrictChild(_ url: URL, of parent: URL) -> Bool {
        let normalizedParent = parent.standardizedFileURL.path
        let normalizedChild = url.standardizedFileURL.path
        let prefix = normalizedParent.hasSuffix("/") ? normalizedParent : normalizedParent + "/"
        return normalizedChild.hasPrefix(prefix) && normalizedChild.count > prefix.count
    }

    private static func ensurePrivateDirectory(at url: URL) {
        try? FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    private static func writePrivateFileAtomically(_ data: Data, to destination: URL, in directory: URL) {
        let tempURL = directory.appendingPathComponent(".tmp-\(UUID().uuidString)", isDirectory: false)
        let created = FileManager.default.createFile(
            atPath: tempURL.path,
            contents: data,
            attributes: [.posixPermissions: 0o600]
        )
        guard created else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tempURL.path)
        if rename(tempURL.path, destination.path) != 0 {
            try? FileManager.default.removeItem(at: tempURL)
        }
    }
}
