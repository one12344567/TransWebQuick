#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p test-results/region-lab
swift build --package-path native -c release --product SpotTransChecks
bin="$(swift build --package-path native -c release --show-bin-path)"
objects=("$bin/SpotTransCore.o")
if [[ ! -f "${objects[0]}" ]]; then objects=("$bin"/SpotTransCore.build/*.swift.o); fi
swiftc -parse-as-library -O -I "$bin" -I "$bin/Modules" "${objects[@]}" -lsqlite3 fixtures/region-lab/SelectionProbe.swift -o test-results/region-lab/selectionprobe
test-results/region-lab/selectionprobe | tee test-results/region-lab/selection.txt
swiftc -parse-as-library -O -I "$bin" -I "$bin/Modules" "${objects[@]}" -lsqlite3 fixtures/region-lab/sizes.swift -o test-results/region-lab/sizeprobe
test-results/region-lab/sizeprobe | tee test-results/region-lab/sizes.tsv
