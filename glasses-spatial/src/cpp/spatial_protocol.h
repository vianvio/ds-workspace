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

enum PanelHotZone : uint8_t {
    HOTZONE_NONE        = 0,
    HOTZONE_BOTTOM_MOVE = 1, // Quest 3 bottom grab pill -> drag + carry while walking
    HOTZONE_CORNER_TL   = 2, // Top-left corner -> resize
    HOTZONE_CORNER_TR   = 3, // Top-right corner -> resize
    HOTZONE_CORNER_BL   = 4, // Bottom-left corner -> resize
    HOTZONE_CORNER_BR   = 5, // Bottom-right corner -> resize
    HOTZONE_BORDER_L    = 6, // Left border -> resize
    HOTZONE_BORDER_R    = 7, // Right border -> resize
    HOTZONE_BORDER_T    = 8, // Top border -> resize
};

enum SpatialMsgType : uint8_t {
    MSG_PING              = 0x01,
    MSG_PONG              = 0x02, // flags: bit0=renderMode(0=FullHD Office,1=OpenXR 3D), bit1=layout(0=Arc,1=Flat), bit2=ext6DoF; payload: int32 hoveredPanel, 5 floats
    MSG_PANEL_RECENTER    = 0x10, // recenter all panels cleanly in front of current head pose
    MSG_PANEL_TRANSFORM   = 0x11, // payload: float dxRight, float dyUp, float dzDepth, float scaleFactor
    MSG_PANEL_STATE       = 0x12, // payload: uint8 visible, uint8 selected, uint16 reserved, float aspect
    MSG_PANEL_POINTER     = 0x13, // payload: float u, float v
    MSG_PANEL_ROTATE      = 0x14, // flags: bit0=resetToAligned; payload: float dYawRad, float dPitchRad, float dRollRad
    MSG_WORKSPACE_LAYOUT  = 0x15, // flags: 0=CurvedArcAlign, 1=FlatWallAlign, 2=AlignCurrentLayout
    MSG_SET_RENDER_MODE   = 0x16, // flags: 0=Native Full-HD 1080p Office (single-pass + Mac VIO 6DoF), 1=Stereo 3D 6DoF (OpenXR 960x1080)
    MSG_PANEL_CARRY       = 0x17, // flags: 0=end(drop), 1=begin(follow head), 2=updateOffset(float dxRight, dyUp, dzDepth)
    MSG_VIDEO_CONFIG      = 0x20, // flags: codec (0=H264, 1=HEVC); payload: uint16 width, uint16 height + csd bytes
    MSG_VIDEO_FRAME       = 0x21, // flags: bit0=keyframe; payload: raw Annex-B H.264/HEVC access unit
    MSG_AUDIO_CONFIG      = 0x22, // payload: uint32 sampleRate, uint16 channels, uint16 bitsPerSample (PCM S16LE)
    MSG_AUDIO_DATA        = 0x23, // payload: interleaved 16-bit little-endian PCM stereo audio chunk
    MSG_SET_HAND_TRACKING = 0x30, // flags: bit0=enabled; payload: uint8 targetFps, uint8 jpegQuality, uint16 reserved
    MSG_HAND_CAMERA_FRAME = 0x31, // Glasses -> Mac; payload: uint16 w,h,rot,flags (+ optional 48B VIO/HotZone meta if flags&1) + JPEG bytes
    MSG_HAND_OVERLAY      = 0x32, // Mac -> Glasses (flags: bit0=locked, bit1=showChrome; 28B): count, gesture, targetPanel, progressPct, 6 floats
    MSG_EXTERNAL_HEAD_POS = 0x33, // Mac -> Glasses (16B): flags(bit0=valid6DoF, bit1=resetOrigin); float posX, posY, posZ, confidence
    MSG_HAND_SKELETON     = 0x34, // Mac -> Glasses (flags: bit0=visible; 4 + 268*count B): 21 Vision joints (u,v,conf) + pinch telemetry per hand
};

} // namespace dsw
