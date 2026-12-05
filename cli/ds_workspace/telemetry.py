"""Hardware telemetry & system health inspection for INMO Future (A311)."""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Dict, List, Optional

from ds_workspace.adb import adb_shell


@dataclass
class BatteryInfo:
    level: Optional[int] = None
    voltage_mv: Optional[int] = None
    temp_c: Optional[float] = None
    powered_by: str = "battery"
    status: Optional[int] = None


@dataclass
class WifiInfo:
    connected: bool = False
    ssid: Optional[str] = None
    ip: Optional[str] = None
    mac: Optional[str] = None
    rssi_dbm: Optional[int] = None
    link_mbps: Optional[int] = None
    freq_mhz: Optional[int] = None
    lost_tx_packets: Optional[int] = None


@dataclass
class TelemetryReport:
    serial: str
    model: str = "unknown"
    soc: str = "unknown"
    android_release: str = "unknown"
    sdk_int: str = "unknown"
    build_id: str = "unknown"
    wakefulness: str = "unknown"
    uhid_accessible: bool = False
    shell_groups: str = ""
    battery: BatteryInfo = field(default_factory=BatteryInfo)
    wifi: WifiInfo = field(default_factory=WifiInfo)
    temps_c: Dict[str, float] = field(default_factory=dict)
    thermal_status: Optional[int] = None
    camera_count: Optional[int] = None
    camera_clients: List[str] = field(default_factory=list)
    active_sensors: List[str] = field(default_factory=list)


def parse_battery(output: str) -> BatteryInfo:
    info = BatteryInfo()
    sources: List[str] = []
    for raw in output.splitlines():
        line = raw.strip()
        if line.startswith("AC powered: true"):
            sources.append("AC")
        elif line.startswith("USB powered: true"):
            sources.append("USB")
        elif line.startswith("Wireless powered: true"):
            sources.append("Wireless")
        elif line.startswith("level:"):
            try:
                info.level = int(line.split(":", 1)[1].strip())
            except ValueError:
                pass
        elif line.startswith("voltage:"):
            try:
                info.voltage_mv = int(line.split(":", 1)[1].strip())
            except ValueError:
                pass
        elif line.startswith("temperature:"):
            try:
                info.temp_c = int(line.split(":", 1)[1].strip()) / 10.0
            except ValueError:
                pass
        elif line.startswith("status:"):
            try:
                info.status = int(line.split(":", 1)[1].strip())
            except ValueError:
                pass
    info.powered_by = "+".join(sources) if sources else "battery"
    return info


def parse_wifi_status(output: str) -> WifiInfo:
    info = WifiInfo()
    m_conn = re.search(r'Wifi is connected to "([^"]*)"', output)
    if m_conn:
        info.connected = True
        info.ssid = m_conn.group(1)
    m_ip = re.search(r"IP:\s*/(\d{1,3}(?:\.\d{1,3}){3})", output)
    if m_ip:
        info.ip = m_ip.group(1)
    m_mac = re.search(r"MAC:\s*([0-9a-fA-F:]{11,17})", output)
    if m_mac:
        info.mac = m_mac.group(1).lower()
    m_rssi = re.search(r"RSSI:\s*(-?\d+)", output)
    if m_rssi:
        info.rssi_dbm = int(m_rssi.group(1))
    m_speed = re.search(r"Link speed:\s*(\d+)Mbps", output)
    if m_speed:
        info.link_mbps = int(m_speed.group(1))
    m_freq = re.search(r"Frequency:\s*(\d+)MHz", output)
    if m_freq:
        info.freq_mhz = int(m_freq.group(1))
    m_lost = re.search(r"lostTxPackets:\s*(\d+)", output)
    if m_lost:
        info.lost_tx_packets = int(m_lost.group(1))
    return info


def parse_thermal(output: str) -> tuple[Optional[int], Dict[str, float]]:
    status: Optional[int] = None
    temps: Dict[str, float] = {}
    m_status = re.search(r"Thermal Status:\s*(\d+)", output)
    if m_status:
        status = int(m_status.group(1))
    for m in re.finditer(
        r"Temperature\{mValue=([0-9.-]+),\s*mType=\d+,\s*mName=([^,}]+)",
        output,
    ):
        try:
            temps[m.group(2).strip()] = float(m.group(1))
        except ValueError:
            pass
    return status, temps


def parse_active_sensors(output: str) -> List[str]:
    """Return human-readable names of currently active sensors."""
    active_handles: Dict[str, str] = {}
    for line in output.splitlines():
        m = re.match(
            r"^\s*(0x[0-9a-fA-F]+)\)\s+active-count\s*=\s*(\d+);\s*.*?selected\s*=\s*([0-9.]+\s*ms)",
            line,
        )
        if m and int(m.group(2)) > 0:
            active_handles[m.group(1).lower()] = m.group(3)

    names: List[str] = []
    seen = set()
    for line in output.splitlines():
        m = re.match(r"^\s*(0x[0-9a-fA-F]+)\)\s+([^|]+)\|", line)
        if not m:
            continue
        handle = m.group(1).lower()
        if handle in active_handles and handle not in seen:
            seen.add(handle)
            names.append(f"{m.group(2).strip()} ({active_handles[handle]})")
    # Include opaque handles that had no descriptor line
    for handle, period in active_handles.items():
        if handle not in seen:
            names.append(f"{handle} ({period})")
    return names


def collect_telemetry(serial: str, include_sensors: bool = False) -> TelemetryReport:
    """Gather device health telemetry in minimal ADB round trips."""
    report = TelemetryReport(serial=serial)

    props_script = (
        'echo "MODEL=$(getprop ro.product.model)"; '
        'echo "SOC=$(getprop ro.soc.model)"; '
        'echo "REL=$(getprop ro.build.version.release)"; '
        'echo "SDK=$(getprop ro.build.version.sdk)"; '
        'echo "BUILD=$(getprop ro.build.display.id)"; '
        'echo "ID=$(id)"; '
        'echo "WAKE=$(dumpsys power | grep -m1 mWakefulness= | tr -d " ")"'
    )
    basic = adb_shell(props_script, serial=serial, timeout=12.0)
    for line in basic.splitlines():
        if line.startswith("MODEL="):
            report.model = line.split("=", 1)[1].strip() or report.model
        elif line.startswith("SOC="):
            report.soc = line.split("=", 1)[1].strip() or report.soc
        elif line.startswith("REL="):
            report.android_release = line.split("=", 1)[1].strip() or report.android_release
        elif line.startswith("SDK="):
            report.sdk_int = line.split("=", 1)[1].strip() or report.sdk_int
        elif line.startswith("BUILD="):
            report.build_id = line.split("=", 1)[1].strip() or report.build_id
        elif line.startswith("ID="):
            report.shell_groups = line.split("=", 1)[1].strip()
            report.uhid_accessible = "(uhid)" in report.shell_groups
        elif line.startswith("WAKE="):
            val = line.split("=", 1)[1].strip()
            report.wakefulness = val.replace("mWakefulness=", "")

    report.battery = parse_battery(adb_shell("dumpsys battery", serial=serial, timeout=8.0))
    report.wifi = parse_wifi_status(adb_shell("cmd wifi status", serial=serial, timeout=8.0))

    thermal_out = adb_shell("dumpsys thermalservice", serial=serial, timeout=8.0)
    report.thermal_status, report.temps_c = parse_thermal(thermal_out)

    if include_sensors:
        cam_out = adb_shell("dumpsys media.camera", serial=serial, timeout=10.0)
        m_cam = re.search(r"Number of camera devices:\s*(\d+)", cam_out)
        if m_cam:
            report.camera_count = int(m_cam.group(1))
        for m_cli in re.finditer(r"Client:\s*([^\n]+)", cam_out):
            c = m_cli.group(1).strip()
            if c and c not in report.camera_clients:
                report.camera_clients.append(c)

        sensor_out = adb_shell("dumpsys sensorservice", serial=serial, timeout=10.0)
        report.active_sensors = parse_active_sensors(sensor_out)

    return report
