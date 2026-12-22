<div align="center">
  <img src="assets/branding/app_icon.svg" width="96" height="96" alt="BaoLink Icon" />
  <h1>BaoLink</h1>
  <p><b>面向 <a href="https://github.com/baocode-dev/baocode">BaoCode</a> 的跨平台原生远程桌面与 AI Agent 协同工作台</b></p>
  <p>
    <b>简体中文</b> · <a href="README_EN.md">English</a>
  </p>
  <p>
    <a href="https://github.com/fwz233-RE/BaoLink/releases"><img src="https://img.shields.io/github/v/release/fwz233-RE/BaoLink?style=flat-square&color=1B6EF3" alt="GitHub Release" /></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-00838F?style=flat-square" alt="License: GPL-3.0" /></a>
    <img src="https://img.shields.io/badge/Releases-Linux%20x86__64%20%7C%20Win%20Bridge%20x64-0842A0?style=flat-square" alt="Releases" />
    <img src="https://img.shields.io/badge/Protocol-baocode%2Flink%2F2-2563EB?style=flat-square" alt="Protocol" />
  </p>
</div>

---

**BaoLink** 是基于 [BaoCode](https://github.com/baocode-dev/baocode) 构建的**纯远端被控连接工作台（Desktop-to-Desktop Companion Client）**。当你的主力开发机（Windows / macOS / Linux）运行着 BaoCode 时，你可以在另一台 **Linux 轻薄本（x86_64）**、**ARM64 开发板/Linux 设备（aarch64）** 或 **Windows 电脑** 上打开 BaoLink，通过局域网直连或 Iroh P2P 加密隧道，以原生 GPU 渲染帧率无缝接管远端所有 AI 会话、代码仓库与实时远程桌面。

<p align="center">
  <img src="assets/branding/workbench_preview.png" width="96%" alt="BaoLink 跨设备远程 AI 工作台实拍预览" />
</p>

## 核心特性

- **双栈零配置互联（`baocode/link/2`）**
  - **局域网毫秒级直连 + Iroh QUIC P2P 穿透**：自动通过 `_baocode._tcp` 发现局域网内开启配对的主力机；跨网段或外出时自动回退至基于 Rust `iroh` 的端到端加密 QUIC 中继/打洞连接。
  - **Ed25519 设备身份认证**：支持粘贴 `baocode://pair?...` 配对链接、6 位局域网配对码或手动 `IP:Port + 公钥 ID` 直连，顶栏实时显示传输通道（`LAN` / `P2P`）与毫秒级 RTT 延迟。
- **完整 AI Agent 远端工作台**
  - **全会话与项目实时同步**：自动镜像被控端项目分组、置顶状态、运行中/待确认状态与流式 Token 输出。
  - **全能力远程交互**：支持远端模型与推理档位切换、工具调用审批（Ask Question / Tool Approval）、子智能体追踪、后台任务实时终端流（`baolink-task-output://`），以及应用内图片一键复制与粘贴发送。
- **100% 对齐原版风控的额度被动订阅**
  - **零额外后台轮询**：严格遵循被控端 BaoCode 原生的 5 分钟冷却保护（`force: false`），纯被动订阅 `open` / `session` 事件推送更新顶栏与上下文用量面板（如 `Gemini 5h / 7d`），仅在手动点击刷新按钮时触发单次查询并附带旋转动效反馈。
- **低延迟 H.264 远程桌面与虚拟屏控制（`bao_screen`）**
  - **原生硬件/OpenH264 & MediaFoundation 解码**：在工作台内直接打开 `screenStream` 远程屏幕标签页，支持多显示器切换、无头虚拟显示器（Virtual Display）与远端分辨率热切换。
  - **键鼠 HID、远程传麦与防误触三合一图标开关**：工具栏内置无文字紧凑三图标开关（键鼠直控、Windows 微信窗口防误触保护、实时麦克风语音传入被控电脑），支持完整鼠标/滚轮/快捷键透传与双向剪贴板同步。
- **免 SSH 远端代码浏览与编辑（`LinkProjectHost`）**
  - 无需在 Windows 被控端额外部署 SSH 服务，直接通过 `baocode/link/2` 协议浏览远端目录树、查看语法高亮源码与 Monaco 并排 Git Diff、预览图片，并支持远端文件新建、编辑保存、重命名与删除（需被控端支持对应文件写接口）。

## 架构概览

```mermaid
flowchart LR
  subgraph Client["BaoLink 控制端 (Windows / Linux x64 / Linux ARM64)"]
    UI["原生 GPU 工作台 UI"]
    Kernel["LinkAgentKernel (远端会话内核)"]
    Proj["LinkProjectHost (免 SSH 文件系统)"]
    Screen["LinkScreenView (H.264 解码与键鼠 HID)"]
    Peer["LinkClientController (Ed25519 + LinkPeer)"]
    UI --> Kernel
    UI --> Proj
    UI --> Screen
    Kernel --> Peer
    Proj --> Peer
    Screen --> Peer
  end

  subgraph Transport["双通道加密传输 (baocode/link/2)"]
    LAN["LAN TCP 直连 (_baocode._tcp)"]
    P2P["Iroh QUIC P2P 端到端加密穿透"]
  end

  subgraph Host["BaoCode 被控主力机 (Windows / macOS / Linux)"]
    Bridge["WorkspaceBridge & LinkHost"]
    Agents["Claude Code / Antigravity / Codex 会话"]
    Capture["DXGI / 原生屏幕采集 + H.264 编码"]
    Bridge --> Agents
    Bridge --> Capture
  end

  Peer <--> LAN <--> Bridge
  Peer <--> P2P <--> Bridge
```

## 下载与安装

前往 [**GitHub Releases**](https://github.com/fwz233-RE/BaoLink/releases) 下载对应平台安装包：

| 平台 | 架构 | 发布格式 | 说明 |
| --- | --- | --- | --- |
| **Linux 客户端** | `x86_64` (`amd64`) | `BaoLink-*-linux-amd64.deb`<br>`BaoLink-*-linux-amd64.tar.gz` | 官方预编译发布，适用于 Ubuntu / Debian / Mint / Deepin 等主流 x86_64 桌面发行版（`glibc >= 2.31`） |
| **Windows 被控端辅助桥** | `x86_64` | `BaoLinkBridge-*-windows-x64.exe`<br>`BaoLinkBridge-*-windows-x64.zip` | 可选独立轻量托盘工具（内置离线驱动与本机微信防误触），搭配被控机官方 BaoCode 使用 |
| **Windows 客户端 / Linux ARM64** | `x86_64` / `aarch64` | 仅提供源码自行构建 | 自 `v1.0.3` 起暂不提供预编译安装包，如需使用请下载源码按下方指南自行构建 |

### Linux `.deb` 安装

```bash
# x86_64 (amd64)
sudo apt install ./BaoLink-1.0.3-linux-amd64.deb
```

### 关于 Windows 客户端（及 Linux ARM64）

> **说明**：本项目自 `v1.0.3` 起**暂不考虑官方预构建 Windows 端 BaoLink 客户端安装包**（及 Linux ARM64 包）。如果你需要在 Windows 端运行 BaoLink 客户端，请自行克隆本仓库源码，并参照下方「[从源码构建](#从源码构建)」步骤在本机编译（支持独立 `AppId` 安装至 `%LOCALAPPDATA%\Programs\BaoLink`，不会覆盖原版 `BaoCode`）。
>
> 若 Windows 电脑仅作为**被控主力机**，只需安装官方原版 **BaoCode**，再按需运行下方单文件辅助桥 `BaoLinkBridge.exe` 即可，无需安装 Windows 版 BaoLink 客户端。

### Windows 被控端可选辅助桥（`BaoLinkBridge.exe`）

如果在被控的 Windows 主机上运行官方原版 `BaoCode`，可额外下载 Release 中的独立轻量单文件 **`BaoLinkBridge.exe`**（约 225 KB，闲置 0% CPU，支持开机自启）：

- **零网络依赖的本机微信防误触**：通过 Windows 底层模拟键鼠钩子只拦截远程注入落在微信上的点击/滚轮与按键（物理键鼠 100% 放行），同 Wi-Fi、外网热点或手机控屏均直接生效。
- **内置离线虚拟麦克风驱动（同 Wi-Fi 局域网可用）**：单文件已内嵌开源微软 WHQL 签名的 `usbip-win2`（GPL-3.0）驱动，右键托盘图标即可离线一键安装（仅首次装驱动需 UAC，后续永久免弹框）。详见 [`tool/windows_bridge/README.md`](tool/windows_bridge/README.md)。

## 快速配对指南

1. 在主力电脑上打开 **BaoCode**，进入 **设置 → 移动端 / 远程连接（Mobile / Link）**，开启允许配对连接。
2. 在另一台电脑上启动 **BaoLink**：
   - **同一局域网**：BaoLink 会自动扫描并列出局域网内的 BaoCode 主机，输入被控端显示的配对码即可秒连；
   - **跨网段 / 远程 P2P**：复制被控端生成的 `baocode://pair?...` 配对链接粘贴到 BaoLink 配对框，即可通过 Iroh P2P 建立加密连接。
3. 配对成功后凭证保存在本地 `~/.config/baolink`（Linux）或 `%APPDATA%\baolink`（Windows），后续启动自动重连。

## 从源码构建

### 环境要求

- **Flutter SDK** `3.47.5`（Dart `^3.13.4`）
- **Rust 工具链**（`rustup`，用于构建 `packages/bao_iroh` 原生 P2P 库）
- **Linux 构建依赖**：`clang`, `cmake`, `ninja-build`, `pkg-config`, `libgtk-3-dev`, `libx11-dev`, `libxtst-dev`, `libxrandr-dev`, `liblzma-dev`
- **Windows 构建依赖**：Visual Studio 2022 C++ 桌面开发工具集、Inno Setup 6（打包 `.exe` 安装程序时使用）

### 构建命令

```bash
# 1. 获取依赖
flutter pub get

# 2. 运行静态分析与端到端测试
flutter analyze
flutter test test/link_client/

# 3. 构建并打包 Linux (x86_64 或 ARM64)
flutter build linux --release
sh tool/package_linux_deb.sh
# 产物位于 build/installers/BaoLink-*-linux-{amd64,arm64}.{deb,tar.gz}

# 4. 构建并打包 Windows (x64)
dart run tool/build_windows.dart
# 产物位于 build/installers/BaoLink-*-windows-x64-setup.exe 与 .zip
```

## 致谢与开源协议

- 本项目基于 [**baocode-dev/baocode**](https://github.com/baocode-dev/baocode) 开发并遵循相同的 [**GNU General Public License v3.0 (GPL-3.0)**](LICENSE) 协议开源。感谢 BaoCode 团队打造的高性能原生 Flutter Agent 工作台与 `bao_link` / `bao_iroh` / `bao_screen` 底层协议生态。
- 仓库内 `packages/` 下的独立子包遵循各自目录内 `LICENSE` 声明的开源许可。
