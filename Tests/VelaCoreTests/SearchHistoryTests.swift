import Testing
@testable import VelaCore

@Suite("SearchHistory")
struct SearchHistoryTests {
    @Test("Records up to 10 unique queries in most-recent-first order")
    func recordsDeduplicatesAndCapsAtTen() {
        var history = SearchHistory()
        history.record("   ")
        #expect(history.queries.isEmpty)

        for index in 1...12 {
            history.record("  Query \(index)  ")
        }

        #expect(history.queries.count == 10)
        #expect(history.queries.first == "Query 12")
        #expect(history.queries.last == "Query 3")

        // Re-recording an existing query (different case) moves it to front without duplicating
        history.record("query 5")
        #expect(history.queries.count == 10)
        #expect(history.queries.first == "query 5")
        #expect(history.queries.filter { $0.caseInsensitiveCompare("Query 5") == .orderedSame }.count == 1)
    }

    @Test("Filters, removes individual entries, and clears history")
    func filterRemoveAndClear() {
        var history = SearchHistory(queries: ["Swift 6", "macOS 27", "SwiftUI Glass", "Podcasts"])

        #expect(history.filtered(by: "") == ["Swift 6", "macOS 27", "SwiftUI Glass", "Podcasts"])
        #expect(history.filtered(by: "swift") == ["Swift 6", "SwiftUI Glass"])

        history.remove("macOS 27")
        #expect(history.queries == ["Swift 6", "SwiftUI Glass", "Podcasts"])

        history.clear()
        #expect(history.queries.isEmpty)
    }
}
