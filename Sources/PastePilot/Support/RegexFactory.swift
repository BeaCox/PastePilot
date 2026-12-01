import Foundation
import os

enum RegexFactory {
    static func make(
        _ pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression? {
        do {
            return try NSRegularExpression(pattern: pattern, options: options)
        } catch {
            NSLog("PastePilot failed to compile regex '\(pattern)': \(error)")
            return nil
        }
    }
}

final class BoundedRegexCache: Sendable {
    private struct Key: Hashable, Sendable {
        let pattern: String
        let optionsRawValue: UInt
    }

    private struct State: @unchecked Sendable {
        var storage: [Key: NSRegularExpression] = [:]
        var insertionOrder: [Key] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let capacity: Int

    init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    func regex(
        for pattern: String,
        options: NSRegularExpression.Options = []
    ) -> NSRegularExpression? {
        let key = Key(pattern: pattern, optionsRawValue: options.rawValue)
        if let cached = state.withLock({ $0.storage[key] }) {
            return cached
        }
        guard let compiled = try? NSRegularExpression(pattern: pattern, options: options) else {
            return nil
        }
        state.withLock { state in
            if state.storage[key] == nil {
                if state.insertionOrder.count >= capacity, !state.insertionOrder.isEmpty {
                    let evicted = state.insertionOrder.removeFirst()
                    state.storage.removeValue(forKey: evicted)
                }
                state.storage[key] = compiled
                state.insertionOrder.append(key)
            }
        }
        return compiled
    }
}
