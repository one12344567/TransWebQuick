[English](README.md) | **简体中文**

<p align="center">
  <img src="docs/assets/icon.png" width="92" height="92" alt="SpotTrans Icon" />
</p>

<h1 align="center">SpotTrans <sup><code>Beta</code></sup></h1>

<p align="center">
  <strong>框选屏幕任意区域，译文直接长在原图上——公式不碎、排版不塌、图标不丢。</strong><br/>
  纯 Swift 原生 macOS 翻译工具，专注 1:1 截图原位还原，兼顾离线查词。
</p>

<p align="center">
  <a href="https://github.com/one12344567/TransWebQuick/releases/latest">
    <img src="https://img.shields.io/github/v/release/one12344567/TransWebQuick?label=%E4%B8%8B%E8%BD%BD%E6%9C%80%E6%96%B0%E7%89%88&color=16A34A" alt="Latest Release" />
  </a>
  <img src="https://img.shields.io/badge/macOS-14.0%2B-black?logo=apple" alt="macOS 14+" />
  <img src="https://img.shields.io/badge/%E6%9E%B6%E6%9E%84-Apple%20Silicon%20%26%20Intel-0A7EA4" alt="Universal" />
  <img src="https://img.shields.io/badge/Swift-%E5%8E%9F%E7%94%9F-F05138?logo=swift&logoColor=white" alt="Pure Swift" />
</p>

<p align="center">
  <a href="https://github.com/one12344567/TransWebQuick/releases/latest"><strong>⬇️ 下载 macOS 通用版 (.dmg)</strong></a>
  &nbsp;·&nbsp;
  <a href="#安装与权限">安装与权限</a>
  &nbsp;·&nbsp;
  <a href="#从源码构建">从源码构建</a>
</p>

<p align="center">
  <img src="docs/assets/demo-hero-zh.gif" width="820" alt="原位框选翻译演示：流程图、分式公式与自然段完整保留，按空格秒切原图对照" />
  <br/>
  <sub><code>⌘⇧S</code> 框选（或点顶部状态栏）→ 原位矢量重排 → 按住 <code>Space</code> 秒切原图对照</sub>
</p>

---

### 1. 不遮挡图标、不打散排版
对比卡、流程图、斜排图表与双栏表格全部原地矢量重排，前置图标与价格/代码原封不动，点击任意译文块即可复制。

<p align="center">
  <img src="docs/assets/demo-cards-zh.gif" width="820" alt="订阅对比卡与前置图标原位对齐演示" />
</p>

### 2. 装好即用，也可自由接大模型
- **零门槛**：默认驻留顶部状态栏，点一下就能框选；全部快捷键支持点击录制。不配 API Key 也能使用内置离线词典（`0.03 ms` 查词，支持导出 Anki）与本机翻译。
- **云端预设**：内置 **DeepSeek、通义千问、Kimi、OpenAI** 一键配置，也支持 **OpenRouter、SiliconFlow、Ollama** 等任意兼容网关。
- **干净克制**：零遥测上报；密钥、用量与可选异常反馈仅存本机并严格限制空间上限。

---

## 安装与权限

1. 在 [Releases](https://github.com/one12344567/TransWebQuick/releases/latest) 下载 `SpotTrans-*-macOS-universal.dmg`（支持 Apple Silicon 与 Intel，要求 **macOS 14.0+**，框选建议 **macOS 15.2+**），打开镜像将 `SpotTrans.app` 拖入 `Applications`。
2. 当前安装包暂未购买 Apple 公证，首次打开若被拦截，在 **系统设置 → 隐私与安全性** 点击 **仍要打开**（或执行 `xattr -cr /Applications/SpotTrans.app`）。
3. 按界面提示开启 **屏幕录制**（框选识别）与 **辅助功能**（跨应用取词）权限即可使用。

> **关于 Windows 版（早期预览）**：[Releases](https://github.com/one12344567/TransWebQuick/releases/latest) 中已统一提供 `v0.7.0` 的 Windows `x64` 安装包（`setup.exe` / `portable.zip`），但 **Windows 端尚未完成核心开发（V3 版面还原引擎与新版设置交互均未移植），目前整体体验较为粗糙**，日常主力使用建议选择 macOS 版。

## 从源码构建

```sh
# 编译并安装到 /Applications
bash scripts/build-native.sh

# 运行核心单元测试与版面回归套件
cd native && swift run SpotTransChecks
```
