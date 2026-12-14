import Testing
@testable import PhontoManager

@Test func libraryOrderNativeSlotsRejectBoundsAndBothSidesOfTheSource() {
    #expect(LibraryOrder.changedInsertionIndex(sourceIndex: 1, proposedIndex: 0, itemCount: 4) == 0)
    #expect(LibraryOrder.changedInsertionIndex(sourceIndex: 1, proposedIndex: 1, itemCount: 4) == nil)
    #expect(LibraryOrder.changedInsertionIndex(sourceIndex: 1, proposedIndex: 2, itemCount: 4) == nil)
    #expect(LibraryOrder.changedInsertionIndex(sourceIndex: 1, proposedIndex: 4, itemCount: 4) == 4)
    for (source, proposed, count) in [(-1, 0, 4), (4, 0, 4), (1, -1, 4), (1, 5, 4), (0, 0, 0), (0, 0, -1)] {
        #expect(LibraryOrder.changedInsertionIndex(sourceIndex: source, proposedIndex: proposed, itemCount: count) == nil)
    }
}

@Test func libraryOrderRemovesSourceBeforeResolvingTheStableDestination() {
    let ids = ["a", "b", "c", "d"]
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "a", to: .before("d")) == ["b", "c", "a", "d"])
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "d", to: .before("a")) == ["d", "a", "b", "c"])
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "b", to: .end) == ["a", "c", "d", "b"])
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "b", to: .before("c")) == ids)
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "d", to: .end) == ids)
}

@Test func libraryOrderRejectsMissingIDsDuplicatesAndDirectSelfTargets() {
    let ids = ["a", "b", "c"]
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "missing", to: .end) == nil)
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "a", to: .before("missing")) == nil)
    #expect(LibraryOrder.reorderedIDs(ids, dragging: "a", to: .before("a")) == nil)
    for invalid in [[String](), ["a", "a"], ["a", "b", "b"]] {
        #expect(LibraryOrder.reorderedIDs(invalid, dragging: "a", to: .end) == nil)
    }
}

@Test func libraryOrderNativeSlotDecisionMatchesFullArrayMovesExhaustively() throws {
    for count in 1...16 {
        let ids = (0..<count).map { "item-\($0)" }
        for source in ids.indices {
            for raw in 0...count {
                // Independent reference: move by native slot, compensating for
                // removal before that slot. No optimized helper is used here.
                var reference = ids
                let moved = reference.remove(at: source)
                reference.insert(moved, at: raw > source ? raw - 1 : raw)
                let index = LibraryOrder.changedInsertionIndex(sourceIndex: source, proposedIndex: raw, itemCount: count)
                if reference == ids {
                    #expect(index == nil)
                } else {
                    let destination = try #require(index)
                    #expect(destination == raw)
                    let insertion: ReorderInsertion = destination < count ? .before(ids[destination]) : .end
                    #expect(LibraryOrder.reorderedIDs(ids, dragging: moved, to: insertion) == reference)
                }
            }
        }
    }
    #expect(LibraryOrder.reorderedIDs(["only"], dragging: "only", to: .end) == ["only"])
}
