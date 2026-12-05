# mac-app (Phase 1 · v0.2+)

原生 macOS 菜单栏应用（Swift / SwiftPM / AppKit / CoreGraphics）。

## 规划能力
1. **v0.2 · 无窗口「通用控制」级键鼠桥**：
   - 全局监听 **双击右 `Option`**（可配置阈值，默认 `< 350ms`），一键将 Mac 键鼠焦点切进/切出 INMO Future；
   - 切入时通过 `CGEventTap` 拦截本地键鼠事件、隐藏并锁定 Mac 光标，经 Wi-Fi 6E 低延迟通道直接喂给眼镜端 `glasses-agent` 的 `/dev/uhid`；
   - 紧急防卡死保护：除双击右 `Option` 外，支持 `Ctrl + Esc` 强制释放以及断连自动归还光标。
2. **Phase 2 · Spatial Display Hub**：
   - `CGVirtualDisplay` 创建 Mac 虚拟扩展屏；
   - `ScreenCaptureKit` 支持按虚拟屏与单个 **RustDesk** 窗口独立捕获，`VideoToolbox` 硬件编码推流给眼镜 6DoF 空间工作站。
