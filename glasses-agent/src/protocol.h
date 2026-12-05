#ifndef DS_WORKSPACE_PROTOCOL_H
#define DS_WORKSPACE_PROTOCOL_H

#include <stdint.h>

/*
 * Binary protocol between mac-app and glasses-agent.
 *
 * 1) Reliable TCP channel (default port 27199, Direct LAN or adb forward):
 *    Fixed 12-byte little-endian header/frame:
 *      Byte 0     : magic    = 0xD5
 *      Byte 1     : msg_type
 *      Bytes 2..11: payload (10 bytes, zero-padded)
 *
 *    Variable-length exception:
 *      DSW_MSG_COMMIT_TEXT (0x08):
 *        payload[0..1] = uint16 LE byte length (<= DSW_MAX_TEXT_LEN)
 *        followed immediately by `length` UTF-8 bytes on the TCP stream.
 *
 * 2) Ultra-low-latency UDP channel (default port 27200, Direct LAN):
 *    Fixed 20-byte datagram for relative mouse movement & Wi-Fi anti-sleep:
 *      Byte 0      : magic = 0xD5
 *      Byte 1      : DSW_MSG_MOUSE_REPORT (0x02) or DSW_MSG_KEEPALIVE (0x09)
 *      Bytes 2..9  : 8-byte session auth token
 *      Bytes 10..13: uint32 LE monotonic sequence number
 *      Byte 14     : mouse buttons bitmask
 *      Bytes 15..16: int16 LE dx
 *      Bytes 17..18: int16 LE dy
 *      Byte 19     : reserved (0)
 */
#define DSW_PROTO_MAGIC       0xD5
#define DSW_FRAME_SIZE        12
#define DSW_UDP_MOUSE_SIZE    20
#define DSW_TOKEN_SIZE        8
#define DSW_MAX_TEXT_LEN      4096
#define DSW_DEFAULT_PORT      27199
#define DSW_DEFAULT_UDP_PORT  27200

#define DSW_MSG_KEY_REPORT    0x01  /* payload[0..7] = [mod, 0, k1, k2, k3, k4, k5, k6] */
#define DSW_MSG_MOUSE_REPORT  0x02  /* payload[0]=buttons, [1..2]=int16 dx, [3..4]=int16 dy, [5]=int8 vwheel, [6]=int8 hwheel */
#define DSW_MSG_CONSUMER_KEY  0x03  /* payload[0..1]=uint16 LE consumer usage (0 = release) */
#define DSW_MSG_RELEASE_ALL   0x04  /* release all keys/buttons immediately */
#define DSW_MSG_HEARTBEAT     0x05  /* keepalive ping -> agent replies PONG */
#define DSW_MSG_PONG          0x06  /* heartbeat / auth ack */
#define DSW_MSG_AUTH          0x07  /* payload[0..7] = 8-byte session token -> replies PONG */
#define DSW_MSG_COMMIT_TEXT   0x08  /* payload[0..1] = uint16 LE UTF-8 length, followed by UTF-8 bytes */
#define DSW_MSG_KEEPALIVE     0x09  /* UDP Wi-Fi low-latency anti-sleep pulse (no HID event) */
#define DSW_MSG_SCROLL_FLOAT  0x0A  /* payload[0..3]=int32 LE vscroll*1000, [4..7]=int32 LE hscroll*1000 */

#endif /* DS_WORKSPACE_PROTOCOL_H */
