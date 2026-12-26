import AppKit
import CoreGraphics
import CoreText
import Foundation

/// 1:1 译文覆盖图渲染器（纯 CoreGraphics + CoreText 线程安全实现）：
/// - Retina 精确对齐：全程以 CGImage 像素尺寸渲染，最终以逻辑点尺寸包装返回
/// - RGBA8（premultipliedLast）统一采样：彻底避免 BGRA 通道反色
/// - 严格原位还原 + 邻居安全边界：绝不垂直推挤同行/下方区块，绝不侵占徽章或溢出彩色按钮
/// - 智能跳过纯数字/符号徽章（1/2/3/4）与无需翻译的原文块，保留原图清晰 UI 细节
public enum ImageTranslationRenderer {
    public struct RGBColor: Equatable, Sendable {
        public let r: CGFloat
        public let g: CGFloat
        public let b: CGFloat

        public init(r: CGFloat, g: CGFloat, b: CGFloat) {
            self.r = r
            self.g = g
            self.b = b
        }

        public var cgColor: CGColor {
            CGColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        }

        public var nsColor: NSColor {
            NSColor(srgbRed: r, green: g, blue: b, alpha: 1.0)
        }

        public func distance(to other: RGBColor) -> CGFloat {
            max(abs(r - other.r), max(abs(g - other.g), abs(b - other.b)))
        }
    }

    public struct NormalizedRGBASampler: Sendable {
        public let width: Int
        public let height: Int
        private let bytes: [UInt8]
        private static let fallbackRGB = RGBColor(r: 0.97, g: 0.97, b: 0.97)

        public init?(cgImage: CGImage) {
            let w = cgImage.width
            let h = cgImage.height
            guard w > 0, h > 0 else { return nil }
            let bytesPerRow = w * 4
            var buffer = [UInt8](repeating: 0, count: bytesPerRow * h)
            let colorSpace = CGColorSpaceCreateDeviceRGB()
            let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

            guard let ctx = CGContext(
                data: &buffer,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return nil }

            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            self.width = w
            self.height = h
            self.bytes = buffer
        }

        public func samplePixelRGB(x: Int, yFromBottom: Int) -> (r: CGFloat, g: CGFloat, b: CGFloat)? {
            guard width > 0, height > 0 else { return nil }
            let cx = max(0, min(width - 1, x))
            let cy = max(0, min(height - 1, yFromBottom))
            let row = (height - 1) - cy
            let offset = (row * width + cx) * 4
            guard offset + 3 < bytes.count else { return nil }
            return (
                r: CGFloat(bytes[offset]) / 255.0,
                g: CGFloat(bytes[offset + 1]) / 255.0,
                b: CGFloat(bytes[offset + 2]) / 255.0
            )
        }

        public static func colorDistance(_ a: NSColor, _ b: NSColor) -> CGFloat {
            let sa = a.usingColorSpace(.sRGB) ?? a
            let sb = b.usingColorSpace(.sRGB) ?? b
            return max(
                abs(sa.redComponent - sb.redComponent),
                max(abs(sa.greenComponent - sb.greenComponent), abs(sa.blueComponent - sb.blueComponent))
            )
        }

        public func sampleBackgroundRGB(pixelRect: CGRect) -> RGBColor {
            guard width > 0, height > 0 else { return Self.fallbackRGB }

            let left = Int(pixelRect.minX)
            let right = Int(pixelRect.maxX)
            let midX = Int(pixelRect.midX)
            let bottom = Int(pixelRect.minY)
            let top = Int(pixelRect.maxY)
            let midY = Int(pixelRect.midY)

            let pad = max(2, min(4, Int(pixelRect.height * 0.12)))
            let points: [(Int, Int)] = [
                (left - pad, top + pad),
                (midX, top + pad),
                (right + pad, top + pad),
                (left - pad, bottom - pad),
                (midX, bottom - pad),
                (right + pad, bottom - pad),
                (left - pad, midY),
                (right + pad, midY),
                (left + Int(pixelRect.width * 0.25), top + pad),
                (left + Int(pixelRect.width * 0.75), top + pad),
                (left + Int(pixelRect.width * 0.25), bottom - pad),
                (left + Int(pixelRect.width * 0.75), bottom - pad),
            ]

            var reds: [UInt8] = []
            var greens: [UInt8] = []
            var blues: [UInt8] = []
            reds.reserveCapacity(points.count)
            greens.reserveCapacity(points.count)
            blues.reserveCapacity(points.count)

            for (px, py) in points {
                let cx = max(0, min(width - 1, px))
                let cyFromBottom = max(0, min(height - 1, py))
                let row = (height - 1) - cyFromBottom
                let offset = (row * width + cx) * 4
                guard offset + 3 < bytes.count else { continue }
                reds.append(bytes[offset])
                greens.append(bytes[offset + 1])
                blues.append(bytes[offset + 2])
            }

            guard !reds.isEmpty else { return Self.fallbackRGB }
            reds.sort()
            greens.sort()
            blues.sort()
            let mid = reds.count / 2
            return RGBColor(
                r: CGFloat(reds[mid]) / 255.0,
                g: CGFloat(greens[mid]) / 255.0,
                b: CGFloat(blues[mid]) / 255.0
            )
        }

        public func sampleBackgroundColor(pixelRect: CGRect) -> NSColor {
            sampleBackgroundRGB(pixelRect: pixelRect).nsColor
        }

        /// 检测上下两块之间（`lowerRect.maxY ..< upperRect.minY`，底部原点像素系）是否存在水平分割线
        public func hasHorizontalDivider(
            between upperRect: CGRect,
            and lowerRect: CGRect,
            upperBg: RGBColor,
            lowerBg: RGBColor
        ) -> Bool {
            let gapStart = max(0, Int(floor(lowerRect.maxY)) + 1)
            let gapEnd = min(height, Int(ceil(upperRect.minY)))
            guard gapEnd - gapStart >= 2 else { return false }

            let spanMinX = max(0, max(upperRect.minX, lowerRect.minX))
            let spanMaxX = min(CGFloat(width - 1), min(upperRect.maxX, lowerRect.maxX))
            let spanW = spanMaxX - spanMinX
            guard spanW >= 8 else { return false }

            let sampleCount = 12
            var sampleXs: [Int] = []
            sampleXs.reserveCapacity(sampleCount)
            for i in 0..<sampleCount {
                let t = CGFloat(i) / CGFloat(sampleCount - 1)
                sampleXs.append(Int((spanMinX + spanW * t).rounded()))
            }

            let threshold: CGFloat = 0.055
            for y in gapStart..<gapEnd {
                var hits = 0
                for x in sampleXs {
                    guard let rgb = samplePixelRGB(x: x, yFromBottom: y) else { continue }
                    let distUpper = max(abs(rgb.r - upperBg.r), max(abs(rgb.g - upperBg.g), abs(rgb.b - upperBg.b)))
                    let distLower = max(abs(rgb.r - lowerBg.r), max(abs(rgb.g - lowerBg.g), abs(rgb.b - lowerBg.b)))
                    if distUpper > threshold && distLower > threshold {
                        hits += 1
                    }
                }
                if hits * 10 >= sampleCount * 7 {
                    return true
                }
            }
            return false
        }

        /// 兼容 NSColor 参数的重载
        public func hasHorizontalDivider(
            between upperRect: CGRect,
            and lowerRect: CGRect,
            upperBg: NSColor,
            lowerBg: NSColor
        ) -> Bool {
            let ua = upperBg.usingColorSpace(.sRGB) ?? upperBg
            let la = lowerBg.usingColorSpace(.sRGB) ?? lowerBg
            return hasHorizontalDivider(
                between: upperRect,
                and: lowerRect,
                upperBg: RGBColor(r: ua.redComponent, g: ua.greenComponent, b: ua.blueComponent),
                lowerBg: RGBColor(r: la.redComponent, g: la.greenComponent, b: la.blueComponent)
            )
        }

        /// 从 `startX` 向右探测同色背景连续区间的右边界，遇按钮/卡片边缘立即停止
        public func maxMatchingBackgroundRightX(
            from startX: CGFloat,
            to limitX: CGFloat,
            rectMinY: CGFloat,
            rectMaxY: CGFloat,
            referenceColor: RGBColor,
            tolerance: CGFloat = 0.075
        ) -> CGFloat {
            guard width > 0, height > 0 else { return startX }
            let start = Int(ceil(startX))
            let end = min(width - 1, Int(floor(limitX)))
            guard start <= end else { return startX }

            let midY = Int(((rectMinY + rectMaxY) * 0.5).rounded())
            let offsetY = max(2, Int(((rectMaxY - rectMinY) * 0.25).rounded()))
            let sampleYs = [
                max(0, min(height - 1, midY - offsetY)),
                max(0, min(height - 1, midY)),
                max(0, min(height - 1, midY + offsetY)),
            ]

            for x in start...end {
                var mismatches = 0
                for y in sampleYs {
                    guard let rgb = samplePixelRGB(x: x, yFromBottom: y) else { continue }
                    let dist = max(
                        abs(rgb.r - referenceColor.r),
                        max(abs(rgb.g - referenceColor.g), abs(rgb.b - referenceColor.b))
                    )
                    if dist > tolerance {
                        mismatches += 1
                    }
                }
                if mismatches >= 2 {
                    return max(startX, CGFloat(x - 1))
                }
            }
            return limitX
        }
    }

    private struct SafeBounds {
        let minX: CGFloat
        let maxX: CGFloat
        let minY: CGFloat
        let maxY: CGFloat
    }

    private struct LineMetrics {
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let leading: CGFloat
        var height: CGFloat { ascent + descent }
    }

    public static func render(
        cgImage: CGImage,
        pointSize: NSSize,
        translation: String,
        ocrLines: [OCRLine],
        ocrBlocks: [OCRBlock]? = nil,
        translatedBlocks: [String]? = nil,
        sampler: NormalizedRGBASampler? = nil
    ) -> NSImage? {
        guard !translation.isEmpty, !ocrLines.isEmpty else { return nil }
        let pixelW = CGFloat(cgImage.width)
        let pixelH = CGFloat(cgImage.height)
        guard pixelW > 0, pixelH > 0 else { return nil }

        let targetSize = (pointSize.width > 0 && pointSize.height > 0)
            ? pointSize
            : NSSize(width: pixelW, height: pixelH)

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: cgImage.width,
            height: cgImage.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: pixelW, height: pixelH))
        ctx.textMatrix = .identity

        let activeSampler = sampler ?? NormalizedRGBASampler(cgImage: cgImage)
        let blocks: [OCRBlock]
        if let ocrBlocks, !ocrBlocks.isEmpty {
            blocks = ocrBlocks
        } else {
            blocks = OCRLayoutAnalyzer.analyze(ocrLines, sampler: activeSampler)
        }

        if let translatedBlocks, translatedBlocks.count == blocks.count, !blocks.isEmpty {
            renderBlocks(ctx: ctx, blocks: blocks, texts: translatedBlocks, pixelW: pixelW, pixelH: pixelH, sampler: activeSampler)
        } else {
            let paragraphChunks = translation
                .components(separatedBy: "\n\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }

            if paragraphChunks.count == blocks.count, !blocks.isEmpty {
                renderBlocks(ctx: ctx, blocks: blocks, texts: paragraphChunks, pixelW: pixelW, pixelH: pixelH, sampler: activeSampler)
            } else {
                let transLines = translation
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                let orderedLineBlocks = OCRLayoutAnalyzer.singleLineBlocks(from: ocrLines)

                if transLines.count == orderedLineBlocks.count, !orderedLineBlocks.isEmpty {
                    renderBlocks(ctx: ctx, blocks: orderedLineBlocks, texts: transLines, pixelW: pixelW, pixelH: pixelH, sampler: activeSampler)
                } else if !blocks.isEmpty {
                    let mapped = mapLines(transLines, toSectionCount: blocks.count)
                    renderBlocks(ctx: ctx, blocks: blocks, texts: mapped, pixelW: pixelW, pixelH: pixelH, sampler: activeSampler)
                }
            }
        }

        guard let outCG = ctx.makeImage() else { return nil }
        return NSImage(cgImage: outCG, size: targetSize)
    }

    private static func renderBlocks(
        ctx: CGContext,
        blocks: [OCRBlock],
        texts: [String],
        pixelW: CGFloat,
        pixelH: CGFloat,
        sampler: NormalizedRGBASampler?
    ) {
        // 预先将全部块（包含跳过的纯数字/符号徽章）转为像素矩形，作为不可侵占的邻居边界
        let allPixelRects: [CGRect] = blocks.map {
            CGRect(
                x: $0.boundingBox.minX * pixelW,
                y: $0.boundingBox.minY * pixelH,
                width: $0.boundingBox.width * pixelW,
                height: $0.boundingBox.height * pixelH
            )
        }

        for (idx, (block, text)) in zip(blocks, texts).enumerated() {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let origTrimmed = block.mergedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  OCRLayoutAnalyzer.isTranslatable(origTrimmed),
                  trimmed.caseInsensitiveCompare(origTrimmed) != .orderedSame
            else { continue }

            let orig = allPixelRects[idx]
            guard orig.width > 4, orig.height > 4 else { continue }

            let bounds = computeSafeBounds(for: idx, allRects: allPixelRects, pixelW: pixelW, pixelH: pixelH)
            let bg = sampler?.sampleBackgroundRGB(pixelRect: orig) ?? RGBColor(r: 0.97, g: 0.97, b: 0.97)
            let textColor = contrastingTextColor(for: bg)

            let bgRight = sampler?.maxMatchingBackgroundRightX(
                from: orig.maxX,
                to: bounds.maxX,
                rectMinY: orig.minY,
                rectMaxY: orig.maxY,
                referenceColor: bg
            ) ?? bounds.maxX
            let bgSafeMaxX = max(orig.maxX, min(bounds.maxX, bgRight))

            if block.lines.count <= 1 {
                drawSingleLineBlock(
                    ctx: ctx,
                    text: trimmed,
                    block: block,
                    orig: orig,
                    bounds: bounds,
                    bgSafeMaxX: bgSafeMaxX,
                    pixelW: pixelW,
                    bg: bg.cgColor,
                    textColor: textColor
                )
            } else {
                drawMultiLineBlock(
                    ctx: ctx,
                    text: trimmed,
                    block: block,
                    orig: orig,
                    bounds: bounds,
                    bgSafeMaxX: bgSafeMaxX,
                    pixelW: pixelW,
                    pixelH: pixelH,
                    sampler: sampler,
                    bg: bg,
                    textColor: textColor
                )
            }
        }
    }

    private static func computeSafeBounds(
        for index: Int,
        allRects: [CGRect],
        pixelW: CGFloat,
        pixelH: CGFloat
    ) -> SafeBounds {
        let orig = allRects[index]
        var safeMinX: CGFloat = 0
        var safeMaxX: CGFloat = pixelW
        var safeMinY: CGFloat = 0
        var safeMaxY: CGFloat = pixelH

        for (j, other) in allRects.enumerated() where j != index {
            let vOverlap = min(orig.maxY, other.maxY) - max(orig.minY, other.minY)
            let minH = min(orig.height, other.height)
            if minH > 0, vOverlap > minH * 0.25 {
                if other.maxX <= orig.minX + 2 {
                    safeMinX = max(safeMinX, other.maxX + 2)
                } else if other.minX >= orig.maxX - 2 {
                    safeMaxX = min(safeMaxX, other.minX - 4)
                }
            }

            let hOverlap = min(orig.maxX, other.maxX) - max(orig.minX, other.minX)
            if hOverlap > 4 {
                if other.minY >= orig.maxY - 2 {
                    safeMaxY = min(safeMaxY, other.minY - 2)
                } else if other.maxY <= orig.minY + 2 {
                    safeMinY = max(safeMinY, other.maxY + 2)
                }
            }
        }

        // 确保不会因为相邻块轻微擦边而漏擦自身原始文字区域
        return SafeBounds(
            minX: min(safeMinX, orig.minX),
            maxX: max(safeMaxX, orig.maxX),
            minY: min(safeMinY, orig.minY),
            maxY: max(safeMaxY, orig.maxY)
        )
    }

    private static func drawSingleLineBlock(
        ctx: CGContext,
        text: String,
        block: OCRBlock,
        orig: CGRect,
        bounds: SafeBounds,
        bgSafeMaxX: CGFloat,
        pixelW: CGFloat,
        bg: CGColor,
        textColor: CGColor
    ) {
        let lineH = max(4, orig.height)
        let padW = max(2.5, min(5.0, lineH * 0.15))
        let padH = max(2.0, min(4.5, lineH * 0.12))

        let maxFontSize = max(10.0, orig.height * (block.isProminent ? 0.80 : 0.74))
        let minFontSize = max(8.0, orig.height * 0.42)

        let maxAllowedFromBg = max(0, bgSafeMaxX - orig.minX)
        let maxTextW = max(orig.width, min(maxAllowedFromBg, max(orig.width * 1.35, orig.width + orig.height * 2.5)))
        let availH = max(orig.height, bounds.maxY - bounds.minY)

        // 二分查找最佳字号，避免 0.5pt 步长线性探测
        let fittedFontSize = fitSingleLineFontSize(
            text: text,
            prominent: block.isProminent,
            minSize: minFontSize,
            maxSize: maxFontSize,
            maxWidth: maxTextW,
            maxHeight: availH
        )
        let font = makeCTFont(size: fittedFontSize, prominent: block.isProminent)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor,
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        let metrics = measure(line: line)

        let coverLeft = max(bounds.minX, orig.minX - padW)
        let padRight = min(padW, max(0, bgSafeMaxX - orig.maxX))
        let clippedMeasuredW = min(metrics.width, maxTextW)
        let textEndRight = orig.minX + clippedMeasuredW + min(padW, max(0, bgSafeMaxX - (orig.minX + clippedMeasuredW)))
        let coverRight = min(bounds.maxX, max(orig.maxX + padRight, textEndRight))

        let neededH = max(orig.height + padH * 2, metrics.height + 2)
        var coverMinY = orig.midY - neededH / 2
        var coverMaxY = orig.midY + neededH / 2
        if coverMinY < bounds.minY {
            coverMaxY = min(bounds.maxY, coverMaxY + (bounds.minY - coverMinY))
            coverMinY = bounds.minY
        }
        if coverMaxY > bounds.maxY {
            coverMinY = max(bounds.minY, coverMinY - (coverMaxY - bounds.maxY))
            coverMaxY = bounds.maxY
        }
        coverMinY = min(coverMinY, orig.minY)
        coverMaxY = max(coverMaxY, orig.maxY)

        let coverRect = CGRect(
            x: coverLeft,
            y: coverMinY,
            width: max(4, coverRight - coverLeft),
            height: max(4, coverMaxY - coverMinY)
        )
        let radius = min(3.5, coverRect.height * 0.16)
        fillRoundedRect(ctx: ctx, rect: coverRect, radius: radius, color: bg)

        let isCenteredShortLabel = orig.width < pixelW * 0.18
            && metrics.width <= orig.width
            && !text.contains(" ")
            && text.count <= 8

        let textX: CGFloat
        let drawW: CGFloat
        if isCenteredShortLabel {
            textX = max(coverRect.minX, orig.midX - metrics.width / 2)
            drawW = min(metrics.width + 1, max(4, coverRect.maxX - textX))
        } else {
            textX = orig.minX
            drawW = max(4, coverRect.maxX - orig.minX - 1)
        }

        let drawLine: CTLine
        if metrics.width > drawW + 0.5 {
            let ellipsisAttr = CFAttributedStringCreate(nil, "…" as CFString, attrs as CFDictionary)!
            let ellipsisLine = CTLineCreateWithAttributedString(ellipsisAttr)
            drawLine = CTLineCreateTruncatedLine(line, Double(drawW), .end, ellipsisLine) ?? line
        } else {
            drawLine = line
        }

        let drawH = min(metrics.height, coverRect.height)
        let textY = max(coverRect.minY, min(coverRect.maxY - drawH, orig.midY - drawH / 2))
        let baselineY = textY + metrics.descent

        ctx.saveGState()
        ctx.clip(to: coverRect)
        ctx.textMatrix = .identity
        ctx.textPosition = CGPoint(x: textX, y: baselineY)
        CTLineDraw(drawLine, ctx)
        ctx.restoreGState()
    }

    private static func drawMultiLineBlock(
        ctx: CGContext,
        text: String,
        block: OCRBlock,
        orig: CGRect,
        bounds: SafeBounds,
        bgSafeMaxX: CGFloat,
        pixelW: CGFloat,
        pixelH: CGFloat,
        sampler: NormalizedRGBASampler?,
        bg: RGBColor,
        textColor: CGColor
    ) {
        let baseLineH = max(4, block.averageLineHeight * pixelH)
        let padW = max(2.5, min(5.0, baseLineH * 0.15))
        let padH = max(2.0, min(4.5, baseLineH * 0.12))

        // 1. 逐行按原行精确坐标与局部背景色擦除原字，避免大块色斑吞并周边留白
        for line in block.lines {
            let lx = line.boundingBox.minX * pixelW
            let ly = line.boundingBox.minY * pixelH
            let lw = line.boundingBox.width * pixelW
            let lh = line.boundingBox.height * pixelH
            guard lw > 2, lh > 2 else { continue }
            let lineRect = CGRect(x: lx, y: ly, width: lw, height: lh)
            let localBg = sampler?.sampleBackgroundRGB(pixelRect: lineRect) ?? bg
            let eMinX = max(bounds.minX, lx - padW)
            let eMaxX = min(bounds.maxX, lx + lw + padW)
            let eMinY = max(bounds.minY, ly - padH)
            let eMaxY = min(bounds.maxY, ly + lh + padH)
            let eraseRect = CGRect(
                x: eMinX,
                y: eMinY,
                width: max(2, eMaxX - eMinX),
                height: max(2, eMaxY - eMinY)
            )
            fillRoundedRect(ctx: ctx, rect: eraseRect, radius: 3, color: localBg.cgColor)
        }

        // 2. 在原块锚点区域内二分查找适配字号并排版译文（顶部对齐，绝不向下推挤邻居）
        let maxFontSize = max(10.0, baseLineH * (block.isProminent ? 0.78 : 0.72))
        let minFontSize = max(8.0, baseLineH * 0.45)
        let lineSpacing = max(2.0, baseLineH * 0.14)

        let availW = max(orig.width, min(max(0, bgSafeMaxX - orig.minX), orig.width * 1.15))
        let topY = min(bounds.maxY, orig.maxY)
        let availH = max(orig.height, topY - bounds.minY)

        let (fittedFontSize, measuredSize) = fitMultiLineFontSize(
            text: text,
            prominent: block.isProminent,
            minSize: minFontSize,
            maxSize: maxFontSize,
            lineSpacing: lineSpacing,
            maxWidth: availW,
            maxHeight: availH
        )

        let font = makeCTFont(size: fittedFontSize, prominent: block.isProminent)
        let paraStyle = makeParagraphStyle(lineSpacing: lineSpacing)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: textColor,
            kCTParagraphStyleAttributeName: paraStyle,
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)

        let measuredH = ceil(measuredSize.height)
        let drawH = min(measuredH, availH)
        let actualW = min(availW, max(min(orig.width, availW), ceil(measuredSize.width)))

        let textRect = CGRect(
            x: orig.minX,
            y: max(bounds.minY, topY - drawH),
            width: availW,
            height: drawH
        )

        // 仅在译文实际占据的紧凑范围补一层局部背景，保证清晰可读又不出现空灰块
        let backPadW = min(padW, 3.0)
        let backPadH = min(padH, 2.0)
        let backMinX = max(bounds.minX, textRect.minX - backPadW)
        let backMaxX = min(bounds.maxX, textRect.minX + actualW + backPadW)
        let backMinY = max(bounds.minY, textRect.minY - backPadH)
        let backMaxY = min(bounds.maxY, textRect.maxY + backPadH)
        let backdropRect = CGRect(
            x: backMinX,
            y: backMinY,
            width: max(4, backMaxX - backMinX),
            height: max(4, backMaxY - backMinY)
        )
        fillRoundedRect(ctx: ctx, rect: backdropRect, radius: 3.5, color: bg.cgColor)

        ctx.saveGState()
        ctx.clip(to: textRect)
        ctx.textMatrix = .identity
        let textPath = CGPath(rect: textRect, transform: nil)
        let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), textPath, nil)
        CTFrameDraw(frame, ctx)
        ctx.restoreGState()
    }

    // MARK: - CoreGraphics / CoreText 纯线程安全辅助

    private static func fillRoundedRect(ctx: CGContext, rect: CGRect, radius: CGFloat, color: CGColor) {
        guard rect.width > 0, rect.height > 0 else { return }
        let clampedRadius = min(radius, min(rect.width, rect.height) * 0.5)
        let path = CGPath(roundedRect: rect, cornerWidth: clampedRadius, cornerHeight: clampedRadius, transform: nil)
        ctx.saveGState()
        ctx.setFillColor(color)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.restoreGState()
    }

    private static func makeCTFont(size: CGFloat, prominent: Bool) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        let weightValue: CGFloat = prominent ? 0.30 : 0.23 // semibold / medium
        let traits: [CFString: Any] = [kCTFontWeightTrait: weightValue]
        let attrs: [CFString: Any] = [kCTFontTraitsAttribute: traits]
        let desc = CTFontDescriptorCreateWithAttributes(attrs as CFDictionary)
        return CTFontCreateCopyWithAttributes(base, size, nil, desc)
    }

    private static func makeParagraphStyle(lineSpacing: CGFloat) -> CTParagraphStyle {
        var lineBreak = CTLineBreakMode.byWordWrapping
        var spacing = lineSpacing
        return withUnsafePointer(to: &lineBreak) { lineBreakPtr in
            withUnsafePointer(to: &spacing) { spacingPtr in
                var settings = [
                    CTParagraphStyleSetting(
                        spec: .lineBreakMode,
                        valueSize: MemoryLayout<CTLineBreakMode>.size,
                        value: lineBreakPtr
                    ),
                    CTParagraphStyleSetting(
                        spec: .lineSpacingAdjustment,
                        valueSize: MemoryLayout<CGFloat>.size,
                        value: spacingPtr
                    ),
                ]
                return CTParagraphStyleCreate(&settings, settings.count)
            }
        }
    }

    private static func measure(line: CTLine) -> LineMetrics {
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return LineMetrics(width: width, ascent: ascent, descent: descent, leading: leading)
    }

    private static func measureSingleLine(text: String, fontSize: CGFloat, prominent: Bool) -> LineMetrics {
        let font = makeCTFont(size: fontSize, prominent: prominent)
        let attrs: [CFString: Any] = [kCTFontAttributeName: font]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attrString)
        return measure(line: line)
    }

    private static func fitSingleLineFontSize(
        text: String,
        prominent: Bool,
        minSize: CGFloat,
        maxSize: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> CGFloat {
        let upper = max(minSize, maxSize)
        let maxMetrics = measureSingleLine(text: text, fontSize: upper, prominent: prominent)
        if maxMetrics.width <= maxWidth && maxMetrics.height <= maxHeight {
            return upper
        }
        let minMetrics = measureSingleLine(text: text, fontSize: minSize, prominent: prominent)
        if minMetrics.width > maxWidth || minMetrics.height > maxHeight {
            return minSize
        }
        var lo = minSize
        var hi = upper
        while hi - lo > 0.5 {
            let mid = (lo + hi) * 0.5
            let m = measureSingleLine(text: text, fontSize: mid, prominent: prominent)
            if m.width <= maxWidth && m.height <= maxHeight {
                lo = mid
            } else {
                hi = mid
            }
        }
        return lo
    }

    private static func measureMultiLine(
        text: String,
        fontSize: CGFloat,
        prominent: Bool,
        lineSpacing: CGFloat,
        maxWidth: CGFloat
    ) -> CGSize {
        let font = makeCTFont(size: fontSize, prominent: prominent)
        let paraStyle = makeParagraphStyle(lineSpacing: lineSpacing)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTParagraphStyleAttributeName: paraStyle,
        ]
        let attrString = CFAttributedStringCreate(nil, text as CFString, attrs as CFDictionary)!
        let framesetter = CTFramesetterCreateWithAttributedString(attrString)
        return CTFramesetterSuggestFrameSizeWithConstraints(
            framesetter,
            CFRange(location: 0, length: 0),
            nil,
            CGSize(width: maxWidth, height: .greatestFiniteMagnitude),
            nil
        )
    }

    private static func fitMultiLineFontSize(
        text: String,
        prominent: Bool,
        minSize: CGFloat,
        maxSize: CGFloat,
        lineSpacing: CGFloat,
        maxWidth: CGFloat,
        maxHeight: CGFloat
    ) -> (CGFloat, CGSize) {
        let upper = max(minSize, maxSize)
        let maxMeasure = measureMultiLine(text: text, fontSize: upper, prominent: prominent, lineSpacing: lineSpacing, maxWidth: maxWidth)
        if ceil(maxMeasure.height) <= maxHeight {
            return (upper, maxMeasure)
        }
        let minMeasure = measureMultiLine(text: text, fontSize: minSize, prominent: prominent, lineSpacing: lineSpacing, maxWidth: maxWidth)
        if ceil(minMeasure.height) > maxHeight {
            return (minSize, minMeasure)
        }
        var lo = minSize
        var hi = upper
        var bestMeasure = minMeasure
        while hi - lo > 0.5 {
            let mid = (lo + hi) * 0.5
            let m = measureMultiLine(text: text, fontSize: mid, prominent: prominent, lineSpacing: lineSpacing, maxWidth: maxWidth)
            if ceil(m.height) <= maxHeight {
                lo = mid
                bestMeasure = m
            } else {
                hi = mid
            }
        }
        return (lo, bestMeasure)
    }

    private static func contrastingTextColor(for background: RGBColor) -> CGColor {
        let luminance = background.r * 0.299 + background.g * 0.587 + background.b * 0.114
        return luminance > 0.54
            ? CGColor(srgbRed: 0.08, green: 0.08, blue: 0.10, alpha: 0.94)
            : CGColor(srgbRed: 0.98, green: 0.98, blue: 0.99, alpha: 0.96)
    }

    public static func mapLines(_ lines: [String], toSectionCount count: Int) -> [String] {
        guard count > 0 else { return [] }
        if count == 1 { return [lines.joined(separator: "\n")] }
        if count == lines.count { return lines }
        if lines.count < count {
            return (0..<count).map { $0 < lines.count ? lines[$0] : "" }
        }
        var result: [String] = []
        for i in 0..<(count - 1) {
            result.append(lines[i])
        }
        result.append(lines[(count - 1)...].joined(separator: "\n"))
        return result
    }
}
