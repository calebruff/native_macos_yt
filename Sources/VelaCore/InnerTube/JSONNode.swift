import Foundation

/// Lightweight, read-only JSON wrapper backed by `JSONSerialization`.
/// Treated as immutable value semantics after parsing.
public struct JSONNode: @unchecked Sendable {
    private let raw: Any

    public init(_ raw: Any) {
        self.raw = raw
    }

    public static func parse(data: Data) throws -> JSONNode {
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        return JSONNode(obj)
    }

    public subscript(_ key: String) -> JSONNode? {
        guard let dict = raw as? [String: Any], let value = dict[key], !(value is NSNull) else {
            return nil
        }
        return JSONNode(value)
    }

    public subscript(_ index: Int) -> JSONNode? {
        guard let list = raw as? [Any], index >= 0, index < list.count else {
            return nil
        }
        let value = list[index]
        return (value is NSNull) ? nil : JSONNode(value)
    }

    public var string: String? {
        raw as? String
    }

    private static let maxRecursionDepth = 64

    public var int: Int? {
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        if let num = raw as? Int {
            return num
        }
        if let str = raw as? String {
            return Int(str)
        }
        return (raw as? NSNumber)?.intValue
    }

    public var double: Double? {
        if let num = raw as? NSNumber, CFGetTypeID(num) == CFBooleanGetTypeID() {
            return nil
        }
        if let num = raw as? Double {
            return num
        }
        if let str = raw as? String {
            return Double(str)
        }
        return (raw as? NSNumber)?.doubleValue
    }

    public var bool: Bool? {
        if let flag = raw as? Bool {
            return flag
        }
        return nil
    }

    var isArray: Bool { raw is [Any] }
    var hasNullElements: Bool { (raw as? [Any])?.contains { $0 is NSNull } == true }

    public var array: [JSONNode] {
        guard let list = raw as? [Any] else {
            return []
        }
        return list.compactMap { ($0 is NSNull) ? nil : JSONNode($0) }
    }

    public var dictionary: [String: JSONNode] {
        guard let dict = raw as? [String: Any] else {
            return [:]
        }
        var result: [String: JSONNode] = [:]
        result.reserveCapacity(dict.count)
        for (key, value) in dict where !(value is NSNull) {
            result[key] = JSONNode(value)
        }
        return result
    }

    public var keys: Dictionary<String, Any>.Keys? {
        (raw as? [String: Any])?.keys
    }

    /// Extracts human-readable text across InnerTube text shapes:
    /// `simpleText`, `content`, direct string, or `runs[].text`.
    public func textValue() -> String? {
        textValue(remainingDepth: Self.maxRecursionDepth)
    }

    private func textValue(remainingDepth: Int) -> String? {
        guard remainingDepth >= 0 else { return nil }
        if let direct = string {
            return direct
        }
        if let simple = self["simpleText"]?.string {
            return simple
        }
        if let content = self["content"]?.string {
            return content
        }
        let runs = self["runs"]?.array ?? []
        if !runs.isEmpty {
            let joined = runs.compactMap { $0["text"]?.string }.joined()
            return joined.isEmpty ? nil : joined
        }
        if let textNode = self["text"] {
            return textNode.textValue(remainingDepth: remainingDepth - 1)
        }
        return nil
    }

    /// Resolves a thumbnail URL from an array of `{ url, width, height }` items or a container holding `sources` / `thumbnails`.
    public func firstURL(preferringMaxWidth maxWidth: Int? = nil) -> URL? {
        if let direct = string {
            return Self.normalizedURL(from: direct)
        }

        let candidates: [JSONNode]
        if let sources = self["sources"]?.array, !sources.isEmpty {
            candidates = sources
        } else if let thumbnails = self["thumbnails"]?.array, !thumbnails.isEmpty {
            candidates = thumbnails
        } else {
            candidates = self.array
        }

        guard !candidates.isEmpty else {
            if let urlStr = self["url"]?.string {
                return Self.normalizedURL(from: urlStr)
            }
            return nil
        }

        struct Candidate {
            let url: URL
            let width: Int
        }

        let parsed: [Candidate] = candidates.compactMap { item in
            guard let urlStr = item["url"]?.string, let url = Self.normalizedURL(from: urlStr) else {
                return nil
            }
            return Candidate(url: url, width: item["width"]?.int ?? 0)
        }

        guard !parsed.isEmpty else { return nil }

        if let maxWidth {
            let fitting = parsed.filter { $0.width > 0 && $0.width <= maxWidth }
            if let bestFit = fitting.max(by: { $0.width < $1.width }) {
                return bestFit.url
            }
            let oversized = parsed.filter { $0.width > 0 && $0.width >= maxWidth }
            if let smallestOversized = oversized.min(by: { $0.width < $1.width }) {
                return smallestOversized.url
            }
        }

        return parsed.max(by: { $0.width < $1.width })?.url ?? parsed.last?.url
    }

    public static func normalizedURL(from rawString: String) -> URL? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidateString = trimmed.hasPrefix("//") ? "https:\(trimmed)" : trimmed
        guard let url = URL(string: candidateString),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty else {
            return nil
        }
        return url
    }

    /// Breadth-first lookup for the first descendant matching `key`.
    public func findFirst(key targetKey: String) -> JSONNode? {
        var queue: [JSONNode] = [self]
        var head = 0
        while head < queue.count {
            let current = queue[head]
            head += 1
            if let dict = current.raw as? [String: Any] {
                if let match = dict[targetKey], !(match is NSNull) {
                    return JSONNode(match)
                }
                for value in dict.values where !(value is NSNull) {
                    if value is [String: Any] || value is [Any] {
                        queue.append(JSONNode(value))
                    }
                }
            } else if let list = current.raw as? [Any] {
                for value in list where !(value is NSNull) {
                    if value is [String: Any] || value is [Any] {
                        queue.append(JSONNode(value))
                    }
                }
            }
        }
        return nil
    }

    /// Collects all descendants matching `key` without descending further into matched subtrees unless `descendIntoMatches` is true.
    public func collectAll(key targetKey: String, descendIntoMatches: Bool = false) -> [JSONNode] {
        var results: [JSONNode] = []
        collect(
            into: &results,
            targetKey: targetKey,
            descendIntoMatches: descendIntoMatches,
            remainingDepth: Self.maxRecursionDepth
        )
        return results
    }

    private func collect(
        into results: inout [JSONNode],
        targetKey: String,
        descendIntoMatches: Bool,
        remainingDepth: Int
    ) {
        guard remainingDepth >= 0 else { return }
        if let dict = raw as? [String: Any] {
            for (key, value) in dict where !(value is NSNull) {
                if key == targetKey {
                    let node = JSONNode(value)
                    results.append(node)
                    if descendIntoMatches {
                        node.collect(
                            into: &results,
                            targetKey: targetKey,
                            descendIntoMatches: true,
                            remainingDepth: remainingDepth - 1
                        )
                    }
                } else if value is [String: Any] || value is [Any] {
                    JSONNode(value).collect(
                        into: &results,
                        targetKey: targetKey,
                        descendIntoMatches: descendIntoMatches,
                        remainingDepth: remainingDepth - 1
                    )
                }
            }
        } else if let list = raw as? [Any] {
            for value in list where !(value is NSNull) {
                if value is [String: Any] || value is [Any] {
                    JSONNode(value).collect(
                        into: &results,
                        targetKey: targetKey,
                        descendIntoMatches: descendIntoMatches,
                        remainingDepth: remainingDepth - 1
                    )
                }
            }
        }
    }
}
