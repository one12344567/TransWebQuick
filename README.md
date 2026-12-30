**English** | [简体中文](README.zh-CN.md)

<p align="center">
  <img src="docs/assets/icon.png" width="92" height="92" alt="SpotTrans Icon" />
</p>

<h1 align="center">SpotTrans <sup><code>Beta</code></sup></h1>

<p align="center">
  <strong>Translate any screen region in place — keeping formulas, icons, and layout intact.</strong><br/>
  A pure Swift macOS utility built for 1:1 in-place screenshot translation and instant offline lookup.
</p>

<p align="center">
  <a href="https://github.com/one12344567/TransWebQuick/releases/latest">
    <img src="https://img.shields.io/github/v/release/one12344567/TransWebQuick?label=Download&color=16A34A" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-black?logo=apple" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/Arch-Apple%20Silicon%20%26%20Intel-0A7EA4" alt="Universal" />
  <img src="https://img.shields.io/badge/Swift-Native-F05138?logo=swift&logoColor=white" alt="Pure Swift" />
</p>

<p align="center">
  <a href="https://github.com/one12344567/TransWebQuick/releases/latest"><strong>⬇️ Download Universal macOS App (.dmg)</strong></a>
  &nbsp;·&nbsp;
  <a href="#installation">Installation</a>
  &nbsp;·&nbsp;
  <a href="#build-from-source">Build from Source</a>
</p>

<p align="center">
  <img src="docs/assets/demo-hero-en.gif" width="820" alt="In-place Chinese-to-English region translation keeping diagrams, formulas, and paragraph breaks intact" />
  <br/>
  <sub>Drag with <code>⌘⇧S</code> (or from the menu bar) → instant English overlay in place → hold <code>Space</code> to compare with the Chinese original</sub>
</p>

---

### 1. Keeps Icons, Tables, and Alignment Intact
Comparison cards, flowcharts, rotated labels, and tables stay cleanly aligned in place rendered with CoreText vectors. Click any block to copy.

<p align="center">
  <img src="docs/assets/demo-cards-en.gif" width="820" alt="Chinese-to-English pricing cards and checklist icons aligned in place" />
</p>

### 2. Works Out of the Box, Bring Your Own Model
- **Zero-Friction Controls**: Lives in the top menu bar for one-click capture, or record custom global shortcuts. Works offline with an embedded SQLite dictionary (`~0.03 ms`, Anki export) and on-device translation.
- **Cloud Presets & Custom Gateways**: One-click setup for **DeepSeek, OpenAI, Qwen, and Kimi**, plus custom `Base URL` support for **OpenRouter, SiliconFlow, and local Ollama**.
- **Bounded & Private**: Zero telemetry. API keys, usage counts, and opt-in feedback caches stay strictly local and size-capped.

---

## Installation

1. Download `SpotTrans-*-macOS-universal.dmg` from [Releases](https://github.com/one12344567/TransWebQuick/releases/latest) (Apple Silicon & Intel, **macOS 14.0+**, **macOS 15.2+** recommended for region capture), open the disk image, and drag `SpotTrans.app` into `Applications`.
2. Builds are ad-hoc signed without Apple notarization. If macOS blocks the first launch, click **Open Anyway** in **System Settings → Privacy & Security** (or run `xattr -cr /Applications/SpotTrans.app`).
3. Grant **Screen Recording** (for region capture) and **Accessibility** (for cross-app selection lookup) when prompted.

> **Windows Builds (Early Preview)**: Windows `x64` packages (`setup.exe` / `portable.zip`) are published under the same `v0.7.0` release on [Releases](https://github.com/one12344567/TransWebQuick/releases/latest), **but major Windows development is unfinished (Layout Engine v3 and the redesigned UX have not been ported yet) and the experience is still rough**. macOS is the primary supported platform.

## Build from Source

```sh
# Build and install to /Applications
bash scripts/build-native.sh

# Run unit tests and layout regression checks
cd native && swift run SpotTransChecks
```
