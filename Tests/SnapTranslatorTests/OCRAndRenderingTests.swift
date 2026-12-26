import AppKit
import CoreGraphics
import XCTest
@testable import SnapTranslatorCore

final class OCRAndRenderingTests: XCTestCase {
    func testOCRLayoutAnalyzerMergesWrappedLinesAndHyphens() {
        let lines = [
            OCRLine(text: "A Great Title", boundingBox: CGRect(x: 0.1, y: 0.85, width: 0.5, height: 0.08)),
            OCRLine(text: "This is an auto-", boundingBox: CGRect(x: 0.1, y: 0.65, width: 0.7, height: 0.04)),
            OCRLine(text: "mated paragraph test.", boundingBox: CGRect(x: 0.1, y: 0.59, width: 0.65, height: 0.04)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(lines)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].mergedText, "A Great Title")
        XCTAssertTrue(blocks[0].isProminent)
        XCTAssertEqual(blocks[1].mergedText, "This is an automated paragraph test.")
    }

    func testOCRLayoutAnalyzerCJKNoExtraSpace() {
        let lines = [
            OCRLine(text: "轻量级截屏翻译", boundingBox: CGRect(x: 0.1, y: 0.70, width: 0.6, height: 0.05)),
            OCRLine(text: "零第三方依赖。", boundingBox: CGRect(x: 0.1, y: 0.63, width: 0.5, height: 0.05)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(lines)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].mergedText, "轻量级截屏翻译零第三方依赖。")
    }

    func testOCRLayoutAnalyzerKeepsTwoColumnsSeparate() {
        let lines = [
            OCRLine(text: "Left col line 1", boundingBox: CGRect(x: 0.05, y: 0.80, width: 0.35, height: 0.04)),
            OCRLine(text: "Left col line 2", boundingBox: CGRect(x: 0.05, y: 0.74, width: 0.35, height: 0.04)),
            OCRLine(text: "Right col line 1", boundingBox: CGRect(x: 0.55, y: 0.80, width: 0.35, height: 0.04)),
            OCRLine(text: "Right col line 2", boundingBox: CGRect(x: 0.55, y: 0.74, width: 0.35, height: 0.04)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(lines)
        XCTAssertEqual(blocks.count, 2)
        XCTAssertEqual(blocks[0].mergedText, "Left col line 1 Left col line 2")
        XCTAssertEqual(blocks[1].mergedText, "Right col line 1 Right col line 2")
    }

    func testNormalizedSamplerNoBGRAChannelSwapAndRetinaExact() throws {
        // 构造一个 400x200 的纯红（R=0.85, G=0.15, B=0.10）图像模拟 Retina 2x 截图（点尺寸 200x100）
        let w = 400
        let h = 200
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue // BGRA!
        let ctx = try XCTUnwrap(CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.85, green: 0.15, blue: 0.10, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let cg = try XCTUnwrap(ctx.makeImage())

        let sampler = try XCTUnwrap(ImageTranslationRenderer.NormalizedRGBASampler(cgImage: cg))
        // 在右上象限（pixelX > 200, pixelY > 100）采样
        let sampled = sampler.sampleBackgroundColor(pixelRect: CGRect(x: 240, y: 120, width: 100, height: 30))
        let srgb = try XCTUnwrap(sampled.usingColorSpace(.sRGB))

        // 验证红蓝通道未反色（红显著高于蓝）
        XCTAssertGreaterThan(srgb.redComponent, 0.75)
        XCTAssertLessThan(srgb.blueComponent, 0.20)

        // 验证 1:1 渲染产出合法 NSImage 且点尺寸保留 200x100
        let ocr = [OCRLine(text: "Hello", boundingBox: CGRect(x: 0.5, y: 0.5, width: 0.3, height: 0.15))]
        let rendered = try XCTUnwrap(ImageTranslationRenderer.render(
            cgImage: cg,
            pointSize: NSSize(width: 200, height: 100),
            translation: "你好",
            ocrLines: ocr
        ))
        XCTAssertEqual(rendered.size.width, 200, accuracy: 0.5)
        XCTAssertEqual(rendered.size.height, 100, accuracy: 0.5)
    }

    func testOCRLayoutAnalyzerKeepsMenuRowsAndBadgesSeparate() {
        let linesWithBadges = [
            OCRLine(text: "Allow read access to this path?", boundingBox: CGRect(x: 0.010, y: 0.886, width: 0.360, height: 0.076)),
            OCRLine(text: "/Users/deshun/.agents/skills/agent-coding-guidelines/SKILL.md", boundingBox: CGRect(x: 0.016, y: 0.733, width: 0.704, height: 0.076)),
            OCRLine(text: "1", boundingBox: CGRect(x: 0.010, y: 0.543, width: 0.020, height: 0.057)),
            OCRLine(text: "Yes, allow this time", boundingBox: CGRect(x: 0.041, y: 0.533, width: 0.201, height: 0.076)),
            OCRLine(text: "2", boundingBox: CGRect(x: 0.010, y: 0.400, width: 0.022, height: 0.057)),
            OCRLine(text: "Yes, and always allow in this conversation", boundingBox: CGRect(x: 0.041, y: 0.381, width: 0.430, height: 0.076)),
            OCRLine(text: "3", boundingBox: CGRect(x: 0.010, y: 0.238, width: 0.020, height: 0.057)),
            OCRLine(text: "Yes, and always allow", boundingBox: CGRect(x: 0.041, y: 0.229, width: 0.226, height: 0.076)),
            OCRLine(text: "4", boundingBox: CGRect(x: 0.010, y: 0.105, width: 0.020, height: 0.057)),
            OCRLine(text: "No (tell the agent what to do instead)", boundingBox: CGRect(x: 0.038, y: 0.095, width: 0.389, height: 0.057)),
            OCRLine(text: "Skip", boundingBox: CGRect(x: 0.844, y: 0.086, width: 0.054, height: 0.076)),
            OCRLine(text: "Submit", boundingBox: CGRect(x: 0.920, y: 0.105, width: 0.064, height: 0.057)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(linesWithBadges)
        XCTAssertEqual(blocks.count, 12)
        XCTAssertFalse(OCRLayoutAnalyzer.isTranslatable("1"))
        XCTAssertFalse(OCRLayoutAnalyzer.isTranslatable("4"))
        XCTAssertTrue(OCRLayoutAnalyzer.isTranslatable("Yes, allow this time"))
        XCTAssertEqual(blocks.map(\.mergedText), [
            "Allow read access to this path?",
            "/Users/deshun/.agents/skills/agent-coding-guidelines/SKILL.md",
            "1",
            "Yes, allow this time",
            "2",
            "Yes, and always allow in this conversation",
            "3",
            "Yes, and always allow",
            "4",
            "No (tell the agent what to do instead)",
            "Skip",
            "Submit",
        ])

        // 即使部分数字徽章未被 OCR 识别，UI 选项行仍不得被错误合并
        let withoutBadges = linesWithBadges.filter { !["1", "3", "4"].contains($0.text) }
        XCTAssertEqual(OCRLayoutAnalyzer.analyze(withoutBadges).count, withoutBadges.count)
    }

    func testOCRLayoutAnalyzerSplitsOnDifferentRowBackgroundAndDivider() throws {
        let w = 400
        let h = 200
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        // 行间距仅为 0.5 * avgH（几何规则允许合并）
        let lines = [
            OCRLine(text: "Option A", boundingBox: CGRect(x: 0.1, y: 0.60, width: 0.5, height: 0.08)), // pixelY: 120..136
            OCRLine(text: "Option B", boundingBox: CGRect(x: 0.1, y: 0.48, width: 0.5, height: 0.08)), // pixelY: 96..112
        ]
        XCTAssertEqual(OCRLayoutAnalyzer.analyze(lines).count, 1)

        // 场景 A：上下行底色不同（高亮选中行 #353535 vs 普通行 #171717）
        let bgCtx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: colorSpace, bitmapInfo: bitmapInfo
        ))
        bgCtx.setFillColor(red: 0.09, green: 0.09, blue: 0.09, alpha: 1.0)
        bgCtx.fill(CGRect(x: 0, y: 0, width: w, height: 115))
        bgCtx.setFillColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1.0)
        bgCtx.fill(CGRect(x: 0, y: 115, width: w, height: 85))
        let bgCG = try XCTUnwrap(bgCtx.makeImage())
        XCTAssertEqual(OCRLayoutAnalyzer.analyze(lines, cgImage: bgCG).count, 2)

        // 场景 B：上下同底色，但中间存在水平分割线（y = 115..117）
        let divCtx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: colorSpace, bitmapInfo: bitmapInfo
        ))
        divCtx.setFillColor(red: 0.11, green: 0.11, blue: 0.11, alpha: 1.0)
        divCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        divCtx.setFillColor(red: 0.45, green: 0.45, blue: 0.45, alpha: 1.0)
        divCtx.fill(CGRect(x: 0, y: 115, width: w, height: 2))
        let divCG = try XCTUnwrap(divCtx.makeImage())
        XCTAssertEqual(OCRLayoutAnalyzer.analyze(lines, cgImage: divCG).count, 2)
    }

    func testRenderPreservesExactRowPositionsWithoutVerticalPushOrBadgeBleed() throws {
        let w = 600
        let h = 120
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: colorSpace, bitmapInfo: bitmapInfo
        ))

        // 暗色卡片底
        ctx.setFillColor(red: 0.11, green: 0.11, blue: 0.11, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // 右侧蓝色 Submit 按钮（x: 510..580, y: 20..56）
        ctx.setFillColor(red: 0.0, green: 0.48, blue: 1.0, alpha: 1.0)
        ctx.fill(CGRect(x: 510, y: 20, width: 70, height: 36))
        // 徽章 [4] 绿色高亮标记（验证渲染时不擦除、不覆盖原徽章）
        ctx.setFillColor(red: 0.10, green: 0.90, blue: 0.15, alpha: 1.0)
        ctx.fill(CGRect(x: 20, y: 28, width: 12, height: 20))
        // 第 4 行原文高亮黄条（验证原位文本被擦除，且未向下推挤）
        ctx.setFillColor(red: 0.95, green: 0.90, blue: 0.10, alpha: 1.0)
        ctx.fill(CGRect(x: 42, y: 34, width: 198, height: 6))

        let cg = try XCTUnwrap(ctx.makeImage())
        let lines = [
            OCRLine(text: "4", boundingBox: CGRect(x: 20.0 / 600.0, y: 28.0 / 120.0, width: 12.0 / 600.0, height: 20.0 / 120.0)),
            OCRLine(text: "No (tell the agent what to do instead)", boundingBox: CGRect(x: 42.0 / 600.0, y: 28.0 / 120.0, width: 198.0 / 600.0, height: 20.0 / 120.0)),
            OCRLine(text: "Skip", boundingBox: CGRect(x: 450.0 / 600.0, y: 28.0 / 120.0, width: 40.0 / 600.0, height: 20.0 / 120.0)),
            OCRLine(text: "Submit", boundingBox: CGRect(x: 520.0 / 600.0, y: 29.0 / 120.0, width: 50.0 / 600.0, height: 18.0 / 120.0)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(lines, cgImage: cg)
        XCTAssertEqual(blocks.count, 4)

        let rendered = try XCTUnwrap(ImageTranslationRenderer.render(
            cgImage: cg,
            pointSize: NSSize(width: w, height: h),
            translation: "4\n\n否（告诉代理该怎么做）\n\n跳过\n\n提交",
            ocrLines: lines,
            ocrBlocks: blocks,
            translatedBlocks: ["4", "否（告诉代理该怎么做）", "跳过", "提交"]
        ))
        let outCG = try XCTUnwrap(rendered.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let outSampler = try XCTUnwrap(ImageTranslationRenderer.NormalizedRGBASampler(cgImage: outCG))

        // 1. 徽章 [4] 原样保留（仍为绿色，未被覆盖）
        let badgePixel = try XCTUnwrap(outSampler.samplePixelRGB(x: 26, yFromBottom: 38))
        XCTAssertGreaterThan(badgePixel.g, 0.70)
        XCTAssertLessThan(badgePixel.r, 0.30)

        // 2. 第 4 行原文黄色已擦除，且原行高度区域内有亮白译文像素
        var foundWhiteTextInRow = false
        for px in stride(from: 44, through: 180, by: 2) {
            for py in 30...46 {
                if let rgb = outSampler.samplePixelRGB(x: px, yFromBottom: py) {
                    XCTAssertFalse(rgb.r > 0.7 && rgb.g > 0.7 && rgb.b < 0.25, "原行黄字残留于 (\(px), \(py))")
                    if rgb.r > 0.7 && rgb.g > 0.7 && rgb.b > 0.7 {
                        foundWhiteTextInRow = true
                    }
                }
            }
        }
        XCTAssertTrue(foundWhiteTextInRow, "译文未绘制在第 4 行原位")

        // 3. 第 4 行下方底部区域（y = 8）保持原始暗底，绝未被向下推挤
        for px in [60, 120, 200] {
            let below = try XCTUnwrap(outSampler.samplePixelRGB(x: px, yFromBottom: 8))
            XCTAssertLessThan(below.r, 0.22)
            XCTAssertLessThan(below.g, 0.22)
            XCTAssertLessThan(below.b, 0.22)
        }

        // 4. 蓝色 Submit 按钮右侧之外（x = 588）保持原始暗底，不被蓝色溢出污染
        let outsideSubmit = try XCTUnwrap(outSampler.samplePixelRGB(x: 588, yFromBottom: 38))
        XCTAssertLessThan(outsideSubmit.b, 0.25)
    }

    func testConcurrentCoreTextRenderingIsSafeAndConsistent() async throws {
        let w = 400
        let h = 160
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: colorSpace, bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let cg = try XCTUnwrap(ctx.makeImage())
        let sampler = try XCTUnwrap(ImageTranslationRenderer.NormalizedRGBASampler(cgImage: cg))
        let lines = [
            OCRLine(text: "Title text here", boundingBox: CGRect(x: 0.05, y: 0.65, width: 0.6, height: 0.16)),
            OCRLine(text: "First paragraph line wrapped nicely across width", boundingBox: CGRect(x: 0.05, y: 0.35, width: 0.85, height: 0.10)),
            OCRLine(text: "Second paragraph line continued right underneath", boundingBox: CGRect(x: 0.05, y: 0.21, width: 0.85, height: 0.10)),
        ]
        let blocks = OCRLayoutAnalyzer.analyze(lines, sampler: sampler)

        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    let rendered = ImageTranslationRenderer.render(
                        cgImage: cg,
                        pointSize: NSSize(width: 200, height: 80),
                        translation: "标题文本\n\n这是一个多行中文段落用于测试后台并发 CoreText 排版安全与二分查找字号适配。",
                        ocrLines: lines,
                        ocrBlocks: blocks,
                        sampler: sampler
                    )
                    guard let rendered else { return false }
                    return abs(rendered.size.width - 200) < 0.5 && abs(rendered.size.height - 80) < 0.5
                }
            }
            var flags: [Bool] = []
            for await ok in group { flags.append(ok) }
            return flags
        }
        XCTAssertEqual(results.count, 8)
        XCTAssertTrue(results.allSatisfy { $0 })
    }
}
