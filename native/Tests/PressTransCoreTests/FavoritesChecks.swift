import Foundation
import PressTransCore

func checkFavorites() async throws {
    let path = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let db = try Favorites(path: path.path)
    let rect = NormalizedBox(x: 10, y: 20, w: 180, h: 40)
    let region = StudyItem(regionBlocks: [
        LayoutTextBlock(id: "1", box: rect, source: "Never give up.", translation: "永不放弃。"),
        LayoutTextBlock(id: "2", box: rect, source: "Keep going.", translation: "继续前进。")
    ])!
    precondition(StudyItem(regionBlocks: []) == nil)
    try await db.save(region)
    let savedRegion = try await db.items().first!
    precondition(savedRegion.original == "Never give up.\nKeep going." && savedRegion.answer == "永不放弃。\n继续前进。")
    try await db.remove(region.id)
    let context = CapturedContext(selection: "bank", context: "Previous. The river bank. Next.", sourceApp: "test", limited: false)
    let item = StudyItem(context, answer: "", saved: Date(timeIntervalSince1970: 100))
    try await db.save(item)
    try await db.save(item)
    let updated = try await db.fillMissingAnswer("河岸\n\n沿河的陆地", for: item.id)
    precondition(updated)
    try await db.save(StudyItem(context, answer: "unexpected"))
    for (selection, line) in [("bank","Go to the bank."), ("take off","We take off now."), ("It's \"fine\", really.", "It's \"fine\", really."), ("=1+2", "=1+2")] {
        let capture = CapturedContext(selection: selection, context: line, sourceApp: "test", limited: false)
        try await db.save(StudyItem(capture, answer: "释义\t<&>\n\n说明"))
    }
    let reopened = try Favorites(path: path.path)
    let result = try await reopened.items()
    precondition(result.count == 5 && result.last?.example == "The river bank.")
    let matching = try await db.items(search: "BANK", since: Date(timeIntervalSince1970: 101))
    precondition(matching.count == 1 && matching[0].example == "Go to the bank.")
    let answer = try await db.items(search: "河岸")
    precondition(answer.map(\.id) == [item.id])
    let csv = StudyExport.csv.render(result, headings: ["Original", "Meaning", "Explanation", "Example", "Saved"])
    precondition(csv.contains("It's \"\"fine\"\", really.") && csv.contains("'=1+2"))
    let tsv = StudyExport.tsv.render(result, headings: [])
    let rows = tsv.split(separator: "\n").dropFirst(2)
    precondition(rows.count == 5 && rows.allSatisfy { $0.components(separatedBy: "\t").count == 2 })
    precondition(tsv.contains("&lt;&amp;&gt;") && tsv.contains("沿河的陆地"))
    try await db.remove(item.id)
    let late = try await db.fillMissingAnswer("late", for: item.id)
    let exists = try await db.contains(item.id)
    precondition(!late && !exists)
    print("Favorites: persistence, senses, duplicates, pending answer, removal, date/search, CSV and Anki passed")
}
