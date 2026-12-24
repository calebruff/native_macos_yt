import Testing
@testable import VelaState

@Suite @MainActor
struct LibraryOrderTests {
    // The oracle applies evidence in start order, independently of delivery.
    private enum Read {
        case full(Set<String>)
        case partial(Set<String>)
        case details(String, Bool)

        func apply(to reference: inout Set<String>) {
            switch self {
            case .full(let rows): reference = rows
            case .partial(let rows): reference.formUnion(rows)
            case .details(let id, let value):
                if value { reference.insert(id) } else { reference.remove(id) }
            }
        }

        @MainActor
        func deliver(to library: LibraryMembership, version: UInt64) {
            switch self {
            case .full(let rows): library.applyPage(rows, at: version, complete: true)
            case .partial(let rows): library.applyPage(rows, at: version, complete: false)
            case .details(let id, let value): library.observe(id, value: value, at: version)
            }
        }
    }

    @Test func everyDeliveryOrderMatchesStartOrder() {
        let sets: [Set<String>] = [[], ["A"], ["B"], ["A", "B"]]
        let reads: [Read] = sets.map(Read.full) + sets.map(Read.partial)
            + [.details("A", false), .details("A", true), .details("B", false), .details("B", true)]
        let orders = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]
        var runs = 0
        var mismatches = 0
        var firstFailure: String?
        for start in sets {
            for a in reads {
                for b in reads {
                    for c in reads {
                        let history = [a, b, c]
                        var expected = start
                        for read in history { read.apply(to: &expected) }
                        for order in orders {
                            let library = LibraryMembership()
                            library.seed(start)
                            let versions = history.map { _ in library.beginRead() }
                            for i in order { history[i].deliver(to: library, version: versions[i]) }
                            runs += 1
                            if library.ids != expected {
                                mismatches += 1
                                if firstFailure == nil {
                                    firstFailure = """
                                    Initial \(start), reads \(history), delivery \(order).
                                    Expected \(expected), got \(library.ids).
                                    """
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(runs == 41_472)
        #expect(mismatches == 0, "\(firstFailure ?? "")")
    }
}
