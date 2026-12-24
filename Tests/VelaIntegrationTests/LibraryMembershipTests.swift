import Testing
@testable import VelaState

@Suite @MainActor
struct LibraryMembershipTests {
    // Three independent requests start in order. Complete them in every order,
    // with each possible value for the initial state and all three responses.
    @Test(arguments: [[0, 1, 2], [0, 2, 1], [1, 0, 2], [1, 2, 0], [2, 0, 1], [2, 1, 0]])
    func detailsAndFullPageRespectStartOrder(order: [Int]) {
        for mask in 0..<16 {
            for page in 0..<3 {
                let membership = LibraryMembership()
                if mask & 8 != 0 { membership.seed(["A"]) }
                let reads = (0..<3).map { _ in membership.beginRead() }
                var newest = -1
                for index in order {
                    let value = mask & (1 << index) != 0
                    if index == page {
                        membership.applyPage(value ? ["A", "B"] : ["B"], at: reads[index], complete: true)
                    } else {
                        membership.observe("A", value: value, at: reads[index])
                    }
                    newest = max(newest, index)
                    let expected = mask & (1 << newest) != 0
                    #expect(membership.value(for: "A") == expected, "mask=\(mask), page=\(page), response=\(index)")
                    #expect(membership.allowsRow("A", at: 0) == expected)
                }
                #expect(membership.ids.contains("B"))
            }
        }
    }

    @Test(arguments: [true, false], [true, false])
    func readsBeforeOrDuringWriteCannotUndoConfirmation(saved: Bool, readFirst: Bool) {
        let membership = LibraryMembership()
        let old = membership.beginRead()
        let edit = membership.beginEdit("A", value: saved)
        let during = membership.beginRead()
        if readFirst { membership.observe("A", value: !saved, at: during) }
        #expect(membership.value(for: "A", pending: edit) == saved)
        membership.confirm(edit)
        if !readFirst { membership.observe("A", value: !saved, at: during) }
        membership.applyPage(saved ? [] : ["A"], at: old, complete: true)
        membership.seed(["A"])
        #expect(membership.value(for: "A") == saved)
        membership.observe("A", value: !saved, at: membership.beginRead())
        #expect(membership.value(for: "A") != saved)
    }

    @Test(arguments: [true, false], [true, false])
    func latestSuccessfulIntentWins(newerFirst: Bool, newerFails: Bool) {
        let membership = LibraryMembership()
        let first = membership.beginEdit("A", value: true)
        let second = membership.beginEdit("A", value: false)
        if newerFirst && !newerFails { membership.confirm(second) }
        let accepted = membership.confirm(first)
        #expect(accepted == (!newerFirst || newerFails))
        if !newerFirst && !newerFails { membership.confirm(second) }
        #expect(membership.value(for: "A") == newerFails)
    }

    @Test(arguments: [true, false])
    func partialPageOnlyConfirmsRowsItContains(partialFirst: Bool) {
        let membership = LibraryMembership()
        membership.seed(["A", "B"])
        let read = membership.beginRead()
        let partial = membership.beginRead()
        if partialFirst { membership.applyPage(["A"], at: partial, complete: false) }
        membership.observe("A", value: false, at: read)
        membership.observe("B", value: false, at: read)
        if !partialFirst { membership.applyPage(["A"], at: partial, complete: false) }
        membership.seed(["B", "C"])
        #expect(membership.ids == ["A", "C"])
        membership.applyPage([], at: membership.beginRead(), complete: true)
        membership.seed(["A", "B", "C"])
        #expect(membership.ids.isEmpty)
    }
}
