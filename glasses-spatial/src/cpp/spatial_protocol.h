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
    MSG_PING             = 0x01,
    MSG_PONG             = 0x02, // flags: bit0=renderMode(0=FullHD,1=OpenXR6DoF), bit1=layout(0=Arc,1=Flat); payload: int32 hoveredPanel, 6 floats
    MSG_PANEL_RECENTER   = 0x10, // recenter all panels cleanly in front of current head pose
    MSG_PANEL_TRANSFORM  = 0x11, // payload: float dxRight, float dyUp, float dzDepth, float scaleFactor
    MSG_PANEL_STATE      = 0x12, // payload: uint8 visible, uint8 selected, uint16 reserved, float aspect
    MSG_PANEL_POINTER    = 0x13, // payload: float u, float v
    MSG_PANEL_ROTATE     = 0x14, // flags: bit0=resetToAligned; payload: float dYawRad, float dPitchRad, float dRollRad
    MSG_WORKSPACE_LAYOUT = 0x15, // flags: 0=CurvedArcAlign, 1=FlatWallAlign, 2=AlignCurrentLayout
    MSG_SET_RENDER_MODE  = 0x16, // flags: 0=Full-HD 6DoF 1920x1080 (binocular=false split-tile), 1=Stereo 3D 6DoF (960x1080)
    MSG_VIDEO_CONFIG     = 0x20, // flags: codec (0=H264, 1=HEVC); payload: uint16 width, uint16 height + csd bytes
    MSG_VIDEO_FRAME      = 0x21, // flags: bit0=keyframe; payload: raw Annex-B H.264/HEVC access unit
    MSG_AUDIO_CONFIG     = 0x22, // payload: uint32 sampleRate, uint16 channels, uint16 bitsPerSample (PCM S16LE)
    MSG_AUDIO_DATA       = 0x23, // payload: interleaved 16-bit little-endian PCM stereo audio chunk
    MSG_SET_HAND_TRACKING = 0x30, // flags: bit0=enabled; payload: uint8 targetFps, uint8 jpegQuality, uint16 reserved
    MSG_HAND_CAMERA_FRAME = 0x31, // Glasses -> Mac; payload: uint16 width, uint16 height, uint16 rotationDeg, uint16 flags + JPEG bytes
    MSG_HAND_OVERLAY     = 0x32, // Mac -> Glasses (28B): uint8 count, uint8 gestureState, uint8 targetPanel, uint8 progressPct, 6 floats (h0u,h0v,h0p,h1u,h1v,h1p)
};

} // namespace dsw
