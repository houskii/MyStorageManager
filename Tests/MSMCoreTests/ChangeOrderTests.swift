import Foundation
import Testing
@testable import MSMCore

@Suite struct ChangeOrderTests {
    private func sorted(_ values: [Int64?], increasesFirst: Bool) -> [Int64?] {
        values.sorted {
            ChangeOrder.compare($0, $1, increasesFirst: increasesFirst) == .orderedAscending
        }
    }

    @Test func increasesComeFirst() {
        let result = sorted([5, nil, -3, 1, 0, -10], increasesFirst: true)
        #expect(Array(result.prefix(4)) == [5, 1, -10, -3])
        #expect(result.suffix(2).allSatisfy { $0 == nil || $0 == 0 })
    }

    @Test func decreasesComeFirst() {
        let result = sorted([5, nil, -3, 1, 0, -10], increasesFirst: false)
        #expect(Array(result.prefix(4)) == [-10, -3, 5, 1])
        #expect(result.suffix(2).allSatisfy { $0 == nil || $0 == 0 })
    }

    @Test func unchangedComparesSame() {
        #expect(ChangeOrder.compare(nil, nil, increasesFirst: true) == .orderedSame)
        #expect(ChangeOrder.compare(nil, 0, increasesFirst: true) == .orderedSame)
        #expect(ChangeOrder.compare(0, nil, increasesFirst: false) == .orderedSame)
        #expect(ChangeOrder.compare(0, 0, increasesFirst: false) == .orderedSame)
    }
}
