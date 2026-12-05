# ds-workspace

> **Double Screen · Deep Scene Workspace** — 面向空间计算 AR 眼镜（首发适配 **INMO Future / A311**）的开源跨端研发底座与空间多屏工作站。

`ds-workspace` 致力于把轻量化一体式 Android 14 AR 眼镜变成真正顺手的生产力与极客终端，解决原生系统在 **输入操控、6DoF 漂移、多窗口自由悬停/缩放/视距推拉、多远程桌面整合（Mac 扩展屏 + RustDesk）与手势交互** 上的核心痛点。

---

## 路线图（Roadmap）

- **Phase 1 · v0.1（已完成）**：`dsw` 命令行研发与控镜底座
  - USB ↔ Wi-Fi 6E 无线调试一键切换、基于 MAC/ARP 的 IP 自动找回与断线重连
  - 免 Root `/dev/uhid` 物理键鼠控镜（纯键鼠无画面 / 1080P 主屏镜像 / 指定 `UnityVD` 虚拟屏独立控制）
  - 实时设备诊断（电量、CPU/GPU/NPU 温度、Wi-Fi 速率、Display 拓扑、传感器/摄像头占用）
  - 研发效率工具：一键唤醒与防休眠、截屏回传、按 XR/INMO 预设过滤 `logcat`、APK 安装并自动启动、URL/文本推送
- **Phase 1 · v0.2–v0.4（已完成）**：原生 macOS 菜单栏 App (`DSWorkspace.app`) + 无窗口「通用控制」键鼠/中文输入桥
  - 50KB 零依赖 ARM64 静态守护进程 `glasses-agent` + 5KB 常驻 Binder 桥 `dsw-bridge.jar`：运行于眼镜 ADB shell（免 Root），通过 `/dev/uhid` 注册物理键鼠与 Consumer 导航键，并支持 **Wi-Fi 局域网直连（UDP+TCP，64-bit 随机会话 token 鉴权，WMM QoS）** 与 ADB 隧道自动回退
  - 原生 Swift 菜单栏 App：全局 `CGEventTap` 监听 **双击右 `Option`**，一键无窗口切入 INMO Future 控制（紧急键 `Ctrl + Esc`）；支持 **`Cmd + I` / `Ctrl + Space` Mac 原生中文输入法直通眼镜（0.28ms Binder）**、**`Cmd + V` 跨端中文剪贴板粘贴**、以及 Apple Development 本地证书自动稳定签名
- **Phase 2（进行中）**：纯原生 **OpenXR `SixDof` + OpenGL ES 3** 6DoF 空间多屏工作站（Mac 虚拟扩展屏 + 多台 RustDesk 远程桌面）
  - 零 Unity 依赖、纯 CLI 编译的原生 Android OpenXR + GLES3 客户端（`glasses-spatial/`），直接对接 INMO Future 标准 Khronos OpenXR 运行时（`SixDof` 视觉 VIO），根治原生桌面纯 IMU 漂移
  - 零拷贝 `MediaCodec → SurfaceTexture → GL_TEXTURE_EXTERNAL_OES` 同时硬解多路 1080P/2K 流
  - Mac 端 `CGVirtualDisplay` + `ScreenCaptureKit` + `VideoToolbox`（支持同时推流多块 Mac 虚拟扩展屏与单个 RustDesk 远程桌面窗口）
  - 每块屏幕独立 6DoF 空间悬停、自由摆放、自由缩放、自由拉近/拉远（Z-Depth）与原生光标/滚轮路由
- **Phase 3**：第一视角摄像头手势交互（基于 16MP 居中超广角摄像头 + OpenXR 并发取帧验证）

---

## 快速开始（Phase 1 · v0.2）

### 前置依赖（macOS）

```bash
brew install --cask android-platform-tools
brew install scrcpy zig
```

### 安装与启动

```bash
make install      # 安装全局命令 `dsw`
make build-app    # 交叉编译 37KB glasses-agent 并打包 DSWorkspace.app
dsw app           # 启动 macOS 菜单栏无窗口控镜 App（双击右 Option 切换焦点）
```

> 首次使用 `DSWorkspace.app` 时，macOS 会提示授予 **「辅助功能」权限**（用于全局捕获双击右 `Option` 与键鼠转发）。授权完成后无需重启，菜单栏即刻生效：
> - **双击右 `Option`**：在 **Mac ↔ INMO Future** 之间无窗口无缝切换键鼠焦点；
> - **`Ctrl + Esc`**：任意时刻强制切回 Mac（紧急逃生键）；
> - **需要同时在 Mac 上看画面**：点菜单栏「打开 1080P 主屏实时镜像窗口」或执行 `dsw mirror --no-control`，边看画面边双击右 `Option` 控镜。

### 常用命令

```bash
# 1. 连接眼镜（若插着 USB 会自动切 Wi-Fi 5555 并记住 IP/MAC；拔线后自动无线重连）
dsw connect

# 2. 查看眼镜健康状态（连接、电量、温控、Wi-Fi 速率、活跃空间窗口、UHID 权限）
dsw status

# 3. 戴着眼镜纯用 Mac 键鼠操作（零视频流低功耗，UHID 物理键鼠）
dsw control

# 4. 在 Mac 上看 1080P 实时画面 + Mac 键鼠控制
dsw mirror

# 5. 查看并单独投射/控制眼镜里某个 2D App 浮窗（UnityVD）
dsw windows
dsw window          # 自动选最新活跃的 UnityVD 窗口
dsw window 28       # 指定 Display ID

# 6. 高频开发辅助
dsw wake            # 唤醒眼镜
dsw stay-awake on   # 开发调试期保持常亮（防摘下休眠）
dsw shot            # 截屏保存到 ./captures/
dsw open https://example.com
dsw type "hello world"
dsw logs --xr       # 实时查看 OpenXR / Unity / INMO 核心日志
dsw install app.apk --launch
dsw doctor          # 全面自检（工具链、UHID、摄像头、传感器、无线质量）
```

> 提示：在 `dsw control` / `dsw mirror` 的 `scrcpy` 窗口中，点击画面接管 Mac 鼠标，按 **左 `Option`** 释放回 Mac；按 **`Option + K`** 可直达眼镜物理键盘设置。

---

## 仓库结构

```text
ds-workspace/
├── cli/                # Phase 1 v0.1: 零第三方依赖 Python 3 CLI (`dsw`)
├── config/             # 默认配置模板
├── docs/               # 架构设计与 INMO Future (A311) 实测技术笔记
├── glasses-agent/      # Phase 1: 眼镜端免 Root UHID 守护进程 + 5KB Binder 桥
├── glasses-spatial/    # Phase 2: 纯原生 Android OpenXR SixDof + GLES3 空间多屏客户端（开发中）
├── mac-app/            # Phase 1/2: 原生 Swift macOS 菜单栏 App（双击右 Option + 扩展屏/RustDesk 推流）
└── Makefile
```

详细架构与硬件调研见：
- [架构设计文档](docs/ARCHITECTURE.md)
- [INMO Future (A311) 实机技术笔记](docs/INMO_FUTURE_NOTES.md)
