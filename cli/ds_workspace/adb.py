"""ADB transport discovery, USB-to-Wi-Fi handoff, and ARP MAC recovery."""

from __future__ import annotations

import re
import shutil
import socket
import subprocess
import time
from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple

from ds_workspace.config import DeviceState, load_state, save_state


class AdbError(RuntimeError):
    """Raised when an ADB operation fails."""


@dataclass(frozen=True)
class AdbDevice:
    serial: str
    state: str
    product: Optional[str] = None
    model: Optional[str] = None
    device: Optional[str] = None
    transport_id: Optional[str] = None

    @property
    def is_wifi(self) -> bool:
        return bool(re.match(r"^\d{1,3}(?:\.\d{1,3}){3}:\d+$", self.serial))

    @property
    def is_usb(self) -> bool:
        return not self.is_wifi

    @property
    def ip(self) -> Optional[str]:
        if self.is_wifi:
            return self.serial.split(":", 1)[0]
        return None


def find_binary(name: str) -> Optional[str]:
    found = shutil.which(name)
    if found:
        return found
    for candidate in (
        f"/opt/homebrew/bin/{name}",
        f"/usr/local/bin/{name}",
    ):
        if shutil.which(candidate):
            return candidate
    return None


def require_adb() -> str:
    adb = find_binary("adb")
    if not adb:
        raise AdbError(
            "未找到 `adb`。请先安装：brew install --cask android-platform-tools"
        )
    return adb


def run_cmd(
    args: List[str],
    timeout: float = 15.0,
    check: bool = False,
) -> subprocess.CompletedProcess[str]:
    try:
        proc = subprocess.run(
            args,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except subprocess.TimeoutExpired as exc:
        raise AdbError(f"命令超时 ({timeout}s): {' '.join(args)}") from exc
    except OSError as exc:
        raise AdbError(f"命令执行失败: {' '.join(args)} ({exc})") from exc

    if check and proc.returncode != 0:
        err = (proc.stderr or proc.stdout).strip()
        raise AdbError(f"命令返回非零退出码 ({proc.returncode}): {err}")
    return proc


def adb_run(
    args: List[str],
    serial: Optional[str] = None,
    timeout: float = 15.0,
    check: bool = False,
) -> subprocess.CompletedProcess[str]:
    adb = require_adb()
    cmd = [adb]
    if serial:
        cmd += ["-s", serial]
    cmd += args
    return run_cmd(cmd, timeout=timeout, check=check)


def adb_shell(
    command: str,
    serial: str,
    timeout: float = 15.0,
    check: bool = False,
) -> str:
    proc = adb_run(["shell", command], serial=serial, timeout=timeout, check=check)
    return proc.stdout.strip()


def parse_adb_devices(output: str) -> List[AdbDevice]:
    """Parse `adb devices -l` stdout into structured AdbDevice entries."""
    devices: List[AdbDevice] = []
    for raw_line in output.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("List of devices") or line.startswith("*"):
            continue
        parts = line.split()
        if len(parts) < 2:
            continue
        serial, state = parts[0], parts[1]
        kv: Dict[str, str] = {}
        for token in parts[2:]:
            if ":" in token:
                k, v = token.split(":", 1)
                kv[k] = v
        devices.append(
            AdbDevice(
                serial=serial,
                state=state,
                product=kv.get("product"),
                model=kv.get("model"),
                device=kv.get("device"),
                transport_id=kv.get("transport_id"),
            )
        )
    return devices


def list_devices() -> List[AdbDevice]:
    proc = adb_run(["devices", "-l"], timeout=10.0, check=True)
    return parse_adb_devices(proc.stdout)


def normalize_mac(mac: str) -> str:
    """Normalize MAC address bytes to lowercase zero-padded colon form."""
    octets = re.findall(r"[0-9a-fA-F]{1,2}", mac)
    if len(octets) != 6:
        return mac.strip().lower()
    return ":".join(f"{int(o, 16):02x}" for o in octets)


def parse_arp_table(arp_output: str) -> Dict[str, str]:
    """Parse macOS `arp -an` output into {normalized_mac: ip}."""
    mapping: Dict[str, str] = {}
    pattern = re.compile(r"\((\d{1,3}(?:\.\d{1,3}){3})\)\s+at\s+([0-9a-fA-F:]+)")
    for line in arp_output.splitlines():
        m = pattern.search(line)
        if not m:
            continue
        ip, mac = m.group(1), m.group(2)
        if mac.lower() in ("(incomplete)", "ff:ff:ff:ff:ff:ff"):
            continue
        mapping[normalize_mac(mac)] = ip
    return mapping


def lookup_ip_by_mac(target_mac: str) -> Optional[str]:
    """Find a device's current IP from macOS ARP table using its WLAN MAC."""
    norm = normalize_mac(target_mac)
    proc = run_cmd(["arp", "-an"], timeout=5.0)
    if proc.returncode != 0:
        return None
    table = parse_arp_table(proc.stdout)
    return table.get(norm)


def lookup_mac_by_ip(ip: str) -> Optional[str]:
    proc = run_cmd(["arp", "-n", ip], timeout=5.0)
    if proc.returncode != 0:
        return None
    m = re.search(r"at\s+([0-9a-fA-F:]+)", proc.stdout)
    if not m or "incomplete" in m.group(1).lower():
        return None
    return normalize_mac(m.group(1))


def ping_rtt_ms(ip: str, timeout_sec: float = 1.5) -> Optional[float]:
    wait_ms = max(200, int(timeout_sec * 1000))
    proc = run_cmd(["ping", "-c", "1", "-W", str(wait_ms), ip], timeout=timeout_sec + 2.0)
    if proc.returncode != 0:
        return None
    m = re.search(r"time=([0-9.]+)\s*ms", proc.stdout)
    return float(m.group(1)) if m else 0.0


def tcp_port_reachable(ip: str, port: int, timeout_sec: float = 1.2) -> bool:
    """Return True if a direct TCP handshake to (ip, port) succeeds from this process."""
    try:
        with socket.create_connection((ip, port), timeout=timeout_sec):
            return True
    except OSError:
        return False


def _is_local_network_block_error(output: str) -> bool:
    """Detect macOS Local Network privacy denial on a stale adb fork-server."""
    lower = output.lower()
    return (
        "no route to host" in lower
        or "host is down" in lower
        or "operation not permitted" in lower
        or "permission denied" in lower
    )


def restart_adb_server() -> None:
    """Restart the local adb daemon so it inherits the caller's macOS Local Network trust."""
    adb_run(["kill-server"], timeout=6.0)
    time.sleep(0.3)
    adb_run(["start-server"], timeout=10.0)
    time.sleep(0.5)


def wait_for_device(
    serial: str,
    timeout_sec: float = 5.0,
    poll_interval: float = 0.4,
) -> Optional[AdbDevice]:
    """Poll `adb devices -l` until `serial` returns to `device` state."""
    deadline = time.monotonic() + timeout_sec
    while True:
        dev = select_device(list_devices(), explicit_serial=serial)
        if dev:
            return dev
        if time.monotonic() >= deadline:
            return None
        time.sleep(poll_interval)


def _adb_connect_with_recovery(
    ip: str,
    port: int,
    state: DeviceState,
    timeout: float = 8.0,
) -> Tuple[Optional[AdbDevice], str]:
    """Connect to ip:port via ADB, clearing stale offline entries and auto-healing
    a macOS Local Network-blocked adb fork-server when TCP is directly reachable."""
    endpoint = f"{ip}:{port}"
    existing = [d for d in list_devices() if d.serial == endpoint]
    if existing and existing[0].state != "device":
        adb_run(["disconnect", endpoint], timeout=5.0)

    proc = adb_run(["connect", endpoint], timeout=timeout)
    out = (proc.stdout + proc.stderr).strip()
    dev = select_device(list_devices(), explicit_serial=endpoint, state=state)
    if dev:
        return dev, out

    if _is_local_network_block_error(out) and tcp_port_reachable(ip, port, timeout_sec=1.5):
        restart_adb_server()
        proc = adb_run(["connect", endpoint], timeout=timeout)
        out = (proc.stdout + proc.stderr).strip()
        dev = select_device(list_devices(), explicit_serial=endpoint, state=state)
        if dev:
            return dev, out

    return None, out


def get_device_wlan_info(serial: str) -> Tuple[Optional[str], Optional[str]]:
    """Return (ip, normalized_mac) from device wlan0 / wifi status."""
    ip: Optional[str] = None
    mac: Optional[str] = None

    ip_out = adb_shell(
        "ip -4 addr show wlan0 | awk '/inet /{print $2}' | cut -d/ -f1",
        serial=serial,
        timeout=8.0,
    )
    if ip_out and re.match(r"^\d{1,3}(?:\.\d{1,3}){3}$", ip_out.splitlines()[0].strip()):
        ip = ip_out.splitlines()[0].strip()

    wifi_out = adb_shell("cmd wifi status", serial=serial, timeout=8.0)
    m_mac = re.search(r"MAC:\s*([0-9a-fA-F:]{11,17})", wifi_out)
    if m_mac:
        mac = normalize_mac(m_mac.group(1))
    if not ip:
        m_ip = re.search(r"IP:\s*/(\d{1,3}(?:\.\d{1,3}){3})", wifi_out)
        if m_ip:
            ip = m_ip.group(1)
    if ip and not mac:
        mac = lookup_mac_by_ip(ip)
    return ip, mac


def update_state_from_device(serial: str, state: DeviceState) -> DeviceState:
    """Refresh persistent device metadata (serial, model, build, IP, MAC)."""
    props_out = adb_shell(
        "echo MODEL=$(getprop ro.product.model); "
        "echo BUILD=$(getprop ro.build.display.id); "
        "echo SERIAL=$(getprop ro.serialno)",
        serial=serial,
        timeout=8.0,
    )
    for line in props_out.splitlines():
        if line.startswith("MODEL="):
            val = line.split("=", 1)[1].strip()
            if val:
                state.model = val
        elif line.startswith("BUILD="):
            val = line.split("=", 1)[1].strip()
            if val:
                state.build_id = val
        elif line.startswith("SERIAL="):
            val = line.split("=", 1)[1].strip()
            if val:
                state.usb_serial = val

    ip, mac = get_device_wlan_info(serial)
    if ip:
        state.last_ip = ip
    if mac:
        state.wlan_mac = mac
    save_state(state)
    return state


def select_device(
    devices: List[AdbDevice],
    explicit_serial: Optional[str] = None,
    transport: str = "auto",
    state: Optional[DeviceState] = None,
) -> Optional[AdbDevice]:
    """Select the best connected online AdbDevice according to transport policy."""
    online = [d for d in devices if d.state == "device"]
    if not online:
        return None

    if explicit_serial:
        for d in online:
            if d.serial == explicit_serial:
                return d
        return None

    def score(d: AdbDevice) -> Tuple[int, int]:
        # Higher is better: (transport match, known device match)
        known = 0
        if state:
            if d.serial == state.usb_serial:
                known = 2
            elif state.last_ip and d.ip == state.last_ip:
                known = 2
        if d.model and "IMA301" in d.model.upper():
            known = max(known, 1)

        pref = transport
        if pref == "auto":
            pref = state.prefer_transport if state else "wifi"

        if pref == "usb":
            t_score = 2 if d.is_usb else 0
        else:  # prefer wifi
            t_score = 2 if d.is_wifi else 1
        return (t_score, known)

    if transport == "usb":
        usb_only = [d for d in online if d.is_usb]
        return max(usb_only, key=score) if usb_only else None
    if transport == "wifi":
        wifi_only = [d for d in online if d.is_wifi]
        return max(wifi_only, key=score) if wifi_only else None

    return max(online, key=score)


def connect_wireless(
    ip: Optional[str] = None,
    port: Optional[int] = None,
    usb_only: bool = False,
) -> Tuple[str, str]:
    """Ensure glasses are connected, automatically promoting USB to Wi-Fi TCP/IP.

    Returns (target_serial, human_summary).
    """
    state = load_state()
    target_port = port or state.wifi_port or 5555
    devices = list_devices()

    if usb_only:
        usb_dev = select_device(devices, transport="usb", state=state)
        if not usb_dev:
            raise AdbError("未检测到 USB 连接的眼镜，请检查 USB-C 线与 USB 调试授权。")
        update_state_from_device(usb_dev.serial, state)
        return usb_dev.serial, f"已通过 USB 连接 ({usb_dev.serial})"

    # 1. If explicit IP requested, try connecting directly first.
    if ip:
        endpoint = f"{ip}:{target_port}"
        dev, out = _adb_connect_with_recovery(ip, target_port, state, timeout=10.0)
        if dev:
            state.last_ip = ip
            state.wifi_port = target_port
            update_state_from_device(dev.serial, state)
            return dev.serial, f"已通过 Wi-Fi 连接 ({dev.serial})"
        raise AdbError(f"无法无线连接到 {endpoint}: {out}")

    # 2. If USB is connected, wake glasses, grab wlan0 IP, enable tcpip 5555 only if needed, and connect!
    usb_dev = select_device(devices, transport="usb", state=state)
    wifi_dev = select_device(devices, transport="wifi", state=state)

    if usb_dev:
        adb_shell("input keyevent KEYCODE_WAKEUP", serial=usb_dev.serial, timeout=8.0)
        wlan_ip, wlan_mac = get_device_wlan_info(usb_dev.serial)
        if wlan_mac:
            state.wlan_mac = wlan_mac

        if wlan_ip:
            endpoint = f"{wlan_ip}:{target_port}"
            if wifi_dev and wifi_dev.serial == endpoint:
                # Already connected wirelessly on the exact right IP.
                update_state_from_device(wifi_dev.serial, state)
                return wifi_dev.serial, f"无线调试已在线 ({wifi_dev.serial})，可随时拔线"

            # Fast path: if adbd is already listening on target_port, connect directly
            # without running `adb tcpip` (which restarts adbd and drops USB for ~2.5s).
            current_tcp_port = adb_shell("getprop service.adb.tcp.port", serial=usb_dev.serial, timeout=5.0)
            new_wifi: Optional[AdbDevice] = None
            if current_tcp_port == str(target_port) or tcp_port_reachable(wlan_ip, target_port, timeout_sec=0.8):
                new_wifi, _ = _adb_connect_with_recovery(wlan_ip, target_port, state, timeout=8.0)

            did_tcpip = False
            if not new_wifi:
                adb_run(["tcpip", str(target_port)], serial=usb_dev.serial, timeout=10.0, check=True)
                did_tcpip = True
                for attempt in range(2):
                    time.sleep(1.5 if attempt == 0 else 1.0)
                    new_wifi, _ = _adb_connect_with_recovery(wlan_ip, target_port, state, timeout=8.0)
                    if new_wifi:
                        break

            if new_wifi:
                state.last_ip = wlan_ip
                state.wifi_port = target_port
                update_state_from_device(new_wifi.serial, state)
                return (
                    new_wifi.serial,
                    f"已从 USB ({usb_dev.serial}) 自动切换至无线调试 ({new_wifi.serial})，现在可以拔掉 USB 线",
                )

            # `adb tcpip` restarts adbd and briefly disconnects USB (~2-4s for FUNCTIONFS_BIND).
            # Wait for USB to re-enumerate so downstream callers never see an empty device list.
            if did_tcpip:
                wait_for_device(usb_dev.serial, timeout_sec=5.0)

        # Fallback to USB if glasses have no Wi-Fi IP or Wi-Fi ADB could not connect
        update_state_from_device(usb_dev.serial, state)
        return (
            usb_dev.serial,
            f"已通过 USB 连接 ({usb_dev.serial})；无线调试暂未连上，已保留 USB 通道",
        )

    # 3. No USB: check if Wi-Fi ADB is already attached and alive.
    if wifi_dev:
        try:
            adb_shell("echo ok", serial=wifi_dev.serial, timeout=5.0, check=True)
            update_state_from_device(wifi_dev.serial, state)
            return wifi_dev.serial, f"无线调试已在线 ({wifi_dev.serial})"
        except AdbError:
            # Stale TCP entry: disconnect and try fresh reconnect below
            adb_run(["disconnect", wifi_dev.serial], timeout=5.0)

    # 4. Try reconnecting to saved last_ip or MAC-discovered IP via ARP table.
    candidate_ips: List[str] = []
    if state.last_ip:
        candidate_ips.append(state.last_ip)
    if state.wlan_mac:
        arp_ip = lookup_ip_by_mac(state.wlan_mac)
        if arp_ip and arp_ip not in candidate_ips:
            candidate_ips.insert(0, arp_ip)

    errors: List[str] = []
    for cand_ip in candidate_ips:
        endpoint = f"{cand_ip}:{target_port}"
        dev, out = _adb_connect_with_recovery(cand_ip, target_port, state, timeout=8.0)
        if dev:
            state.last_ip = cand_ip
            state.wifi_port = target_port
            update_state_from_device(dev.serial, state)
            return dev.serial, f"已自动重连无线调试 ({dev.serial})"
        errors.append(f"{endpoint}: {out}")

    hint = (
        "未能连接到眼镜。\n"
        "可能原因：\n"
        "  1) 眼镜处于休眠状态（戴上眼镜或按一下电源键唤醒后重试 `dsw connect`）；\n"
        "  2) 眼镜重启过导致 5555 端口复位（插一次 USB-C 线后执行 `dsw connect` 即可自动切回无线）。"
    )
    if errors:
        hint += "\n尝试记录：\n  " + "\n  ".join(errors)
    raise AdbError(hint)


def resolve_target(
    explicit_serial: Optional[str] = None,
    transport: str = "auto",
    auto_connect: bool = True,
) -> str:
    """Resolve an online ADB target serial, auto-reconnecting wireless if needed."""
    state = load_state()
    devices = list_devices()
    chosen = select_device(
        devices,
        explicit_serial=explicit_serial,
        transport=transport,
        state=state,
    )
    if chosen:
        return chosen.serial

    if auto_connect and not explicit_serial and transport != "usb":
        serial, _ = connect_wireless()
        return serial

    raise AdbError(
        "当前没有可用的在线眼镜设备。请先执行 `dsw connect` 检查 USB 或无线连接。"
    )
