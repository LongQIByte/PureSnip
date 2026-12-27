# PureSnip

**极轻量、零水印、纯本地运行的 macOS 原生截图与滚动截长图工具。**

[English](README.md) · [简体中文](README_CN.md)

[![macOS CI](https://github.com/LongQIByte/PureSnip/actions/workflows/ci.yml/badge.svg)](https://github.com/LongQIByte/PureSnip/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-65E0B1.svg)](LICENSE)
[![Platform: macOS 14+](https://img.shields.io/badge/macOS-14.0%2B-black.svg)](#运行要求与权限)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-orange.svg)](#源码构建与验证)

PureSnip 完全基于原生 **Swift 6 + AppKit + ScreenCaptureKit + CoreGraphics** 构建，零第三方依赖、零水印、零后台遥测，完整已签名 `.app` 安装包体积小于 **1.5 MB**。

<table>
  <tr>
    <td width="65%" align="center" valign="top">
      <img src="docs/assets/toolbar-window-light.png" alt="PureSnip 独立窗口原生阴影截图与暗色毛玻璃浮动工具栏" />
      <br />
      <sub><strong>独立窗口截图与 Studio HUD 工具栏</strong> — 保留原生圆角与透明阴影，暗色毛玻璃标注控制栏</sub>
    </td>
    <td width="35%" align="center" valign="top">
      <img src="docs/assets/scroll-panel-dark.png" alt="PureSnip 闭环自动滚动截长图悬浮预览面板" />
      <br />
      <sub><strong>闭环滚动截长图面板</strong> — 分块实时预览、进度状态提示与一键启停自动滚动</sub>
    </td>
  </tr>
</table>

---

## 核心特性

### 1. 独立窗口与区域截图（默认 `⌘⇧X`）
- **原生独立窗口阴影与圆角**：悬停自动识别最前可见窗口，单击通过 `SCContentFilter(desktopIndependentWindow:)` 独立捕获该窗口，保留真实的抗锯齿圆角、透明 PNG 通道与原生系统投影（按住 `⌥` 单击可单次反转阴影开关，也可在工具栏直接切换）。
- **多屏冻结快照**：弹出遮罩前并发冻结可用显示器，保留下拉菜单等短暂浮层。以主显示器（`CGMainDisplayID()`）高度为统一锚点，支持混合 1×/2× 分辨率、负坐标副屏与竖屏布局。
- **高可读暗色毛玻璃 HUD 与像素放大镜**：按内容精确计算宽度的浮动工具栏（自动避让 Dock 与顶部刘海）、双对比度选区边框、12pt 紧凑准星与 `13×13` 正方形像素放大镜（屏边外区域以棋盘格补齐，中心格始终精准对应当前像素）。
- **零泄漏隐私打码与标注**：支持矩形、箭头、画笔、像素马赛克以及**不可逆实色遮挡**（右键或 `⌥` 点击马赛克图标切换），支持撤销（`⌘Z`）与重做（`⌘⇧Z`）。窗口模式下标注严格归一化到窗口正文，不破坏外侧阴影与圆角透明度；任何打码渲染异常都会直接中止导出，绝不回退泄漏未遮挡原图。
- **广色域保留与安全导出**：全链路保留 Display P3 / sRGB 色彩配置；可选写入 Retina 2× DPI 元数据（PNG `pHYs` 144 DPI）；JPEG (92%) 导出前显式以纯白底展平透明区域；磁盘保存采用同目录临时文件 + `RENAME_EXCL` 原子独占发布，高并发同秒保存互不覆盖。

### 2. 滚动截长图（默认 `⌘⇧L`，或选区内按 `L` / 点「长图」）
- **实时 `SCStream` 区域流采集**：自动排除 PureSnip 自身窗口与鼠标光标；外描边提示框位于选区外侧且完全鼠标穿透。
- **防错拼长图拼接引擎（`ScrollStitcher`）**：
  - 独立紧凑条带存储（只拷贝新增像素行，绝不滞留整帧父图），从首帧起同时受最大高度（默认 `40,000 px`）与工作/会话内存字节预算保护。
  - 屏蔽右侧滚动条干扰带，区分有纹理的吸顶/吸底固定栏与纯空白边距，对齐阶段自动屏蔽固定侧栏，对周期重复或双向等价内容直接拒绝并暂停，避免静默错拼。
  - 支持误回滚恢复、超速提示与恢复、低内存撤销（撤销后挂起接收直至视口重新对准，不会自动补回刚撤销段），以及定宽分块预览（向上翻看历史时暂停自动跟尾，回到底部自动恢复）。
- **可选闭环自动滚动**：
  - **手动使用滚轮或触控板截长图无需辅助功能权限。**
  - 自动滚动采用单步闭环状态机（在途步数 `≤ 1`）：启动前核验辅助功能 + 事件投递双权限、目标窗口/进程/遮挡及 `Esc` 紧急停止通道；仅在收到发步后的新鲜有效帧并分析后才推进下一步。任意真实鼠标点击、手动滚轮、`> 8 pt` 光标移动、修饰键或 `Esc` 均立即暂停且不再继续投递。

---

## 运行要求与权限

- **macOS 14.0 (Sonoma) 及以上**（支持 Apple Silicon 与 Intel 源码构建）。

| 系统权限 | 适用范围 | 说明 |
|---|---|---|
| **屏幕录制** | 所有截图与长图采集 | 全部图像仅在本地处理，无联网上传。 |
| **辅助功能 + 事件投递** | 仅可选「自动滚动」按钮 | 普通截图、全局快捷键及**手动滚动截长图均不需要**此权限。 |

---

## 快捷键与焦点说明

| 操作 | 快捷键 | 生效作用域 |
|---|---|---|
| 区域 / 窗口截图 | `⌘⇧X`（可自定义） | 全局（Carbon `RegisterEventHotKey`，无需辅助功能权限） |
| 直接滚动截长图 | `⌘⇧L`（可自定义） | 全局（自动滚动中再次按下会暂停并聚焦长图面板） |
| 选区切入长图 | `L` | 选区遮罩拥有焦点时 |
| 复制到剪贴板 | `Enter` / `⌘C` / 双击选区 | 仅当 PureSnip 选区或长图面板拥有键盘焦点时 |
| 保存到默认目录 | `⌘S` | 仅当 PureSnip 选区或长图面板拥有键盘焦点时 |
| 撤销 / 重做 | `⌘Z` / `⌘⇧Z` | 选区模式撤销/重做标注；长图面板聚焦时 `⌘Z` 撤销上段 |
| 临时隐藏工具栏 | 按住 `Space` | 选区遮罩拥有焦点时 |
| 暂停 / 取消 | `Esc` / 右键 | 自动滚动中首次按 `Esc` 暂停并保留已拼成果，再次按 `Esc` 取消 |

> **关于长图模式下的回车键**：PureSnip 刻意**不会**注册全局 `Enter` 快捷键。当焦点在外部窗口（例如聊天软件或终端）时，按回车会按原样送往目标应用以避免误发送消息；此时请点击悬浮面板的**复制长图**按钮，或按 `⌘⇧L` 暂停并聚焦面板。

---

## 已知边界与限制

- **纯空白或强周期内容**：完全重复的列表或大面积纯色画面无法仅凭像素唯一确定滚动量，引擎会暂停并提示用户带上有区分度的内容，而不盲目拼接。
- **自动滚动与第三方自绘容器**：部分自绘界面（如某些 Electron/网页嵌套滚动区）不暴露标准辅助功能滚动条；无法通过 AX 确认底部时，自动滚动会在多次确认无新增内容后提示「未发现新内容，可能已到底」并暂停供人工确认。随时可使用手动滚动。
- **跨应用 DPI 缩放差异**：写入 `144 DPI` / `pHYs` 可让支持 DPI 元数据的应用按 1:1 逻辑尺寸显示；忽略图像 DPI 的接收端仍会按其自身规则缩放。
- **系统受保护窗口**：受 DRM 或系统隐私保护的内容会安全拒绝捕获，绝不尝试绕过系统保护。
- **色彩动态范围**：当前面向 SDR（Display P3 / sRGB）优化，暂不支持 HDR/XDR 高光保留。

---

## 源码构建与验证

```bash
# 1. Swift 6 严格并发 Release 构建检查
swift build -c release -Xswiftc -strict-concurrency=complete

# 2. 运行全部单元测试（Release 与 Debug）
swift test -c release
swift test

# 3. 仅本地打包 dist/PureSnip.app（默认绝不修改 /Applications 或结束任何进程）
./scripts/build_app.sh

# 4. 运行生产视图离屏视觉快照与布局/对比度自动化门禁
./scripts/visual_snapshots.sh /tmp/puresnip-visual-audit

# 5. 显式安全安装至 /Applications/PureSnip.app（需先退出正在运行的 PureSnip）
./scripts/build_app.sh --install

# 6. 可选：打包版本化发布归档（ZIP + SHA-256，可选 --dmg / Developer ID 签名与公证）
./scripts/package_release.sh --app dist/PureSnip.app --dmg
```

---

## 隐私与卸载

- PureSnip 零联网、零统计埋点，所有截图与拼接均在内存本地完成，仅在用户主动点击保存或复制时写出。
- **卸载**：从菜单栏退出 PureSnip，将 `/Applications/PureSnip.app` 移入废纸篓，并可选运行 `defaults delete io.github.LongQIByte.PureSnip` 清理偏好配置。

更多架构与协作规范请见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)、[CONTRIBUTING.md](CONTRIBUTING.md)、[SECURITY.md](SECURITY.md) 与 [CHANGELOG.md](CHANGELOG.md)。
