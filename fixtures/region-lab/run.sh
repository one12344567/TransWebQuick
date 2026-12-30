#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/test-results/region-lab"
mkdir -p "$out"
# Use a scratch application target. Expose only the test input and offscreen canvas.
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cp "$root/native/Package.swift" "$scratch/"
cp -R "$root/native/Sources" "$scratch/"
ln -s "$root/native/Tests" "$scratch/Tests"
app="$scratch/Sources/SpotTrans"
sed -i '' 's/@main struct SpotTransApp/@MainActor struct SpotTransApp/' "$app/App.swift"
cp Probe.swift "$app/"
cat >> "$app/Region/RegionSessionStore.swift" <<'SWIFT'

extension RegionSessionStore {
    func inject(_ image: CGImage, _ doc: RegionTranslationDocument) {
        capturedImage = image
        surfaceMode = .inPlace
        opaqueInPlaceBackdrop = true
        document = doc
        translatedBlockIDs = Set(doc.blocks.map(\.id))
        phase = .ready
    }
}
SWIFT
cat >> "$app/Region/RegionOverlayView.swift" <<'SWIFT'

@MainActor func raster(_ store: RegionSessionStore, scale: CGFloat) -> CGImage? {
    let targetSize = store.activeCanvasSize
    let canvas = RegionCanvasView(store: store, canvasSize: targetSize, onRequestPermission: {})
    let renderer = ImageRenderer(content: canvas.environment(\.displayScale, scale).environment(\.colorScheme, .light))
    renderer.scale = scale
    return renderer.cgImage
}
SWIFT
swift build --package-path "$scratch" --build-system native -c release --product SpotTrans
probe="$(swift build --package-path "$scratch" --build-system native -c release --show-bin-path)/SpotTrans"
"$probe" suite "$out"
: > "$out/time.jsonl"
for ((i=1;i<=${PAIRS:-12};i++)); do
    if ((i%2)); then modes="cold warm"; else modes="warm cold"; fi
    for mode in $modes; do
        "$probe" "$mode" "$out" >> "$out/time.jsonl"
    done
done

if command -v node >/dev/null 2>&1; then
    node score.mjs "$out"
    node compare.mjs "$out"
else
    echo "[region-lab] node not found; running built-in CoreGraphics + Python scorer"
    cat > "$scratch/DiffHelper.swift" <<'SWIFT'
import AppKit
import CoreGraphics
import Foundation

func loadRGBA(_ path: String) -> (w: Int, h: Int, px: [UInt8])? {
    let url = URL(fileURLWithPath: path)
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
          let im = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
    let w = im.width, h = im.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
    let ok = px.withUnsafeMutableBytes { ptr -> Bool in
        guard let ctx = CGContext(data: ptr.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space, bitmapInfo: info) else { return false }
        ctx.draw(im, in: CGRect(x: 0, y: 0, width: w, height: h))
        return true
    }
    return ok ? (w, h, px) : nil
}

let args = CommandLine.arguments
guard args.count == 7,
      let mask = loadRGBA(args[1]),
      let src = loadRGBA(args[2]),
      let dst = loadRGBA(args[3]),
      let expectedW = Int(args[5]),
      let expectedH = Int(args[6]) else {
    fputs("invalid args or image load\n", stderr)
    exit(2)
}
guard mask.w == expectedW, mask.h == expectedH,
      src.w == expectedW, src.h == expectedH,
      dst.w == expectedW, dst.h == expectedH else {
    fputs("scale mismatch: mask=\(mask.w)x\(mask.h) src=\(src.w)x\(src.h) dst=\(dst.w)x\(dst.h) expected=\(expectedW)x\(expectedH)\n", stderr)
    exit(3)
}

let w = expectedW, h = expectedH
var heat = [UInt8](repeating: 0, count: w * h * 4)
var protectedPx = 0
var changedPx = 0
for i in stride(from: 0, to: w * h * 4, by: 4) {
    if mask.px[i] < 200 { continue }
    protectedPx += 1
    let dr = abs(Int(src.px[i]) - Int(dst.px[i]))
    let dg = abs(Int(src.px[i + 1]) - Int(dst.px[i + 1]))
    let db = abs(Int(src.px[i + 2]) - Int(dst.px[i + 2]))
    if max(dr, max(dg, db)) > 24 {
        changedPx += 1
        heat[i] = 255; heat[i + 1] = 0; heat[i + 2] = 56; heat[i + 3] = 255
    }
}
let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
let info = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
if let provider = CGDataProvider(data: Data(heat) as CFData),
   let cg = CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent),
   let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
    try png.write(to: URL(fileURLWithPath: args[4]))
}
print("{\"protectedPx\":\(protectedPx),\"changedPx\":\(changedPx)}")
SWIFT
    swiftc -O "$scratch/DiffHelper.swift" -o "$scratch/diffhelper"
    python3 - "$out" "$scratch/diffhelper" <<'PY'
import json, math, os, re, subprocess, sys

out = os.path.abspath(sys.argv[1])
diff_bin = sys.argv[2]

def load_json(p):
    with open(p, 'r', encoding='utf-8') as f:
        return json.load(f)

def save_json(p, obj):
    with open(p, 'w', encoding='utf-8') as f:
        json.dump(obj, f, indent=2)
        f.write('\n')

def median(arr):
    s = sorted(arr)
    assert s and all(math.isfinite(x) for x in s)
    mid_lo = s[(len(s) - 1) // 2]
    mid_hi = s[len(s) // 2]
    return round((mid_lo + mid_hi) / 2.0, 2)

scenes = [s for s in load_json('assets/truth.json') if s['id'] != 'seed']
with open(os.path.join(out, 'time.jsonl'), 'r', encoding='utf-8') as f:
    runs = [json.loads(line) for line in f if line.strip()]

timings = {}
for mode in ('cold', 'warm'):
    grp = [r for r in runs if r['mode'] == mode]
    timings[mode] = {
        'n': len(grp),
        'prep': median([r['prep'] for r in grp]),
        'first': median([r['ms'][0] for r in grp]),
        'repeat': median([x for r in grp for x in r['ms'][1:]]),
        'total': median([r['ms'][0] + r['prep'] for r in grp]),
        'max': max(r['ms'][0] for r in grp),
    }
assert timings['cold']['n'] == timings['warm']['n']
print("Timings:", json.dumps(timings, indent=2))

def norm(v):
    return re.sub(r'\s+', ' ', v.replace('**', '').strip())

report = []
for scene in scenes:
    sid = scene['id']
    scale = scene['scale']
    width = scene['width']
    height = scene['height']
    labels = scene['labels']
    doc = load_json(os.path.join(out, f"{sid}.json"))
    meta = load_json(os.path.join(out, f"{sid}-meta.json"))
    blocks = doc['blocks']
    assert len({b['id'] for b in blocks}) == len(blocks)

    res = subprocess.check_output([
        diff_bin,
        f"assets/{sid}-mask.png",
        os.path.join(out, f"{sid}-original.png"),
        os.path.join(out, f"{sid}-overlay.png"),
        os.path.join(out, f"{sid}-diff.png"),
        str(int(width * scale)),
        str(int(height * scale)),
    ], text=True)
    diff = json.loads(res.strip())
    assert diff['protectedPx'] > 0

    used = set()
    errors = []
    details = []
    for label in labels:
        point = [(label['quad'][0][k] + label['quad'][2][k]) / 2.0 for k in (0, 1)]
        best = None
        dist = float('inf')
        for b in blocks:
            if b['id'] in used or norm(b['source']) != norm(label['src']):
                continue
            q = b['box']
            d = math.hypot((q['x'] + q['w'] / 2.0) * width / 1000.0 - point[0],
                           (q['y'] + q['h'] / 2.0) * height / 1000.0 - point[1])
            if d <= max(label['size'], 12) and d < dist:
                dist = d
                best = b
        if best is None:
            details.append({'id': label['id'], 'match': None})
        else:
            used.add(best['id'])
            px = round(dist * scale, 2)
            errors.append(px)
            details.append({
                'id': label['id'],
                'match': best['id'],
                'centerPx': px,
                'angle': best.get('angleDeg', 0),
                'deltaDeg': round(abs(best.get('angleDeg', 0) - label['angle']), 2),
            })

    row = {
        'id': sid,
        'labels': len(labels),
        'blocks': len(blocks),
        'exact': len(used),
        'centerMedianPx': median(errors) if errors else None,
        **meta,
        **diff,
    }
    report.append(row)
    save_json(os.path.join(out, f"{sid}-matches.json"), details)
    if sid == 'empty':
        assert len(blocks) == 0, 'empty negative case hallucinated text'

save_json(os.path.join(out, 'summary.json'), {'timings': timings, 'report': report})

print("\nScene Summary:")
for r in report:
    print(f"  {r['id']:8s} labels={r['labels']:3d} blocks={r['blocks']:3d} exact={r['exact']:3d} subst={r['substituted']:3d} protPx={r['protectedPx']:6d} chgPx={r['changedPx']:5d} clean={r['clean']} recMs={r['recognizeMs']:.1f}")

# Compare against checked-in baseline/summary.json
golden = load_json('baseline/summary.json')
checks = []
print("\nComparison vs checked-in baseline:")
for s in scenes:
    sid = s['id']
    x = next(r for r in golden['report'] if r['id'] == sid)
    y = next(r for r in report if r['id'] == sid)
    before = load_json(f"baseline/{sid}-matches.json")
    after = load_json(os.path.join(out, f"{sid}-matches.json"))
    lost = [m['id'] for m, a in zip(before, after) if m.get('match') and not a.get('match')]
    print(f"  {sid:8s} dExact={y['exact']-x['exact']:+3d} dSubst={y['substituted']-x['substituted']:+3d} dChgPx={y['changedPx']-x['changedPx']:+6d} lost={len(lost)}")
    if sid == 'angles':
        axes = [a for a, l in zip(after, s['labels']) if l.get('kind') == 'axis']
        checks.append(('12 independent axis labels within 2 degrees', len(axes) == 12 and all(m.get('match') and m['deltaDeg'] <= 2 for m in axes)))
    if sid in ('clean', 'rules'):
        checks.append((f"{sid} separators intact", y['changedPx'] == 0 and not y['clean']))
    if sid == 'map':
        checks.append(('map protected pixels intact', y['changedPx'] == 0))
    if sid == 'empty':
        checks.append(('no text on empty image', y['blocks'] == 0))

for label, ok in checks:
    print('PASS' if ok else 'OPEN', label)
for k in ('cold', 'warm'):
    print(f"{k} first median ms: {golden['timings'][k]['first']} -> {timings[k]['first']}")
PY
fi
