import AppKit
import CoreGraphics
import Foundation

/// OCR 2D 排版分析器：
/// 1. 识别阅读顺序（支持多栏/并行区块，同行从左到右、从上到下）
/// 2. 结合几何对齐、早断行检测、左侧序号徽章与可选图像背景/分割线采样，区分独立 UI 选项与真实折行段落
/// 3. 智能拼接折行（修复英文行尾连字符 `word-\nnext`，中/日/韩不插多余空格，拉丁语系补空格）
public enum OCRLayoutAnalyzer {
    public static func analyze(
        _ rawLines: [OCRLine],
        cgImage: CGImage? = nil,
        sampler prebuiltSampler: ImageTranslationRenderer.NormalizedRGBASampler? = nil
    ) -> [OCRBlock] {
        let lines = rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard !lines.isEmpty else { return [] }

        let overallAvgH = lines.map(\.boundingBox.height).reduce(0, +) / CGFloat(lines.count)
        let ordered = sortReadingOrder(lines)

        let sampler = prebuiltSampler ?? cgImage.flatMap { ImageTranslationRenderer.NormalizedRGBASampler(cgImage: $0) }
        var rowBgs: [UUID: ImageTranslationRenderer.RGBColor] = [:]
        var pixelRects: [UUID: CGRect] = [:]
        if let sampler {
            let pw = CGFloat(sampler.width)
            let ph = CGFloat(sampler.height)
            for line in ordered {
                let rect = CGRect(
                    x: line.boundingBox.minX * pw,
                    y: line.boundingBox.minY * ph,
                    width: line.boundingBox.width * pw,
                    height: line.boundingBox.height * ph
                )
                pixelRects[line.id] = rect
                rowBgs[line.id] = sampler.sampleBackgroundRGB(pixelRect: rect)
            }
        }

        var groups: [[OCRLine]] = []
        for line in ordered {
            if let groupIndex = findMatchingGroup(
                for: line,
                in: groups,
                allLines: ordered,
                sampler: sampler,
                pixelRects: pixelRects,
                rowBgs: rowBgs
            ) {
                groups[groupIndex].append(line)
            } else {
                groups.append([line])
            }
        }

        // 组内按视觉从上到下排序（Vision 坐标系原点在左下，midY 越大越靠上）
        let normalizedGroups = groups.map { group in
            group.sorted { a, b in
                if abs(a.boundingBox.midY - b.boundingBox.midY) > min(a.boundingBox.height, b.boundingBox.height) * 0.4 {
                    return a.boundingBox.midY > b.boundingBox.midY
                }
                return a.boundingBox.minX < b.boundingBox.minX
            }
        }

        // 组间按阅读顺序排序（先分栏从上到下，若同行并排则从左到右）
        let sortedGroups = normalizedGroups.sorted { lhs, rhs in
            let lBox = unionBox(lhs)
            let rBox = unionBox(rhs)
            let verticalOverlap = min(lBox.maxY, rBox.maxY) - max(lBox.minY, rBox.minY)
            let minH = min(lBox.height, rBox.height)
            if minH > 0, verticalOverlap > minH * 0.5 {
                return lBox.minX < rBox.minX
            }
            return lBox.maxY > rBox.maxY
        }

        return sortedGroups.enumerated().map { idx, group in
            let box = unionBox(group)
            let avgH = group.map(\.boundingBox.height).reduce(0, +) / CGFloat(group.count)
            return OCRBlock(
                id: idx + 1,
                lines: group,
                mergedText: mergeLines(group),
                boundingBox: box,
                averageLineHeight: avgH,
                isProminent: avgH > overallAvgH * 1.18
            )
        }
    }

    /// 逐行独立成块（按标准视觉阅读顺序），用于「原始换行」模式或逐行 1:1 渲染回退
    public static func singleLineBlocks(from rawLines: [OCRLine]) -> [OCRBlock] {
        let lines = sortReadingOrder(
            rawLines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        )
        guard !lines.isEmpty else { return [] }
        let overallAvgH = lines.map(\.boundingBox.height).reduce(0, +) / CGFloat(lines.count)
        return lines.enumerated().map { idx, line in
            let h = line.boundingBox.height
            return OCRBlock(
                id: idx + 1,
                lines: [line],
                mergedText: line.text.trimmingCharacters(in: .whitespacesAndNewlines),
                boundingBox: line.boundingBox,
                averageLineHeight: h,
                isProminent: h > overallAvgH * 1.18
            )
        }
    }

    /// 判断文本是否包含需要翻译的文字字母或表意字符（跳过纯数字徽章 `1/2/3/4`、纯标点/图标）
    public static func isTranslatable(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        for scalar in trimmed.unicodeScalars {
            if CharacterSet.letters.contains(scalar) || isCJKIdeographOrKana(scalar) {
                return true
            }
        }
        return false
    }

    /// 按标准阅读顺序排序（自上而下，同行自左向右）
    public static func sortReadingOrder(_ lines: [OCRLine]) -> [OCRLine] {
        lines.sorted { a, b in
            let yDiff = a.boundingBox.midY - b.boundingBox.midY
            let threshold = min(a.boundingBox.height, b.boundingBox.height) * 0.45
            if abs(yDiff) > threshold {
                return yDiff > 0
            }
            return a.boundingBox.minX < b.boundingBox.minX
        }
    }

    /// 合并同一段落块内的折行文本
    public static func mergeLines(_ lines: [OCRLine]) -> String {
        guard !lines.isEmpty else { return "" }
        var result = ""
        for line in lines {
            let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            // 英文行尾连字符断词修复：如 "transla-" + "tion" -> "translation"
            if result.hasSuffix("-"),
               let prevScalar = result.dropLast().unicodeScalars.last,
               let nextScalar = trimmed.unicodeScalars.first,
               CharacterSet.letters.contains(prevScalar),
               CharacterSet.lowercaseLetters.contains(nextScalar) {
                result.removeLast()
                result += trimmed
            } else if shouldInsertSpace(between: result, and: trimmed) {
                result += " " + trimmed
            } else {
                result += trimmed
            }
        }
        return result
    }

    // MARK: - 内部聚类辅助

    private static func findMatchingGroup(
        for line: OCRLine,
        in groups: [[OCRLine]],
        allLines: [OCRLine],
        sampler: ImageTranslationRenderer.NormalizedRGBASampler?,
        pixelRects: [UUID: CGRect],
        rowBgs: [UUID: ImageTranslationRenderer.RGBColor]
    ) -> Int? {
        guard isTranslatable(line.text) else { return nil }
        let lineHasBadge = hasSameRowLeftBadge(for: line, in: allLines)

        var bestIndex: Int?
        var bestGap: CGFloat = .greatestFiniteMagnitude

        for (index, group) in groups.enumerated() {
            guard let last = group.last else { continue }
            guard isTranslatable(last.text) else { continue }

            let box1 = last.boundingBox
            let box2 = line.boundingBox

            // 1. 行高相似（18% 容差内；标题与正文不混入同一块）
            let maxH = max(box1.height, box2.height)
            guard maxH > 0 else { continue }
            let heightDiff = abs(box1.height - box2.height) / maxH
            guard heightDiff <= 0.18 else { continue }

            // 2. 垂直间距紧凑（收紧至 0.75 * avgH，避免独立 UI 列表/菜单项误合并）
            let avgH = (box1.height + box2.height) / 2
            let vGap = box1.minY - box2.maxY
            guard vGap >= -avgH * 0.20, vGap <= avgH * 0.75 else { continue }

            // 3. 水平重叠且边界对齐（左对齐或居中对齐）
            let groupBox = unionBox(group)
            let overlapX = min(groupBox.maxX, box2.maxX) - max(groupBox.minX, box2.minX)
            let minW = min(groupBox.width, box2.width)
            let hasHorizontalOverlap = minW > 0 && (overlapX / minW) >= 0.25
            let alignTol = max(0.035, avgH * 1.5)
            let leftAligned = abs(groupBox.minX - box2.minX) <= alignTol
            let centerAligned = abs(groupBox.midX - box2.midX) <= alignTol
            guard hasHorizontalOverlap && (leftAligned || centerAligned) else { continue }

            // 4. 列表项或同行左侧序号徽章独立成块
            if isListItemStart(line.text) || lineHasBadge || hasSameRowLeftBadge(for: last, in: allLines) {
                continue
            }

            // 5. 早断行守卫：上一行未排满即主动换行（如短菜单项上方紧邻长选项）禁止合并
            let lastTrimmed = last.text.trimmingCharacters(in: .whitespaces)
            if !lastTrimmed.hasSuffix("-"), box1.width < box2.width * 0.72 {
                continue
            }

            // 6. 段尾句号守卫：若上一行以句末标点结束且明显短于当前最宽行，视为前一段已结束
            let groupMaxW = max(group.map(\.boundingBox.width).max() ?? box1.width, box2.width)
            if endsWithSentencePunctuation(lastTrimmed), box1.width < groupMaxW * 0.82 {
                continue
            }

            // 7. 图像视觉守卫：不同行底色（高亮选中行 vs 普通行）或存在水平分割线时禁止合并
            if let sampler,
               let rect1 = pixelRects[last.id],
               let rect2 = pixelRects[line.id],
               let bg1 = rowBgs[last.id],
               let bg2 = rowBgs[line.id] {
                if bg1.distance(to: bg2) > 0.055 {
                    continue
                }
                if sampler.hasHorizontalDivider(between: rect1, and: rect2, upperBg: bg1, lowerBg: bg2) {
                    continue
                }
            }

            if vGap < bestGap {
                bestGap = vGap
                bestIndex = index
            }
        }
        return bestIndex
    }

    private static func hasSameRowLeftBadge(for target: OCRLine, in allLines: [OCRLine]) -> Bool {
        let tBox = target.boundingBox
        for candidate in allLines where candidate.id != target.id {
            let cBox = candidate.boundingBox
            guard cBox.width < 0.08 else { continue }
            let vOverlap = min(tBox.maxY, cBox.maxY) - max(tBox.minY, cBox.minY)
            let minH = min(tBox.height, cBox.height)
            guard minH > 0, vOverlap > minH * 0.45 else { continue }
            if cBox.maxX <= tBox.minX + 0.01 && (tBox.minX - cBox.maxX) <= 0.06 {
                return true
            }
        }
        return false
    }

    private static func endsWithSentencePunctuation(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return last == "." || last == "!" || last == "?" || last == "。" || last == "！" || last == "？"
    }

    private static func isListItemStart(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("•") || trimmed.hasPrefix("·") || trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") {
            return true
        }
        return trimmed.range(of: #"^\d+[\.\)、]\s*"#, options: .regularExpression) != nil
    }

    private static func unionBox(_ lines: [OCRLine]) -> CGRect {
        guard let first = lines.first else { return .zero }
        return lines.dropFirst().reduce(first.boundingBox) { $0.union($1.boundingBox) }
    }

    private static func shouldInsertSpace(between lhs: String, and rhs: String) -> Bool {
        guard let last = lhs.unicodeScalars.last, let first = rhs.unicodeScalars.first else {
            return false
        }
        if isCJK(last) && isCJK(first) {
            return false
        }
        if isCJK(last) || isCJK(first) {
            // CJK 与中文标点之间不插空格；其余情况保持自然紧凑
            return false
        }
        return true
    }

    private static func isCJKIdeographOrKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, // 日文假名
             0x3400...0x4DBF, // CJK 扩展 A
             0x4E00...0x9FFF, // CJK 基本
             0xAC00...0xD7A3, // 韩文谚文
             0xF900...0xFAFF: // CJK 兼容汉字
            return true
        default:
            return false
        }
    }

    private static func isCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3000...0x303F, // CJK 标点
             0x3040...0x30FF, // 日文假名
             0x3400...0x4DBF, // CJK 扩展 A
             0x4E00...0x9FFF, // CJK 基本
             0xAC00...0xD7A3, // 韩文谚文
             0xFF00...0xFFEF: // 全角标点
            return true
        default:
            return false
        }
    }
}
