"""Command-line interface for ds-workspace (`dsw`)."""

from __future__ import annotations

import argparse
import dataclasses
import json
import sys
from typing import Any, List, Optional

from ds_workspace import __version__
from ds_workspace.adb import (
    AdbError,
    adb_run,
    connect_wireless,
    find_binary,
    list_devices,
    ping_rtt_ms,
    resolve_target,
)
from ds_workspace.config import load_state
from ds_workspace.control import launch_scrcpy
from ds_workspace.devtools import (
    capture_screenshot,
    install_apk,
    open_url,
    read_mac_clipboard,
    run_keepalive,
    set_stay_awake,
    sleep_device,
    stream_logs,
    type_text,
    wake_device,
)
from ds_workspace.display import inspect_displays, pick_best_unity_vd
from ds_workspace.telemetry import collect_telemetry


def _transport_from_args(args: argparse.Namespace) -> str:
    if getattr(args, "usb", False):
        return "usb"
    if getattr(args, "wifi", False):
        return "wifi"
    return "auto"


def _cmd_connect(args: argparse.Namespace) -> int:
    serial, summary = connect_wireless(
        ip=args.ip,
        port=args.port,
        usb_only=args.usb,
    )
    print(f"OK: {summary}")
    if ":" in serial:
        ip = serial.split(":", 1)[0]
        rtt = ping_rtt_ms(ip)
        if rtt is not None:
            print(f"Wi-Fi 延迟: {rtt:.1f} ms")
    return 0


def _cmd_status(args: argparse.Namespace) -> int:
    serial = resolve_target(
        explicit_serial=args.serial,
        transport=_transport_from_args(args),
        auto_connect=not args.no_auto_connect,
    )
    report = collect_telemetry(serial, include_sensors=args.sensors)
    displays = inspect_displays(serial)

    if args.json:
        payload: dict[str, Any] = {
            "telemetry": dataclasses.asdict(report),
            "displays": [dataclasses.asdict(d) for d in displays],
        }
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0

    transport = "Wi-Fi 无线" if ":" in serial else "USB 有线"
    print(f"=== ds-workspace 设备状态 ({transport}: {serial}) ===")
    print(f"型号 / SoC : {report.model} / {report.soc}")
    print(f"固件 / 系统 : {report.build_id} (Android {report.android_release} / API {report.sdk_int})")
    print(f"唤醒状态    : {report.wakefulness}")
    uhid_str = "可用 (免 Root 物理键鼠就绪)" if report.uhid_accessible else "不可用"
    print(f"UHID 权限   : {uhid_str}")

    bat = report.battery
    bat_parts = []
    if bat.level is not None:
        bat_parts.append(f"{bat.level}%")
    if bat.voltage_mv is not None:
        bat_parts.append(f"{bat.voltage_mv / 1000:.2f}V")
    if bat.temp_c is not None:
        bat_parts.append(f"{bat.temp_c:.1f}°C")
    bat_parts.append(f"供电: {bat.powered_by}")
    print(f"电池        : {' | '.join(bat_parts)}")

    if report.temps_c:
        cpu_temps = [v for k, v in report.temps_c.items() if k.startswith("CPU")]
        gpu_temps = [v for k, v in report.temps_c.items() if k.startswith("GPU")]
        parts = []
        if cpu_temps:
            parts.append(f"CPU 最高 {max(cpu_temps):.1f}°C")
        if gpu_temps:
            parts.append(f"GPU 最高 {max(gpu_temps):.1f}°C")
        if "battery" in report.temps_c:
            parts.append(f"电池 {report.temps_c['battery']:.1f}°C")
        if report.thermal_status is not None:
            parts.append(f"ThermalStatus={report.thermal_status}")
        print(f"温控        : {' | '.join(parts)}")

    w = report.wifi
    if w.connected:
        wifi_line = f'SSID "{w.ssid}" | IP {w.ip} | {w.link_mbps}Mbps @ {w.freq_mhz}MHz | RSSI {w.rssi_dbm}dBm'
        if w.lost_tx_packets is not None:
            wifi_line += f" | 丢包 {w.lost_tx_packets}"
        print(f"Wi-Fi       : {wifi_line}")
    else:
        print("Wi-Fi       : 未连接")

    print("\n--- 活跃显示与空间窗口 ---")
    if not displays:
        print("  (未检测到显示设备)")
    for d in displays:
        app = d.resumed_activity or (d.activities[0] if d.activities else "空闲")
        print(
            f"  Display #{d.display_id:<2} | {d.width}x{d.height}@{d.fps:.0f}Hz "
            f"| {d.state:<3} | {d.label} | {app}"
        )

    if args.sensors:
        print("\n--- 摄像头与传感器 ---")
        clients = ", ".join(report.camera_clients) if report.camera_clients else "无活跃占用"
        print(f"  摄像头数量: {report.camera_count} | 当前占用: {clients}")
        if report.active_sensors:
            print("  活跃传感器:")
            for s in report.active_sensors:
                print(f"    - {s}")
        else:
            print("  活跃传感器: 无")
    return 0


def _cmd_windows(args: argparse.Namespace) -> int:
    serial = resolve_target(
        explicit_serial=args.serial,
        transport=_transport_from_args(args),
    )
    displays = inspect_displays(serial, include_scrcpy=args.all)
    if args.json:
        print(json.dumps([dataclasses.asdict(d) for d in displays], indent=2, ensure_ascii=False))
        return 0
    if not displays:
        print("未检测到显示窗口。")
        return 0
    for d in displays:
        app = d.resumed_activity or (d.activities[0] if d.activities else "(空)")
        print(
            f"Display #{d.display_id:<2}  {d.width}x{d.height}@{d.fps:.0f}Hz  "
            f"[{d.state:<3}]  {d.label:<20}  {app}"
        )
    return 0


def _cmd_control(args: argparse.Namespace) -> int:
    state = load_state()
    serial = resolve_target(
        explicit_serial=args.serial,
        transport=_transport_from_args(args),
    )
    return launch_scrcpy(
        serial=serial,
        mode="control",
        keyboard=args.keyboard or state.scrcpy.get("keyboard_mode", "uhid"),
        mouse=args.mouse or state.scrcpy.get("mouse_mode", "uhid"),
        stay_awake=not args.no_stay_awake,
        wake=not args.no_wake,
        background=args.bg,
        dry_run=args.dry_run,
    )


def _cmd_mirror(args: argparse.Namespace) -> int:
    state = load_state()
    serial = resolve_target(
        explicit_serial=args.serial,
        transport=_transport_from_args(args),
    )
    return launch_scrcpy(
        serial=serial,
        mode="mirror",
        display_id=args.display_id,
        fps=args.fps or int(state.scrcpy.get("mirror_fps", 60)),
        width=args.width or int(state.scrcpy.get("mirror_width", 1280)),
        audio=args.audio,
        keyboard=args.keyboard or state.scrcpy.get("keyboard_mode", "uhid"),
        mouse=args.mouse or state.scrcpy.get("mouse_mode", "uhid"),
        no_control=args.no_control,
        stay_awake=not args.no_stay_awake,
        wake=not args.no_wake,
        background=args.bg,
        dry_run=args.dry_run,
    )


def _cmd_app(args: argparse.Namespace) -> int:
    import subprocess
    from pathlib import Path

    repo_root = Path(__file__).resolve().parents[2]
    app_bundle = repo_root / "mac-app" / "build" / "DSWorkspace.app"
    build_script = repo_root / "mac-app" / "scripts" / "build_app.sh"

    if args.rebuild or not app_bundle.exists():
        if not build_script.is_file():
            raise AdbError(f"未找到构建脚本: {build_script}")
        print("[ds-workspace] 正在编译并打包 DSWorkspace.app ...")
        rc = subprocess.call(["bash", str(build_script)])
        if rc != 0:
            raise AdbError("构建 DSWorkspace.app 失败。")

    if args.build_only:
        print(f"已构建: {app_bundle}")
        return 0

    print(f"[ds-workspace] 启动菜单栏应用: {app_bundle}")
    rc = subprocess.call(["open", str(app_bundle)])
    if rc != 0:
        raise AdbError("启动 DSWorkspace.app 失败。")
    return 0


def _cmd_window(args: argparse.Namespace) -> int:
    state = load_state()
    serial = resolve_target(
        explicit_serial=args.serial,
        transport=_transport_from_args(args),
    )
    disp_id = args.display_id
    if disp_id is None:
        displays = inspect_displays(serial)
        best = pick_best_unity_vd(displays)
        if not best:
            raise AdbError(
                "当前未找到活跃的 2D 空间浮窗 (UnityVD)。请先在眼镜中打开一个 2D 应用，或使用 `dsw mirror` 镜像主屏。"
            )
        disp_id = best.display_id
        app = best.resumed_activity or (best.activities[0] if best.activities else "未知应用")
        print(f"[ds-workspace] 自动选中 UnityVD Display #{disp_id} ({app})")

    return launch_scrcpy(
        serial=serial,
        mode="window",
        display_id=disp_id,
        fps=args.fps or int(state.scrcpy.get("mirror_fps", 60)),
        width=args.width or int(state.scrcpy.get("mirror_width", 1280)),
        audio=args.audio,
        keyboard=args.keyboard or state.scrcpy.get("keyboard_mode", "uhid"),
        mouse=args.mouse or state.scrcpy.get("window_mouse_mode", "sdk"),
        stay_awake=not args.no_stay_awake,
        wake=not args.no_wake,
        background=args.bg,
        dry_run=args.dry_run,
    )


def _cmd_wake(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    wake_device(serial)
    print(f"已唤醒眼镜 ({serial})")
    return 0


def _cmd_sleep(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    sleep_device(serial)
    print(f"已使眼镜息屏 ({serial})")
    return 0


def _cmd_stay_awake(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    val = set_stay_awake(serial, args.mode)
    print(f"已设置防休眠模式: stayon={val} ({serial})")
    return 0


def _cmd_shot(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    dest = capture_screenshot(serial, out_path=args.output, display_id=args.display_id)
    print(f"截屏已保存: {dest}")
    return 0


def _cmd_open(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    open_url(serial, args.url)
    print(f"已在眼镜中打开: {args.url}")
    return 0


def _cmd_type(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    text = read_mac_clipboard() if args.from_clipboard else args.text
    if not text:
        raise AdbError("输入内容为空。")
    type_text(serial, text, press_enter=args.enter)
    print(f"已发送 {len(text)} 个字符到眼镜 ({serial})")
    return 0


def _cmd_install(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    install_apk(serial, args.apk, launch=args.launch)
    return 0


def _cmd_logs(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    preset = "raw" if args.raw else ("inmo" if args.inmo else ("crash" if args.crash else "xr"))
    return stream_logs(serial, preset=preset, package=args.pkg, clear=args.clear)


def _cmd_keepalive(args: argparse.Namespace) -> int:
    return run_keepalive(interval=args.interval, port=args.port)


def _cmd_doctor(args: argparse.Namespace) -> int:
    print(f"=== ds-workspace v{__version__} 环境与设备自检 ===")
    adb_bin = find_binary("adb")
    scrcpy_bin = find_binary("scrcpy")
    swift_bin = find_binary("swift")
    print(f"[Mac] adb    : {adb_bin or '缺失 (brew install --cask android-platform-tools)'}")
    print(f"[Mac] scrcpy : {scrcpy_bin or '缺失 (brew install scrcpy)'}")
    print(f"[Mac] swift  : {swift_bin or '未安装 (v0.2 菜单栏 App 需要 Xcode Command Line Tools)'}")

    state = load_state()
    print(
        f"[Cfg] 已记住 : serial={state.usb_serial or '-'} | "
        f"last_ip={state.last_ip or '-'}:{state.wifi_port} | "
        f"mac={state.wlan_mac or '-'} | hotkey={state.hotkey}"
    )

    if not adb_bin:
        return 1

    devices = list_devices()
    print(f"[ADB] 当前连接设备数: {len(devices)}")
    for d in devices:
        kind = "Wi-Fi" if d.is_wifi else "USB"
        print(f"  - {d.serial:<22} [{d.state:<12}] ({kind}, model={d.model or '-'})")

    try:
        serial = resolve_target(
            explicit_serial=args.serial,
            transport=_transport_from_args(args),
            auto_connect=False,
        )
    except AdbError:
        print("[提示] 当前没有在线设备；插 USB 或唤醒眼镜后执行 `dsw connect`。")
        return 0

    report = collect_telemetry(serial, include_sensors=True)
    displays = inspect_displays(serial)
    print(f"\n[眼镜] {report.model} / {report.soc} / {report.build_id}")
    print(f"[眼镜] UHID 免 Root 权限 : {'PASS' if report.uhid_accessible else 'FAIL'}")
    if report.wifi.connected and report.wifi.ip:
        rtt = ping_rtt_ms(report.wifi.ip)
        rtt_s = f"{rtt:.1f}ms" if rtt is not None else "ping 超时(可能休眠)"
        print(
            f"[眼镜] Wi-Fi 链路        : {report.wifi.link_mbps}Mbps "
            f"(RSSI {report.wifi.rssi_dbm}dBm, 丢包 {report.wifi.lost_tx_packets}, RTT {rtt_s})"
        )
    print(f"[眼镜] 摄像头            : {report.camera_count} 颗 (活跃占用: {len(report.camera_clients)})")
    print(f"[眼镜] 活跃传感器        : {len(report.active_sensors)} 个")
    for s in report.active_sensors:
        print(f"        · {s}")
    print(f"[眼镜] 活跃显示          : {len(displays)} 个")
    for d in displays:
        print(f"        · Display #{d.display_id} ({d.label}, {d.width}x{d.height}, {d.state})")
    return 0


def _cmd_shell(args: argparse.Namespace) -> int:
    serial = resolve_target(args.serial, _transport_from_args(args))
    if args.command:
        proc = adb_run(["shell"] + args.command, serial=serial, timeout=60.0)
        if proc.stdout:
            print(proc.stdout, end="")
        if proc.stderr:
            print(proc.stderr, end="", file=sys.stderr)
        return proc.returncode
    # Interactive shell
    adb = find_binary("adb") or "adb"
    import subprocess

    return subprocess.call([adb, "-s", serial, "shell"])


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="dsw",
        description="ds-workspace: INMO Future (A311) 无线控镜与长期研发底座 CLI",
    )
    parser.add_argument("--version", action="version", version=f"ds-workspace {__version__}")
    parser.add_argument("-s", "--serial", help="显式指定 ADB 目标序列号或 IP:PORT")
    transport_group = parser.add_mutually_exclusive_group()
    transport_group.add_argument("--usb", action="store_true", help="强制使用 USB 通道")
    transport_group.add_argument("--wifi", action="store_true", help="强制使用 Wi-Fi 无线通道")

    sub = parser.add_subparsers(dest="subcommand", required=True)

    # connect
    p_conn = sub.add_parser("connect", help="连接眼镜（USB 自动切 Wi-Fi 5555，断线自动按 IP/MAC 重连）")
    p_conn.add_argument("--ip", help="手动指定眼镜 Wi-Fi IP")
    p_conn.add_argument("--port", type=int, default=5555, help="无线 ADB 端口（默认 5555）")
    p_conn.set_defaults(func=_cmd_connect)

    # status
    p_status = sub.add_parser("status", help="查看眼镜电量、温控、Wi-Fi 质量、UHID 权限与空间窗口")
    p_status.add_argument("--sensors", action="store_true", help="附带摄像头与传感器占用详情")
    p_status.add_argument("--json", action="store_true", help="以 JSON 格式输出")
    p_status.add_argument("--no-auto-connect", action="store_true", help="未连接时不自动尝试重连")
    p_status.set_defaults(func=_cmd_status)

    # windows
    p_wins = sub.add_parser("windows", help="列出 Display 0 与全部 UnityVD 空间浮窗")
    p_wins.add_argument("--all", action="store_true", help="包含 scrcpy 虚拟采集屏")
    p_wins.add_argument("--json", action="store_true", help="以 JSON 格式输出")
    p_wins.set_defaults(func=_cmd_windows)

    # control
    p_ctrl = sub.add_parser("control", help="纯 UHID 物理键鼠控镜（无视频流、零功耗，戴眼镜看空间界面）")
    p_ctrl.add_argument("--keyboard", choices=["uhid", "sdk", "aoa", "disabled"])
    p_ctrl.add_argument("--mouse", choices=["uhid", "sdk", "aoa", "disabled"])
    p_ctrl.add_argument("--bg", action="store_true", help="后台分离运行")
    p_ctrl.add_argument("--no-wake", action="store_true", help="启动前不自动唤醒眼镜")
    p_ctrl.add_argument("--no-stay-awake", action="store_true", help="不阻止眼镜休眠")
    p_ctrl.add_argument("--dry-run", action="store_true", help="仅打印 scrcpy 命令不执行")
    p_ctrl.set_defaults(func=_cmd_control)

    # mirror
    p_mir = sub.add_parser("mirror", help="在 Mac 上实时镜像眼镜主屏 (1080P) + UHID 物理键鼠控制")
    p_mir.add_argument("--display-id", type=int, default=0, help="指定镜像 Display ID（默认 0）")
    p_mir.add_argument("--fps", type=int, help="最大帧率（默认 60）")
    p_mir.add_argument("--width", type=int, help="Mac 窗口宽度（默认 1280）")
    p_mir.add_argument("--audio", action="store_true", help="转发眼镜音频到 Mac")
    p_mir.add_argument("--no-control", action="store_true", help="仅观看实时画面（搭配 DSWorkspace 菜单栏双击右 Option 控镜）")
    p_mir.add_argument("--keyboard", choices=["uhid", "sdk", "aoa", "disabled"])
    p_mir.add_argument("--mouse", choices=["uhid", "sdk", "aoa", "disabled"])
    p_mir.add_argument("--bg", action="store_true", help="后台分离运行")
    p_mir.add_argument("--no-wake", action="store_true", help="启动前不自动唤醒眼镜")
    p_mir.add_argument("--no-stay-awake", action="store_true", help="不阻止眼镜休眠")
    p_mir.add_argument("--dry-run", action="store_true", help="仅打印 scrcpy 命令不执行")
    p_mir.set_defaults(func=_cmd_mirror)

    # app
    p_app = sub.add_parser("app", help="启动原生 macOS 菜单栏无窗口键鼠桥 (DSWorkspace.app，双击右 Option 切换)")
    p_app.add_argument("--rebuild", action="store_true", help="强制重新编译 glasses-agent 与 DSWorkspace.app")
    p_app.add_argument("--build-only", action="store_true", help="仅编译打包不启动")
    p_app.set_defaults(func=_cmd_app)

    # window
    p_win = sub.add_parser("window", help="单独镜像并直接点选控制眼镜中的某个 2D 空间浮窗 (UnityVD)")
    p_win.add_argument("display_id", nargs="?", type=int, help="目标 UnityVD Display ID（省略则自动选中最新活跃浮窗）")
    p_win.add_argument("--fps", type=int, help="最大帧率（默认 60）")
    p_win.add_argument("--width", type=int, help="Mac 窗口宽度（默认 1280）")
    p_win.add_argument("--audio", action="store_true", help="转发音频")
    p_win.add_argument("--keyboard", choices=["uhid", "sdk", "aoa", "disabled"])
    p_win.add_argument("--mouse", choices=["sdk", "uhid", "aoa", "disabled"])
    p_win.add_argument("--bg", action="store_true", help="后台分离运行")
    p_win.add_argument("--no-wake", action="store_true")
    p_win.add_argument("--no-stay-awake", action="store_true")
    p_win.add_argument("--dry-run", action="store_true")
    p_win.set_defaults(func=_cmd_window)

    # wake / sleep / stay-awake
    p_wake = sub.add_parser("wake", help="唤醒眼镜屏幕")
    p_wake.set_defaults(func=_cmd_wake)

    p_sleep = sub.add_parser("sleep", help="让眼镜息屏休眠")
    p_sleep.set_defaults(func=_cmd_sleep)

    p_stay = sub.add_parser("stay-awake", help="开关开发期防休眠 (on | usb | off)")
    p_stay.add_argument("mode", choices=["on", "usb", "off"], help="on=常亮, usb=仅充电常亮, off=恢复默认")
    p_stay.set_defaults(func=_cmd_stay_awake)

    # shot
    p_shot = sub.add_parser("shot", help="截取眼镜画面保存为 PNG")
    p_shot.add_argument("output", nargs="?", help="保存路径（默认 ./captures/inmo-时间戳.png）")
    p_shot.add_argument("--display-id", type=int, help="指定物理 Display ID")
    p_shot.set_defaults(func=_cmd_shot)

    # open
    p_open = sub.add_parser("open", help="在眼镜默认浏览器中打开指定 URL")
    p_open.add_argument("url", help="要打开的网址")
    p_open.set_defaults(func=_cmd_open)

    # type
    p_type = sub.add_parser("type", help="向眼镜当前输入框发送 ASCII 文本（或从 Mac 剪贴板读取）")
    p_type.add_argument("text", nargs="?", default="", help="要发送的 ASCII 文本")
    p_type.add_argument("--from-clipboard", "-c", action="store_true", help="读取 Mac 剪贴板 (pbpaste)")
    p_type.add_argument("--enter", action="store_true", help="输入完成后发送回车键")
    p_type.set_defaults(func=_cmd_type)

    # install
    p_inst = sub.add_parser("install", help="无线/USB 安装 APK 到眼镜（支持安装后自动启动）")
    p_inst.add_argument("apk", help="APK 文件路径")
    p_inst.add_argument("--launch", "-l", action="store_true", help="安装后自动启动主入口")
    p_inst.set_defaults(func=_cmd_install)

    # logs
    p_logs = sub.add_parser("logs", help="实时过滤眼镜 logcat 日志（默认 OpenXR/Unity/INMO 预设）")
    log_mode = p_logs.add_mutually_exclusive_group()
    log_mode.add_argument("--xr", action="store_true", help="OpenXR / Unity / InmoXR 日志（默认）")
    log_mode.add_argument("--inmo", action="store_true", help="INMO 空间桌面与输入服务日志")
    log_mode.add_argument("--crash", action="store_true", help="仅查看崩溃与 Fatal 错误")
    log_mode.add_argument("--raw", action="store_true", help="完整原始日志")
    p_logs.add_argument("--pkg", help="按指定包名 PID 过滤日志")
    p_logs.add_argument("--clear", action="store_true", help="先清空旧日志缓冲")
    p_logs.set_defaults(func=_cmd_logs)

    # keepalive
    p_ka = sub.add_parser("keepalive", help="无线 ADB 断线自动重连保活守护")
    p_ka.add_argument("--interval", type=float, default=10.0, help="检测间隔秒数（默认 10s）")
    p_ka.add_argument("--port", type=int, default=5555, help="无线 ADB 端口（默认 5555）")
    p_ka.set_defaults(func=_cmd_keepalive)

    # doctor
    p_doc = sub.add_parser("doctor", help="完整环境、无线质量、UHID、摄像头与传感器自检")
    p_doc.set_defaults(func=_cmd_doctor)

    # shell
    p_sh = sub.add_parser("shell", help="直通眼镜 adb shell（自动选择当前无线/USB 目标）")
    p_sh.add_argument("command", nargs=argparse.REMAINDER, help="可选的远程 shell 命令")
    p_sh.set_defaults(func=_cmd_shell)

    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        return int(args.func(args))
    except AdbError as exc:
        print(f"[ds-workspace] 错误: {exc}", file=sys.stderr)
        return 1
    except KeyboardInterrupt:
        return 130
