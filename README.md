# iDockOut

[![Build iDockOut dylib](https://github.com/lyh1980/iDockOut/actions/workflows/build.yml/badge.svg)](https://github.com/lyh1980/iDockOut/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

[English](#english) | [中文](#中文)

---

## English

**iDockOut** is a lightweight, zero-dependency iOS dynamic library (`.dylib`) that brings a console-like **Dock Mode** to sideloaded iOS games and ports (such as `d2r-mobile`, `OpenWar3`, and emulators).

When connected to an external monitor via USB-C / HDMI, `iDockOut` automatically migrates the game's Metal or OpenGL ES rendering layer to a dedicated **16:9** external display window while turning the iPhone's OLED main screen pure black to save battery and prevent burn-in.

### Features
- **Zero Dependencies**: Built purely with Objective-C Runtime, `UIKit`, and `QuartzCore`. No jailbreak, CydiaSubstrate, or ElleKit required — works out of the box with **LiveContainer**, SideStore, and Sideloadly.
- **Native 16:9 External Output**: Automatically selects the best 16:9 resolution (preferring `1920x1080`) with overscan compensation disabled, eliminating iPhone's 19.5:9 letterboxing.
- **OLED Blackout & Anti-Sleep**: Covers the primary screen with a pure black overlay (pixels off on OLED) and disables the idle timer so external video stays active.
- **Auto-Restore on Disconnect**: Automatically moves the rendering view back to the main screen and removes the black overlay when the cable is unplugged.
- **Multi-Engine Support**: Supports both Metal (`CAMetalLayer` / `MTKView`) and OpenGL ES (`CAEAGLLayer`).

### Usage (LiveContainer)
1. Download `iDockOut.dylib` from the latest [Releases](https://github.com/lyh1980/iDockOut/releases) or **Actions** artifacts.
2. Open the iOS **Files** app and place `iDockOut.dylib` inside a dedicated subfolder under `LiveContainer/Tweaks/` (e.g., `LiveContainer/Tweaks/iDockOut/`).
3. In **LiveContainer**, long-press your target game → **Settings** → **Tweak Folder**, and select the folder you created.
4. **Connect your external display first**, then launch the game.

### Building from Source
This repository uses GitHub Actions (`macos-latest`) to automatically compile and ad-hoc sign `iDockOut.dylib` for `arm64` iOS devices on every push. Pushing a tag like `v1.0.0` automatically creates a GitHub Release with the `.dylib` attached.

---

## 中文

**iDockOut** 是一个轻量级、零外部依赖的 iOS 动态库（`.dylib`），用于为自签 iOS 游戏和移植版（如 `d2r-mobile`、`OpenWar3` 及各类模拟器）提供类似主机的 **底座模式（Dock Mode）**。

通过 USB-C / HDMI 连接外接显示器时，`iDockOut` 会自动将游戏的 Metal 或 OpenGL ES 渲染层迁移至外接屏的独立 **16:9** 窗口输出，同时将 iPhone 主屏切换为纯黑防息屏状态，利用 OLED 特性实现等效关屏省电。

### 核心特性
- **零依赖原生实现**：纯 Objective-C Runtime + 系统框架编写，不依赖越狱环境或 Substrate/ElleKit，完美兼容 **LiveContainer**、SideStore、Sideloadly 注入。
- **外接屏 16:9 全屏输出**：自动匹配外接显示器最佳 16:9 分辨率（优先 `1920x1080`）并关闭过扫描补偿，告别 iPhone 镜像时的 19.5:9 黑边。
- **本机 OLED 纯黑防息屏**：主屏覆盖纯黑遮罩（OLED 像素不发光）并禁用自动锁屏，防止锁屏导致外接画面中断。
- **拔线自动恢复**：断开外接显示器后，自动将游戏画面迁回主屏并移除黑屏遮罩。
- **双图形引擎兼容**：同时支持 Metal（`CAMetalLayer` / `MTKView`）与老游戏 OpenGL ES（`CAEAGLLayer`）。

### 使用方法（LiveContainer）
1. 从本仓库的 [Releases](https://github.com/lyh1980/iDockOut/releases) 或 **Actions** 构建产物中下载 `iDockOut.dylib`。
2. 打开 iPhone 自带的 **「文件」App**，在 `LiveContainer/Tweaks/` 下新建独立文件夹（例如 `iDockOut`），将 `iDockOut.dylib` 放入其中。
3. 打开 **LiveContainer**，长按目标游戏 → **Settings** → **Tweak Folder**，选中刚才新建的文件夹。
4. **先插好外接显示器线材**，再启动游戏即可生效。

### 云端自动编译
本仓库已配置 GitHub Actions（`.github/workflows/build.yml`），每次推送代码都会在云端 `macos-latest` 自动编译并签名 `arm64` 架构的 `iDockOut.dylib`。推送形如 `v1.0.0` 的标签（Tag）时会自动发布 GitHub Release。
