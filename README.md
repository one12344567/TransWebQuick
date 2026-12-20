**English** | [简体中文](README.zh-CN.md)

# PressTrans

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Swift Native](https://img.shields.io/badge/Swift-5%20%2F%206-F05138?logo=swift&logoColor=white)
![Offline Dictionary](https://img.shields.io/badge/Dictionary-Offline%20SQLite-0A7EA4)
![1:1 Spatial Overlay](https://img.shields.io/badge/Region%20OCR-1%3A1%20Spatial%20v3-16A34A)

A native, ultra-lightweight macOS translation utility combining **Force Click instant contextual word lookup** with **1:1 Spatial Screenshot Translation (`⌘⇧S`)** — built in pure Swift without external runtime dependencies.

---

## Key Features

### 1. Force Click Instant Lookup
- **Force Touch / Pressure Detection**: Deep-press any word or selected phrase across macOS apps to trigger an anchored, non-intrusive floating definition card.
- **Favorites** — Click the bookmark in a lookup to save a word, phrase, or sentence with its example and answer. Open Favorites, choose Last 7 days, then hide answers to practice or export the filtered list to CSV or Anki TSV. Entries stay in the local PressTrans application support folder.
- **Built-in Offline SQLite Dictionary**: Instant `~0.03 ms` lookup powered by an embedded SQLite dictionary (`dictionary.sqlite`) with lemmatization, phrase matching, and fuzzy spelling suggestions — works with zero API configuration.
- **Contextual AI Disambiguation**: Optional streaming LLM enhancement disambiguates technical terms and polysemous words using surrounding screen context.

### 2. 1:1 Spatial Screenshot Translation (v3 Engine)
Press `⌘⇧S` and drag across any region — academic papers, architecture diagrams, bar charts, tables, or IDE/UI lists — to translate in-place while preserving visual hierarchy:

- **Arbitrary-Angle Oriented Geometry**: Extracts Vision 4-corner quads (`0°`, `±90°` vertical chart axes, and tilted axis labels such as `±24°`) to render rotated background patches and rotated translations without bounding-box inflation.
- **Pixel-Level Font Weight Hierarchy**: Measures per-word stroke thickness in parallel across CPU cores to preserve `heading` / `subheading` / `bold` / `regular` hierarchy and inline `**bold**` spans.
- **Native 2D Math Formula Rendering**: Parses inline `$...$` LaTeX into a pure Swift AST (`RegionMathParser`) and renders stacked `\frac` fractions, subscripts/superscripts, Greek letters, and accents (`\tilde`, `\bar`, `\hat`) natively in SwiftUI — with optional micro-crop VLM refinement for OCR-garbled equations.
- **Ultra-Compact Streaming Protocol (`ID|text`)**: Replaces verbose JSON scaffolding with a minimal line-oriented wire protocol, cutting token usage by ~55–70% and halving wall-clock latency via 2-way concurrent chunking on dense diagrams (`> 20` blocks) plus a bounded LRU translation cache.
- **Zero-Token Preservation & UI Protection**: Automatically skips pure numbers, percentages, pure equations, and code identifiers (`snake_case` / `kebab-case` UI slugs), while strictly isolating UI list icons, hover highlights, 2-tone rows, truncation ellipses (`...`), and booktabs table rules.

---

## Architecture (v3 Pipeline)

```mermaid
flowchart LR
    A["ScreenCaptureKit / CGImage"] --> B["Vision OCR (4-Corner Quads)"]
    B --> C["Parallel 1200px Pixel & Stroke Analyzer"]
    C --> D["RegionBlockMerger (UI Barriers & Math Tagging)"]
    D --> E{"Pure Math / Code Slug?"}
    E -- "Yes (0 tokens)" --> H["RegionLayoutSolver"]
    E -- "No" --> F["LRU Cache & Compact ID|text Stream"]
    F --> G["Optional Micro-Crop Math VLM"]
    G --> H
    H --> I["SwiftUI 1:1 Overlay (Oriented Patches + 2D Math)"]
```

- **`PressTransCore`** (`native/Sources/PressTransCore/`): Pure `Foundation` + `CoreGraphics` + `Vision` + `SQLite3` library (zero `AppKit`/`SwiftUI` coupling) owning the IR (`RegionLayoutProtocol`), math AST (`RegionMathParser`), pixel/stroke analyzer (`RegionTextRecognizer`), compact wire codec (`RegionTranslationCodec`), and LRU cache (`RegionTranslationCache`).
- **`PressTrans`** (`native/Sources/PressTrans/`): Native `AppKit` + `SwiftUI` menu-bar app, Force Touch gesture monitor, 1:1 region capture & overlay renderer (`RegionOverlayView`, `RegionMathView`).

---

## Quick Start

### Requirements
- macOS 14.0+ (ScreenCaptureKit region capture optimized for macOS 15.2+)
- Xcode Command Line Tools (`swift`, `codesign`)

### Build & Run
```sh
bash scripts/build-native.sh
open native/build/PressTrans.app
```

### Run Unit & Regression Checks
```sh
swift build --package-path native --disable-sandbox --cache-path "$PWD/native/.build/cache" -c release --product PressTransChecks
PRESSTRANS_DICTIONARY="$PWD/native/Resources/dictionary.sqlite" native/.build/release/PressTransChecks
```

### Permissions & Shortcuts
- **Accessibility**: Required for Force Click / selected-text lookup across applications.
- **Screen Recording**: Required for `⌘⇧S` region capture and OCR.
- **`⌘⇧S`**: Start 1:1 spatial screenshot translation (`Space` toggles original/translation comparison; click any block to copy clean Unicode text; `Esc` closes).

---

## Provider Configuration & Privacy
- API keys are stored locally in `~/Library/Application Support/PressTrans/provider.json` and never transmitted anywhere except your configured OpenAI-compatible endpoint (DeepSeek, OpenAI, Alibaba Cloud, Moonshot/Kimi, or custom endpoints).
- Zero telemetry or analytics. Offline dictionary lookup works completely offline.

---

## Roadmap
- **Windows (x86 / x64) Native Port**: Because `PressTransCore` cleanly decouples the versioned spatial IR, math AST, and compact `ID|text` protocol from `AppKit`/`SwiftUI`, the Windows port will pair `Windows.Media.Ocr` + Direct2D/DirectWrite (or Skia) with the exact same wire protocol and layout semantics.

---

## Legacy Safari Web Prototype
The original Safari reading-lab prototype remains in `src/`, `tests/`, and `docs/acceptance.md` for reference.
