[English](README.md) | **简体中文**

# PressTrans

![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)
![Swift Native](https://img.shields.io/badge/Swift-5%20%2F%206-F05138?logo=swift&logoColor=white)
![Offline Dictionary](https://img.shields.io/badge/词典-离线%20SQLite-0A7EA4)
![1:1 Spatial Overlay](https://img.shields.io/badge/区域翻译-1%3A1%20空间排版%20v3-16A34A)

原生超轻量级 macOS 翻译工具，将 **Force Click 触控板重按即时查词** 与 **1:1 空间截图排版翻译（`⌘⇧S`）** 融为一体——纯 Swift 原生构建，无外部运行时依赖。

---

## 核心特性

### 1. Force Click 即时语境查词
- **压感手势识别**：在任意 macOS 应用中重按单词或拖选短语，立即在指针旁弹出轻量浮窗。
- **收藏与复习** — 点查词浮窗里的书签，保存原文、例句和释义。在「收藏夹」选「最近 7 天」，可以隐藏释义自测，也可以将筛选结果导出为 CSV 或 Anki TSV。收藏保存在本机 PressTrans 应用支持目录。
- **内置离线 SQLite 词典**：基于内置 `dictionary.sqlite` 实现 `~0.03 ms` 极速离线查词，支持词形还原、短语匹配与拼写纠错建议，零配置即可使用。
- **语境 AI 消歧**：可选开启流式大模型增强，结合屏幕上下文精准消歧多义词与专业术语。

### 2. 1:1 空间截图排版翻译（v3 引擎）
按下 `⌘⇧S` 框选任意区域（学术论文、架构图、柱状图、三线表或 IDE/UI 列表），在原位渲染高保真译文：

- **任意角度定向几何（Oriented Geometry）**：直接读取 Vision 四角顶点（`0°` 水平、`±90°` 纵轴标签及 `±24°` 倾斜柱状图横轴标签），按真实法线字号采样并旋转擦除底图与译文，彻底消除斜排文字碰撞与字号爆炸。
- **像素级字重层次对齐**：多核并行测量单行与逐词笔画粗细，自动对齐 `heading` / `subheading` / `bold` / `regular` 层级及段内 `**加粗**` 短语。
- **原生 2D 数学公式渲染**：将行内 `$...$` LaTeX 解析为纯 Swift AST（`RegionMathParser`），原生渲染上下堆叠 `\frac` 分式、上下标、希腊字母与重音符号（`\tilde`、`\bar`、`\hat`）；支持对 OCR 乱码公式自动触发局部微裁剪 VLM 纠偏。
- **极简流式线协议（`ID|text`）**：用紧凑的 `ID|text` 行协议替代冗长 JSON 脚手架，Token 消耗降低约 55–70%；密集图表（`> 20` 块）自动双路并发分块请求，配合本地 LRU 翻译缓存实现重复区域毫秒级命中。
- **零 Token 原样保留与 UI 保护**：自动跳过纯数字、百分比、纯公式及代码标识符（`snake_case` / `kebab-case` 命令名），严格保护 UI 列表左侧图标、行悬停底色、双色行内结构、省略号（`...`）截断及学术三线表分隔线。

---

## 系统架构（v3 流水线）

```mermaid
flowchart LR
    A["ScreenCaptureKit / CGImage"] --> B["Vision OCR (四角顶点定位)"]
    B --> C["1200px 并行像素与笔画分析"]
    C --> D["RegionBlockMerger (UI 隔离与公式标记)"]
    D --> E{"纯公式 / 代码标识?"}
    E -- "是 (0 Token 原样保留)" --> H["RegionLayoutSolver"]
    E -- "否" --> F["LRU 缓存与紧凑 ID|text 流式翻译"]
    F --> G["可选局部微裁剪数学 VLM 纠偏"]
    G --> H
    H --> I["SwiftUI 1:1 浮层 (旋转贴片 + 原生 2D 公式)"]
```

- **`PressTransCore`**（`native/Sources/PressTransCore/`）：纯 `Foundation` + `CoreGraphics` + `Vision` + `SQLite3` 核心库（零 `AppKit`/`SwiftUI` 耦合），承载排版 IR（`RegionLayoutProtocol`）、数学 AST（`RegionMathParser`）、像素与笔画分析（`RegionTextRecognizer`）、紧凑协议编解码（`RegionTranslationCodec`）及 LRU 缓存（`RegionTranslationCache`）。
- **`PressTrans`**（`native/Sources/PressTrans/`）：原生 `AppKit` + `SwiftUI` 菜单栏应用、Force Touch 压感监听与 1:1 区域截图浮层渲染器（`RegionOverlayView`、`RegionMathView`）。

---

## 快速开始

### 环境要求
- macOS 14.0+（`ScreenCaptureKit` 区域截图建议 macOS 15.2+）
- Xcode Command Line Tools（`swift`、`codesign`）

### 构建与运行
```sh
bash scripts/build-native.sh
open native/build/PressTrans.app
```

### 运行单元测试与回归校验
```sh
swift build --package-path native --disable-sandbox --cache-path "$PWD/native/.build/cache" -c release --product PressTransChecks
PRESSTRANS_DICTIONARY="$PWD/native/Resources/dictionary.sqlite" native/.build/release/PressTransChecks
```

### 权限与快捷键
- **辅助功能权限**：用于跨应用 Force Click 与选区上下文提取。
- **屏幕录制权限**：用于 `⌘⇧S` 区域截图与本地 OCR 识别。
- **`⌘⇧S`**：启动 1:1 空间截图翻译（`Space` 切换原图对照；点击任意译文块复制纯净 Unicode 文本；`Esc` 关闭）。

---

## 服务配置与隐私
- API 密钥仅保存在本地 `~/Library/Application Support/PressTrans/provider.json`，仅请求用户配置的 OpenAI 兼容接口（支持 DeepSeek、OpenAI、阿里云百炼、Moonshot / Kimi 或自定义端点）。
- 零遥测、零统计上报；离线词典查词完全在本地运行。

---

## 跨平台规划
- **Windows（x86 / x64）原生移植**：`PressTransCore` 已将版本化空间 IR、数学公式 AST 与紧凑 `ID|text` 协议与 `AppKit`/`SwiftUI` 完全解耦，后续 Windows 端将采用 `Windows.Media.Ocr` + Direct2D/DirectWrite（或 Skia）对接同一套协议与排版语义。

---

## 旧版 Safari 网页实验原型
早期 Safari 网页版原型保留于 `src/`、`tests/` 与 `docs/acceptance.md` 供参考。
