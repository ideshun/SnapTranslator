import CryptoKit
import Foundation
import os

/// 线程安全的内存 LRU 翻译缓存：重复查词、切回历史、反复切语向 0ms 瞬时响应并节省 API Token
public final class TranslationCache: Sendable {
    public static let shared = TranslationCache(capacity: 256)

    public struct Entry: Equatable, Sendable {
        public let translation: String
        public let provider: String
        public let cachedAt: Date

        public init(translation: String, provider: String, cachedAt: Date = Date()) {
            self.translation = translation
            self.provider = provider
            self.cachedAt = cachedAt
        }
    }

    private struct State: Sendable {
        var storage: [String: Entry] = [:]
        var accessOrder: [String] = []
    }

    private let capacity: Int
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(capacity: Int = 256) {
        self.capacity = max(1, capacity)
    }

    public static func makeKey(
        engine: PrimaryEngine,
        profileID: String,
        model: String = "",
        baseURL: String = "",
        source: Language?,
        target: Language,
        style: TranslationStyle,
        offlineOnly: Bool,
        text: String
    ) -> String {
        let payload = "\(engine.rawValue)|\(profileID)|\(baseURL)|\(model)|\(source?.rawValue ?? "auto")->\(target.rawValue)|\(style.rawValue)|\(offlineOnly)|\(text)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func get(_ key: String) -> Entry? {
        state.withLock { state in
            guard let entry = state.storage[key] else { return nil }
            if let idx = state.accessOrder.firstIndex(of: key) {
                state.accessOrder.remove(at: idx)
            }
            state.accessOrder.append(key)
            return entry
        }
    }

    public func set(_ key: String, translation: String, provider: String) {
        state.withLock { state in
            state.storage[key] = Entry(translation: translation, provider: provider)
            if let idx = state.accessOrder.firstIndex(of: key) {
                state.accessOrder.remove(at: idx)
            }
            state.accessOrder.append(key)
            while state.accessOrder.count > capacity {
                let evicted = state.accessOrder.removeFirst()
                state.storage.removeValue(forKey: evicted)
            }
        }
    }

    public func clear() {
        state.withLock { state in
            state.storage.removeAll()
            state.accessOrder.removeAll()
        }
    }

    public var count: Int {
        state.withLock { $0.storage.count }
    }
}
