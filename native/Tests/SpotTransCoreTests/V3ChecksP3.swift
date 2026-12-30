import AppKit
import CoreGraphics
import Foundation
import SpotTransCore

private struct SynTruthRect: Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct SynTruthBlock: Codable {
    var id: String
    var text: String
    var mode: String
    var styleGroupID: String
    var fontPt: Double
    var fontWeight: String
    var colorRGB: [Int]
    var family: String
    var translation: String
    var rectPt: SynTruthRect
}

private struct SynTruthFile: Codable {
    var caseID: String
    var widthPt: Double
    var heightPt: Double
    var scale: Double
    var blocks: [SynTruthBlock]
}

@MainActor
public func checkV3Phase3() async throws {
    // Locate repo root via #filePath
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent() // SpotTransCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // native
        .deletingLastPathComponent() // repo root
    let synDir = repoRoot.appendingPathComponent("fixtures/synthetic", isDirectory: true)
    guard FileManager.default.fileExists(atPath: synDir.appendingPathComponent("syn01-singlecol-rich-prose.png").path) else {
        print("V3 P3 skipped (local-only fixture PNGs not present)")
        return
    }

    let truthFiles = try FileManager.default.contentsOfDirectory(at: synDir, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix("-truth.json") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    precondition(truthFiles.count >= 8, "Expected >= 8 synthetic truth files in \(synDir.path)")

    var fontErrors: [Double] = []
    var colorDeltaEs: [Double] = []
    var sgAgreements: [Double] = []

    for tf in truthFiles {
        let truthData = try Data(contentsOf: tf)
        let truth = try JSONDecoder().decode(SynTruthFile.self, from: truthData)
        let imgURL = synDir.appendingPathComponent("\(truth.caseID).png")
        guard let src = CGImageSourceCreateWithURL(imgURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            preconditionFailure("Failed to load \(imgURL.path)")
        }

        let canvasSize = CGSize(width: truth.widthPt, height: truth.heightPt)
        let obs = try await V3Observer.observe(image: cg, canvasSize: canvasSize)
        let (containers, lineToContainer) = V3ContainerDetector.detectContainers(
            buffer: obs.buffer, canvasSize: canvasSize, lines: obs.lines, documentAnalysis: obs.documentAnalysis
        )
        let extracted = V3StyleExtractor.extractLineStyles(
            observation: obs, containers: containers, lineToContainer: lineToContainer
        )

        // Match each truth block to overlapping extracted lines
        var matchedPairs: [(truthSG: String, style: V3TextStyle)] = []
        for (bIdx, tb) in truth.blocks.enumerated() {
            let tr = tb.rectPt.cgRect
            let hits = extracted.filter { ls in
                let lr = ls.line.quad.boundingRectPt(in: canvasSize)
                let inter = lr.intersection(tr)
                return !inter.isNull && (inter.width * inter.height) > min(lr.width * lr.height, tr.width * tr.height) * 0.35
            }
            guard !hits.isEmpty else { continue }
            let pts = hits.map(\.baseStyle.fontPt).sorted()
            let medPt = pts[pts.count / 2]
            fontErrors.append(abs(medPt - tb.fontPt))

            let inks = hits.map(\.baseStyle.ink)
            let medInk = inks[inks.count / 2]
            let truthRGB = V3RGB(r: UInt8(tb.colorRGB[0]), g: UInt8(tb.colorRGB[1]), b: UInt8(tb.colorRGB[2]))
            colorDeltaEs.append(medInk.toLab().deltaE(to: truthRGB.toLab()))

            matchedPairs.append((tb.styleGroupID, V3TextStyle(
                fontPt: medPt,
                weight: hits[0].baseStyle.weight,
                ink: medInk,
                family: hits[0].baseStyle.family,
                highlight: nil
            )))
            _ = bIdx
        }

        // Cluster with k = 1.0 to evaluate raw grouping agreement against truth styleGroupID
        let inputs = matchedPairs.enumerated().map { idx, p in
            V3StyleGrouper.ClusterInput(unitID: "m\(idx)", style: p.style)
        }
        let (_, predGroups) = V3StyleGrouper.cluster(inputs: inputs, cjkFontScale: 1.0)
        var totalPairs = 0, agreePairs = 0
        for i in matchedPairs.indices {
            for j in matchedPairs.indices where j > i {
                let sameTruth = matchedPairs[i].truthSG == matchedPairs[j].truthSG
                let samePred = predGroups["m\(i)"] == predGroups["m\(j)"]
                totalPairs += 1
                if sameTruth == samePred { agreePairs += 1 }
            }
        }
        if totalPairs > 0 {
            sgAgreements.append(Double(agreePairs) / Double(totalPairs))
        }
    }

    fontErrors.sort()
    colorDeltaEs.sort()
    let medFontErr = fontErrors[fontErrors.count / 2]
    let p90FontErr = fontErrors[min(fontErrors.count - 1, Int(Double(fontErrors.count) * 0.90))]
    let medColorDE = colorDeltaEs[colorDeltaEs.count / 2]
    let meanSGAgree = sgAgreements.reduce(0, +) / Double(max(1, sgAgreements.count))

    print(String(format: "V3 P3 synthetic truth check: cases=%d medFontErr=%.2fpt p90FontErr=%.2fpt medColorDE=%.2f sgAgree=%.1f%%",
                 truthFiles.count, medFontErr, p90FontErr, medColorDE, meanSGAgree * 100.0))

    precondition(medFontErr <= 0.50, "Median fontPt error must be <= 0.5 pt, got \(medFontErr)")
    precondition(medColorDE <= 6.0, "Median ink color deltaE must be <= 6.0, got \(medColorDE)")
    precondition(meanSGAgree >= 0.90, "Style group agreement must be >= 90%, got \(meanSGAgree * 100)%")
}
