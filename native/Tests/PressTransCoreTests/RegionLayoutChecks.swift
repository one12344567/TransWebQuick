import AppKit
import Foundation
import PressTransCore

@MainActor func checkRegionLayout() async throws {
    // 1. Vision bottom-left normalized rect -> top-left 0...1000 NormalizedBox.
    let topLeftBox = NormalizedBox.fromVision(CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1))
    precondition(topLeftBox == NormalizedBox(x: 100, y: 100, w: 300, h: 100), "Unexpected box: \(topLeftBox)")

    // 2. Protocol JSON round-trip.
    let doc = RegionMockTemplates.build(for: CGSize(width: 520, height: 300), theme: .light)
    let json = doc.prettyJSON()
    precondition(json.contains("\"version\" : 1") && json.contains("\"blocks\""), "Missing protocol fields in JSON")
    let decoded = try JSONDecoder().decode(RegionTranslationDocument.self, from: Data(json.utf8))
    precondition(decoded == doc, "Protocol JSON round-trip mismatch")

    // 3. Spatial preservation in RegionBlockMerger.
    let rawLines = [
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 40, y: 40, w: 360, h: 70), text: "Release Notes", bgHex: "#FFFFFF", fgHex: "#111111"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 780, y: 45, w: 170, h: 42), text: "v2.0", bgHex: "#E0ECFF", fgHex: "#1D4ED8"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 150, y: 380, w: 680, h: 46), text: "First line of the centered paragraph", bgHex: "#FFFFFF", fgHex: "#111111"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 150, y: 440, w: 640, h: 46), text: "Second line continuing the paragraph", bgHex: "#FFFFFF", fgHex: "#111111"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 720, y: 840, w: 220, h: 64), text: "Continue", bgHex: "#2563EB", fgHex: "#FFFFFF")
    ]
    let merged = RegionBlockMerger.merge(rawLines)
    precondition(merged.count == 4, "Expected 4 distinct blocks, got \(merged.count)")
    precondition(merged[0].source == "Release Notes" && merged[0].role == .heading)
    precondition(merged[1].source == "v2.0" && merged[1].box.x > 700)
    precondition(merged[2].lines == 2 && merged[2].source.contains("First line") && merged[2].source.contains("Second line"), "Center paragraph should merge into 2 lines")
    precondition(merged[3].source == "Continue" && merged[3].box.y > 800)

    // 4. Layout solver clamps within canvas bounds and keeps readable font sizes.
    let canvasSize = CGSize(width: 520, height: 300)
    let solved = RegionLayoutSolver.solve(document: doc, canvasSize: canvasSize)
    precondition(solved.count == doc.blocks.count)
    for item in solved {
        precondition(item.frame.minX >= 0 && item.frame.minY >= 0)
        precondition(item.frame.maxX <= canvasSize.width + 0.01 && item.frame.maxY <= canvasSize.height + 0.01)
        precondition(item.fontSize >= 9.5)
    }

    // 5. Real Vision OCR multi-zone raster check + RegionColorSampler check.
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: 800,
        pixelsHigh: 400,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 800, height: 400).fill()
    let titleAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 30), .foregroundColor: NSColor.black]
    let bodyAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 26), .foregroundColor: NSColor.darkGray]
    ("Header Title" as NSString).draw(at: NSPoint(x: 32, y: 330), withAttributes: titleAttrs)
    ("Center body text" as NSString).draw(at: NSPoint(x: 240, y: 170), withAttributes: bodyAttrs)
    NSGraphicsContext.restoreGraphicsState()

    let ocrDoc = try await RegionTextRecognizer.recognize(image: bitmap.cgImage!, canvasSize: CGSize(width: 400, height: 200))
    precondition(ocrDoc.theme == .light, "Expected light theme on white bitmap")
    precondition(ocrDoc.blocks.count >= 2, "Expected at least 2 OCR blocks, got \(ocrDoc.blocks.count)")
    let topBlock = ocrDoc.blocks.min(by: { $0.box.y < $1.box.y })!
    let centerBlock = ocrDoc.blocks.max(by: { $0.box.y < $1.box.y })!
    precondition(topBlock.box.x < 250 && topBlock.box.y < 300, "Top-left block coordinates unexpected: \(topBlock.box)")
    precondition(centerBlock.box.y > topBlock.box.y + 150 && centerBlock.box.x > topBlock.box.x, "Center block should sit lower and more central")

    let sampler = RegionColorSampler(image: bitmap.cgImage!)!
    precondition(sampler.overallTheme == .light)
    let sampledColors = sampler.sampleColors(in: topBlock.box)
    precondition(sampledColors.bgHex.hasPrefix("#") && sampledColors.fgHex.hasPrefix("#"))

    // 6. Streaming NDJSON and JSON codec tests for Text-LLM & Multimodal VLM.
    let partialNDJSON = """
    {"id":"b1","t":"快速开始"}
    {"id":"b2","t":"测试版"}
    {"id":"b3","t":"正在流式输出
    """
    let partialMap = RegionTranslationCodec.parseTextUpdates(from: partialNDJSON)
    precondition(partialMap == ["b1": "快速开始", "b2": "测试版"], "Partial trailing NDJSON line must be ignored cleanly")

    let fencedJSON = """
    ```json
    {"blocks":[{"id":"b1","translation":"标题"},{"id":"b2","text":"正文"}]}
    ```
    """
    let fencedMap = RegionTranslationCodec.parseTextUpdates(from: fencedJSON)
    precondition(fencedMap == ["b1": "标题", "b2": "正文"])

    let arrayJSON = """
    [{"id":"b1","t":"确认"},{"id":"b2","t":"取消"}]
    """
    precondition(RegionTranslationCodec.parseTextUpdates(from: arrayJSON) == ["b1": "确认", "b2": "取消"])

    let visionNDJSON = """
    {"id":"b1","box":[40,50,300,90],"src":"Quick Start","t":"快速开始","align":"leading","role":"heading","lines":1}
    {"id":"b2","box":[700,820,240,110],"src":"Next","t":"下一步","align":"center","role":"button","lines":1}
    """
    let visionBlocks = RegionTranslationCodec.parseVisionBlocks(from: visionNDJSON)
    precondition(visionBlocks.count == 2)
    precondition(visionBlocks[0].box == NormalizedBox(x: 40, y: 50, w: 300, h: 90) && visionBlocks[0].role == .heading)
    precondition(visionBlocks[1].align == .center && visionBlocks[1].role == .button && visionBlocks[1].translation == "下一步")

    let visionWrapper = """
    ```json
    {"blocks":[{"id":"v1","box":{"x":100,"y":200,"w":400,"h":120},"source":"Body","translation":"正文内容","lines":2}]}
    ```
    """
    let wrappedBlocks = RegionTranslationCodec.parseVisionBlocks(from: visionWrapper)
    precondition(wrappedBlocks.count == 1 && wrappedBlocks[0].box == NormalizedBox(x: 100, y: 200, w: 400, h: 120) && wrappedBlocks[0].lines == 2)

    let bboxNDJSON = """
    {"id":"b1","bbox":[68,255,735,305],"src":"ClaudeCode Project","t":"ClaudeCode 项目","align":"leading","role":"body","lines":1}
    {"id":"b2","bbox":[915,465,960,515],"src":"3d","t":"3天","align":"trailing","role":"caption","lines":1}
    """
    let bboxBlocks = RegionTranslationCodec.parseVisionBlocks(from: bboxNDJSON)
    precondition(bboxBlocks.count == 2 && bboxBlocks[0].box == NormalizedBox(x: 68, y: 255, w: 667, h: 50))
    precondition(bboxBlocks[1].box == NormalizedBox(x: 915, y: 465, w: 45, h: 50) && bboxBlocks[1].align == .trailing)

    let ocrAnchor = [
        LayoutTextBlock(id: "o1", box: NormalizedBox(x: 67, y: 280, w: 671, h: 147), source: "ClaudeCode Project", translation: "ClaudeCode Project"),
        LayoutTextBlock(id: "o2", box: NormalizedBox(x: 923, y: 528, w: 40, h: 85), source: "3d", translation: "3d")
    ]
    let snapped = RegionLayoutSnapper.snap(vlmBlocks: bboxBlocks, to: ocrAnchor)
    precondition(snapped[0].box == ocrAnchor[0].box && snapped[0].translation == "ClaudeCode 项目")
    precondition(snapped[1].box == ocrAnchor[1].box && snapped[1].translation == "3天" && snapped[1].align == .trailing)

    // 7. Sidebar list regression: separate rows must not merge, plain short tokens stay .body/.caption,
    // right-edge tokens align trailing and expand leftward without clipping, sibling rows share font size.
    let sidebarLines = [
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 70, y: 40, w: 120, h: 75), text: "atk-agent", bgHex: "#F7F8FA", fgHex: "#6B7280"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 70, y: 250, w: 660, h: 80), text: "ClaudeCode Project Optimization And Iteration", bgHex: "#FFFFFF", fgHex: "#1F2937"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 70, y: 460, w: 520, h: 75), text: "Agent Project Redesign And Planning", bgHex: "#FFFFFF", fgHex: "#1F2937"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 925, y: 465, w: 26, h: 68), text: "3d", bgHex: "#FFFFFF", fgHex: "#6B7280"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 70, y: 670, w: 500, h: 84), text: "Development Journey PPT Creation", bgHex: "#FFFFFF", fgHex: "#1F2937"),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 925, y: 675, w: 26, h: 68), text: "3d", bgHex: "#FFFFFF", fgHex: "#6B7280")
    ]
    var sidebarBlocks = RegionBlockMerger.merge(sidebarLines, canvasBgHex: "#FFFFFF")
    precondition(sidebarBlocks.count == 6, "Expected 6 separate sidebar blocks, got \(sidebarBlocks.count)")
    precondition(sidebarBlocks.allSatisfy { $0.role != .badge && $0.role != .button }, "Plain white-bg sidebar items must not become badge/button")
    let trailing3d = sidebarBlocks.filter { $0.source == "3d" }
    precondition(trailing3d.count == 2 && trailing3d.allSatisfy { $0.align == .trailing }, "Right-edge 3d must align trailing")

    sidebarBlocks[1].translation = "ClaudeCode 项目优化与迭代"
    sidebarBlocks[2].translation = "Agent 项目重新设计与规划"
    sidebarBlocks[3].translation = "3天"
    sidebarBlocks[4].translation = "开发历程 PPT 制作"
    sidebarBlocks[5].translation = "3天"
    let sidebarDoc = RegionTranslationDocument(
        mode: .textLLM,
        canvas: .init(width: 680, height: 220),
        theme: .light,
        blocks: sidebarBlocks
    )
    let solvedSidebar = RegionLayoutSolver.solve(document: sidebarDoc, canvasSize: CGSize(width: 680, height: 220))
    precondition(abs(solvedSidebar[1].fontSize - solvedSidebar[2].fontSize) < 0.01 && abs(solvedSidebar[2].fontSize - solvedSidebar[4].fontSize) < 0.01, "Sibling list rows should share harmonized font size")
    precondition(solvedSidebar[3].frame.width >= 24, "Expanded 3天 frame must have enough width: \(solvedSidebar[3].frame)")
    precondition(solvedSidebar[3].eraseFrame.width > solvedSidebar[3].frame.width, "Erase frame must bleed outward over original glyphs")

    // 8. Distinct-background badge/button must center and keep right edge anchored (not drift to canvas border).
    let buttonLine = [
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 750, y: 850, w: 160, h: 50), text: "Save", bgHex: "#2663EB", fgHex: "#FFFFFF")
    ]
    var buttonBlocks = RegionBlockMerger.merge(buttonLine, canvasBgHex: "#1C1F26")
    precondition(buttonBlocks.count == 1 && buttonBlocks[0].role == .button && buttonBlocks[0].align == .center)
    buttonBlocks[0].translation = "保存更改"
    let solvedButton = RegionLayoutSolver.solve(
        document: RegionTranslationDocument(mode: .textLLM, canvas: .init(width: 480, height: 280), theme: .dark, blocks: buttonBlocks),
        canvasSize: CGSize(width: 480, height: 280)
    )
    precondition(solvedButton[0].frame.maxX <= 450, "Button must stay near its original right edge, not drift to canvas border")

    // 9. Display P3 BGRA image (ScreenCaptureKit native format) must normalize cleanly without CRImageReaderError.
    let p3Space = CGColorSpace(name: CGColorSpace.displayP3)!
    let p3Info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
    let p3Ctx = CGContext(data: nil, width: 600, height: 180, bitsPerComponent: 8, bytesPerRow: 0, space: p3Space, bitmapInfo: p3Info)!
    p3Ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
    p3Ctx.fill(CGRect(x: 0, y: 0, width: 600, height: 180))
    let p3Image = p3Ctx.makeImage()!
    let p3Doc = try await RegionTextRecognizer.recognize(image: p3Image, canvasSize: CGSize(width: 300, height: 90))
    precondition(p3Doc.theme == .light && p3Doc.blocks.isEmpty)

    // 10. Unified output language & parenthetical terminology rules in both text and vision prompts.
    let mixedPolicy = TranslationPolicy(
        targetLanguage: "Chinese (Simplified)",
        explanationLanguage: "Chinese (Simplified)",
        sameLanguageTranslate: true,
        alternateLanguage: "English"
    )
    let tPrompt = RegionTranslationCodec.textSystemPrompt(policy: mixedPolicy)
    let vPrompt = RegionTranslationCodec.visionSystemPrompt(policy: mixedPolicy)
    precondition(tPrompt.contains("NEVER mix output languages") && tPrompt.contains("in parentheses"))
    precondition(vPrompt.contains("NEVER mix output languages") && vPrompt.contains("in parentheses"))

    // 11. Role-scoped disjoint clustering: small captions must not pull a slightly shorter body row down.
    let mixedFontBlocks = [
        LayoutTextBlock(id: "r1", box: NormalizedBox(x: 60, y: 200, w: 600, h: 110), source: "Row One", translation: "第一行文本", role: .body, fontPt: 15.6),
        LayoutTextBlock(id: "r2", box: NormalizedBox(x: 60, y: 440, w: 500, h: 100), source: "Row Two", translation: "第二行文本", role: .body, fontPt: 14.1),
        LayoutTextBlock(id: "r3", box: NormalizedBox(x: 60, y: 680, w: 550, h: 120), source: "Row Three", translation: "第三行文本", role: .body, fontPt: 17.4),
        LayoutTextBlock(id: "c1", box: NormalizedBox(x: 920, y: 200, w: 50, h: 80), source: "1h", translation: "1小时", align: .trailing, role: .caption, fontPt: 12.5),
        LayoutTextBlock(id: "c2", box: NormalizedBox(x: 920, y: 440, w: 50, h: 80), source: "7d", translation: "7天", align: .trailing, role: .caption, fontPt: 12.8),
        LayoutTextBlock(id: "c3", box: NormalizedBox(x: 920, y: 680, w: 50, h: 80), source: "7d", translation: "7天", align: .trailing, role: .caption, fontPt: 12.8)
    ]
    let solvedMixed = RegionLayoutSolver.solve(
        document: RegionTranslationDocument(mode: .textLLM, canvas: .init(width: 500, height: 150), theme: .light, blocks: mixedFontBlocks),
        canvasSize: CGSize(width: 500, height: 150)
    )
    precondition(abs(solvedMixed[0].fontSize - solvedMixed[1].fontSize) < 0.01 && abs(solvedMixed[1].fontSize - solvedMixed[2].fontSize) < 0.01, "All 3 body rows must harmonize to identical fontSize: \(solvedMixed.map(\.fontSize))")
    precondition(solvedMixed[3].fontSize == solvedMixed[4].fontSize && solvedMixed[4].fontSize == solvedMixed[5].fontSize, "All 3 captions must share identical fontSize")
    precondition(solvedMixed[0].fontSize > solvedMixed[3].fontSize + 1.5, "Body tier must stay distinct from caption tier")

    // 12. Pixel ink-height measurement consistency across CJK and Latin rendered at identical NSFont size (30px @2x = 15pt).
    let fontBitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 800, pixelsHigh: 300, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: fontBitmap)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 800, height: 300).fill()
    let uniformAttrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 30), .foregroundColor: NSColor.black]
    ("Google Sheets" as NSString).draw(at: NSPoint(x: 40, y: 200), withAttributes: uniformAttrs)
    ("中文排版测试" as NSString).draw(at: NSPoint(x: 40, y: 80), withAttributes: uniformAttrs)
    NSGraphicsContext.restoreGraphicsState()
    let fontSampler = RegionColorSampler(image: fontBitmap.cgImage!)!
    let latinPt = fontSampler.estimateFontPt(in: NormalizedBox(x: 40, y: 180, w: 320, h: 180), text: "Google Sheets", canvasHeight: 150)!
    let cjkPt = fontSampler.estimateFontPt(in: NormalizedBox(x: 40, y: 580, w: 320, h: 180), text: "中文排版测试", canvasHeight: 150)!
    precondition(abs(latinPt - cjkPt) <= 2.5 && latinPt >= 12 && latinPt <= 18, "Font pt estimates diverged: latin=\(latinPt), cjk=\(cjkPt)")

    // 13. Multi-line prose paragraphs (gap/maxH ~0.55..0.69 inside paragraphs vs ~1.2..1.4 between paragraphs)
    // must merge cleanly into 3 paragraphs without breaking mid-sentence words like "tokens.".
    let proseLines = [
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 31, y: 77, w: 906, h: 72), text: "Such methods allow the model to focus on essential information by retrieving", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 31, y: 196, w: 891, h: 65), text: "a small number of relevant memories, thereby reducing the number of input", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 29, y: 306, w: 93, h: 55), text: "tokens.", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 33, y: 452, w: 879, h: 65), text: "Moreover, existing models [20, 41] typically retrieve a fixed number of clips", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 31, y: 561, w: 848, h: 65), text: "with predetermined durations, such as retrieving three 30-second clips.", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 31, y: 704, w: 836, h: 61), text: "Visual details are essential for many real-world tasks requiring attribute", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 29, y: 806, w: 867, h: 65), text: "recognition, spatial reasoning, or precise scene understanding, while this", fontPt: 11.5),
        RegionBlockMerger.RawLine(box: NormalizedBox(x: 29, y: 907, w: 550, h: 66), text: "knowledge cannot be fully represented in text.", fontPt: 11.5)
    ]
    var proseBlocks = RegionBlockMerger.merge(proseLines, canvasBgHex: "#FAF9F5")
    precondition(proseBlocks.count == 3, "Expected 3 merged prose paragraphs, got \(proseBlocks.count)")
    precondition(proseBlocks[0].lines == 3 && proseBlocks[0].source.hasSuffix("input tokens."))
    precondition(proseBlocks[1].lines == 2 && proseBlocks[2].lines == 3)
    proseBlocks[0].translation = "此类方法通过检索少量相关记忆，使模型能够聚焦于关键信息，从而减少输入令牌 (tokens) 的数量。"
    proseBlocks[1].translation = "此外，现有模型 [20, 41] 通常检索固定数量且时长预先设定的片段，例如检索三个 30 秒的片段。"
    proseBlocks[2].translation = "视觉细节对于许多需要属性识别、空间推理或精确场景理解的真实世界任务至关重要，而这些知识无法完全用文本表示。"
    let solvedProse = RegionLayoutSolver.solve(
        document: RegionTranslationDocument(mode: .textLLM, canvas: .init(width: 512, height: 230), theme: .light, blocks: proseBlocks),
        canvasSize: CGSize(width: 512, height: 230)
    )
    precondition(solvedProse[0].lineSpacing >= 4 && solvedProse[0].tracking > 0, "Denser Chinese paragraph should gain balanced spacing & tracking")

    // 14. Academic multi-column table + checkmarks + horizontal rules + caption + 5-line paragraph.
    let tableLines: [RegionBlockMerger.RawLine] = [
        // 5 2-line column headers
        .init(box: NormalizedBox(x: 340, y: 55, w: 72, h: 20), text: "Embodied", fontPt: 9.0),
        .init(box: NormalizedBox(x: 335, y: 78, w: 82, h: 20), text: "Reasoning", fontPt: 9.0),
        .init(box: NormalizedBox(x: 435, y: 55, w: 80, h: 20), text: "Long-Term", fontPt: 9.0),
        .init(box: NormalizedBox(x: 446, y: 78, w: 58, h: 20), text: "Memory", fontPt: 9.0),
        .init(box: NormalizedBox(x: 540, y: 55, w: 86, h: 20), text: "Information", fontPt: 9.0),
        .init(box: NormalizedBox(x: 536, y: 78, w: 94, h: 20), text: "Aggregation", fontPt: 9.0),
        .init(box: NormalizedBox(x: 646, y: 55, w: 80, h: 20), text: "Preference", fontPt: 9.0),
        .init(box: NormalizedBox(x: 646, y: 78, w: 80, h: 20), text: "Reasoning", fontPt: 9.0),
        .init(box: NormalizedBox(x: 745, y: 55, w: 120, h: 20), text: "Task Horizon /", fontPt: 9.0),
        .init(box: NormalizedBox(x: 735, y: 78, w: 140, h: 20), text: "Max Allowed Steps", fontPt: 9.0),
        // Tight table data rows with numeric companion & non-text checkmarks
        .init(box: NormalizedBox(x: 45, y: 122, w: 260, h: 20), text: "BabyAI [Chevalier-Boisvert et al., 2018]", fontPt: 9.2, hasVisualCompanion: true),
        .init(box: NormalizedBox(x: 790, y: 122, w: 25, h: 18), text: "—", fontPt: 9.2),
        .init(box: NormalizedBox(x: 45, y: 147, w: 205, h: 20), text: "ALFRED [Shridhar et al., 2020]", fontPt: 9.2, hasVisualCompanion: true),
        .init(box: NormalizedBox(x: 782, y: 147, w: 42, h: 18), text: "~ 50", fontPt: 9.2),
        .init(box: NormalizedBox(x: 45, y: 172, w: 210, h: 20), text: "ALFWorld [Shridhar et al., 2021]", fontPt: 9.2, hasVisualCompanion: true),
        .init(box: NormalizedBox(x: 792, y: 172, w: 24, h: 18), text: "50", fontPt: 9.2),
        .init(box: NormalizedBox(x: 45, y: 197, w: 190, h: 20), text: "WebArena [Zhou et al., 2023]", fontPt: 9.2, hasVisualCompanion: true),
        .init(box: NormalizedBox(x: 792, y: 197, w: 24, h: 18), text: "30", fontPt: 9.2),
        .init(box: NormalizedBox(x: 45, y: 222, w: 185, h: 20), text: "UserBench [Qian et al., 2025]", fontPt: 9.2, hasVisualCompanion: true),
        .init(box: NormalizedBox(x: 792, y: 222, w: 24, h: 18), text: "20", fontPt: 9.2),
        // Caption + 4-line paragraph below
        .init(box: NormalizedBox(x: 90, y: 390, w: 810, h: 26), text: "Table 1: Measured agent capability and task horizon comparison across benchmarks.", fontPt: 10.5),
        .init(box: NormalizedBox(x: 30, y: 455, w: 910, h: 32), text: "consists of a preference set of size N, organized into seven semantic categories, and a candidate pool", fontPt: 11.2),
        .init(box: NormalizedBox(x: 30, y: 505, w: 905, h: 32), text: "of size 1 + 3M. Among these candidates, one is the golden environment, which fully aligns with", fontPt: 11.2),
        .init(box: NormalizedBox(x: 30, y: 555, w: 908, h: 32), text: "all preferences, while the remaining 3M candidates are distractors that only partially align with", fontPt: 11.2),
        .init(box: NormalizedBox(x: 30, y: 605, w: 620, h: 32), text: "them under this setup for evaluation.", fontPt: 11.2)
    ]
    precondition(RegionBlockMerger.isNumericOrSymbolic("~ 50") && RegionBlockMerger.isNumericOrSymbolic("15 - 30") && !RegionBlockMerger.isNumericOrSymbolic("3d"))
    let mergedTable = RegionBlockMerger.merge(tableLines, canvasBgHex: "#FFFFFF", canvasHeight: 346) { top, bot in
        // Horizontal rule between headers (y=78..98) and BabyAI (y=122)
        top.box.bottom <= 105 && bot.box.y >= 115
    }
    // Expect 5 headers + 5 bench names + 5 numeric cells + 1 caption + 1 paragraph = 17 blocks.
    precondition(mergedTable.count == 17, "Expected 17 separate blocks in academic table + prose, got \(mergedTable.count)")
    let babyBlock = mergedTable.first { $0.source.contains("BabyAI") }!
    precondition(babyBlock.lines == 1 && !babyBlock.source.contains("ALFRED"), "Table rows must stay separate")
    let paraBlock = mergedTable.first { $0.source.contains("preference set") }!
    precondition(paraBlock.lines == 4 && paraBlock.role == .body && paraBlock.weight == .regular, "Paragraph below small table must remain .body/.regular, got \(paraBlock.role)/\(paraBlock.weight)")
    let embodiedHeader = mergedTable.first { $0.source.contains("Embodied") }!
    precondition(embodiedHeader.lines == 2 && embodiedHeader.align == .center, "2-line header must center align")
    let solvedTable = RegionLayoutSolver.solve(
        document: RegionTranslationDocument(mode: .textLLM, canvas: .init(width: 757, height: 346), theme: .light, blocks: mergedTable),
        canvasSize: CGSize(width: 757, height: 346)
    )
    for i in solvedTable.indices {
        for j in solvedTable.indices where j > i {
            if !mergedTable[i].box.rect(in: CGSize(width: 757, height: 346)).intersects(mergedTable[j].box.rect(in: CGSize(width: 757, height: 346))) {
                precondition(!solvedTable[i].frame.intersects(solvedTable[j].frame), "Solved frames must not overlap: \(solvedTable[i].block.source) vs \(solvedTable[j].block.source)")
            }
        }
    }

    // 15. Cross-crop stability: cropping the exact same content with 5 varied margins must produce
    // identical role/weight, fontSize within +/- 0.5pt, and consistent fgHex.
    let stabW = 1000, stabH = 500
    let stabRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: stabW, pixelsHigh: stabH, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: stabRep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: stabW, height: stabH).fill()
    let stabParaAttrs: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 28, weight: .regular),
        .foregroundColor: NSColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 1.0)
    ]
    ("First stable paragraph line with mixed technical tokens" as NSString).draw(at: NSPoint(x: 120, y: 310), withAttributes: stabParaAttrs)
    ("second stable paragraph line ending cleanly here." as NSString).draw(at: NSPoint(x: 120, y: 270), withAttributes: stabParaAttrs)
    NSGraphicsContext.restoreGraphicsState()
    let stabFull = stabRep.cgImage!
    let cropOffsets: [(x: Int, y: Int, w: Int, h: Int)] = [
        (40, 60, 900, 340),
        (55, 80, 870, 300),
        (80, 100, 820, 260),
        (20, 40, 940, 380),
        (95, 115, 790, 240)
    ]
    var cropRoles: [LayoutTextBlock.BlockRole] = []
    var cropWeights: [LayoutTextBlock.FontWeight] = []
    var cropFontSizes: [CGFloat] = []
    var cropInkRs: [Int] = []
    for crop in cropOffsets {
        let cropped = stabFull.cropping(to: CGRect(x: crop.x, y: crop.y, width: crop.w, height: crop.h))!
        let canvas = CGSize(width: CGFloat(crop.w) / 2.0, height: CGFloat(crop.h) / 2.0)
        let recognized = try await RegionTextRecognizer.recognize(image: cropped, canvasSize: canvas)
        precondition(recognized.blocks.count == 1, "Expected 1 merged block per stability crop, got \(recognized.blocks.count)")
        let solvedStab = RegionLayoutSolver.solve(document: recognized, canvasSize: canvas)
        let s = solvedStab[0]
        cropRoles.append(s.block.role)
        cropWeights.append(s.block.weight)
        cropFontSizes.append(s.fontSize)
        if let hex = s.block.fgHex, let rgb = RegionBlockMerger.parseHexRGB(hex) {
            cropInkRs.append(rgb.r)
        }
    }
    precondition(Set(cropRoles).count == 1 && cropRoles[0] == .body, "Roles drifted across crops: \(cropRoles)")
    precondition(Set(cropWeights).count == 1 && cropWeights[0] == .regular, "Weights drifted across crops: \(cropWeights)")
    let minFS = cropFontSizes.min()!, maxFS = cropFontSizes.max()!
    precondition(maxFS - minFS <= 0.51, "Font size drifted across crops: \(cropFontSizes)")
    let minInk = cropInkRs.min()!, maxInk = cropInkRs.max()!
    precondition(maxInk - minInk <= 15, "Ink R channel drifted across crops: \(cropInkRs)")

    // 16. Pixel-level horizontal rule and visual companion obstacle detection.
    let obsRep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 600, pixelsHigh: 240, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: obsRep)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 600, height: 240).fill()
    NSColor.black.setFill()
    NSRect(x: 20, y: 120, width: 560, height: 3).fill() // horizontal divider rule in middle
    NSRect(x: 420, y: 40, width: 12, height: 18).fill() // visual companion icon on bottom row right
    NSGraphicsContext.restoreGraphicsState()
    let obsSampler = RegionColorSampler(image: obsRep.cgImage!)!
    let topV = CGRect(x: 0.08, y: 0.60, width: 0.30, height: 0.12)
    let botV = CGRect(x: 0.08, y: 0.16, width: 0.30, height: 0.12)
    precondition(obsSampler.hasHorizontalRule(between: topV, and: botV), "Expected horizontal rule between topV and botV")
    precondition(obsSampler.hasVisualRowCompanion(for: botV, canvasSize: CGSize(width: 300, height: 120)), "Expected visual companion icon detection")
    let clearance = obsSampler.obstacleFreeClearance(for: botV, canvasSize: CGSize(width: 300, height: 120))
    precondition(clearance.right <= 700, "Clearance must stop before visual icon at x=420/600 (0.70): \(clearance)")

    print("Region layout protocol, codecs, color sampler, merger, solver, and multi-zone Vision OCR checks passed")
}
