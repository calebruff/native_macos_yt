import Testing
@testable import VelaState

@MainActor @Suite
struct Vela044OrderingTests {
    // Truth table per ID. -1 means no evidence, 0 means absent, 1 means present.
    private struct Signal {
        var first: Int
        var second: Int
        var kind: Int

        func merge(into bits: inout Int) {
            if first >= 0 { bits = (bits & 2) + first }
            if second >= 0 { bits = (bits & 1) + second * 2 }
        }

        @MainActor
        func deliver(to membership: LibraryMembership, version: UInt64) {
            if kind < 2 {
                var ids = Set<String>()
                if first == 1 { ids.insert("A") }
                if second == 1 { ids.insert("B") }
                membership.applyPage(ids, at: version, complete: kind == 0)
            } else {
                membership.observe(first >= 0 ? "A" : "B", value: (first == 1 || second == 1), at: version)
            }
        }
    }

    private static let alphabet: [Signal] = {
        var items = [Signal]()
        for i in 0..<4 {
            items.append(Signal(first: i & 1, second: i >> 1, kind: 0))
            items.append(Signal(first: i & 1 == 1 ? 1 : -1, second: i >> 1 == 1 ? 1 : -1, kind: 1))
            items.append(Signal(first: i < 2 ? i : -1, second: i < 2 ? -1 : i & 1, kind: 2))
        }
        return items
    }()

    private static let seedStates: [Set<String>] = [[], ["A"], ["B"], ["A", "B"]]
    private static let orders: [[Int]] = [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]]

    @MainActor
    private func verifyHistory(
        state: Int,
        events: [Signal],
        order: [Int],
        slot: Int,
        save: Bool,
        checks: inout Int,
        wrong: inout Int
    ) {
        let membership = LibraryMembership()
        membership.seed(Self.seedStates[state])
        let edit = membership.beginEdit("A", value: save)
        var versions = [UInt64]()
        for index in 0..<3 {
            if slot == index { membership.confirm(edit) }
            versions.append(membership.beginRead())
        }
        if slot == 3 { membership.confirm(edit) }
        var arrived = 0
        for (step, i) in order.enumerated() {
            events[i].deliver(to: membership, version: versions[i])
            arrived |= 1 << i
            if slot == step + 4 { membership.confirm(edit) }
            var oracle = state
            for j in 0...3 {
                if j == min(3, slot), slot <= step + 4 {
                    oracle = (oracle & 2) + (save ? 1 : 0)
                }
                if j < 3, (arrived & (1 << j)) != 0 {
                    events[j].merge(into: &oracle)
                }
            }
            let bits = (membership.ids.contains("A") ? 1 : 0) + (membership.ids.contains("B") ? 2 : 0)
            if bits != oracle { wrong += 1 }
            checks += 1
        }
    }

    @Test func confirmedWriteAmongStartsOrCompletionsExhaustiveSlice() {
        // Exhaustively exercise every (state, order, slot, save) interleaving
        // across representative cross-kind signal triples (complete, partial, observe).
        let representativeTriples: [[Int]] = [
            [0, 5, 8],   // complete([]) + partial(A) + observe(A=false)
            [3, 9, 6],   // complete(AB) + observe(A=true) + partial(B)
            [2, 1, 10],  // complete(B) + complete(A) + observe(B=false)
            [9, 0, 7],   // observe(A=true) + complete([]) + partial(AB)
            [8, 11, 0],  // observe(A=false) + observe(B=true) + complete([])
            [5, 6, 9],   // partial(A) + partial(B) + observe(A=true)
            [1, 8, 11],  // complete(A) + observe(A=false) + observe(B=true)
            [4, 2, 10]   // partial([]) + complete(B) + observe(B=false)
        ]

        var checks = 0, histories = 0, wrong = 0
        for triple in representativeTriples {
            let events = triple.map { Self.alphabet[$0] }
            for state in 0..<4 {
                for order in Self.orders {
                    for slot in 0...6 {
                        for save in [true, false] {
                            verifyHistory(
                                state: state,
                                events: events,
                                order: order,
                                slot: slot,
                                save: save,
                                checks: &checks,
                                wrong: &wrong
                            )
                            histories += 1
                        }
                    }
                }
            }
        }

        #expect(histories == 2_688)
        #expect(checks == 8_064)
        #expect(wrong == 0)
    }

    @Test func confirmedWriteAcrossAllSignalTriplesStratified() {
        // Sweep all 12^3 = 1,728 signal triples with both save polarities
        // while deterministically rotating through all initial states, orders, and slots.
        var checks = 0, histories = 0, wrong = 0
        for n in 0..<(12 * 12 * 12) {
            let events = [Self.alphabet[n % 12], Self.alphabet[(n / 12) % 12], Self.alphabet[n / 144]]
            for save in [true, false] {
                let state = (n + (save ? 1 : 0)) % 4
                let order = Self.orders[(n * 5 + (save ? 3 : 0)) % Self.orders.count]
                let slot = (n * 3 + (save ? 2 : 0)) % 7
                verifyHistory(
                    state: state,
                    events: events,
                    order: order,
                    slot: slot,
                    save: save,
                    checks: &checks,
                    wrong: &wrong
                )
                histories += 1
            }
        }

        #expect(histories == 3_456)
        #expect(checks == 10_368)
        #expect(wrong == 0)
    }

    @Test func targetedBoundaryCasesForMembershipBarrier() {
        // 1. Confirmed edit fences out already-started partial/complete pages and observations.
        let membership = LibraryMembership()
        membership.seed(["A"])
        let readBeforeConfirm = membership.beginRead()
        let edit = membership.beginEdit("A", value: false)
        #expect(membership.confirm(edit))
        #expect(membership.applyPage(["A", "B"], at: readBeforeConfirm, complete: false))
        #expect(!membership.observe("A", value: true, at: readBeforeConfirm))
        #expect(membership.ids == ["B"])
        #expect(membership.applyPage(["A", "C"], at: readBeforeConfirm, complete: true))
        #expect(membership.ids == ["C"])

        // 2. Stale complete page cannot replace a newer complete page, and newer edit supersedes older edit.
        let staleRead = membership.beginRead()
        let newerRead = membership.beginRead()
        #expect(membership.applyPage(["A"], at: newerRead, complete: true))
        #expect(!membership.applyPage(["B"], at: staleRead, complete: true))
        #expect(membership.ids == ["A"])

        let olderEdit = membership.beginEdit("A", value: false)
        let newerEdit = membership.beginEdit("A", value: true)
        #expect(membership.confirm(newerEdit))
        #expect(!membership.confirm(olderEdit))
        #expect(membership.ids == ["A"])
    }
}
