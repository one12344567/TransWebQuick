import Foundation
import SpotTransCore
#if canImport(FoundationModels)
import FoundationModels
#endif

func log(_ object:[String:Any]) {
    print(String(decoding:try! JSONSerialization.data(withJSONObject:object,options:[.sortedKeys]),as:UTF8.self))
}
@main enum Lab {
    static func run() async throws {
        let mode=CommandLine.arguments[1], data=CommandLine.arguments[2]+"/"
        var provider:(any TextProvider)?
        if mode=="apple" {
            #if canImport(FoundationModels)
            if #available(macOS 26.0,*) {
                log(["availability":String(describing:SystemLanguageModel.default.availability)])
                if SystemLanguageModel.default.isAvailable {provider=AppleLocal()}
            }
            #endif
            guard provider != nil else {log(["skipped":"Apple model unavailable"]);return}
        } else if mode=="deepseek" {
            let deep=try DeepSeek()
            provider=deep
            log(["model":deep.model,"instructions":instructions])
        }
        var cases:[(String,Evidence)]=[]
        let photos=[("coffee.png","plate"),("motorcycle_left.png","plate"),("rocket.jpg","stage"),("camera.png","shot"),("chelsea.png","coat")]
        var missing:[String]=[]
        for (file,word) in photos {
            let s=try Scene.inspect(data+file,overlay:word)
            // Only send the exact benchmark word. Never include other OCR results or paths.
            let match=s.ocr.first{$0==word}
            log(["file":file,"target":word,"matched":match != nil,"labels":s.labels,"classifyMS":s.classificationMS,"ocrMS":s.ocrMS])
            guard let match else {missing.append(file);continue}
            if !cases.contains(where:{$0.1.selectedText==word}) {cases.append(("blind-"+word,Evidence(selectedText:match)))}
            cases.append((file,Evidence(selectedText:match,sceneLabels:s.labels)))
        }
        for file in ["operator.png","assets/angles.png","assets/editor.png"] {
            let s=try Scene.inspect("fixtures/region-lab/"+file,overlay:nil)
            log(["file":file,"labels":s.labels,"classifyMS":s.classificationMS])
            guard s.labels.isEmpty else {throw Failure.invariant("document classified as photo")}
        }
        guard missing.isEmpty else {throw Failure.ocr(missing.joined(separator:","))}
        let bank="🧭 The bank approved the mortgage. "+String(repeating:"… ",count:200)+"They landed on the river bank after crossing the stream."
        let a=Evidence.selected("bank",in:bank,range:(bank as NSString).range(of:"bank"))
        let b=Evidence.selected("bank",in:bank,range:(bank as NSString).range(of:"bank",options:.backwards))
        guard a.before.contains("🧭"),a.after.contains("mortgage"),!b.after.contains("mortgage"),b.before.contains("river"),
              Evidence.selected("bank",in:bank,range:NSRange(location:0,length:4)) == Evidence(selectedText:"bank"),
              Evidence.selected("bank",in:bank,range:nil) == Evidence(selectedText:"bank"),
              Scene.filter([("people",1),("cat",0.4),("unknown",1)]).isEmpty else { throw Failure.invariant("offset/filter") }
        cases += [
            ("bank-credit",a),("bank-river",b),
            ("operator",Evidence(selectedText:"grid sample",before:"3D detector: warp features using ",after:" at the projected BEV coordinates.")),
            ("layout",Evidence(selectedText:"grid sample",before:"In the typography handbook, compare this ",after:" with the other example page layouts.")),
            ("conflict",Evidence(selectedText:"stage",before:"The actors took a bow on the ",after:" after the play.",sceneLabels:["rocket"])),
            ("phrase",Evidence(selectedText:"a frozen object detector",before:"Back-propagate through ",after:" to update only the upstream layer.")),
            ("paragraph",Evidence(selectedText:"Do not update the detector.\n\nKeep grid_sample enabled even when the error falls below 0.05."))]
        var cache:[Evidence:String]=[:]
        for (name,e) in cases {cache[e]=name}
        guard cache.count==cases.count,cache[b]=="bank-river",cache[a]=="bank-credit" else {throw Failure.invariant("evidence collision")}
        log(["cases":cases.count,"checks":"passed"])
        for (id,e) in cases {
            var row:[String:Any]=["id":id,"input":try JSONSerialization.jsonObject(with:Data(e.json.utf8))]
            if let provider {
                let start=ProcessInfo.processInfo.systemUptime
                func elapsed()->Int { Int((ProcessInfo.processInfo.systemUptime-start)*1000) }
                var frames:[[Any]]=[],last=""
                let r=try await provider.stream(e) { text in
                    if text != last && !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
                        frames.append([elapsed(),text]);last=text
                    }
                }
                row["totalMS"]=elapsed()
                row["frames"]=frames
                row["answer"]=r.answer
                if let t=r.tokens {row["inputTokens"]=t.input;row["outputTokens"]=t.output}
            }
            log(row)
        }
    }
    static func main() async {
        do {try await run()} catch {log(["error":String(describing:error)]);exit(1)}
    }
}
