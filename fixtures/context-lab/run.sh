#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mode="${1:-local}"
case "$mode" in local|deepseek|apple) ;; *) echo 'Usage: run.sh [local|deepseek|apple]' >&2; exit 2;; esac
out=test-results/context-lab
mkdir -p "$out"
data=$(uv run --with scikit-image==0.26.0 python -c 'import pathlib,skimage;print(pathlib.Path(skimage.__file__).parent/"data")')
swift build --package-path native -c release --product SpotTransChecks
bin=$(swift build --package-path native -c release --show-bin-path)
objects=("$bin/SpotTransCore.o")
if [[ ! -f "${objects[0]}" ]]; then objects=("$bin"/SpotTransCore.build/*.swift.o); fi
swiftc -parse-as-library -O -I "$bin" -I "$bin/Modules" "${objects[@]}" -lsqlite3 fixtures/context-lab/*.swift -o "$out/probe"
"$out/probe" "$mode" "$data" | tee "$out/$mode.jsonl"
