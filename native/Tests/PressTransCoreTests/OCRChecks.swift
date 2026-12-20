import AppKit
import PressTransCore

@MainActor func checkOCR() async throws {
    let bitmap=NSBitmapImageRep(bitmapDataPlanes:nil,pixelsWide:960,pixelsHigh:240,bitsPerSample:8,samplesPerPixel:4,hasAlpha:true,isPlanar:false,colorSpaceName:.deviceRGB,bytesPerRow:0,bitsPerPixel:0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current=NSGraphicsContext(bitmapImageRep:bitmap)
    NSColor.white.setFill();NSRect(x:0,y:0,width:960,height:240).fill()
    let font=NSFont.systemFont(ofSize:36),attributes:[NSAttributedString.Key:Any]=[.font:NSFont.systemFont(ofSize:36),.foregroundColor:NSColor.black]
    ("Higher DM limits" as NSString).draw(at:NSPoint(x:40,y:130),withAttributes:attributes)
    NSGraphicsContext.restoreGraphicsState()
    let image=bitmap.cgImage!
    // A 2x Retina crop on a display to the left of the primary display.
    let region=CGRect(x:-800,y:120,width:480,height:120)
    let offset=("Higher DM " as NSString).size(withAttributes:attributes).width
    let width=("limits" as NSString).size(withAttributes:attributes).width
    let point=CGPoint(x:region.minX+(40+offset+width/2)/2,y:region.minY+(240-130-font.ascender/2)/2)
    let start=Date()
    let result=try await ScreenTextRecognizer.recognize(image:image,region:region,point:point)
    precondition(result.word=="limits", "Wrong OCR target: \(result.word)")
    precondition(result.line.contains("Higher DM limits") && result.rect.contains(point))
    print("OCR raster check passed: limits, exact word bounds, line context, Retina / negative screen origin [\(Int(Date().timeIntervalSince(start)*1000)) ms]")
    do {
        _=try await ScreenTextRecognizer.recognize(image:image,region:region,point:CGPoint(x:-795,y:125))
        preconditionFailure("Blank area must not return a nearby word")
    } catch ScreenTextRecognizer.RecognitionFailure.noText {}
    print("OCR blank-area rejection passed")
    let superseded = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try await ScreenTextRecognizer.recognize(image:image, region:region, point:point)
    }
    do {
        _ = try await superseded.value
        preconditionFailure("Superseded captures must stop before entering Vision")
    } catch is CancellationError {}
    print("Superseded OCR cancellation passed")
    try await checkColumns()
    let strip = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1600, pixelsHigh: 100, bitsPerSample: 8,
                                 samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                 bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: strip)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 1600, height: 100).fill()
    ("Edit" as NSString).draw(at: NSPoint(x: 60, y: 32), withAttributes: attributes)
    NSGraphicsContext.restoreGraphicsState()
    let toolbar = try await RegionTextRecognizer.recognize(image: strip.cgImage!, canvasSize: CGSize(width: 800, height: 50))
    precondition(toolbar.blocks.contains { $0.source.lowercased() == "edit" && !$0.isVertical })
    print("Wide toolbar: horizontal Edit label preserved")
}

@MainActor private func checkColumns() async throws {
    for dark in [false, true] {
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1100, pixelsHigh: 320,
                                      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                      isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        (dark ? NSColor.black : NSColor.white).setFill()
        NSRect(x: 0, y: 0, width: 1100, height: 320).fill()
        let ink = dark ? NSColor.white : NSColor.black
        let words = [("Morning", 40, 235), ("Evening", 725, 235), ("Reading", 40, 172), ("Language", 725, 172)]
        for (word, x, y) in words {
            (word as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: 36), .foregroundColor: ink])
        }
        ("中文  practice  练习" as NSString).draw(at: NSPoint(x: 40, y: 60), withAttributes: [.font: NSFont.systemFont(ofSize: 32), .foregroundColor: ink])
        NSGraphicsContext.restoreGraphicsState()
        let image = bitmap.cgImage!
        let scale: CGFloat = dark ? 1.5 : 2
        let region = CGRect(x: -900, y: -60, width: 1100 / scale, height: 320 / scale)
        for (word, x, y) in words + [("practice", 165, 60)] {
            let point = CGPoint(x: region.minX + CGFloat(x + (word == "practice" ? 0 : 58)) / scale,
                                y: region.maxY - CGFloat(y + 20) / scale)
            let hit = try await ScreenTextRecognizer.recognize(image: image, region: region, point: point)
            precondition(hit.word.lowercased() == word.lowercased(), "OCR mismatch: \(hit.word) for \(word)")
        }
        do {
            _ = try await ScreenTextRecognizer.recognize(image: image, region: region,
                point: CGPoint(x: region.midX, y: region.maxY - 255 / scale))
            preconditionFailure("Gutter matched a word")
        } catch ScreenTextRecognizer.RecognitionFailure.noText {}
        print("OCR: two columns, mixed scripts, adjacent rows, gutter, dark=\(dark), scale=\(scale) passed")
    }
}
