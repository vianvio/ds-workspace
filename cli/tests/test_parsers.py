"""Unit tests for ds-workspace parsers, device selection, state, and scrcpy builders."""

from __future__ import annotations

import tempfile
import unittest
from pathlib import Path
from unittest import mock

from ds_workspace.adb import (
    AdbDevice,
    normalize_mac,
    parse_adb_devices,
    parse_arp_table,
    select_device,
)
from ds_workspace.config import DeviceState, load_state, save_state
from ds_workspace.control import build_scrcpy_cmd
from ds_workspace.display import (
    parse_display_activities,
    parse_displays,
    pick_best_unity_vd,
)
from ds_workspace.telemetry import (
    parse_active_sensors,
    parse_battery,
    parse_thermal,
    parse_wifi_status,
)


SAMPLE_ADB_DEVICES = """List of devices attached
INMO_SAMPLE_SN01       device usb:34603008X product:IMA301 model:IMA301 device:IMA301 transport_id:5
192.168.1.50:5555      device product:IMA301 model:IMA301 device:IMA301 transport_id:6
"""

SAMPLE_ARP = """? (192.168.1.1) at 00:11:22:33:44:55 on en0 ifscope [ethernet]
? (192.168.1.50) at aa:bb:cc:40:4:14 on en0 ifscope [ethernet]
? (192.168.1.255) at ff:ff:ff:ff:ff:ff on en0 ifscope [ethernet]
"""

SAMPLE_DUMPSYS_DISPLAY = """
    mBaseDisplayInfo=DisplayInfo{"内置屏幕", displayId 0, displayGroupId 0, FLAG_SECURE, real 1920 x 1080, largest app 1920 x 1080, mode 2, modes [{id=1, width=1920, height=1080, fps=90.0}], state ON, committedState ON, type INTERNAL, uniqueId "local:4630947039571902850"}
    mBaseDisplayInfo=DisplayInfo{"UnityVD", displayId 19, displayGroupId 0, FLAG_PRIVATE, real 1920 x 1080, mode 22, modes [{id=22, width=1920, height=1080, fps=60.0}], state OFF, type VIRTUAL, uniqueId "virtual:com.inmo.InmoAir3Launcher,1000,UnityVD,0", owner com.inmo.InmoAir3Launcher (uid 1000)}
    mBaseDisplayInfo=DisplayInfo{"UnityVD", displayId 28, displayGroupId 0, FLAG_PRIVATE, real 1920 x 1080, mode 31, modes [{id=31, width=1920, height=1080, fps=60.0}], state ON, type VIRTUAL, uniqueId "virtual:com.inmo.InmoAir3Launcher,1000,UnityVD,1", owner com.inmo.InmoAir3Launcher (uid 1000)}
"""

SAMPLE_ACTIVITIES = """
Display #28 (activities from top to bottom):
      * Hist  #1: ActivityRecord{6424771 u0 com.android.settings/.SubSettings t75}
      * Hist  #0: ActivityRecord{e35e4b5 u0 com.android.settings/.Settings t75}
    Resumed: ActivityRecord{6424771 u0 com.android.settings/.SubSettings t75}
Display #19 (activities from top to bottom):
Display #0 (activities from top to bottom):
    * Hist  #0: ActivityRecord{d5f6416 u0 com.inmo.InmoAir3Launcher/com.unity3d.player.CustomUnityPlayerActivity t56}
    Resumed: ActivityRecord{d5f6416 u0 com.inmo.InmoAir3Launcher/com.unity3d.player.CustomUnityPlayerActivity t56}
"""

SAMPLE_WIFI = """Wifi is enabled
Wifi is connected to "Lab5G"
WifiInfo: SSID: "Lab5G", BSSID: 00:11:22:33:44:55, MAC: aa:bb:cc:40:24:14, IP: /192.168.1.50, RSSI: -40, Link speed: 866Mbps, Frequency: 5805MHz
lostTxPackets: 0
"""

SAMPLE_BATTERY = """Current Battery Service state:
  AC powered: true
  USB powered: false
  level: 40
  voltage: 3660
  temperature: 300
  status: 3
"""

SAMPLE_THERMAL = """Thermal Status: 0
Cached temperatures:
	Temperature{mValue=26.0, mType=2, mName=battery, mStatus=0}
	Temperature{mValue=41.5, mType=0, mName=CPU5, mStatus=0}
	Temperature{mValue=35.4, mType=1, mName=GPU1, mStatus=0}
"""

SAMPLE_SENSORS = """
0x0000000b) active-count = 2; sampling_period(ms) = {20.0, 1.2}, selected = 1.25 ms; batching_period(ms) = {0.0, 0.0}, selected = 0.00 ms
0x00000029) active-count = 1; sampling_period(ms) = {1.2}, selected = 1.25 ms; batching_period(ms) = {0.0}, selected = 0.00 ms
0x0000000b) icm456xx Accelerometer Non-wakeup | TDK-Invensense | ver: 265
0x00000029) icm456xx Gyroscope Non-wakeup | TDK-Invensense | ver: 265
"""


class TestParsers(unittest.TestCase):
    def test_parse_adb_devices_and_selection(self) -> None:
        devs = parse_adb_devices(SAMPLE_ADB_DEVICES)
        self.assertEqual(len(devs), 2)
        self.assertTrue(devs[0].is_usb)
        self.assertTrue(devs[1].is_wifi)
        self.assertEqual(devs[1].ip, "192.168.1.50")

        state = DeviceState(usb_serial="INMO_SAMPLE_SN01", last_ip="192.168.1.50", prefer_transport="wifi")
        self.assertEqual(select_device(devs, transport="auto", state=state).serial, "192.168.1.50:5555")
        self.assertEqual(select_device(devs, transport="usb", state=state).serial, "INMO_SAMPLE_SN01")
        self.assertEqual(select_device(devs, transport="wifi", state=state).serial, "192.168.1.50:5555")

    def test_mac_normalization_and_arp_parse(self) -> None:
        self.assertEqual(normalize_mac("AA:BB:CC:40:4:14"), "aa:bb:cc:40:04:14")
        table = parse_arp_table(SAMPLE_ARP)
        self.assertEqual(table["aa:bb:cc:40:04:14"], "192.168.1.50")
        self.assertNotIn("ff:ff:ff:ff:ff:ff", table)

    def test_display_and_unity_vd_parsing(self) -> None:
        displays = parse_displays(SAMPLE_DUMPSYS_DISPLAY)
        self.assertEqual([d.display_id for d in displays], [0, 19, 28])
        self.assertFalse(displays[0].is_unity_vd)
        self.assertTrue(displays[1].is_unity_vd)
        self.assertTrue(displays[2].is_unity_vd)

        acts = parse_display_activities(SAMPLE_ACTIVITIES)
        for d in displays:
            if d.display_id in acts:
                d.resumed_activity = acts[d.display_id]["resumed"]
                d.activities = acts[d.display_id]["activities"]

        best = pick_best_unity_vd(displays)
        self.assertIsNotNone(best)
        assert best is not None
        self.assertEqual(best.display_id, 28)
        self.assertEqual(best.resumed_activity, "com.android.settings/.SubSettings")

    def test_telemetry_parsers(self) -> None:
        bat = parse_battery(SAMPLE_BATTERY)
        self.assertEqual(bat.level, 40)
        self.assertEqual(bat.voltage_mv, 3660)
        self.assertAlmostEqual(bat.temp_c or 0.0, 30.0)
        self.assertEqual(bat.powered_by, "AC")

        wifi = parse_wifi_status(SAMPLE_WIFI)
        self.assertTrue(wifi.connected)
        self.assertEqual(wifi.ssid, "Lab5G")
        self.assertEqual(wifi.ip, "192.168.1.50")
        self.assertEqual(wifi.link_mbps, 866)
        self.assertEqual(wifi.rssi_dbm, -40)
        self.assertEqual(wifi.lost_tx_packets, 0)

        status, temps = parse_thermal(SAMPLE_THERMAL)
        self.assertEqual(status, 0)
        self.assertAlmostEqual(temps["CPU5"], 41.5)
        self.assertAlmostEqual(temps["GPU1"], 35.4)

        sensors = parse_active_sensors(SAMPLE_SENSORS)
        self.assertEqual(len(sensors), 2)
        self.assertIn("icm456xx Accelerometer Non-wakeup (1.25 ms)", sensors)

    def test_state_roundtrip(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            cfg_dir = Path(tmp)
            st = DeviceState(
                usb_serial="INMO_SAMPLE_SN01",
                last_ip="192.168.1.50",
                wlan_mac="aa:bb:cc:40:24:14",
                hotkey="double_right_option",
            )
            save_state(st, config_dir=cfg_dir)
            loaded = load_state(config_dir=cfg_dir)
            self.assertEqual(loaded.usb_serial, "INMO_SAMPLE_SN01")
            self.assertEqual(loaded.last_ip, "192.168.1.50")
            self.assertEqual(loaded.wlan_mac, "aa:bb:cc:40:24:14")
            self.assertEqual(loaded.hotkey, "double_right_option")

    def test_build_scrcpy_cmd(self) -> None:
        with mock.patch("ds_workspace.control.require_scrcpy", return_value="/opt/homebrew/bin/scrcpy"):
            ctrl = build_scrcpy_cmd("192.168.1.50:5555", mode="control")
            self.assertIn("--no-video", ctrl)
            self.assertIn("--keyboard=uhid", ctrl)
            self.assertIn("--mouse=uhid", ctrl)
            self.assertIn("--stay-awake", ctrl)

            win = build_scrcpy_cmd("192.168.1.50:5555", mode="window", display_id=28)
            self.assertIn("--display-id=28", win)
            self.assertIn("--mouse=sdk", win)


if __name__ == "__main__":
    unittest.main()
