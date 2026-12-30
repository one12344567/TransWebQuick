import CoreGraphics
import Foundation
import SpotTransCore

private actor Batch2Events {
    var items: [LookupUpdate] = []
    func add(_ u: LookupUpdate) { items.append(u) }
}

func checkBatch2() async throws {
    // 1. Compact adaptive LookupPlacement (140..260 width) & non-flipping side
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let word = CGRect(x: 300, y: 500, width: 80, height: 18)
    let placement = LookupPlacement(anchor: word, screen: screen, tip: 10)
    let initialSide = placement.below
    for w in [CGFloat(140), 190, 260, 380] {
        let frame = placement.frame(bodyHeight: LookupPlacement.compactMinimumBodyHeight, width: w)
        precondition(abs(frame.width - w) < 0.01)
        precondition(!frame.intersects(word))
        precondition(placement.below == initialSide)
    }
    let clampedLow = placement.frame(bodyHeight: 56, width: 80)
    precondition(clampedLow.width == LookupPlacement.compactMinWidth)
    let clampedHigh = placement.frame(bodyHeight: 56, width: 500)
    precondition(clampedHigh.width == LookupPlacement.standardWidth)

    // 2. Parallel local dictionary + online without overwriting selection
    let events = Batch2Events()
    let sampleEntry = DictionaryEntry(term: "plate", phonetic: "/pleɪt/", translation: "n. 盘子；车牌")
    let sampleResult = DictionaryResult(entries: [sampleEntry], kind: .exact)
    await LookupEngine.runParallel(
        isShortWord: true,
        local: { sampleResult },
        online: { sink in
            try? await Task.sleep(nanoseconds: 25_000_000)
            await sink("车牌")
        },
        emit: { await events.add($0) }
    )
    let recorded = await events.items
    // Must have an early reference update (before online completes) with empty primary text,
    // and final update with online text "车牌" + reference!
    precondition(recorded.contains(where: { $0.reference?.entries.first?.term == "plate" && $0.text.isEmpty }))
    precondition(recorded.last?.text == "车牌" && recorded.last?.complete == true && recorded.last?.reference?.entries.first?.term == "plate")

    print("Batch 2 checks passed: compact placement (140..260), non-flipping side, parallel short-word lookup")
}
