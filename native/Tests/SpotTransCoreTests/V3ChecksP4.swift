import AppKit
import CoreGraphics
import Foundation
import SpotTransCore

private struct P4SynTruthRect: Codable {
    var x: Double
    var y: Double
    var width: Double
    var height: Double
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

private struct P4SynTruthBlock: Codable {
    var id: String
    var text: String
    var mode: String
    var styleGroupID: String
    var translation: String
    var rectPt: P4SynTruthRect
}

private struct P4SynTruthFile: Codable {
    var caseID: String
    var widthPt: Double
    var heightPt: Double
    var scale: Double
    var blocks: [P4SynTruthBlock]
}

@MainActor
public func checkV3Phase4() async throws {
    let thisFile = URL(fileURLWithPath: #filePath)
    let repoRoot = thisFile
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let synDir = repoRoot.appendingPathComponent("fixtures/synthetic", isDirectory: true)
    guard FileManager.default.fileExists(atPath: synDir.appendingPathComponent("syn01-singlecol-rich-prose.png").path) else {
        print("V3 P4 skipped (local-only fixture PNGs not present)")
        return
    }

    let truthFiles = try FileManager.default.contentsOfDirectory(at: synDir, includingPropertiesForKeys: nil)
        .filter { $0.lastPathComponent.hasSuffix("-truth.json") }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    precondition(truthFiles.count >= 8, "Expected >= 8 synthetic truth files")

    var totalMatched = 0
    var modeCorrect = 0
    var m5Violations = 0
    var m7Violations = 0

    for tf in truthFiles {
        let truth = try JSONDecoder().decode(P4SynTruthFile.self, from: Data(contentsOf: tf))
        let imgURL = synDir.appendingPathComponent("\(truth.caseID).png")
        guard let src = CGImageSourceCreateWithURL(imgURL as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            preconditionFailure("Failed to load \(imgURL.path)")
        }
        let canvasSize = CGSize(width: truth.widthPt, height: truth.heightPt)
        let res = try await V3Pipeline.run(image: cg, canvasSize: canvasSize, scale: CGFloat(truth.scale))

        for tb in truth.blocks {
            let tr = tb.rectPt.cgRect
            let overlapping = res.scene.units.filter { u in
                let ur = u.quad.boundingRectPt(in: canvasSize)
                let inter = ur.intersection(tr)
                return !inter.isNull && (inter.width * inter.height) > min(ur.width * ur.height, tr.width * tr.height) * 0.35
            }
            guard !overlapping.isEmpty else { continue }
            totalMatched += 1
            let predFlow = overlapping.contains { $0.mode.isFlow }
            let truthFlow = (tb.mode == "flow")
            if predFlow == truthFlow { modeCorrect += 1 }
        }

        // Check M5 (tilted/vertical & horizontal anchor stability) & M7 (territory containment)
        for u in res.scene.units where u.isTranslatable && u.degradation == .none {
            guard let solved = u.solved, !solved.lines.isEmpty else { continue }
            if !u.mode.isFlow {
                let srcRect = u.quad.boundingRectPt(in: canvasSize)
                let dstRect = solved.canvasFramePt
                let edge = u.mode.anchorEdge
                let srcPt: CGPoint = switch edge {
                case .center: CGPoint(x: srcRect.midX, y: srcRect.midY)
                case .trailing: CGPoint(x: srcRect.maxX, y: srcRect.midY)
                case .leading: CGPoint(x: srcRect.minX, y: srcRect.midY)
                }
                let dstPt: CGPoint = switch edge {
                case .center: CGPoint(x: dstRect.midX, y: dstRect.midY)
                case .trailing: CGPoint(x: dstRect.maxX, y: dstRect.midY)
                case .leading: CGPoint(x: dstRect.minX, y: dstRect.midY)
                }
                let shift = hypot(Double(dstPt.x - srcPt.x), Double(dstPt.y - srcPt.y))
                let angDiff = abs(solved.angleDeg - u.quad.angleDeg(in: canvasSize))
                if shift > 2.0 || angDiff > 1.0 {
                    m5Violations += 1
                }
            }
            let territories = u.territory.toRectsPt()
            for l in solved.lines {
                let lf = l.framePt
                let inside = territories.contains { t in
                    lf.minX >= t.minX - 0.5 && lf.maxX <= t.maxX + 0.5 && lf.minY >= t.minY - 0.5 && lf.maxY <= t.maxY + 0.5
                }
                if !inside {
                    m7Violations += 1
                }
            }
        }
    }

    let modeAcc = totalMatched > 0 ? Double(modeCorrect) / Double(totalMatched) : 1.0
    print(String(format: "V3 P4 checks: matched=%d modeAcc=%.1f%% M5_viol=%d M7_viol=%d",
                 totalMatched, modeAcc * 100.0, m5Violations, m7Violations))
    precondition(modeAcc >= 0.90, "Mode accuracy must be >= 90%, got \(modeAcc * 100)%")
    precondition(m5Violations == 0, "Expected 0 M5 anchor violations, got \(m5Violations)")
    precondition(m7Violations == 0, "Expected 0 M7 territory violations, got \(m7Violations)")
}
