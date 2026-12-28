import Foundation

struct NavigationHistory<Element: Equatable>: Equatable {
    private(set) var entries: [Element] = []
    private(set) var currentIndex: Int?
    let maxEntries: Int

    init(maxEntries: Int = 100) {
        self.maxEntries = max(1, maxEntries)
    }

    var current: Element? {
        guard let currentIndex, entries.indices.contains(currentIndex) else {
            return nil
        }
        return entries[currentIndex]
    }

    mutating func reset(to element: Element? = nil) {
        if let element {
            entries = [element]
            currentIndex = 0
        } else {
            entries = []
            currentIndex = nil
        }
    }

    mutating func record(_ element: Element) {
        if let currentIndex, entries.indices.contains(currentIndex) {
            if entries[currentIndex] == element {
                return
            }
            if currentIndex + 1 < entries.count {
                entries.removeSubrange((currentIndex + 1)...)
            }
            entries.append(element)
            self.currentIndex = entries.count - 1
        } else {
            entries = [element]
            currentIndex = 0
        }

        trimToCapacity()
    }

    func canGoBack(isValid: (Element) -> Bool = { _ in true }) -> Bool {
        peekBack(isValid: isValid) != nil
    }

    func canGoForward(isValid: (Element) -> Bool = { _ in true }) -> Bool {
        peekForward(isValid: isValid) != nil
    }

    func peekBack(isValid: (Element) -> Bool = { _ in true }) -> Element? {
        let state = prunedState(isValid: isValid)
        guard let index = state.currentIndex, index > 0 else { return nil }
        return state.entries[index - 1]
    }

    func peekForward(isValid: (Element) -> Bool = { _ in true }) -> Element? {
        let state = prunedState(isValid: isValid)
        guard let index = state.currentIndex, index + 1 < state.entries.count else { return nil }
        return state.entries[index + 1]
    }

    mutating func goBack(isValid: (Element) -> Bool = { _ in true }) -> Element? {
        prune(isValid: isValid)
        guard let index = currentIndex, index > 0 else {
            return nil
        }
        let targetIndex = index - 1
        currentIndex = targetIndex
        return entries[targetIndex]
    }

    mutating func goForward(isValid: (Element) -> Bool = { _ in true }) -> Element? {
        prune(isValid: isValid)
        guard let index = currentIndex, index + 1 < entries.count else {
            return nil
        }
        let targetIndex = index + 1
        currentIndex = targetIndex
        return entries[targetIndex]
    }

    mutating func prune(isValid: (Element) -> Bool) {
        let state = prunedState(isValid: isValid)
        entries = state.entries
        currentIndex = state.currentIndex
    }

    private func prunedState(isValid: (Element) -> Bool) -> (entries: [Element], currentIndex: Int?) {
        guard let currentIndex, entries.indices.contains(currentIndex) else {
            return ([], nil)
        }

        var before = Self.collapseAdjacentDuplicates(entries[..<currentIndex].filter(isValid))
        var after = Self.collapseAdjacentDuplicates(entries[(currentIndex + 1)...].filter(isValid))
        let currentElement = entries[currentIndex]

        if isValid(currentElement) {
            if before.last == currentElement {
                before.removeLast()
            }
            if after.first == currentElement {
                after.removeFirst()
            }
            return (before + [currentElement] + after, before.count)
        }

        if !before.isEmpty {
            if before.last == after.first {
                after.removeFirst()
            }
            return (before + after, before.count - 1)
        }

        if !after.isEmpty {
            return (after, 0)
        }

        return ([], nil)
    }

    private static func collapseAdjacentDuplicates(_ items: [Element]) -> [Element] {
        var result: [Element] = []
        result.reserveCapacity(items.count)
        for item in items where result.last != item {
            result.append(item)
        }
        return result
    }

    private mutating func trimToCapacity() {
        let overflow = entries.count - maxEntries
        guard overflow > 0 else { return }
        entries.removeFirst(overflow)
        if let index = currentIndex {
            currentIndex = max(0, index - overflow)
        }
    }
}
