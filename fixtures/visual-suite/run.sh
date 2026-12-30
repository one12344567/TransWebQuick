#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"
out="$root/test-results/visual-suite"
mkdir -p "$out"

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
cp "$root/native/Package.swift" "$scratch/"
cp -R "$root/native/Sources" "$scratch/"
ln -s "$root/native/Tests" "$scratch/Tests"
app="$scratch/Sources/SpotTrans"
sed -i '' 's/@main struct SpotTransApp/@MainActor struct SpotTransApp/' "$app/App.swift"
cp SuiteProbe.swift "$app/"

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
cd "$root"
"$probe" "$out"
