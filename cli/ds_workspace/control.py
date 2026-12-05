"""scrcpy session launcher for UHID keyboard/mouse control and spatial mirroring."""

from __future__ import annotations

import subprocess
import sys
from typing import List, Optional

from ds_workspace.adb import AdbError, adb_shell, find_binary


def require_scrcpy() -> str:
    scrcpy = find_binary("scrcpy")
    if not scrcpy:
        raise AdbError("未找到 `scrcpy`。请先安装：brew install scrcpy")
    return scrcpy


def build_scrcpy_cmd(
    serial: str,
    mode: str,
    display_id: Optional[int] = None,
    fps: int = 60,
    width: int = 1280,
    audio: bool = False,
    keyboard: str = "uhid",
    mouse: Optional[str] = None,
    no_control: bool = False,
    stay_awake: bool = True,
    title: Optional[str] = None,
    extra_args: Optional[List[str]] = None,
) -> List[str]:
    """Build deterministic scrcpy command line for control / mirror / window modes."""
    scrcpy = require_scrcpy()
    cmd: List[str] = [scrcpy, "-s", serial]

    if mode == "control":
        cmd += ["--no-video", "--no-audio"]
        mouse_mode = mouse or "uhid"
        win_title = title or f"ds-workspace 键鼠控镜 ({serial}) · 左Option释放"
    elif mode == "mirror":
        disp = 0 if display_id is None else display_id
        cmd += [f"--display-id={disp}", f"--max-fps={fps}", f"--window-width={width}"]
        if not audio:
            cmd.append("--no-audio")
        mouse_mode = mouse or "uhid"
        if no_control:
            win_title = title or f"ds-workspace 眼镜画面 Display {disp} ({serial}) · 双击右Option控镜"
        else:
            win_title = title or f"ds-workspace 画面镜像 Display {disp} ({serial}) · 左Option释放"
    elif mode == "window":
        if display_id is None:
            raise ValueError("window mode requires display_id")
        cmd += [f"--display-id={display_id}", f"--max-fps={fps}", f"--window-width={width}"]
        if not audio:
            cmd.append("--no-audio")
        # Default to SDK mouse for isolated 2D UnityVD window direct clicking
        mouse_mode = mouse or "sdk"
        win_title = title or f"ds-workspace 独立浮窗 Display {display_id} ({serial})"
    else:
        raise ValueError(f"Unsupported scrcpy mode: {mode}")

    if no_control:
        cmd.append("--no-control")
    else:
        if keyboard:
            cmd.append(f"--keyboard={keyboard}")
        if mouse_mode:
            cmd.append(f"--mouse={mouse_mode}")
        if stay_awake:
            cmd.append("--stay-awake")
    cmd.append(f"--window-title={win_title}")

    if extra_args:
        cmd += extra_args
    return cmd


def launch_scrcpy(
    serial: str,
    mode: str,
    display_id: Optional[int] = None,
    fps: int = 60,
    width: int = 1280,
    audio: bool = False,
    keyboard: str = "uhid",
    mouse: Optional[str] = None,
    no_control: bool = False,
    stay_awake: bool = True,
    wake: bool = True,
    background: bool = False,
    title: Optional[str] = None,
    dry_run: bool = False,
    extra_args: Optional[List[str]] = None,
) -> int:
    cmd = build_scrcpy_cmd(
        serial=serial,
        mode=mode,
        display_id=display_id,
        fps=fps,
        width=width,
        audio=audio,
        keyboard=keyboard,
        mouse=mouse,
        no_control=no_control,
        stay_awake=stay_awake,
        title=title,
        extra_args=extra_args,
    )

    if dry_run:
        print(" ".join(cmd))
        return 0

    if wake:
        try:
            adb_shell("input keyevent KEYCODE_WAKEUP", serial=serial, timeout=6.0)
        except AdbError:
            pass

    print(f"[ds-workspace] 启动模式: {mode} | 目标设备: {serial}")
    if mode in ("control", "mirror") and (mouse or "uhid") == "uhid":
        print("  提示: 点击窗口接管键鼠 → 按左 Option 释放回 Mac → Option+K 进物理键盘设置")

    if background:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        print(f"  已在后台启动 (PID={proc.pid})")
        return 0

    try:
        completed = subprocess.run(cmd)
        return completed.returncode
    except KeyboardInterrupt:
        print("\n[ds-workspace] 已退出控镜会话。", file=sys.stderr)
        return 0
