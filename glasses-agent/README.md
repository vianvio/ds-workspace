# glasses-agent (Phase 1 · v0.2+)

运行于 INMO Future（Android 14 / ARM64）ADB shell（`uid=2000`, `gid=uhid(3011)`）的免 Root 轻量守护进程。

## 规划能力
- 直接打开 `/dev/uhid` 注册内核级虚拟物理 HID 键盘与相对位移鼠标（含滚轮与导航键）；
- 通过本地 Unix / TCP socket 接收来自 `mac-app` 的低延迟输入帧，支持心跳防卡键；
- 提供无窗口状态下的双向剪贴板同步通道（支持中文 Unicode）。
