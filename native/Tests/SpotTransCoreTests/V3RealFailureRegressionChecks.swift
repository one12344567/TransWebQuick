import CoreGraphics
import Foundation
import ImageIO
import SpotTransCore

private struct RealFailureDeterministicBackend: V3TranslationBackend {
    func translate(
        units: [V3Unit],
        policy: TranslationPolicy,
        effectiveTarget: String
    ) async throws -> [String: String] {
        var out: [String: String] = [:]
        for u in units {
            let base = baseTranslation(for: u.source)
            out[u.id] = preserveTagsAndAtoms(from: u.source, body: base)
        }
        return out
    }

    private func baseTranslation(for source: String) -> String {
        let lower = V3TranslationProtocol.stripStyleTags(from: source).lowercased()
        if lower.contains("token-based methods") {
            return "基于令牌的方法在 3D 位置编码中编码空间位置。因此，我们直接用预测光流调整异步传感器的三维坐标，以获得时间戳 $t_1$ 的令牌，如图 3 a) 所示。最终三维令牌坐标用于生成新编码。"
        }
        if lower.contains("features in their native coordinate") {
            return "在其原生坐标系中提取特征，得到透视视图多视图图像特征与鸟瞰图 LiDAR 特征，随后将特征映射至共享三维坐标空间。"
        }
        if lower.contains("to handle dynamic objects") || lower.contains("motion estimation") || lower.contains("where") {
            return "为了处理动态目标，AsyncBEV 将场景流概念适配到新任务中，并在时刻 $t_0$ 与 $t_1$ 之间以时间间隔 $\\Delta t$ 建模。"
        }
        if lower.contains("flow estimation") {
            return "光流估计。对齐传感器坐标系和特征图的基本步骤是自车运动补偿，在时刻 $t_0$ 到 $t_1$ 之间进行变换，流场属于 $\\mathbb{R}$ 空间，且时间间隔 $\\Delta t$ 可连续变化。"
        }
        if lower.contains("grid-based methods") {
            return "基于网格的方法在空间位置隐式编码特征，并在时刻 $t_0$ 与 $t_1$ 之间执行网格采样。"
        }
        if lower.contains("experiments") {
            return "4 实验"
        }
        if lower.contains("nuscenes") && lower.contains("dataset") {
            return "数据集。我们在 nuScenes（Caesar 等，2020）数据集上进行实验，它包含 1000 个场景。"
        }
        if lower.contains("token-based 3d object detector") {
            return "a) 基于令牌的三维目标检测器"
        }
        if lower.contains("grid-based 3d object detector") {
            return "b) 基于网格的三维目标检测器"
        }
        if lower.contains("grid sample") {
            return "网格采样（扭曲）"
        }
        if lower.contains("element-wise multiplication") {
            return "：逐元素乘法"
        }
        if lower.contains("object") && lower.contains("position") {
            return "：对象位置"
        }
        if lower.contains("loss functions") || lower.contains("asyncbev") {
            return "损失函数。AsyncBEV 可通过在现有冻结目标检测框架中进行反向传播来训练，采用分类焦点损失 $L_{\\text{cls}}$ 和三维边界框回归 $L_{\\text{reg}}$。"
        }
        if lower.contains("oceanbase integrations") {
            return "OceanBase 集成"
        }
        if lower.contains("compatible with") {
            return "兼容主流生态系统，包括 AI、应用集成、数据治理、数据集成与备份以及控制平台。"
        }
        if lower.contains("quickstart") {
            return "快速开始"
        }
        if lower.contains("data migration") {
            return "数据迁移"
        }
        if lower.contains("application development") {
            return "应用开发"
        }
        return "中文译文示例"
    }

    private func preserveTagsAndAtoms(from source: String, body: String) -> String {
        var result = body
        let ns = source as NSString

        // Preserve any style tags ⟦sN⟧...⟦/sN⟧
        if let tagRe = try? NSRegularExpression(pattern: #"⟦s(\d+)⟧"#) {
            let matches = tagRe.matches(in: source, range: NSRange(location: 0, length: ns.length))
            var seenIDs = Set<String>()
            for m in matches {
                let id = ns.substring(with: m.range(at: 1))
                if seenIDs.insert(id).inserted {
                    let open = "⟦s\(id)⟧"
                    let close = "⟦/s\(id)⟧"
                    if !result.contains(open) {
                        result = "\(open)重点\(close) " + result
                    }
                }
            }
        }

        // Preserve every atom placeholder ⟦AN⟧
        if let atomRe = try? NSRegularExpression(pattern: #"⟦A\d+⟧"#) {
            let matches = atomRe.matches(in: source, range: NSRange(location: 0, length: ns.length))
            var missingAtoms: [String] = []
            for m in matches {
                let tok = ns.substring(with: m.range)
                if !result.contains(tok) {
                    missingAtoms.append(tok)
                }
            }
            if !missingAtoms.isEmpty {
                result += " " + missingAtoms.joined(separator: " ")
            }
        }

        return result
    }
}

private func loadPNG(_ url: URL) throws -> CGImage {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
        throw CocoaError(.fileReadCorruptFile)
    }
    return cg
}

private func countGreenBorderPixels(in cg: CGImage) -> Int {
    guard let buf = RGBA8Buffer(cgImage: cg) else { return 0 }
    var count = 0
    for y in 0..<buf.height {
        for x in 0..<buf.width {
            let p = buf.pixelRGB(x: x, y: y)
            if p.g > p.r + 45 && p.g > p.b + 45 {
                count += 1
            }
        }
    }
    return count
}

@MainActor
public func checkV3RealFailureRegressions() async throws {
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let suiteDir = repoRoot.appendingPathComponent("fixtures/visual-suite", isDirectory: true)
    guard FileManager.default.fileExists(atPath: suiteDir.appendingPathComponent("case14-dense-math-flow-paragraph.png").path) else {
        print("V3 Real Failure Regression checks skipped (local-only fixture PNGs not present)")
        return
    }

    let caseNames = [
        "case14-dense-math-flow-paragraph",
        "case15-pdf-hyperref-citation-boxes",
        "case16-grid-methods-hyperref-display-eq",
        "case17-detector-dual-panel-diagram",
        "case18-loss-functions-prose-paragraph",
        "case19-tight-crop-hero-dotted-bg",
        "case20-tight-crop-single-caption",
        "case21-ui-step-checklist-markers",
        "case22-three-feature-cards-icons",
        "case23-token-methods-2d-tensors",
        "case24-grid-and-loss-two-paragraphs",
        "case25-multiview-tensor-subscripts",
        "case26-bevflow-display-equations",
        "case27-docs-sidebar-menu-items",
        "case28-checklist-leading-icons",
        "case29-loss-functions-two-paragraphs",
        "case30-baselines-fullwidth-two-paragraphs",
        "case31-checklist-icon-rail-alignment"
    ]

    let backend = RealFailureDeterministicBackend()
    let policy = TranslationPolicy(
        targetLanguage: "Simplified Chinese",
        explanationLanguage: "Simplified Chinese",
        sameLanguageTranslate: true,
        alternateLanguage: "English"
    )

    for name in caseNames {
        let url = suiteDir.appendingPathComponent("\(name).png")
        let cg = try loadPNG(url)
        let scale: CGFloat = 2.0
        let canvasSize = CGSize(width: CGFloat(cg.width) / scale, height: CGFloat(cg.height) / scale)

        let res = try await V3Pipeline.run(
            image: cg,
            canvasSize: canvasSize,
            scale: scale,
            policy: policy,
            backend: backend,
            renderDebugOverlay: false,
            fallbackPolicy: .overflowAndPillFill
        )
        let scene = res.scene
        let rendered = res.assets.renderedOverlayImage
        precondition(rendered.width == cg.width && rendered.height == cg.height,
                     "[\(name)] Rendered image size mismatch")

        let transUnits = scene.units.filter(\.isTranslatable)
        let hoverCards = transUnits.filter { $0.degradation == .hoverCard }
        precondition(hoverCards.isEmpty,
                     "[\(name)] Expected 0 hoverCards under .overflowAndPillFill, got \(hoverCards.count): \(hoverCards.map(\.source))")
        for u in transUnits {
            precondition(u.degradation == .none && u.solved != nil && !(u.solved?.lines.isEmpty ?? true),
                         "[\(name)] Translatable unit \(u.id) '\(u.source)' failed to solve/draw")
            precondition(!(u.translation?.contains("⟦s") ?? false) && !(u.translation?.contains("⟦/s") ?? false),
                         "[\(name)] Raw style tag leaked into translation of \(u.id): \(u.translation ?? "")")
        }

        switch name {
        case "case14-dense-math-flow-paragraph":
            precondition(transUnits.count == 1 && transUnits[0].mode.isFlow,
                         "[case14] Expected 1 .flow paragraph, got count=\(transUnits.count)")
            let placedAtoms = transUnits[0].solved?.lines.flatMap(\.atoms) ?? []
            precondition(placedAtoms.count >= 2, "[case14] Expected >= 2 placed inline math atoms, got \(placedAtoms.count)")
            let allSlices = transUnits[0].solved?.lines.flatMap(\.slices) ?? []
            precondition(allSlices.contains(where: { $0.style.scriptLevel == -1 }),
                         "[case14] Expected subscript run (scriptLevel == -1)")
            let joinedLines = transUnits[0].solved?.lines.map(\.text).joined(separator: " ") ?? ""
            precondition(!joinedLines.contains("mathbb"), "[case14] Literal 'mathbb' must not appear in rendered text")

        case "case15-pdf-hyperref-citation-boxes":
            precondition(transUnits.count >= 2, "[case15] Expected >= 2 drawn units, got \(transUnits.count)")
            precondition(transUnits.contains(where: { !$0.extraReplaceableRectsPt.isEmpty }),
                         "[case15] Expected hyperref green box extraReplaceableRectsPt to be populated")
            let inGreen = countGreenBorderPixels(in: cg)
            let outGreen = countGreenBorderPixels(in: rendered)
            precondition(inGreen > 50 && Double(outGreen) <= Double(inGreen) * 0.10,
                         "[case15] Expected green hyperref border pixels to drop >= 90% (in=\(inGreen), out=\(outGreen))")

        case "case16-grid-methods-hyperref-display-eq":
            precondition(transUnits.contains(where: { $0.mode.isFlow && !$0.extraReplaceableRectsPt.isEmpty }),
                         "[case16] Expected .flow paragraph with hyperref extraReplaceableRectsPt")
            precondition(scene.units.contains(where: { !$0.isTranslatable }),
                         "[case16] Expected bottom display equation to stay untranslated")

        case "case17-detector-dual-panel-diagram":
            precondition(transUnits.count >= 5, "[case17] Expected >= 5 translatable diagram labels, got \(transUnits.count)")
            let transLower = transUnits.map { $0.source.lowercased() }
            precondition(transLower.contains(where: { $0.contains("grid-based 3d object detector") }),
                         "[case17] Expected 'b) Grid-based 3D Object Detector' to be translated")
            precondition(transLower.contains(where: { $0.contains("element-wise multiplication") }),
                         "[case17] Expected ':element-wise multiplication' to be translated")
            for noise in ["ent", "geev", "rev", "vrfv"] {
                precondition(!transLower.contains(noise),
                             "[case17] Math subscript OCR noise '\(noise)' should not be translated")
            }

        case "case18-loss-functions-prose-paragraph":
            precondition(transUnits.count == 1 && transUnits[0].mode.isFlow && transUnits[0].modeReason != "r5_table_cell",
                         "[case18] Expected 1 .flow paragraph without r5_table_cell, got count=\(transUnits.count) reason=\(transUnits.map(\.modeReason))")
            let allSlices = transUnits[0].solved?.lines.flatMap(\.slices) ?? []
            precondition(allSlices.contains(where: { $0.style.scriptLevel == -1 }),
                         "[case18] Expected subscript run (scriptLevel == -1) in Loss functions paragraph")

        case "case19-tight-crop-hero-dotted-bg":
            precondition(transUnits.count == 2, "[case19] Expected 2 units, got \(transUnits.count)")
            if let hero = transUnits.first(where: { $0.source.lowercased().contains("oceanbase integrations") }) {
                precondition(!hero.mode.isFlow, "[case19] Hero title should be .anchor, got \(hero.mode)")
            }

        case "case20-tight-crop-single-caption":
            precondition(transUnits.count == 1 && !transUnits[0].mode.isFlow,
                         "[case20] Expected 1 .anchor unit, got count=\(transUnits.count)")

        case "case21-ui-step-checklist-markers":
            precondition(scene.units.allSatisfy { $0.modeReason != "r5_table_cell" },
                         "[case21] Checklist should not be classified as r5_table_cell")
            precondition(transUnits.count >= 4, "[case21] Expected >= 4 translatable checklist items, got \(transUnits.count)")

        case "case22-three-feature-cards-icons":
            precondition(transUnits.count >= 6, "[case22] Expected >= 6 translatable card units, got \(transUnits.count)")
            let noCrossCardSpan = transUnits.allSatisfy { ($0.solved?.canvasFramePt.width ?? 0) < canvasSize.width * 0.40 }
            precondition(noCrossCardSpan, "[case22] Card units must stay within their individual card columns")

        case "case23-token-methods-2d-tensors":
            precondition(transUnits.count == 1, "[case23] Expected 1 .flow paragraph, got \(transUnits.count)")
            let placedAtoms = transUnits[0].solved?.lines.flatMap(\.atoms) ?? []
            precondition(placedAtoms.count >= 4, "[case23] Expected >= 4 placed 2D tensor atoms, got \(placedAtoms.count)")
            let allSlices = transUnits[0].solved?.lines.flatMap(\.slices) ?? []
            let hasRedSlice = allSlices.contains { Int($0.style.ink.r) - Int($0.style.ink.b) >= 70 }
            precondition(!hasRedSlice, "[case23] Hyperref red color must not leak into translated text slices")

        case "case24-grid-and-loss-two-paragraphs":
            precondition(transUnits.count == 2, "[case24] Expected 2 .flow paragraphs (Grid-based + Loss functions), got \(transUnits.count)")
            precondition(transUnits[0].mode.isFlow && transUnits[1].mode.isFlow, "[case24] Both paragraphs must be .flow")
            let placedAtoms = transUnits[0].solved?.lines.flatMap(\.atoms) ?? []
            precondition(placedAtoms.count >= 6, "[case24] Expected >= 6 placed 2D tensor atoms in Grid-based paragraph, got \(placedAtoms.count)")
            let f0 = transUnits[0].solved?.canvasFramePt ?? .zero
            let f1 = transUnits[1].solved?.canvasFramePt ?? .zero
            precondition(f0.intersection(f1).isNull, "[case24] Two paragraphs must not overlap: \(f0) vs \(f1)")
            for u in transUnits {
                for l in u.solved?.lines ?? [] {
                    precondition(l.framePt.maxX <= canvasSize.width + 0.5, "[case24] Line framePt.maxX \(l.framePt.maxX) exceeds canvasWidth \(canvasSize.width)")
                }
            }

        case "case25-multiview-tensor-subscripts":
            precondition(transUnits.count == 1, "[case25] Expected 1 .flow paragraph, got \(transUnits.count)")
            let placedAtoms = transUnits[0].solved?.lines.flatMap(\.atoms) ?? []
            precondition(placedAtoms.count >= 6, "[case25] Expected >= 6 placed 2D tensor atoms, got \(placedAtoms.count)")

        case "case26-bevflow-display-equations":
            let preservedEqs = scene.units.filter { !$0.isTranslatable }
            precondition(preservedEqs.count >= 2, "[case26] Expected >= 2 standalone display equations preserved, got \(preservedEqs.count)")
            let totalPlacedAtoms = transUnits.flatMap { $0.solved?.lines.flatMap(\.atoms) ?? [] }.count
            precondition(totalPlacedAtoms >= 3, "[case26] Expected >= 3 placed inline atoms across prose units, got \(totalPlacedAtoms)")

        case "case27-docs-sidebar-menu-items":
            let sidebarUnits = transUnits.filter {
                let r = $0.quad.boundingRectPt(in: canvasSize)
                return r.minX < 250.0 && r.minY > 150.0 && r.maxY < 580.0
            }
            precondition(sidebarUnits.count >= 9, "[case27] Expected >= 9 preserved left-sidebar menu items, got \(sidebarUnits.count)")

        case "case28-checklist-leading-icons":
            precondition(transUnits.count >= 4, "[case28] Expected >= 4 checklist translation units, got \(transUnits.count)")
            for u in transUnits {
                let trimmed = u.source.trimmingCharacters(in: .whitespacesAndNewlines)
                precondition(!trimmed.hasPrefix("•"), "[case28] Hallucinated leading bullet not stripped from unit: '\(trimmed)'")
                let r = u.quad.boundingRectPt(in: canvasSize)
                if r.minY > 30.0, let solved = u.solved {
                    precondition(solved.canvasFramePt.minX >= 48.0, "[case28] Checklist row canvasFramePt.minX=\(solved.canvasFramePt.minX) overlaps leading icon for '\(trimmed)'")
                }
            }

        case "case29-loss-functions-two-paragraphs":
            precondition(transUnits.count == 2, "[case29] Expected 2 natural .flow paragraphs, got \(transUnits.count)")
            precondition(transUnits[0].mode.isFlow && transUnits[1].mode.isFlow, "[case29] Both paragraphs must be .flow")
            if let f0 = transUnits[0].solved?.canvasFramePt, let f1 = transUnits[1].solved?.canvasFramePt {
                precondition(f0.intersection(f1).isNull && (f1.minY - f0.maxY) >= 6.0,
                             "[case29] Expected >= 6pt visual paragraph separation, got f0=\(f0) f1=\(f1)")
            }
            precondition(!transUnits[1].source.contains("et ⟦A"),
                         "[case29] Citation 'et al.' must not turn 'al.,' into a bitmap atom: \(transUnits[1].source)")

        case "case30-baselines-fullwidth-two-paragraphs":
            precondition(transUnits.count == 2, "[case30] Expected 2 natural paragraphs (Baselines + Furthermore), got \(transUnits.count)")
            precondition(transUnits[1].source.contains("Furthermore"),
                         "[case30] Second paragraph should start with 'Furthermore', got: \(transUnits[1].source)")
            if let f0 = transUnits[0].solved?.canvasFramePt, let f1 = transUnits[1].solved?.canvasFramePt {
                precondition(f0.intersection(f1).isNull && (f1.minY - f0.maxY) >= 6.0,
                             "[case30] Expected >= 6pt visual paragraph separation, got f0=\(f0) f1=\(f1)")
            }

        case "case31-checklist-icon-rail-alignment":
            let checklistUnits = transUnits.filter {
                let r = $0.quad.boundingRectPt(in: canvasSize)
                return r.minY > 60.0 && r.maxY < 235.0
            }
            precondition(checklistUnits.count == 5, "[case31] Expected 5 separate checklist rows, got \(checklistUnits.count)")
            precondition(!scene.units.contains(where: { $0.source.trimmingCharacters(in: .whitespacesAndNewlines) == "O" }),
                         "[case31] Hollow circle icon must not remain as standalone 'O' unit")
            for u in checklistUnits {
                precondition(!u.source.contains("::") && !(u.translation ?? "").contains("::"),
                             "[case31] 4-dots spinner icon must not remain as '::': src='\(u.source)'")
            }
            let leftXs = checklistUnits.compactMap { $0.solved?.canvasFramePt.minX }
            precondition(leftXs.count == 5 && (leftXs.max()! - leftXs.min()!) <= 1.0 && leftXs.min()! >= 95.0,
                         "[case31] Expected all 5 checklist rows strictly aligned at x >= 95pt, got \(leftXs)")

        default:
            break
        }
    }

    print("V3 Real Failure Regression checks passed: \(caseNames.count) real cases (case14..case\(13 + caseNames.count)), 0 hoverCards")
}
