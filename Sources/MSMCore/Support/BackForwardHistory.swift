/// 后退 / 前进历史。只记录“位置”变化；和当前位置相同的记录不入栈，后退 / 前进时跳过。
public struct BackForwardHistory<Entry: Equatable & Sendable>: Sendable {
    /// 栈上限：太久以前的位置不再保留。
    private let limit: Int
    public private(set) var backStack: [Entry] = []
    public private(set) var forwardStack: [Entry] = []

    public init(limit: Int = 100) {
        self.limit = max(1, limit)
    }

    /// 栈里存在与 current 不同的记录才能后退。
    public func canGoBack(from current: Entry) -> Bool {
        backStack.contains { $0 != current }
    }

    public func canGoForward(from current: Entry) -> Bool {
        forwardStack.contains { $0 != current }
    }

    /// 从 current 走到 target：位置没变就什么都不做；否则 current 入后退栈，前进栈清空。
    public mutating func visit(from current: Entry, to target: Entry) {
        guard target != current else { return }
        backStack = appending(current, to: backStack)
        forwardStack.removeAll()
    }

    /// 后退一步；跳过与当前位置相同的记录，返回真正要去的那个位置。
    public mutating func back(from current: Entry) -> Entry? {
        while let entry = backStack.popLast() {
            guard entry != current else { continue }
            forwardStack = appending(current, to: forwardStack)
            return entry
        }
        return nil
    }

    public mutating func forward(from current: Entry) -> Entry? {
        while let entry = forwardStack.popLast() {
            guard entry != current else { continue }
            backStack = appending(current, to: backStack)
            return entry
        }
        return nil
    }

    /// 与栈顶相同则不重复压；超过上限时丢掉最早的一条。
    private func appending(_ entry: Entry, to stack: [Entry]) -> [Entry] {
        var result = stack
        if result.last != entry { result.append(entry) }
        if result.count > limit { result.removeFirst(result.count - limit) }
        return result
    }
}
