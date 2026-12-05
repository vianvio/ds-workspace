#!/usr/bin/env python3
"""CLI probe & controller for `glasses-spatial` TCP 27300 Direct LAN protocol."""

from __future__ import annotations

import argparse
import os
import socket
import struct
import sys

MAGIC = 0x5344
PORT = 27300

MSG_PING = 0x01
MSG_PONG = 0x02
MSG_PANEL_RECENTER = 0x10
MSG_PANEL_TRANSFORM = 0x11
MSG_PANEL_STATE = 0x12
MSG_PANEL_POINTER = 0x13


def pack_msg(msg_type: int, panel_id: int = 0, flags: int = 0, seq: int = 1, payload: bytes = b"") -> bytes:
    hdr = struct.pack("<HBBIII", MAGIC, msg_type, panel_id, flags, len(payload), seq)
    return hdr + payload


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise EOFError("connection closed")
        buf.extend(chunk)
    return bytes(buf)


def main() -> int:
    ap = argparse.ArgumentParser(description="Control DS Workspace 6DoF on INMO Future")
    ap.add_argument("--host", default=os.environ.get("DSW_GLASSES_IP", "127.0.0.1"), help="Glasses LAN IP (or set DSW_GLASSES_IP)")
    ap.add_argument("--port", type=int, default=PORT)
    sub = ap.add_subparsers(dest="cmd", required=True)

    sub.add_parser("ping", help="Query live 6DoF head pose & hovered panel")
    sub.add_parser("recenter", help="Recenter all 6DoF spatial screens in front of head")

    p_tr = sub.add_parser("transform", help="Move / push-pull depth / scale a panel")
    p_tr.add_argument("--panel", type=int, default=0)
    p_tr.add_argument("--dx", type=float, default=0.0, help="Meters right")
    p_tr.add_argument("--dy", type=float, default=0.0, help="Meters up")
    p_tr.add_argument("--dz", type=float, default=0.0, help="Meters depth (+farther, -closer)")
    p_tr.add_argument("--scale", type=float, default=1.0, help="Scale multiplier")

    args = ap.parse_args()

    with socket.create_connection((args.host, args.port), timeout=5.0) as sock:
        sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
        if args.cmd == "ping":
            sock.sendall(pack_msg(MSG_PING, seq=42))
            hdr = recv_exact(sock, 16)
            magic, mtype, panel_id, flags, pay_len, seq = struct.unpack("<HBBIII", hdr)
            pay = recv_exact(sock, pay_len) if pay_len else b""
            if magic != MAGIC or mtype != MSG_PONG or len(pay) < 24:
                print(f"Unexpected reply: magic=0x{magic:04x} type={mtype} len={len(pay)}", file=sys.stderr)
                return 1
            hovered, hx, hy, hz, yaw, pitch = struct.unpack("<ifffff", pay[:24])
            print(
                f"PONG seq={seq} hoveredPanel={hovered} "
                f"headPos=({hx:.3f}, {hy:.3f}, {hz:.3f})m "
                f"yaw={yaw * 57.2958:.1f}deg pitch={pitch * 57.2958:.1f}deg"
            )
        elif args.cmd == "recenter":
            sock.sendall(pack_msg(MSG_PANEL_RECENTER, seq=1))
            print("Sent MSG_PANEL_RECENTER")
        elif args.cmd == "transform":
            pay = struct.pack("<ffff", args.dx, args.dy, args.dz, args.scale)
            sock.sendall(pack_msg(MSG_PANEL_TRANSFORM, panel_id=args.panel, payload=pay))
            print(f"Sent MSG_PANEL_TRANSFORM panel={args.panel} dx={args.dx} dy={args.dy} dz={args.dz} scale={args.scale}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
