import AppKit
import SpotTransCore

@main struct Sizes {
    static func main() async throws {
        let lab = "fixtures/region-lab/"
        let url = URL(fileURLWithPath:lab+"operator.png")
        guard let src = CGImageSourceCreateWithURL(url as CFURL,nil),
              let image = CGImageSourceCreateImageAtIndex(src,0,nil) else { throw CocoaError(.fileReadCorruptFile) }
        // Same document, changing crop dimensions and content. One process per run.
        for (w,h) in [(1360,1568),(1360,1568),(1120,712),(1120,712),(902,1316),(902,1316),(1360,1568)] {
            guard let crop=image.cropping(to:CGRect(x:0,y:0,width:w,height:h)) else { throw CocoaError(.fileReadCorruptFile) }
            let start = DispatchTime.now().uptimeNanoseconds
            let page=try await RegionTextRecognizer.recognize(image:crop,canvasSize:CGSize(width:Double(w)/2,height:Double(h)/2))
            let ms = Double(DispatchTime.now().uptimeNanoseconds-start)/1e6
            print("\(w)x\(h)\t\(page.blocks.count)\t\(ms)")
            fflush(stdout)
        }
    }
}
