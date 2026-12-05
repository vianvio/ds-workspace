#pragma once

#include <cstdint>

namespace dsw {

/*
 * Direct LAN binary protocol between Mac Spatial Display Hub (`DSWorkspace.app`)
 * and `glasses-spatial` (TCP port 27300).
 *
 * Fixed 16-byte little-endian header followed by `payloadLen` bytes:
 *   [0..1]  uint16 magic      = 0x5344 ('D','S')
 *   [2]     uint8  type
 *   [3]     uint8  panelId    (0..3)
 *   [4..7]  uint32 flags      (e.g. keyframe / codec / mode)
 *   [8..11] uint32 payloadLen (max 4 MiB)
 *   [12..15]uint32 seq        (monotonic frame/cmd sequence)
 */
constexpr uint16_t kSpatialMagic = 0x5344;
constexpr uint16_t kSpatialPort  = 27300;
constexpr uint32_t kSpatialHeaderSize = 16;
constexpr uint32_t kSpatialMaxPayload = 4 * 1024 * 1024;

enum SpatialMsgType : uint8_t {
    MSG_PING            = 0x01,
    MSG_PONG            = 0x02, // payload: int32 hoveredPanelId, float headX, headY, headZ, yaw, pitch
    MSG_PANEL_RECENTER  = 0x10, // recenter all panels cleanly in front of current 6DoF head pose
    MSG_PANEL_TRANSFORM = 0x11, // payload: float dxRight, float dyUp, float dzDepth, float scaleFactor
    MSG_PANEL_STATE     = 0x12, // payload: uint8 visible, uint8 selected, uint16 reserved, float aspect
    MSG_PANEL_POINTER   = 0x13, // payload: float u, float v
    MSG_VIDEO_CONFIG    = 0x20, // flags: codec (0=H264, 1=HEVC); payload: uint16 width, uint16 height + csd bytes
    MSG_VIDEO_FRAME     = 0x21, // flags: bit0=keyframe; payload: raw Annex-B H.264/HEVC access unit
};

} // namespace dsw
