"""Developer productivity utilities for INMO Future (wake, shot, logs, apk, open, keepalive)."""

from __future__ import annotations

import datetime
import re
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import List, Optional

from ds_workspace.adb import (
    AdbError,
    adb_run,
    adb_shell,
    connect_wireless,
    ping_rtt_ms,
    require_adb,
    run_cmd,
)

LOGCAT_PRESETS = {
    "xr": [
        "InmoXR:V",
        "OpenXR:V",
        "Unity:I",
        "InmoRuntime:V",
        "AndroidRuntime:E",
        "DEBUG:F",
        "*:S",
    ],
    "inmo": [
        "InmoAir3Launcher:I",
        "InmoInput:I",
        "InmoXR:V",
        "OpenXR:V",
        "AndroidRuntime:E",
        "*:S",
    ],
    "crash": [
        "AndroidRuntime:E",
        "DEBUG:F",
        "libc:F",
        "*:S",
    ],
}


def wake_device(serial: str) -> None:
    adb_shell("input keyevent KEYCODE_WAKEUP", serial=serial, timeout=8.0, check=True)


def sleep_device(serial: str) -> None:
    adb_shell("input keyevent KEYCODE_SLEEP", serial=serial, timeout=8.0, check=True)


def set_stay_awake(serial: str, mode: str) -> str:
    """Toggle `svc power stayon` (`on` -> true, `usb` -> usb, `off` -> false)."""
    mapping = {
        "on": "true",
        "true": "true",
        "usb": "usb",
        "off": "false",
        "false": "false",
    }
    if mode not in mapping:
        raise AdbError(f"不支持的模式 `{mode}`，可选：on | usb | off")
    val = mapping[mode]
    adb_shell(f"svc power stayon {val}", serial=serial, timeout=8.0, check=True)
    return val


def capture_screenshot(
    serial: str,
    out_path: Optional[str] = None,
    display_id: Optional[int] = None,
) -> Path:
    """Capture a PNG screenshot from the glasses directly to Mac disk."""
    if out_path:
        dest = Path(out_path).expanduser().resolve()
    else:
        ts = datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        suffix = f"-d{display_id}" if display_id is not None else ""
        cwd = Path.cwd()
        base_dir = (
            Path.home() / "Pictures" / "ds-workspace"
            if str(cwd) == "/" or not cwd.exists()
            else cwd / "captures"
        )
        dest = (base_dir / f"inmo-{ts}{suffix}.png").resolve()
    dest.parent.mkdir(parents=True, exist_ok=True)

    adb = require_adb()
    cmd = [adb, "-s", serial, "exec-out", "screencap", "-p"]
    if display_id is not None:
        # Android 14 `screencap -d <physical_id>` only accepts physical display ids,
        # so keep default display 0 unless explicitly requested.
        cmd += ["-d", str(display_id)]

    proc = subprocess.run(cmd, capture_output=True, timeout=15.0)
    if proc.returncode != 0 or not proc.stdout.startswith(b"\x89PNG"):
        err = proc.stderr.decode("utf-8", errors="ignore").strip()
        raise AdbError(
            f"截屏失败（请确认眼镜处于亮屏状态）: {err or '未返回有效 PNG 数据'}"
        )
    dest.write_bytes(proc.stdout)
    return dest


def open_url(serial: str, url: str) -> None:
    if not re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://", url):
        url = "https://" + url
    safe_url = shlex.quote(url)
    adb_shell(
        f"am start -a android.intent.action.VIEW -d {safe_url}",
        serial=serial,
        timeout=10.0,
        check=True,
    )


def type_text(serial: str, text: str, press_enter: bool = False) -> None:
    """Send ASCII text via `input text`; warn on non-ASCII Unicode."""
    if any(ord(ch) > 127 for ch in text):
        raise AdbError(
            "Android `input text` 仅支持 ASCII 字符。\n"
            "中文/Unicode 输入请使用 `dsw control` 或 `dsw mirror`（在 scrcpy 窗口里直接打字或 Cmd+V 粘贴，v0.2 的 glasses-agent 将原生支持无窗口中文剪贴板同步）。"
        )
    escaped = (
        text.replace("\\", "\\\\")
        .replace(" ", "%s")
        .replace('"', '\\"')
        .replace("'", "\\'")
        .replace("&", "\\&")
        .replace(";", "\\;")
        .replace("|", "\\|")
        .replace("(", "\\(")
        .replace(")", "\\)")
        .replace("<", "\\<")
        .replace(">", "\\>")
    )
    adb_shell(f'input text "{escaped}"', serial=serial, timeout=10.0, check=True)
    if press_enter:
        adb_shell("input keyevent KEYCODE_ENTER", serial=serial, timeout=8.0, check=True)


def read_mac_clipboard() -> str:
    proc = run_cmd(["pbpaste"], timeout=5.0, check=True)
    return proc.stdout


def install_apk(serial: str, apk_path: str, launch: bool = False) -> Optional[str]:
    path = Path(apk_path).expanduser().resolve()
    if not path.is_file():
        raise AdbError(f"APK 文件不存在: {path}")

    print(f"[ds-workspace] 正在安装 {path.name} → {serial} ...")
    proc = adb_run(["install", "-r", "-g", str(path)], serial=serial, timeout=120.0)
    if proc.returncode != 0:
        raise AdbError(f"APK 安装失败:\n{(proc.stdout + proc.stderr).strip()}")
    print(proc.stdout.strip() or "Success")

    if not launch:
        return None

    # Resolve package name via aapt2 / aapt if available
    pkg = _extract_apk_package(path)
    if not pkg:
        print("提示: 本地未检测到 aapt/aapt2，无法自动解析包名，请手动启动或指定包名。")
        return None

    print(f"[ds-workspace] 正在启动 {pkg} ...")
    adb_shell(
        f"monkey -p {shlex.quote(pkg)} -c android.intent.category.LAUNCHER 1",
        serial=serial,
        timeout=12.0,
    )
    return pkg


def _extract_apk_package(apk_path: Path) -> Optional[str]:
    for tool in ("aapt2", "aapt"):
        proc = run_cmd(["which", tool], timeout=3.0)
        if proc.returncode == 0 and proc.stdout.strip():
            dump = run_cmd([proc.stdout.strip(), "dump", "badging", str(apk_path)], timeout=10.0)
            m = re.search(r"package:\s+name='([^']+)'", dump.stdout)
            if m:
                return m.group(1)
    return None


def stream_logs(
    serial: str,
    preset: str = "xr",
    package: Optional[str] = None,
    clear: bool = False,
) -> int:
    adb = require_adb()
    if clear:
        adb_run(["logcat", "-c"], serial=serial, timeout=8.0)

    cmd: List[str] = [adb, "-s", serial, "logcat", "-v", "color,time"]
    if package:
        pid_out = adb_shell(f"pidof -s {shlex.quote(package)}", serial=serial, timeout=6.0)
        if not pid_out:
            raise AdbError(f"应用 `{package}` 当前未运行（未找到 PID）。")
        cmd += [f"--pid={pid_out.strip()}"]
    elif preset != "raw":
        filters = LOGCAT_PRESETS.get(preset)
        if not filters:
            raise AdbError(f"未知日志预设 `{preset}`，可选：xr | inmo | crash | raw")
        cmd += filters

    print(f"[ds-workspace] 实时日志 ({serial}, preset={package or preset}) · Ctrl+C 退出")
    try:
        proc = subprocess.run(cmd)
        return proc.returncode
    except KeyboardInterrupt:
        return 0


def run_keepalive(interval: float = 10.0, port: Optional[int] = None) -> int:
    """Keep wireless ADB alive and auto-reconnect when glasses wake up."""
    print(f"[ds-workspace] 启动无线 ADB 保活守护（每 {interval:.0f}s 检查一次，Ctrl+C 停止）")
    try:
        while True:
            ts = datetime.datetime.now().strftime("%H:%M:%S")
            try:
                serial, msg = connect_wireless(port=port)
                rtt_str = ""
                if ":" in serial:
                    ip = serial.split(":", 1)[0]
                    rtt = ping_rtt_ms(ip, timeout_sec=1.0)
                    if rtt is not None:
                        rtt_str = f" | RTT {rtt:.1f}ms"
                print(f"[{ts}] OK · {serial}{rtt_str} ({msg})")
            except AdbError as exc:
                first_line = str(exc).splitlines()[0]
                print(f"[{ts}] 等待重连 · {first_line}")
            time.sleep(interval)
    except KeyboardInterrupt:
        print("\n[ds-workspace] 保活守护已停止。", file=sys.stderr)
        return 0
