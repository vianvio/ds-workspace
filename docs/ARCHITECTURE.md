# ds-workspace 架构设计

> **Double Screen · Deep Scene Workspace**

本文档记录 `ds-workspace` 从 Phase 1 到 Phase 3 的整体技术演进路线，确保早期搭建的研发底座能平滑承接后续的无感跨屏键鼠、6DoF 空间多屏工作站与手势交互。

---

## 1. 核心目标与痛点拆解

针对 **INMO Future (A311)** 原生桌面在实际开发与日常生产力中的 6 大痛点：

| # | 痛点 | 根因（真机实测确认） | `ds-workspace` 解决方案 |
| --- | --- | --- | --- |
| 1 | 头部转动后 App 悬停严重漂移 | 自带 `InmoAir3Launcher` 默认未开启摄像头 VIO 与磁力计，仅跑 800Hz 陀螺仪 3DoF 积分 | Phase 2 自研 OpenXR `SixDof` 空间工作站，启用视觉 VIO 根治累积漂移 |
| 2 | App 无法独立悬停，仅主视窗固定位 | 影目原生桌面采用固定轨道布局管理 `UnityVD` | 独立 3D 空间锚点管理，每个屏幕独立 `Transform` 自由摆放 |
| 3 | App 缩放受限 | 原生窗口系统硬编码缩放上下限 | Unity 3D 曲面/平面面板自由无级缩放与曲率调整 |
| 4 | 无法拉近/拉远（视距固定） | 原生交互缺乏 Z-Depth 自由调节 | 支持手柄/热键/滚轮/手势平滑推拉 Z 轴视距（遵守 ≥1.2m 防眩晕下限可配置） |
| 5 | 无手势交互，16MP 摄像头闲置 | 官方 SDK 1.2.0 仅开放 Controller 3DoF 射线与头控凝视 | Phase 3 实测 6DoF 下摄像头并发取帧（Camera2 / `ICamStream`），接入 MediaPipe 手势识别 |
| 6 | Mac 扩展屏 + 多台 RustDesk 空间多屏 | 缺乏多路低延迟屏幕汇聚与空间呈现协议 | Mac 端 `CGVirtualDisplay` + `ScreenCaptureKit`（虚拟屏 + 单窗口独立捕获）→ 眼镜端多路 `MediaCodec` 零拷贝渲染 |

---

## 2. 分阶段架构

### Phase 1 · v0.1：统一研发与控镜 CLI 底座（当前）

```text
Mac (dsw CLI)
  ├── DeviceManager (USB 自动发现 → tcpip 5555 → Wi-Fi 自动连接 → ARP/MAC 找回 IP)
  ├── DisplayInspector (解析 dumpsys display + activity，区分 Display 0 与 UnityVD 虚拟屏)
  ├── ScrcpyLauncher (无画面 UHID 键鼠 / 1080P 主屏镜像 / 指定 UnityVD 独立窗口)
  └── DevTools (唤醒、防休眠、截屏、logcat 预设过滤、APK 安装启动、设备遥测诊断)
```

* **零外部 Python 依赖**：仅使用 Python 3 标准库 + `adb` + `scrcpy`，任何 macOS 机器克隆即可运行。
* **状态持久化**：`~/.config/ds-workspace/state.json` 记住设备序列号、上次无线 IP、WLAN MAC 地址及默认连接偏好，拔线重启后自动恢复。

### Phase 1 · v0.2：无窗口「通用控制」级 Mac ↔ 眼镜键鼠桥（Swift + `/dev/uhid`）

解决 `scrcpy` 必须手动切换/点击窗口才能输入的割裂感：

```text
macOS Menu Bar App (Swift / AppKit / CGEventTap)
  │  全局监听：双击右 Option (Right Option × 2, < 350ms)
  │  切入态：隐藏并锁定 Mac 光标，吞掉本地键鼠事件，通过低延迟 TCP/UDP 转发
  ▼  (Wi-Fi 6E / ADB forward, < 3ms)
INMO Future (glasses-agent, 运行于 ADB shell UID 2000, 拥有 uhid 组 3011 权限，免 Root)
  ├── 打开 /dev/uhid 创建虚拟物理 HID 键盘 + 相对位移鼠标（含滚轮与媒体/导航键）
  ├── 双向剪贴板同步通道
  └── 心跳保活（Mac 端断连时自动释放所有按下按键，避免卡键）
```

关键安全设计：
* **防卡死机制**：除双击右 `Option` 切回外，额外支持 `Ctrl + Esc` 紧急释放与断连自动归还 Mac 光标。
* **零 Root 依赖**：已实测验证 INMO Future 的 `shell` 用户自带 `3011(uhid)` 组权限，可直接创建内核级 HID 设备。

### Phase 2：6DoF 空间多屏工作站（Spatial Multi-Screen Hub）

```text
Mac Spatial Hub (Swift)
  ├── VirtualDisplayManager (CGVirtualDisplay 创建 1~N 块 1080P/1440P 虚拟扩展屏)
  ├── WindowCaptureManager (ScreenCaptureKit 按窗口独立捕获多个 RustDesk / 终端 / IDE 窗口)
  ├── VideoToolbox H.264/HEVC 硬件低延迟编码 (Zero-B-Frame, Ultra-Low-Latency)
  └── ControlRouter (根据眼镜当前注视/选中的屏幕 ID，把 Mac 键鼠自动路由到对应虚拟屏或 RustDesk 窗口)
        │  Wi-Fi 6E (实测 866Mbps, 0 丢包)
        ▼
INMO Future Spatial Client (Unity 2022.3 LTS + InmoXRSDK 1.2.0 OpenXR SixDof)
  ├── 多路 Android MediaCodec 硬解 → SurfaceTexture 零拷贝绑定到独立 3D Screen Quad
  ├── 自由空间管理：任意独立 6DoF 锚定、无级缩放、自由推拉 Z 轴视距、曲面/平面切换
  ├── 一键复位/重排（扇形弧面排列 / 环绕工位 / 预设布局持久化）
  └── (可选扩展) 眼镜端直连远程协议（RustDesk / Moonlight / VNC），脱离 Mac 亦可独立使用
```

### Phase 3：第一视角摄像头手势交互

* 优先做 **10 分钟硬件并发 PoC**：开启 OpenXR `SixDof` 后验证 Camera2 是否可并发采集低分辨率帧（如 640×480 @ 30fps），或探索系统分发机制。
* 推理分层：
  * 方案 A（端侧独立）：MediaPipe Hand Landmarker (TFLite GPU/NNAPI on SM6450P)
  * 方案 B（联动 Mac 低功耗）：眼镜端低码率抽帧发 Mac（Apple Silicon Neural Engine / CoreML 毫秒级推理），回传 21 点手势骨架（捏合拖拽、双指缩放、前后推拉 Z 轴），大幅降低眼镜端发热与耗电。
