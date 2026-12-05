"""Persistent configuration and device state management for ds-workspace."""

from __future__ import annotations

import json
import os
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Any, Dict, Optional

DEFAULT_CONFIG_DIR = Path(
    os.environ.get("DSW_CONFIG_DIR", str(Path.home() / ".config" / "ds-workspace"))
)
REPO_DEFAULT_CONFIG = Path(__file__).resolve().parents[2] / "config" / "default.json"


@dataclass
class DeviceState:
    """Remembered INMO glasses identity and last known network details."""

    usb_serial: Optional[str] = None
    last_ip: Optional[str] = None
    wifi_port: int = 5555
    wlan_mac: Optional[str] = None
    model: Optional[str] = None
    build_id: Optional[str] = None
    prefer_transport: str = "wifi"
    hotkey: str = "double_right_option"
    scrcpy: Dict[str, Any] = field(
        default_factory=lambda: {
            "mirror_fps": 60,
            "mirror_width": 1280,
            "mirror_audio": False,
            "keyboard_mode": "uhid",
            "mouse_mode": "uhid",
            "window_mouse_mode": "sdk",
            "stay_awake": True,
        }
    )


def get_state_path(config_dir: Optional[Path] = None) -> Path:
    base = config_dir or DEFAULT_CONFIG_DIR
    return base / "state.json"


def _load_repo_defaults() -> Dict[str, Any]:
    if REPO_DEFAULT_CONFIG.is_file():
        try:
            return json.loads(REPO_DEFAULT_CONFIG.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError):
            return {}
    return {}


def load_state(config_dir: Optional[Path] = None) -> DeviceState:
    """Load saved state merged with repository defaults."""
    defaults = _load_repo_defaults()
    state = DeviceState()
    if "wifi_port" in defaults:
        state.wifi_port = int(defaults["wifi_port"])
    if "prefer_transport" in defaults:
        state.prefer_transport = str(defaults["prefer_transport"])
    if "hotkey" in defaults:
        state.hotkey = str(defaults["hotkey"])
    if isinstance(defaults.get("scrcpy"), dict):
        state.scrcpy.update(defaults["scrcpy"])

    path = get_state_path(config_dir)
    if path.is_file():
        try:
            saved = json.loads(path.read_text(encoding="utf-8"))
            for key in (
                "usb_serial",
                "last_ip",
                "wifi_port",
                "wlan_mac",
                "model",
                "build_id",
                "prefer_transport",
                "hotkey",
            ):
                if key in saved and saved[key] is not None:
                    setattr(state, key, saved[key])
            if isinstance(saved.get("scrcpy"), dict):
                state.scrcpy.update(saved["scrcpy"])
        except (OSError, json.JSONDecodeError):
            pass
    return state


def save_state(state: DeviceState, config_dir: Optional[Path] = None) -> Path:
    """Atomically write device state to disk."""
    path = get_state_path(config_dir)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.with_suffix(".json.tmp")
    tmp_path.write_text(
        json.dumps(asdict(state), indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    tmp_path.replace(path)
    return path
