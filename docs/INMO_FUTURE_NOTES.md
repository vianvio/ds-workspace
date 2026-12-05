# INMO Future (A311) 实机技术笔记

> 基于官方产品手册、开发者门户（`InmoXRSDK 1.2.0` / `INMO-SDK-AI-Skills 0.8.0`）以及真机 ADB 实测数据整理（2026-12-05）。

---

## 1. 真机硬件与固件实测

| 项目 | 实测值 / 规格 |
| --- | --- |
| 内部型号 / 平台 | 开发者文档称 `A311`；设备 `ro.product.model=IMA301`，`ro.board.platform=parrot`，`ro.soc.model=SM6450P`（高通 8 核） |
| 固件版本 | `Future_DC_V3.20.056_202610301926`（Android 14 / API 34，`user` 构建，`ro.debuggable=0`） |
| 内存 / 存储 | 8GB RAM + 128GB ROM（ARM64） |
| 光学显示 | 双目全彩阵列光波导 + Micro OLED，单眼 `1920×1080`（density 240），36° FOV（60 PPD），最高 800 nits；物理屏支持 30/45/60/90Hz（手册标称最高 120Hz 自适应） |
| 电池 / 充电 | 880mAh；USB-C 支持 PD3.0 / QC4.0+ |
| 散热 / 温控 | 镜身内置微型离心风扇主动散热；`thermalservice` 可实时读出 `CPU0-7`、`GPU0-1`、`nsp0-1`、`battery` 温度 |
| 无线连接 | Wi-Fi 6E（实测 5GHz 频段 866Mbps 协商速率，RSSI -40dBm，0 丢包）+ 蓝牙 5.2 |
| 摄像头 | `media.camera` 枚举为 **1 颗后置/外向 16MP 摄像头**；系统另有 `ds-service (com.dream.streamService.ICamStream)` 与 `com.inmo.inmocameraprovider` |
| 传感器 | TDK `icm456xx` 加速计 + 陀螺仪（最高 800Hz）、MEMSIC `mmc56x3x` 磁力计、Sensortek `stk6a2x` 环境光传感器、电容佩戴检测 |
| 音频 | 四麦克风阵列（AEC/降噪/定向拾音）+ 双声道立体声（AAC 0920 定制腔体） |

---

## 2. 空间窗口与输入机制实测

1. **Display 拓扑**：
   * `Display 0`（`内置屏幕`, `1920×1080`）：运行 Unity 3D 空间桌面 `com.inmo.InmoAir3Launcher`。
   * `Display N`（如 `19` / `28`，名为 `UnityVD`）：由 `com.inmo.InmoAir3Launcher` 动态创建的 `VIRTUAL` + `FLAG_PRIVATE` 显示屏，**每个打开的 2D Android App 实际运行在一个独立的 `UnityVD` 上**，再由 Unity 贴图投射为 3D 空间浮窗。
2. **自带桌面为何漂移严重**：
   * 实测在自带桌面下：`icm456xx` 加速计与陀螺仪以 800Hz 运行，但 `mmc56x3x` 磁力计 `active-count = 0`，且 `media.camera` 无打开的相机客户端——即未跑视觉 VIO，纯靠陀螺仪积分必然产生累积偏航漂移。
3. **免 Root UHID 权限**：
   * ADB `shell`（`uid=2000`）自带 `groups=...,1004(input),...,3011(uhid)`，`/dev/uhid` 与 `/dev/uinput` 均为 `crw-rw---- uhid:uhid`，可直接创建内核级虚拟物理键盘与鼠标（已实测通过 `scrcpy 5.0.1` 注册 `Device 11: scrcpy` 并正常工作）。
4. **预装关键系统包**：
   * `com.inmo.InmoAir3Launcher`（3D 空间桌面）
   * `com.inmo.inmoxrruntime` / `com.inmo.inmoxrservice`（OpenXR Runtime）
   * `com.inmo.inmoinputservice` / `com.inmo.ring3.cursor`（空间输入与光标）
   * `com.inmo.inmocameraprovider` / `ds-service`（相机共享服务）
   * `ai.inmo.assist` / `ai.inmo.openclaw.capability`（内置 AI 能力与无障碍服务）
   * `com.bytedance.android.doubaoime`（预装豆包输入法）

---

## 3. 开启 ADB 与无线调试要点

1. 眼镜内：**设置 → 关于眼镜 → 滑到最底部连续点击「版本号」7~10 次**（注意不是「Android 版本」，点那个会进 Android 14 彩蛋）。
2. 返回 **设置 → 系统 → 开发者选项 → 打开「USB 调试」**，重插 USB-C 线并点击「一律允许」。
   * USB PID 变化：纯 MTP 为 `0x4EE1`，开启 ADB 后为 `0x4EE2`（VID 均为 `0x18D1`）。
3. 切无线调试：`dsw connect` 会自动执行 `adb tcpip 5555` 并连接 `wlan0` IP（眼镜重启后 `tcpip 5555` 会复位，再插一次线跑 `dsw connect` 即可恢复）。

---

## 4. InmoXRSDK 1.2.0 开发硬约束（Phase 2 必读）

* **引擎与构建**：Unity `2022.3 LTS` + `OpenXR 1.14.3` + `XRI 2.6.5` + `Input System 1.14.0`；强制 `IL2CPP` + `ARM64` + `minSdk 34` + `screenOrientation="landscape"`。
* **图形 API**：**仅支持 OpenGL ES 3（Linear 色彩空间），不支持 Vulkan（启用会黑屏）**；推荐 URP 前向渲染，目标稳 60fps 配合底层 ATW。
* **光学透明原则**：加光式光波导下纯黑 `(0,0,0)` 为透明，无法遮挡现实世界；主阅读 UI 建议 2m 视距、33° 安全视场内。
* **当前 SDK 能力边界**：
  * 支持：启动期/运行期 `3DoF / 6DoF` 切换（注意 `SixDof` 启动会打开摄像头，勿阻塞主线程）、Controller 3DoF 射线与按键路由、Head Gaze 头控凝视、Gimbal Space 云台跟随、系统 Back/Reposition 回调、MRC 录屏。
  * 暂不支持：原生平面检测/网格重建、跨会话建图与重定位（虽有接口但官方尚未交付建图流程）、原生裸手 6DoF 手势 SDK。
