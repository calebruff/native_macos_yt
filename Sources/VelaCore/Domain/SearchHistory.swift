import Foundation

public struct SearchHistory: Sendable, Equatable, Codable {
    public static let maxCount = 10

    public private(set) var queries: [String]

    public init(queries: [String] = []) {
        var normalized: [String] = []
        for raw in queries {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !normalized.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) {
                normalized.append(trimmed)
                if normalized.count == Self.maxCount {
                    break
                }
            }
        }
        self.queries = normalized
    }

    public mutating func record(_ rawQuery: String) {
        let trimmed = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        queries.removeAll { $0.caseInsensitiveCompare(trimmed) == .orderedSame }
        queries.insert(trimmed, at: 0)
        if queries.count > Self.maxCount {
            queries.removeLast(queries.count - Self.maxCount)
        }
    }

    public mutating func remove(_ query: String) {
        queries.removeAll { $0 == query }
    }

    public mutating func clear() {
        queries.removeAll()
    }

    public func filtered(by input: String) -> [String] {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return queries }
        return queries.filter { $0.localizedCaseInsensitiveContains(trimmed) }
    }
}
