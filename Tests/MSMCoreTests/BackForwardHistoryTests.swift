import Testing
@testable import MSMCore

@Suite struct BackForwardHistoryTests {
    @Test func sameLocationIsNotRecorded() {
        var history = BackForwardHistory<String>()
        history.visit(from: "A", to: "A")
        #expect(!history.canGoBack(from: "A"))
        #expect(history.back(from: "A") == nil)
        #expect(!history.canGoForward(from: "A"))
    }

    @Test func backAndForwardWalkThroughVisitedLocations() {
        var history = BackForwardHistory<String>()
        history.visit(from: "A", to: "B")
        history.visit(from: "B", to: "C")

        #expect(history.canGoBack(from: "C"))
        #expect(history.back(from: "C") == "B")
        #expect(history.back(from: "B") == "A")
        #expect(!history.canGoBack(from: "A"))

        #expect(history.canGoForward(from: "A"))
        #expect(history.forward(from: "A") == "B")
    }

    @Test func visitingNewLocationAfterBackClearsForwardStack() {
        var history = BackForwardHistory<String>()
        history.visit(from: "A", to: "B")
        #expect(history.back(from: "B") == "A")
        #expect(history.canGoForward(from: "A"))

        history.visit(from: "A", to: "D")
        #expect(!history.canGoForward(from: "D"))
        #expect(history.back(from: "D") == "A")
    }

    @Test func backSkipsRecordsEqualToCurrentLocation() {
        var history = BackForwardHistory<String>()
        // A→B→A 之后，后退栈里同时有 A（当前）和 B。
        history.visit(from: "A", to: "B")
        history.visit(from: "B", to: "A")
        history.visit(from: "A", to: "B")

        #expect(history.back(from: "B") == "A")
        #expect(history.back(from: "A") == "B")
        #expect(history.back(from: "B") == "A")
    }

    @Test func stackKeepsAtMostOneHundredEntries() {
        var history = BackForwardHistory<Int>()
        var current = 0
        for next in 1...150 {
            history.visit(from: current, to: next)
            current = next
        }

        var steps = 0
        while let previous = history.back(from: current) {
            current = previous
            steps += 1
        }
        #expect(steps == 100)
        #expect(current == 50)
    }
}
