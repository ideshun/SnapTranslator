import Foundation

/// Google 免费翻译接口（零配置兜底，增加 HTTP 状态码校验与 429 限流识别）
public struct GoogleProvider: TranslationProviding {
    public let name = "Google"
    public let providerID = "google"
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public var isAvailable: Bool { true }

    public func translate(
        _ text: String,
        from source: Language?,
        to target: Language,
        style: TranslationStyle
    ) async throws -> String {
        var components = URLComponents(string: "https://translate.googleapis.com/translate_a/single")
        components?.queryItems = [
            URLQueryItem(name: "client", value: "gtx"),
            URLQueryItem(name: "sl", value: source?.googleCode ?? "auto"),
            URLQueryItem(name: "tl", value: target.googleCode),
            URLQueryItem(name: "dt", value: "t"),
            URLQueryItem(name: "q", value: text),
        ]
        guard let url = components?.url else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = engineTimeoutSeconds
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            if http.statusCode == 429 {
                throw TranslationError.rateLimited(name)
            }
            throw TranslationError.httpError(provider: name, statusCode: http.statusCode, detail: "HTTP \(http.statusCode)")
        }
        guard let result = Self.parse(data), !result.isEmpty else {
            throw TranslationError.emptyResponse
        }
        return result
    }

    /// 批量 1:1 翻译：优先单次换行拼接请求，若长度过长或返回行数发生偏移则二分递归直至严格对齐
    public func translateBatch(
        _ texts: [String],
        from source: Language?,
        to target: Language,
        style: TranslationStyle
    ) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        if texts.count == 1 {
            return [try await translate(texts[0], from: source, to: target, style: style)]
        }

        let sanitized = texts.map {
            $0.replacingOccurrences(of: "\r\n", with: " ")
              .replacingOccurrences(of: "\n", with: " ")
        }
        let joined = sanitized.joined(separator: "\n")
        if joined.count <= 1600 {
            let translated = try await translate(joined, from: source, to: target, style: style)
            let parts = translated.components(separatedBy: "\n")
            if parts.count == texts.count {
                return zip(texts, parts).map { orig, part in
                    let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? orig : trimmed
                }
            }
        }

        let mid = texts.count / 2
        let left = try await translateBatch(Array(texts[..<mid]), from: source, to: target, style: style)
        let right = try await translateBatch(Array(texts[mid...]), from: source, to: target, style: style)
        return left + right
    }

    /// 解析嵌套数组响应：[[["译文","原文",null,null,10],...],...]
    public static func parse(_ data: Data) -> String? {
        guard let top = try? JSONSerialization.jsonObject(with: data) as? [Any],
              let segments = top.first as? [Any]
        else { return nil }
        var result = ""
        for segment in segments {
            if let array = segment as? [Any],
               let translated = array.first as? String {
                result += translated
            }
        }
        return result
    }
}
