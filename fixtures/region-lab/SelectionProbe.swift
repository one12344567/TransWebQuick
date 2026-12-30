import AppKit
import SpotTransCore

@main struct SelectionProbe {
    static func main() async throws {
        let url = URL(fileURLWithPath:"fixtures/region-lab/operator.png")
        guard let source = CGImageSourceCreateWithURL(url as CFURL,nil),
              let image = CGImageSourceCreateImageAtIndex(source,0,nil) else { throw CocoaError(.fileReadCorruptFile) }
        let page = try await RegionTextRecognizer.recognize(image:image,canvasSize:CGSize(width:680,height:784))
        try page.prettyJSON().write(toFile:"test-results/region-lab/operator.json",atomically:true,encoding:.utf8)
        let dict = try OfflineDictionary(path:"native/Resources/dictionary.sqlite")
        for term in ["aforementioned","grid sample","grid_sample","AsyncBEV can be trained by back-propagating through an existing frozen object detector framework, using the regular object detection losses.", "The confidence interval is narrow, but the estimate is still biased."] {
            let result = await dict.lookup(term)
            print(term, "=>", result.kind, result.entries.map(\.term))
            if term.count <= 16 { print(result.text.prefix(170)) }
        }
        let repeated = "The bank approved credit. " + String(repeating:"Excerpt. ",count:180) + "The river bank was muddy."
        if let result = ContextBuilder.make(selection:"bank",surrounding:repeated,sourceApp:"Fixture") {
            print("second bank context includes river:", result.context.contains("river"), "includes credit:", result.context.contains("credit"))
        }
        print("1001 scalars accepted:", ContextBuilder.make(selection:String(repeating:"x",count:1001), surrounding:nil,sourceApp:"Fixture") != nil)
    }
}
