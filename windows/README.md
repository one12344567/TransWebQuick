# SpotTrans Windows (Rust) — Early Preview

> **Note**: Windows is synced to unified version `0.7.0` as an early preview. Major development (Layout Engine v3 and redesigned settings UX parity with macOS) is not finished yet and the experience is still rough.

Native Windows port of SpotTrans, built in Rust across five workspace crates under `windows/`.

## Workspace Architecture

- `crates/presstrans-core`: Pure cross-platform core (SQLite offline dictionary, SSE stream parser, token usage ledger, layout placement, spring motion, glyph highlight rasterizer, v3 region layout protocol, solver, color sampler, inline LaTeX math parser, SoM renderer).
- `crates/presstrans-platform`: Win32 Per-Monitor V2 DPI, `IUIAutomation` non-destructive text capture, `Windows.Media.Ocr` pointer & full-region OCR, GDI screen capture, low-level mouse trigger & dismissal hooks, global hotkeys, system tray icon, JSON settings, and user-ACL credentials store (`%LOCALAPPDATA%\PressTrans\provider.json`).
- `crates/presstrans-render`: Direct2D & DirectWrite layered overlays (`LookupPanelWindow`, `WordHighlightWindow`, multi-monitor `RegionSelectionController`, and 1:1 `RegionOverlayWindow` with rotated erase patches and native 2D math rendering).
- `crates/presstrans-settings-ui`: On-demand 5-tab WebView2 (`wry`) settings UI (Style A Glass Sidebar / Style B Paper Tabs, live demos, usage ledger, API provider editor, and manual lookup modal) that releases its WebView completely on close.
- `crates/presstrans-app`: Coordinator executable (`presstrans-app.exe`) tying tray, hotkeys, capture, translation, and overlays together.

## Default Shortcuts & Triggers

| Action | Default |
|---|---|
| Look Up Selection | `Alt + Shift + T` |
| Look Up Under Pointer | `Alt + Shift + P` (or Middle Click / customizable in Settings) |
| Translate Region (1:1) | `Ctrl + Shift + S` |
| Region Compare / Close | `Space` / `Esc` |

## Prerequisites & Build

- Windows 10/11 (WebView2 runtime preinstalled on Windows 11; English/Chinese WinRT OCR language pack as needed)
- Rust toolchain (`stable-x86_64-pc-windows-msvc`) + Visual Studio Build Tools (MSVC + Windows 11 SDK)
- Python 3 (optional, for generating `dictionary.sqlite` via `scripts/build-dictionary.py`)

```powershell
# Run workspace tests (add -Release to compile release binary)
powershell -ExecutionPolicy Bypass -File scripts\build-windows.ps1 -SkipDictionary
```

Or run Cargo directly from the repository root:

```powershell
cargo test --workspace --manifest-path windows\Cargo.toml
cargo build --workspace --release --manifest-path windows\Cargo.toml
```

### Quick UI Launch Flags

- `--demo` — Preview the floating lookup bubble immediately
- `--region-demo` — Preview the 1:1 region translation overlay
- `--settings` — Open the 5-tab Settings window directly

## Packaging & Release

```powershell
# Build release binary + portable ZIP (+ Inno Setup installer if ISCC.exe is installed) + SHA256SUMS.txt
powershell -ExecutionPolicy Bypass -File scripts\package-windows.ps1 -SkipDictionary
```

- Output artifacts are placed in `dist/`:
  - `SpotTrans-v<version>-win-x64-portable.zip`
  - `SpotTrans-v<version>-win-x64-setup.exe` (when Inno Setup 6 is installed)
  - `SHA256SUMS.txt`
- Automated GitHub Releases: push a `v*` tag (`git tag v0.7.0 && git push origin v0.7.0`) to trigger `.github/workflows/release.yml`.
