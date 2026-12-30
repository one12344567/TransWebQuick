#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
root="$(cd ../.. && pwd)"

engines="v1,v2"
dataset="$root/fixtures/visual-suite"
out_root="$root/test-results/eval"
cache_file="$root/fixtures/eval/cache/translations.json"
cjk_scale=""
v3_fallback=""
skip_eval=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --engines) engines="$2"; shift 2 ;;
    --dataset) dataset="$2"; shift 2 ;;
    --out) out_root="$2"; shift 2 ;;
    --cjk-scale) cjk_scale="$2"; shift 2 ;;
    --v3-fallback) v3_fallback="$2"; shift 2 ;;
    --skip-eval) skip_eval=1; shift ;;
    *) echo "Unknown arg: $1" >&2; exit 1 ;;
  esac
done

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT

cp "$root/native/Package.swift" "$scratch/"
cp -R "$root/native/Sources" "$scratch/"
ln -s "$root/native/Tests" "$scratch/Tests"
app="$scratch/Sources/SpotTrans"
sed -i '' 's/@main struct SpotTransApp/@MainActor struct SpotTransApp/' "$app/App.swift"
cp "$root/fixtures/eval/EngineRunner.swift" "$app/"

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

echo "[eval] Building EngineRunner..."
swift build --package-path "$scratch" --build-system native -c release --product SpotTrans
runner="$(swift build --package-path "$scratch" --build-system native -c release --show-bin-path)/SpotTrans"

echo "[eval] Building standalone Evaluate (zero SpotTransCore)..."
eval_bin="$scratch/Evaluate"
swiftc -O "$root/fixtures/eval/Evaluate.swift" -o "$eval_bin"

cd "$root"
IFS=',' read -ra eng_arr <<< "$engines"
for eng in "${eng_arr[@]}"; do
  eng_out="$out_root/$eng"
  mkdir -p "$eng_out"
  echo "[eval] Running engine=$eng on $dataset..."
  extra_args=()
  if [[ -n "$cjk_scale" ]]; then extra_args+=(--cjk-scale "$cjk_scale"); fi
  if [[ -n "$v3_fallback" ]]; then extra_args+=(--v3-fallback "$v3_fallback"); fi
  "$runner" --engine "$eng" --dataset "$dataset" --out "$eng_out" --cache "$cache_file" ${extra_args[@]+"${extra_args[@]}"}
  if [[ "$skip_eval" -eq 0 ]]; then
    echo "[eval] Evaluating engine=$eng..."
    "$eval_bin" --engine "$eng" --dataset "$dataset" --dir "$eng_out"
  fi
done

if [[ "$skip_eval" -eq 0 ]]; then
  node "$root/fixtures/eval/generate_gallery.mjs" --dataset "$dataset" --out "$out_root" --engines "$engines"
fi
