import Foundation
import os

/// 细粒度引擎熔断器：
/// - 语向级错误（如 Apple 未安装俄语包）仅熔断 `(providerID, source, target)`，不误杀中英等正常语向
/// - 服务级错误（超时/401/429/网络中断）熔断整个 `providerID`
/// - 支持在用户修改 Key / 代理 / 引擎设置时调用 `resetAll()` 立即恢复
public final class EngineBreaker: Sendable {
    public static let shared = EngineBreaker()

    public let cooldown: TimeInterval
    private let blockedUntil = OSAllocatedUnfairLock(initialState: [String: Date]())

    public init(cooldown: TimeInterval = 60) {
        self.cooldown = cooldown
    }

    private func pairKey(_ providerID: String, source: Language?, target: Language) -> String {
        "\(providerID)|\(source?.rawValue ?? "auto")->\(target.rawValue)"
    }

    private func globalKey(_ providerID: String) -> String {
        "\(providerID)|*"
    }

    public func isBlocked(_ providerID: String, source: Language?, target: Language, now: Date = Date()) -> Bool {
        let keys = [globalKey(providerID), pairKey(providerID, source: source, target: target)]
        return blockedUntil.withLock { map in
            for key in keys {
                if let until = map[key] {
                    if until > now {
                        return true
                    } else {
                        map.removeValue(forKey: key)
                    }
                }
            }
            return false
        }
    }

    public func recordFailure(
        _ providerID: String,
        source: Language?,
        target: Language,
        languagePairScoped: Bool = false,
        now: Date = Date()
    ) {
        let key = languagePairScoped
            ? pairKey(providerID, source: source, target: target)
            : globalKey(providerID)
        blockedUntil.withLock { map in
            map[key] = now.addingTimeInterval(cooldown)
        }
    }

    public func recordSuccess(_ providerID: String, source: Language?, target: Language) {
        let gKey = globalKey(providerID)
        let pKey = pairKey(providerID, source: source, target: target)
        blockedUntil.withLock { map in
            map.removeValue(forKey: gKey)
            map.removeValue(forKey: pKey)
        }
    }

    public func resetAll() {
        blockedUntil.withLock { $0.removeAll() }
    }
}
