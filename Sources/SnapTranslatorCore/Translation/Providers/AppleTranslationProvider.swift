import Foundation
import SwiftUI
import Translation

/// Apple 翻译锚点：持有当前请求，由专用翻译锚点窗口中的隐藏锚点视图消费执行
/// （Translation 框架只能通过挂载在窗口上的视图触发 TranslationSession）
@MainActor
public final class TranslationAnchor: ObservableObject, @unchecked Sendable {
    public enum Payload {
        case single(text: String, continuation: CheckedContinuation<String, Error>)
        case batch(texts: [String], continuation: CheckedContinuation<[String], Error>)
        case prepareOnly(continuation: CheckedContinuation<Void, Error>)
    }

    public struct Request: Identifiable {
        public let id: UUID
        public let source: Locale.Language?
        public let target: Locale.Language
        public let payload: Payload

        func fail(with error: Error) {
            switch payload {
            case .single(_, let cont):
                cont.resume(throwing: error)
            case .batch(_, let cont):
                cont.resume(throwing: error)
            case .prepareOnly(let cont):
                cont.resume(throwing: error)
            }
        }
    }

    @Published public var request: Request?
    /// 递增触发器：强制 SwiftUI 重建子视图以重新触发 translationTask
    @Published public private(set) var trigger: Int = 0

    private var slotBusy = false
    /// 当锚点窗口需要显示/隐藏时由宿主控制器按需响应（避免纯云引擎翻译时反复弹出/隐藏透明窗口）
    public var onActivityChanged: (@MainActor (Bool) -> Void)?

    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Bool, Never>
    }
    private var waiting: [Waiter] = []

    public init() {}

    private static func localeLanguage(_ language: Language) -> Locale.Language {
        Locale.Language(identifier: language.rawValue)
    }

    public func translate(_ text: String, from source: Language?, to target: Language) async throws -> String {
        guard await acquireSlot() else { throw CancellationError() }
        defer { releaseSlot() }
        try Task.checkCancellation()

        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                request = Request(
                    id: requestID,
                    source: source.map(Self.localeLanguage),
                    target: Self.localeLanguage(target),
                    payload: .single(text: text, continuation: continuation)
                )
                trigger += 1
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelRequest(id: requestID) }
        }
    }

    /// 批量 1:1 翻译：通过单次 TranslationSession.translations(from:) 完成多块精准对齐
    public func translateBatch(_ texts: [String], from source: Language?, to target: Language) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        if texts.count == 1 {
            return [try await translate(texts[0], from: source, to: target)]
        }

        guard await acquireSlot() else { throw CancellationError() }
        defer { releaseSlot() }
        try Task.checkCancellation()

        let requestID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[String], Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                request = Request(
                    id: requestID,
                    source: source.map(Self.localeLanguage),
                    target: Self.localeLanguage(target),
                    payload: .batch(texts: texts, continuation: continuation)
                )
                trigger += 1
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelRequest(id: requestID) }
        }
    }

    public func prepareLanguages(source: Language?, target: Language) async throws {
        guard await acquireSlot() else { throw CancellationError() }
        defer { releaseSlot() }
        try Task.checkCancellation()

        let requestID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                request = Request(
                    id: requestID,
                    source: source.map(Self.localeLanguage),
                    target: Self.localeLanguage(target),
                    payload: .prepareOnly(continuation: continuation)
                )
                trigger += 1
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelRequest(id: requestID) }
        }
    }

    public func cancelPending() {
        guard let pending = request else { return }
        request = nil
        pending.fail(with: CancellationError())
    }

    public func cancelRequest(id: UUID) {
        guard let pending = request, pending.id == id else { return }
        request = nil
        pending.fail(with: CancellationError())
    }

    public func cancelAll() {
        cancelPending()
        let pendingWaiters = waiting
        waiting.removeAll()
        for waiter in pendingWaiters {
            waiter.continuation.resume(returning: false)
        }
    }

    private func acquireSlot() async -> Bool {
        if !slotBusy {
            slotBusy = true
            onActivityChanged?(true)
            return true
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                waiting.append(Waiter(id: waiterID, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.removeWaiter(id: waiterID) }
        }
    }

    private func removeWaiter(id: UUID) {
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiting.remove(at: index)
        waiter.continuation.resume(returning: false)
    }

    private func releaseSlot() {
        if let next = waiting.first {
            waiting.removeFirst()
            next.continuation.resume(returning: true)
        } else {
            slotBusy = false
            onActivityChanged?(false)
        }
    }
}

@available(macOS 15.0, *)
public struct TranslationAnchorView: View {
    @ObservedObject var anchor: TranslationAnchor

    public init(anchor: TranslationAnchor) {
        self.anchor = anchor
    }

    public var body: some View {
        AnchorSessionView(anchor: anchor)
            .id(anchor.trigger)
    }
}

@available(macOS 15.0, *)
private struct AnchorSessionView: View {
    @ObservedObject var anchor: TranslationAnchor
    @State private var config: TranslationSession.Configuration?

    private enum CompletedPayload {
        case single(String)
        case batch([String])
        case prepareOnly
    }

    private func finish(request: TranslationAnchor.Request, result: Result<CompletedPayload, Error>) {
        guard anchor.request?.id == request.id else { return }
        anchor.request = nil
        switch (request.payload, result) {
        case (.single(_, let cont), .success(.single(let value))):
            cont.resume(returning: value)
        case (.batch(_, let cont), .success(.batch(let values))):
            cont.resume(returning: values)
        case (.prepareOnly(let cont), .success(.prepareOnly)):
            cont.resume(returning: ())
        case (_, .failure(let error)):
            request.fail(with: Self.actionableError(
                error, source: request.source, target: request.target
            ))
        default:
            request.fail(with: CancellationError())
        }
    }

    private static func actionableError(
        _ error: Error, source: Locale.Language?, target: Locale.Language
    ) -> Error {
        let combined = (String(describing: error) + " " + error.localizedDescription).lowercased()
        let unable = combined.contains("unable to translate") || combined.contains("unabletotranslate")
        guard unable else { return error }
        return AppleTranslationError(message:
            "语向 \(displayName(of: source)) → \(displayName(of: target)) 不被 Apple 离线翻译支持或语言包未安装；请在「设置 → 引擎」下载语言包或切换其他引擎"
        )
    }

    private static func displayName(of language: Locale.Language?) -> String {
        guard let language else { return "自动" }
        var code = language.languageCode?.identifier ?? "?"
        if let script = language.script?.identifier {
            code += "-\(script)"
        }
        return code
    }

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(config) { session in
                guard let request = anchor.request else { return }
                func runWithAutoPrepare<T>(_ operation: () async throws -> T) async throws -> T {
                    do {
                        return try await operation()
                    } catch {
                        let errorDesc = String(describing: error).lowercased()
                        let languageRelatedKeywords = ["language", "pack", "download", "languagedownload", "unsupported", "not download"]
                        if languageRelatedKeywords.contains(where: { errorDesc.contains($0) }) {
                            try await session.prepareTranslation()
                            return try await operation()
                        }
                        throw error
                    }
                }

                do {
                    switch request.payload {
                    case .prepareOnly:
                        try await session.prepareTranslation()
                        finish(request: request, result: .success(.prepareOnly))
                    case .single(let text, _):
                        let targetText = try await runWithAutoPrepare {
                            try await session.translate(text).targetText
                        }
                        finish(request: request, result: .success(.single(targetText)))
                    case .batch(let texts, _):
                        let requests = texts.enumerated().map { idx, text in
                            TranslationSession.Request(sourceText: text, clientIdentifier: "\(idx)")
                        }
                        let responses = try await runWithAutoPrepare {
                            try await session.translations(from: requests)
                        }
                        var mapped = texts
                        for response in responses {
                            if let idStr = response.clientIdentifier,
                               let idx = Int(idStr),
                               mapped.indices.contains(idx) {
                                let targetText = response.targetText
                                if !targetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    mapped[idx] = targetText
                                }
                            }
                        }
                        finish(request: request, result: .success(.batch(mapped)))
                    }
                } catch {
                    finish(request: request, result: .failure(error))
                }
            }
            .task {
                guard let request = anchor.request else { return }
                config = TranslationSession.Configuration(
                    source: request.source,
                    target: request.target
                )
            }
    }
}

public struct AppleTranslationError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// Apple Translation 框架（macOS 15+），完全离线
@available(macOS 15.0, *)
public final class AppleTranslationProvider: TranslationProviding, @unchecked Sendable {
    public let name = "Apple 系统翻译"
    public let providerID = "apple"
    public let requiresNetwork = false

    private let anchor: TranslationAnchor

    public init(anchor: TranslationAnchor) {
        self.anchor = anchor
    }

    public var isAvailable: Bool { true }

    public func translate(
        _ text: String,
        from source: Language?,
        to target: Language,
        style: TranslationStyle
    ) async throws -> String {
        try await anchor.translate(text, from: source, to: target)
    }

    public func translateBatch(
        _ texts: [String],
        from source: Language?,
        to target: Language,
        style: TranslationStyle
    ) async throws -> [String] {
        try await anchor.translateBatch(texts, from: source, to: target)
    }
}
