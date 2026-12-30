import Foundation
import Vision
import CoreText
import ImageIO

struct Scene {
    let labels: [String]
    let ocr: [String]
    let classificationMS: Int
    let ocrMS: Int
    static let allowed: Set<String> = ["cup","tableware","spoon","tripod","camera","motorcycle","rocket","cat","grass","horse","coin","vehicle","wheel"]
    static func filter(_ scores: [(String, Float)]) -> [String] {
        let documents: Set<String> = ["document","printed_page","chart","diagram","screenshot"]
        if scores.contains(where: { documents.contains($0.0) && $0.1 >= 0.5 }) { return [] }
        return scores.filter { allowed.contains($0.0) && $0.1 >= 0.70 }.prefix(3).map { $0.0 }
    }

    // Put a known short label over a bundled photo, then recover it via OCR.
    static func inspect(_ path: String, overlay: String?) throws -> Scene {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath:path) as CFURL,nil),
              var image = CGImageSourceCreateImageAtIndex(src,0,nil) else { throw CocoaError(.fileReadCorruptFile) }
        if let overlay {
            let w = image.width, h = image.height
            let c = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,bytesPerRow:0,space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue)!
            c.draw(image,in:CGRect(x:0,y:0,width:w,height:h))
            c.setFillColor(gray:1,alpha:1)
            c.fill(CGRect(x:10,y:10,width:112,height:44))
            c.setFillColor(gray:0,alpha:1)
            c.textPosition=CGPoint(x:20,y:22)
            let line=NSAttributedString(string:overlay,attributes:[NSAttributedString.Key(kCTFontAttributeName as String):CTFontCreateWithName("Helvetica" as CFString,30,nil)])
            CTLineDraw(CTLineCreateWithAttributedString(line),c)
            image=c.makeImage()!
            let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath:"test-results/context-lab/" + (path as NSString).lastPathComponent + ".png") as CFURL, "public.png" as CFString,1,nil)!
            CGImageDestinationAddImage(dest,image,nil)
            guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
        }
        let classifier=VNClassifyImageRequest()
        let t=ProcessInfo.processInfo.systemUptime
        try VNImageRequestHandler(cgImage:image,options:[:]).perform([classifier])
        let ms=Int((ProcessInfo.processInfo.systemUptime-t)*1000)
        let labels=filter((classifier.results ?? []).map{($0.identifier,$0.confidence)})
        var words:[String]=[]
        let t2=ProcessInfo.processInfo.systemUptime
        if overlay != nil {
            let request=VNRecognizeTextRequest()
            request.recognitionLanguages=["en-US"]
            request.usesLanguageCorrection=false
            try VNImageRequestHandler(cgImage:image,options:[:]).perform([request])
            words=(request.results ?? []).compactMap{$0.topCandidates(1).first?.string}
        }
        return Scene(labels:labels,ocr:words,classificationMS:ms,ocrMS:Int((ProcessInfo.processInfo.systemUptime-t2)*1000))
    }
}
