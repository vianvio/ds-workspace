"""Parse Android 14 / INMO Future display topology (Display 0 + UnityVD windows)."""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Dict, List, Optional

from ds_workspace.adb import adb_shell


@dataclass
class SpatialDisplay:
    display_id: int
    name: str
    display_type: str  # INTERNAL / VIRTUAL
    width: int
    height: int
    fps: float
    state: str
    owner: Optional[str] = None
    unique_id: Optional[str] = None
    resumed_activity: Optional[str] = None
    activities: List[str] = field(default_factory=list)

    @property
    def is_unity_vd(self) -> bool:
        return self.name == "UnityVD" or (
            self.unique_id is not None and "UnityVD" in self.unique_id
        )

    @property
    def is_scrcpy(self) -> bool:
        return self.name == "scrcpy"

    @property
    def label(self) -> str:
        if self.display_id == 0:
            return "主屏 (3D空间桌面)"
        if self.is_unity_vd:
            return "2D空间浮窗 (UnityVD)"
        if self.is_scrcpy:
            return "scrcpy 虚拟采集屏"
        return f"{self.display_type} ({self.name})"


def parse_displays(dumpsys_display: str) -> List[SpatialDisplay]:
    """Extract logical displays from `dumpsys display`."""
    results: Dict[int, SpatialDisplay] = {}
    pattern = re.compile(
        r'mBaseDisplayInfo=DisplayInfo\{"([^"]*)",\s*displayId\s+(\d+),'
        r'.*?real\s+(\d+)\s*x\s*(\d+),'
        r'.*?state\s+([A-Z_]+),'
        r'.*?type\s+([A-Z_]+),'
        r'.*?uniqueId\s+"([^"]*)"'
    )
    fps_pattern = re.compile(r"fps=([0-9.]+)")
    owner_pattern = re.compile(r"owner\s+([^\s,]+)")

    for line in dumpsys_display.splitlines():
        if "mBaseDisplayInfo=DisplayInfo{" not in line:
            continue
        m = pattern.search(line)
        if not m:
            continue
        name = m.group(1)
        display_id = int(m.group(2))
        width = int(m.group(3))
        height = int(m.group(4))
        state = m.group(5)
        dtype = m.group(6)
        unique_id = m.group(7)

        m_fps = fps_pattern.search(line)
        fps = float(m_fps.group(1)) if m_fps else 60.0

        m_owner = owner_pattern.search(line)
        owner = m_owner.group(1) if m_owner else None

        results[display_id] = SpatialDisplay(
            display_id=display_id,
            name=name,
            display_type=dtype,
            width=width,
            height=height,
            fps=fps,
            state=state,
            owner=owner,
            unique_id=unique_id,
        )

    return [results[k] for k in sorted(results)]


def parse_display_activities(dumpsys_activities: str) -> Dict[int, Dict[str, object]]:
    """Map each Display #id to its resumed activity and activity stack."""
    per_display: Dict[int, Dict[str, object]] = {}
    current_id: Optional[int] = None

    disp_re = re.compile(r"^\s*Display #(\d+)\s+\(activities")
    resumed_re = re.compile(r"Resumed:\s+ActivityRecord\{[^\s]+\s+u\d+\s+([^\s}]+)")
    hist_re = re.compile(r"\*\s+Hist\s+#\d+:\s+ActivityRecord\{[^\s]+\s+u\d+\s+([^\s}]+)")

    for line in dumpsys_activities.splitlines():
        m_disp = disp_re.match(line)
        if m_disp:
            current_id = int(m_disp.group(1))
            per_display.setdefault(current_id, {"resumed": None, "activities": []})
            continue
        if current_id is None:
            continue
        if line.strip().startswith("DisplayContent") or line.strip().startswith("ResumedActivity:"):
            current_id = None
            continue

        m_res = resumed_re.search(line)
        if m_res:
            per_display[current_id]["resumed"] = m_res.group(1)
            continue

        m_hist = hist_re.search(line)
        if m_hist:
            act = m_hist.group(1)
            acts = per_display[current_id]["activities"]
            assert isinstance(acts, list)
            if act not in acts:
                acts.append(act)

    return per_display


def inspect_displays(serial: str, include_scrcpy: bool = False) -> List[SpatialDisplay]:
    """Query the device for all displays and attach active Android apps."""
    disp_raw = adb_shell("dumpsys display", serial=serial, timeout=12.0)
    act_raw = adb_shell("dumpsys activity activities", serial=serial, timeout=12.0)

    displays = parse_displays(disp_raw)
    act_map = parse_display_activities(act_raw)

    enriched: List[SpatialDisplay] = []
    for disp in displays:
        if disp.is_scrcpy and not include_scrcpy:
            continue
        info = act_map.get(disp.display_id)
        if info:
            resumed = info.get("resumed")
            disp.resumed_activity = str(resumed) if resumed else None
            acts = info.get("activities")
            if isinstance(acts, list):
                disp.activities = [str(a) for a in acts]
        enriched.append(disp)
    return enriched


def pick_best_unity_vd(displays: List[SpatialDisplay]) -> Optional[SpatialDisplay]:
    """Pick the most relevant active UnityVD window (preferring ON + non-keyboard app)."""
    vds = [d for d in displays if d.is_unity_vd]
    if not vds:
        return None

    def is_real_app(act: Optional[str]) -> bool:
        return bool(act) and "KeyBoardEmptyActivity" not in str(act)

    on_with_app = [d for d in vds if d.state == "ON" and is_real_app(d.resumed_activity)]
    if on_with_app:
        return on_with_app[-1]
    with_resumed = [d for d in vds if is_real_app(d.resumed_activity)]
    if with_resumed:
        return with_resumed[-1]
    with_acts = [d for d in vds if any(is_real_app(a) for a in d.activities)]
    if with_acts:
        return with_acts[-1]
    return vds[-1]
