import AppKit
import Foundation

/// 持久化识别历史条目：含压缩截图文件名、原文、译文、OCR 行位置（回看时依然支持 1:1 覆盖渲染）与星标状态
public struct HistoryRecord: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let imageFileName: String?
    public let sourceText: String
    public let translatedText: String
    public let timestamp: Date
    public let sourceLanguage: Language?
    public let targetLanguage: Language
    public let providerName: String
    public let ocrLines: [OCRLine]
    public var isStarred: Bool

    public init(
        id: UUID = UUID(),
        imageFileName: String? = nil,
        sourceText: String,
        translatedText: String,
        timestamp: Date = Date(),
        sourceLanguage: Language?,
        targetLanguage: Language,
        providerName: String,
        ocrLines: [OCRLine] = [],
        isStarred: Bool = false
    ) {
        self.id = id
        self.imageFileName = imageFileName
        self.sourceText = sourceText
        self.translatedText = translatedText
        self.timestamp = timestamp
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.providerName = providerName
        self.ocrLines = ocrLines
        self.isStarred = isStarred
    }
}

/// 识别历史磁盘存储：
/// - 索引存 `Application Support/SnapTranslator/history/index.json`（紧凑 JSON + 后台串行队列原子写入）
/// - 图片按像素尺寸降采样（最长边 ≤ 1600px，保留逻辑点宽高比）+ 后台 JPEG 压缩落盘
/// - 使用 NSCache 管理内存缩略图缓存，避免大历史列表内存膨胀
/// - 星标条目在裁剪上限时优先保留，删除时自动清理孤儿图片文件
@MainActor
public final class HistoryStore: ObservableObject {
    /// 保留上限特殊值：-1 表示无限制保留
    public static let unlimitedLimit = -1

    @Published public private(set) var records: [HistoryRecord] = []

    private let baseDirectory: URL?
    private let indexURL: URL?
    private let imagesDirectory: URL?
    private let ioQueue = DispatchQueue(label: "com.deshun.snaptranslator.history-io", qos: .utility)
    private let imageCache = NSCache<NSUUID, NSImage>()

    public init(inMemory: Bool = false, customDirectory: URL? = nil) {
        imageCache.countLimit = 40

        if inMemory {
            baseDirectory = nil
            indexURL = nil
            imagesDirectory = nil
        } else {
            let root: URL?
            if let customDirectory {
                root = customDirectory
            } else {
                root = FileManager.default
                    .urls(for: .applicationSupportDirectory, in: .userDomainMask)
                    .first?
                    .appendingPathComponent("SnapTranslator/history", isDirectory: true)
            }
            baseDirectory = root
            indexURL = root?.appendingPathComponent("index.json")
            imagesDirectory = root?.appendingPathComponent("images", isDirectory: true)

            if let imagesDirectory {
                try? FileManager.default.createDirectory(at: imagesDirectory, withIntermediateDirectories: true)
            }
        }
        load()
    }

    /// 新增一条历史记录并异步落盘
    @discardableResult
    public func append(
        image: NSImage?,
        sourceText: String,
        translatedText: String,
        sourceLanguage: Language?,
        targetLanguage: Language,
        providerName: String,
        ocrLines: [OCRLine],
        limit: Int
    ) -> HistoryRecord? {
        guard limit != 0 else { return nil }
        let id = UUID()
        var fileName: String?

        if let image {
            // 先放入内存缓存供即时回看，再在后台线程降采样并写入磁盘
            imageCache.setObject(image, forKey: id as NSUUID)
            if let imagesDirectory, let cg = image.cgImageFast {
                let name = "\(id.uuidString).jpg"
                let url = imagesDirectory.appendingPathComponent(name)
                let origPointSize = image.size
                fileName = name
                ioQueue.async { [weak self] in
                    let archived = Self.downsampleIfNeeded(cgImage: cg, originalPointSize: origPointSize, maxPixelSide: 1600)
                    guard let jpeg = archived.jpegData(compressionFactor: 0.84) else { return }
                    do {
                        try jpeg.write(to: url, options: .atomic)
                        Task { @MainActor [weak self] in
                            guard let self, self.records.contains(where: { $0.id == id }) else { return }
                            self.imageCache.setObject(archived, forKey: id as NSUUID)
                        }
                    } catch {
                        AppLogger.persistence.error("历史图片写入失败: \(error.localizedDescription, privacy: .public)")
                    }
                }
            }
        }

        let record = HistoryRecord(
            id: id,
            imageFileName: fileName,
            sourceText: sourceText,
            translatedText: translatedText,
            timestamp: Date(),
            sourceLanguage: sourceLanguage,
            targetLanguage: targetLanguage,
            providerName: providerName,
            ocrLines: ocrLines,
            isStarred: false
        )
        records.insert(record, at: 0)
        trim(limit: limit)
        persistIndex()
        return record
    }

    public func toggleStar(_ recordID: UUID) {
        guard let idx = records.firstIndex(where: { $0.id == recordID }) else { return }
        records[idx].isStarred.toggle()
        persistIndex()
    }

    public func delete(_ recordID: UUID) {
        if let idx = records.firstIndex(where: { $0.id == recordID }) {
            let removed = records.remove(at: idx)
            removeImageFile(for: removed)
            imageCache.removeObject(forKey: recordID as NSUUID)
            persistIndex()
        }
    }

    public func clearAll(keepStarred: Bool = false) {
        if keepStarred {
            let toRemove = records.filter { !$0.isStarred }
            for item in toRemove {
                removeImageFile(for: item)
                imageCache.removeObject(forKey: item.id as NSUUID)
            }
            records.removeAll { !$0.isStarred }
        } else {
            for item in records {
                removeImageFile(for: item)
            }
            imageCache.removeAllObjects()
            records.removeAll()
        }
        persistIndex()
    }

    /// 裁剪历史数量：limit < 0 表示无限制；星标记录始终豁免清理
    public func trim(limit: Int) {
        if limit < 0 { return }
        if limit == 0 {
            clearAll(keepStarred: true)
            return
        }
        let unstarredCount = records.filter { !$0.isStarred }.count
        guard unstarredCount > limit else { return }

        var keptUnstarred = 0
        var remaining: [HistoryRecord] = []
        for record in records {
            if record.isStarred {
                remaining.append(record)
            } else if keptUnstarred < limit {
                remaining.append(record)
                keptUnstarred += 1
            } else {
                removeImageFile(for: record)
                imageCache.removeObject(forKey: record.id as NSUUID)
            }
        }
        records = remaining
        persistIndex()
    }

    /// 按需读取历史图片（NSCache 自动淘汰）
    public func image(for record: HistoryRecord) -> NSImage? {
        if let cached = imageCache.object(forKey: record.id as NSUUID) {
            return cached
        }
        guard let fileName = record.imageFileName,
              let url = imagesDirectory?.appendingPathComponent(fileName),
              let loaded = NSImage(contentsOf: url)
        else { return nil }

        imageCache.setObject(loaded, forKey: record.id as NSUUID)
        return loaded
    }

    /// 等待所有后台挂起的磁盘写入完成（用于应用退出前或单元测试断言前）
    public func flush() {
        ioQueue.sync {}
    }

    // MARK: - 私有辅助

    private func load() {
        guard let indexURL, let data = try? Data(contentsOf: indexURL) else { return }
        do {
            records = try JSONDecoder().decode([HistoryRecord].self, from: data)
        } catch {
            AppLogger.persistence.error("识别历史读取失败: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func persistIndex() {
        guard let indexURL else { return }
        let snapshot = records
        ioQueue.async {
            do {
                let encoder = JSONEncoder()
                let data = try encoder.encode(snapshot)
                try data.write(to: indexURL, options: .atomic)
            } catch {
                AppLogger.persistence.error("识别历史索引写入失败: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func removeImageFile(for record: HistoryRecord) {
        guard let fileName = record.imageFileName,
              let url = imagesDirectory?.appendingPathComponent(fileName)
        else { return }
        ioQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 纯 CoreGraphics 像素级降采样（按 Retina 真实像素判断并保留逻辑点宽高比）
    nonisolated public static func downsampleIfNeeded(
        cgImage cg: CGImage,
        originalPointSize: NSSize,
        maxPixelSide: CGFloat
    ) -> NSImage {
        let pixelW = CGFloat(cg.width)
        let pixelH = CGFloat(cg.height)
        let longestPixel = max(pixelW, pixelH)
        let basePointSize = (originalPointSize.width > 0 && originalPointSize.height > 0)
            ? originalPointSize
            : NSSize(width: pixelW, height: pixelH)

        guard longestPixel > maxPixelSide, longestPixel > 0 else {
            return NSImage(cgImage: cg, size: basePointSize)
        }

        let scale = maxPixelSide / longestPixel
        let targetPixelW = max(1, Int((pixelW * scale).rounded(.down)))
        let targetPixelH = max(1, Int((pixelH * scale).rounded(.down)))
        let targetPointSize = NSSize(
            width: max(1, (basePointSize.width * scale).rounded(.down)),
            height: max(1, (basePointSize.height * scale).rounded(.down))
        )

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: targetPixelW,
            height: targetPixelH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return NSImage(cgImage: cg, size: basePointSize)
        }

        ctx.interpolationQuality = .high
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: targetPixelW, height: targetPixelH))
        guard let outCG = ctx.makeImage() else {
            return NSImage(cgImage: cg, size: basePointSize)
        }
        return NSImage(cgImage: outCG, size: targetPointSize)
    }
}
