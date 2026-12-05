/*
 * ds-glasses-agent: Rootless Linux /dev/uhid keyboard, mouse & consumer HID daemon
 * + native UTF-8 Chinese IME text injection for Android 14 AR glasses (INMO Future / A311).
 *
 * Runs under `adb shell` (uid=2000, gid=3011 uhid) with zero Root required.
 * Supports:
 *   - Direct LAN TCP (27199) + UDP fast-mouse (27200) authenticated with a 64-bit session token
 *   - Automatic loopback compatibility for `adb forward` over USB or isolated Wi-Fi
 *   - Native UTF-8 text commit via Android `cmd input_method commit` (zero clipboard clobber)
 */

#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/uhid.h>
#include <netinet/in.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "protocol.h"

#define WATCHDOG_TIMEOUT_MS 2500
#define RX_BUFFER_SIZE      (DSW_FRAME_SIZE + DSW_MAX_TEXT_LEN + 512)

static volatile sig_atomic_t g_running = 1;

static void on_signal(int sig) {
    (void)sig;
    g_running = 0;
}

static uint64_t monotonic_ms(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000ULL + (uint64_t)(ts.tv_nsec / 1000000ULL);
}

static int hex_nibble(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static bool parse_token_hex(const char *hex, uint8_t out[DSW_TOKEN_SIZE]) {
    if (!hex || strlen(hex) != DSW_TOKEN_SIZE * 2) return false;
    for (int i = 0; i < DSW_TOKEN_SIZE; i++) {
        int hi = hex_nibble(hex[i * 2]);
        int lo = hex_nibble(hex[i * 2 + 1]);
        if (hi < 0 || lo < 0) return false;
        out[i] = (uint8_t)((hi << 4) | lo);
    }
    return true;
}

/* Standard USB Boot Keyboard HID report descriptor (8-byte input report). */
static const uint8_t KBD_REPORT_DESC[] = {
    0x05, 0x01,       /* Usage Page (Generic Desktop Ctrls) */
    0x09, 0x06,       /* Usage (Keyboard) */
    0xA1, 0x01,       /* Collection (Application) */
    0x05, 0x07,       /*   Usage Page (Kbrd/Keypad) */
    0x19, 0xE0,       /*   Usage Minimum (Left Control) */
    0x29, 0xE7,       /*   Usage Maximum (Right GUI) */
    0x15, 0x00,       /*   Logical Minimum (0) */
    0x25, 0x01,       /*   Logical Maximum (1) */
    0x75, 0x01,       /*   Report Size (1) */
    0x95, 0x08,       /*   Report Count (8) */
    0x81, 0x02,       /*   Input (Data,Var,Abs) - modifiers */
    0x95, 0x01,       /*   Report Count (1) */
    0x75, 0x08,       /*   Report Size (8) */
    0x81, 0x01,       /*   Input (Const,Array,Abs) - reserved */
    0x95, 0x05,       /*   Report Count (5) */
    0x75, 0x01,       /*   Report Size (1) */
    0x05, 0x08,       /*   Usage Page (LEDs) */
    0x19, 0x01,       /*   Usage Minimum (Num Lock) */
    0x29, 0x05,       /*   Usage Maximum (Kana) */
    0x91, 0x02,       /*   Output (Data,Var,Abs) */
    0x95, 0x01,       /*   Report Count (1) */
    0x75, 0x03,       /*   Report Size (3) */
    0x91, 0x01,       /*   Output (Const,Array,Abs) */
    0x95, 0x06,       /*   Report Count (6) */
    0x75, 0x08,       /*   Report Size (8) */
    0x15, 0x00,       /*   Logical Minimum (0) */
    0x26, 0xFF, 0x00, /*   Logical Maximum (255) */
    0x05, 0x07,       /*   Usage Page (Kbrd/Keypad) */
    0x19, 0x00,       /*   Usage Minimum (0) */
    0x2A, 0xFF, 0x00, /*   Usage Maximum (255) */
    0x81, 0x00,       /*   Input (Data,Array,Abs) - 6 keycodes */
    0xC0              /* End Collection */
};

/* Relative Mouse HID report descriptor (7-byte input report: btn, dx16, dy16, vwheel, hwheel). */
static const uint8_t MOUSE_REPORT_DESC[] = {
    0x05, 0x01,       /* Usage Page (Generic Desktop Ctrls) */
    0x09, 0x02,       /* Usage (Mouse) */
    0xA1, 0x01,       /* Collection (Application) */
    0x09, 0x01,       /*   Usage (Pointer) */
    0xA1, 0x00,       /*   Collection (Physical) */
    0x05, 0x09,       /*     Usage Page (Button) */
    0x19, 0x01,       /*     Usage Minimum (Button 1) */
    0x29, 0x05,       /*     Usage Maximum (Button 5) */
    0x15, 0x00,       /*     Logical Minimum (0) */
    0x25, 0x01,       /*     Logical Maximum (1) */
    0x95, 0x05,       /*     Report Count (5) */
    0x75, 0x01,       /*     Report Size (1) */
    0x81, 0x02,       /*     Input (Data,Var,Abs) */
    0x95, 0x01,       /*     Report Count (1) */
    0x75, 0x03,       /*     Report Size (3) */
    0x81, 0x01,       /*     Input (Const,Array,Abs) */
    0x05, 0x01,       /*     Usage Page (Generic Desktop Ctrls) */
    0x09, 0x30,       /*     Usage (X) */
    0x09, 0x31,       /*     Usage (Y) */
    0x16, 0x01, 0x80, /*     Logical Minimum (-32767) */
    0x26, 0xFF, 0x7F, /*     Logical Maximum (32767) */
    0x75, 0x10,       /*     Report Size (16) */
    0x95, 0x02,       /*     Report Count (2) */
    0x81, 0x06,       /*     Input (Data,Var,Rel) */
    0x09, 0x38,       /*     Usage (Wheel) */
    0x15, 0x81,       /*     Logical Minimum (-127) */
    0x25, 0x7F,       /*     Logical Maximum (127) */
    0x75, 0x08,       /*     Report Size (8) */
    0x95, 0x01,       /*     Report Count (1) */
    0x81, 0x06,       /*     Input (Data,Var,Rel) */
    0x05, 0x0C,       /*     Usage Page (Consumer) */
    0x0A, 0x38, 0x02, /*     Usage (AC Pan) */
    0x15, 0x81,       /*     Logical Minimum (-127) */
    0x25, 0x7F,       /*     Logical Maximum (127) */
    0x75, 0x08,       /*     Report Size (8) */
    0x95, 0x01,       /*     Report Count (1) */
    0x81, 0x06,       /*     Input (Data,Var,Rel) */
    0xC0,             /*   End Collection */
    0xC0              /* End Collection */
};

/* Consumer Control HID descriptor (2-byte 16-bit usage: Home, Back, Volume, Media). */
static const uint8_t CONSUMER_REPORT_DESC[] = {
    0x05, 0x0C,       /* Usage Page (Consumer) */
    0x09, 0x01,       /* Usage (Consumer Control) */
    0xA1, 0x01,       /* Collection (Application) */
    0x15, 0x00,       /*   Logical Minimum (0) */
    0x26, 0xFF, 0x03, /*   Logical Maximum (0x03FF) */
    0x19, 0x00,       /*   Usage Minimum (0) */
    0x2A, 0xFF, 0x03, /*   Usage Maximum (0x03FF) */
    0x75, 0x10,       /*   Report Size (16) */
    0x95, 0x01,       /*   Report Count (1) */
    0x81, 0x00,       /*   Input (Data,Array,Abs) */
    0xC0              /* End Collection */
};

static int uhid_write_event(int fd, const struct uhid_event *ev) {
    ssize_t ret = write(fd, ev, sizeof(*ev));
    if (ret < 0) {
        fprintf(stderr, "[glasses-agent] uhid write error: %s\n", strerror(errno));
        return -1;
    }
    if ((size_t)ret != sizeof(*ev)) {
        fprintf(stderr, "[glasses-agent] partial uhid write: %zd/%zu\n", ret, sizeof(*ev));
        return -1;
    }
    return 0;
}

static int uhid_create_device(
    const char *name,
    const char *uniq,
    uint32_t product_id,
    const uint8_t *rdesc,
    size_t rdesc_len
) {
    int fd = open("/dev/uhid", O_RDWR | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        fprintf(stderr, "[glasses-agent] open(/dev/uhid) failed for %s: %s\n", name, strerror(errno));
        return -1;
    }

    struct uhid_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = UHID_CREATE2;
    snprintf((char *)ev.u.create2.name, sizeof(ev.u.create2.name), "%s", name);
    snprintf((char *)ev.u.create2.phys, sizeof(ev.u.create2.phys), "ds-workspace/%s", uniq);
    snprintf((char *)ev.u.create2.uniq, sizeof(ev.u.create2.uniq), "%s", uniq);
    ev.u.create2.rd_size = (uint16_t)rdesc_len;
    ev.u.create2.bus = BUS_VIRTUAL;
    ev.u.create2.vendor = 0x1D6B; /* Linux Foundation / virtual */
    ev.u.create2.product = product_id;
    ev.u.create2.version = 0x0100;
    ev.u.create2.country = 0;
    memcpy(ev.u.create2.rd_data, rdesc, rdesc_len);

    if (uhid_write_event(fd, &ev) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void uhid_destroy_device(int fd) {
    if (fd < 0) return;
    struct uhid_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = UHID_DESTROY;
    (void)write(fd, &ev, sizeof(ev));
    close(fd);
}

static void uhid_send_input(int fd, const uint8_t *data, size_t len) {
    if (fd < 0 || len > sizeof(((struct uhid_input2_req *)0)->data)) return;
    struct uhid_event ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = UHID_INPUT2;
    ev.u.input2.size = (uint16_t)len;
    memcpy(ev.u.input2.data, data, len);
    (void)uhid_write_event(fd, &ev);
}

static void uhid_drain(int fd) {
    if (fd < 0) return;
    struct uhid_event ev;
    for (int i = 0; i < 16; i++) {
        ssize_t n = read(fd, &ev, sizeof(ev));
        if (n <= 0) break;
    }
}

static void release_all_inputs(int kbd_fd, int mouse_fd, int consumer_fd) {
    uint8_t zero_kbd[8] = {0};
    uint8_t zero_mouse[7] = {0};
    uint8_t zero_consumer[2] = {0};
    uhid_send_input(kbd_fd, zero_kbd, sizeof(zero_kbd));
    uhid_send_input(mouse_fd, zero_mouse, sizeof(zero_mouse));
    uhid_send_input(consumer_fd, zero_consumer, sizeof(zero_consumer));
}

static void apply_low_latency_qos(int fd) {
    /* DSCP EF (0xB8) maps to WMM AC_VO on 802.11 Wi-Fi for lowest TX jitter. */
    int tos = 0xB8;
    (void)setsockopt(fd, IPPROTO_IP, IP_TOS, &tos, sizeof(tos));
}

static int create_listen_socket(const char *bind_addr, uint16_t port) {
    int s = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    if (s < 0) {
        fprintf(stderr, "[glasses-agent] tcp socket() failed: %s\n", strerror(errno));
        return -1;
    }

    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, bind_addr, &addr.sin_addr) != 1) {
        fprintf(stderr, "[glasses-agent] invalid bind address: %s\n", bind_addr);
        close(s);
        return -1;
    }

    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[glasses-agent] tcp bind(%s:%u) failed: %s\n", bind_addr, port, strerror(errno));
        close(s);
        return -1;
    }
    if (listen(s, 4) < 0) {
        fprintf(stderr, "[glasses-agent] listen failed: %s\n", strerror(errno));
        close(s);
        return -1;
    }
    return s;
}

static int create_udp_socket(const char *bind_addr, uint16_t port) {
    int s = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
    if (s < 0) {
        fprintf(stderr, "[glasses-agent] udp socket() failed: %s\n", strerror(errno));
        return -1;
    }

    int one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    apply_low_latency_qos(s);

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    if (inet_pton(AF_INET, bind_addr, &addr.sin_addr) != 1) {
        close(s);
        return -1;
    }

    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        fprintf(stderr, "[glasses-agent] udp bind(%s:%u) failed: %s\n", bind_addr, port, strerror(errno));
        close(s);
        return -1;
    }
    return s;
}

static void send_pong(int client_fd) {
    uint8_t pong[DSW_FRAME_SIZE] = {0};
    pong[0] = DSW_PROTO_MAGIC;
    pong[1] = DSW_MSG_PONG;
    (void)send(client_fd, pong, sizeof(pong), MSG_NOSIGNAL);
}

/*
 * Persistent Android Binder bridge (`app_process64` + `dsw-bridge.jar`):
 *  - Injects native zero-click `MotionEvent.ACTION_SCROLL` directly into active 2D UnityVD
 *  - Commits arbitrary UTF-8 Chinese text in ~0.3ms via IInputMethodManager Binder
 */
static int g_bridge_fd = -1;
static pid_t g_bridge_pid = -1;
static const char *g_bridge_jar = NULL;
static double g_est_cursor_x = 960.0;
static double g_est_cursor_y = 540.0;

static void update_estimated_cursor(int16_t dx, int16_t dy) {
    /* Approximate Android PointerController movement so split-screen apps (e.g. Settings)
     * know whether the user is hovering over the left sidebar or right detail pane. */
    g_est_cursor_x += (double)dx * 1.4;
    g_est_cursor_y += (double)dy * 1.4;
    if (g_est_cursor_x < 0.0) g_est_cursor_x = 0.0;
    if (g_est_cursor_x > 1920.0) g_est_cursor_x = 1920.0;
    if (g_est_cursor_y < 0.0) g_est_cursor_y = 0.0;
    if (g_est_cursor_y > 1080.0) g_est_cursor_y = 1080.0;
}

static void bridge_stop(void) {
    if (g_bridge_fd >= 0) {
        (void)write(g_bridge_fd, "Q\n", 2);
        close(g_bridge_fd);
        g_bridge_fd = -1;
    }
    if (g_bridge_pid > 0) {
        kill(g_bridge_pid, SIGTERM);
        g_bridge_pid = -1;
    }
}

static bool bridge_start(const char *jar_path) {
    if (!jar_path || access(jar_path, R_OK) != 0) return false;
    bridge_stop();

    int pfd[2];
    if (pipe2(pfd, O_CLOEXEC) != 0) {
        return false;
    }

    pid_t pid = fork();
    if (pid < 0) {
        close(pfd[0]);
        close(pfd[1]);
        return false;
    }

    if (pid == 0) {
        /* Child: bind pipe read end to STDIN and exec app_process64 */
        dup2(pfd[0], STDIN_FILENO);
        close(pfd[0]);
        close(pfd[1]);

        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }

        setenv("CLASSPATH", jar_path, 1);
        char *argv[] = {
            "/system/bin/app_process64",
            "/system/bin",
            "DSWAndroidBridge",
            NULL
        };
        execv("/system/bin/app_process64", argv);
        _exit(127);
    }

    close(pfd[0]);
    int flags = fcntl(pfd[1], F_GETFL, 0);
    if (flags >= 0) {
        (void)fcntl(pfd[1], F_SETFL, flags | O_NONBLOCK);
    }
    g_bridge_fd = pfd[1];
    g_bridge_pid = pid;
    return true;
}

static bool bridge_write_line(const char *line, size_t len) {
    if (g_bridge_fd < 0 && g_bridge_jar) {
        (void)bridge_start(g_bridge_jar);
    }
    if (g_bridge_fd < 0) return false;

    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(g_bridge_fd, line + sent, len - sent);
        if (n > 0) {
            sent += (size_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) continue;
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            /* Pipe temporarily full; don't stall HID polling loop */
            return false;
        }
        /* Broken pipe: close and restart bridge lazily on next call */
        close(g_bridge_fd);
        g_bridge_fd = -1;
        g_bridge_pid = -1;
        return false;
    }
    return true;
}

static void bridge_send_scroll(int32_t vscroll_milli, int32_t hscroll_milli) {
    char buf[128];
    double nx = g_est_cursor_x / 1920.0;
    double ny = g_est_cursor_y / 1080.0;
    int n = snprintf(
        buf, sizeof(buf),
        "S %.3f %.3f %.3f %.3f\n",
        (double)vscroll_milli / 1000.0,
        (double)hscroll_milli / 1000.0,
        nx,
        ny
    );
    if (n > 0 && (size_t)n < sizeof(buf)) {
        (void)bridge_write_line(buf, (size_t)n);
    }
}

static size_t base64_encode(const uint8_t *in, size_t len, char *out) {
    static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    size_t j = 0;
    for (size_t i = 0; i < len; i += 3) {
        uint32_t a = in[i];
        uint32_t b = (i + 1 < len) ? in[i + 1] : 0;
        uint32_t c = (i + 2 < len) ? in[i + 2] : 0;
        uint32_t triple = (a << 16) | (b << 8) | c;
        out[j++] = tbl[(triple >> 18) & 0x3F];
        out[j++] = tbl[(triple >> 12) & 0x3F];
        out[j++] = (i + 1 < len) ? tbl[(triple >> 6) & 0x3F] : '=';
        out[j++] = (i + 2 < len) ? tbl[triple & 0x3F] : '=';
    }
    out[j] = '\0';
    return j;
}

/*
 * Commit arbitrary UTF-8 (Chinese, emoji, punctuation) directly into the focused Android
 * InputConnection. Prefers persistent DSWAndroidBridge (~0.3ms Binder call), with automatic
 * fallback to `cmd input_method commit <text>`.
 */
static void commit_utf8_text(const uint8_t *utf8, size_t len) {
    if (len == 0 || len > DSW_MAX_TEXT_LEN) return;

    char text[DSW_MAX_TEXT_LEN + 1];
    size_t out_len = 0;
    for (size_t i = 0; i < len; i++) {
        if (utf8[i] != '\0') {
            text[out_len++] = (char)utf8[i];
        }
    }
    text[out_len] = '\0';
    if (out_len == 0) return;

    /* Fast path: persistent Binder bridge (~0.3ms) */
    if (g_bridge_jar) {
        static char b64_line[2 + ((DSW_MAX_TEXT_LEN + 2) / 3) * 4 + 2];
        b64_line[0] = 'T';
        b64_line[1] = ' ';
        size_t b64_len = base64_encode((const uint8_t *)text, out_len, b64_line + 2);
        b64_line[2 + b64_len] = '\n';
        if (bridge_write_line(b64_line, 2 + b64_len + 1)) {
            return;
        }
    }

    /* Fallback: fork+exec built-in `cmd input_method commit` */
    pid_t pid = fork();
    if (pid == 0) {
        int devnull = open("/dev/null", O_RDWR);
        if (devnull >= 0) {
            dup2(devnull, STDIN_FILENO);
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            if (devnull > STDERR_FILENO) close(devnull);
        }
        char *argv[] = { "/system/bin/cmd", "input_method", "commit", text, NULL };
        execv("/system/bin/cmd", argv);
        _exit(127);
    }
}

static int32_t read_i32_le(const uint8_t *p) {
    uint32_t u = (uint32_t)p[0]
               | ((uint32_t)p[1] << 8)
               | ((uint32_t)p[2] << 16)
               | ((uint32_t)p[3] << 24);
    return (int32_t)u;
}

static void handle_fixed_frame(
    const uint8_t frame[DSW_FRAME_SIZE],
    int client_fd,
    int kbd_fd,
    int mouse_fd,
    int consumer_fd,
    bool *inputs_dirty
) {
    uint8_t msg = frame[1];
    switch (msg) {
        case DSW_MSG_KEY_REPORT:
            uhid_send_input(kbd_fd, &frame[2], 8);
            *inputs_dirty = (frame[2] != 0 || frame[4] != 0 || frame[5] != 0 ||
                             frame[6] != 0 || frame[7] != 0 || frame[8] != 0 || frame[9] != 0);
            break;
        case DSW_MSG_MOUSE_REPORT: {
            int16_t mdx = (int16_t)((uint16_t)frame[3] | ((uint16_t)frame[4] << 8));
            int16_t mdy = (int16_t)((uint16_t)frame[5] | ((uint16_t)frame[6] << 8));
            if (mdx != 0 || mdy != 0) update_estimated_cursor(mdx, mdy);
            uhid_send_input(mouse_fd, &frame[2], 7);
            if (frame[2] != 0) *inputs_dirty = true;
            break;
        }
        case DSW_MSG_CONSUMER_KEY:
            uhid_send_input(consumer_fd, &frame[2], 2);
            if (frame[2] != 0 || frame[3] != 0) *inputs_dirty = true;
            break;
        case DSW_MSG_RELEASE_ALL:
            release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
            *inputs_dirty = false;
            break;
        case DSW_MSG_HEARTBEAT:
            send_pong(client_fd);
            break;
        case DSW_MSG_SCROLL_FLOAT: {
            int32_t vm = read_i32_le(&frame[2]);
            int32_t hm = read_i32_le(&frame[6]);
            bridge_send_scroll(vm, hm);
            break;
        }
        default:
            break;
    }
}

static void drain_udp_packets(
    int udp_fd,
    int mouse_fd,
    bool use_token,
    const uint8_t token[DSW_TOKEN_SIZE],
    bool *has_udp_seq,
    uint32_t *last_udp_seq,
    uint64_t *last_rx_ms,
    bool *inputs_dirty
) {
    uint8_t pkt[64];
    for (int i = 0; i < 64; i++) {
        ssize_t n = recv(udp_fd, pkt, sizeof(pkt), 0);
        if (n < 0) {
            if (errno == EAGAIN || errno == EWOULDBLOCK) break;
            break;
        }
        if (n != DSW_UDP_MOUSE_SIZE) continue;
        if (pkt[0] != DSW_PROTO_MAGIC) continue;
        if (use_token && memcmp(&pkt[2], token, DSW_TOKEN_SIZE) != 0) continue;

        uint32_t seq = (uint32_t)pkt[10]
                     | ((uint32_t)pkt[11] << 8)
                     | ((uint32_t)pkt[12] << 16)
                     | ((uint32_t)pkt[13] << 24);
        if (*has_udp_seq && (int32_t)(seq - *last_udp_seq) <= 0) {
            continue;
        }
        *has_udp_seq = true;
        *last_udp_seq = seq;
        *last_rx_ms = monotonic_ms();

        if (pkt[1] == DSW_MSG_MOUSE_REPORT) {
            int16_t mdx = (int16_t)((uint16_t)pkt[15] | ((uint16_t)pkt[16] << 8));
            int16_t mdy = (int16_t)((uint16_t)pkt[17] | ((uint16_t)pkt[18] << 8));
            if (mdx != 0 || mdy != 0) update_estimated_cursor(mdx, mdy);
            uint8_t report[7] = {
                pkt[14], /* buttons */
                pkt[15], pkt[16], /* dx LE */
                pkt[17], pkt[18], /* dy LE */
                0, 0 /* vwheel, hwheel */
            };
            uhid_send_input(mouse_fd, report, sizeof(report));
            if (report[0] != 0) *inputs_dirty = true;
        } else if (pkt[1] == DSW_MSG_KEEPALIVE) {
            /* Wi-Fi radio keep-awake pulse: no HID output needed. */
        }
    }
}

int main(int argc, char **argv) {
    const char *bind_addr = "127.0.0.1";
    uint16_t port = DSW_DEFAULT_PORT;
    uint16_t udp_port = 0;
    uint8_t token[DSW_TOKEN_SIZE] = {0};
    bool use_token = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "--port") == 0 && i + 1 < argc) {
            port = (uint16_t)atoi(argv[++i]);
        } else if (strcmp(argv[i], "--udp-port") == 0 && i + 1 < argc) {
            udp_port = (uint16_t)atoi(argv[++i]);
        } else if (strcmp(argv[i], "--bind") == 0 && i + 1 < argc) {
            bind_addr = argv[++i];
        } else if (strcmp(argv[i], "--token") == 0 && i + 1 < argc) {
            if (!parse_token_hex(argv[++i], token)) {
                fprintf(stderr, "[glasses-agent] invalid --token (need 16 hex chars)\n");
                return 2;
            }
            use_token = true;
        } else if (strcmp(argv[i], "--bridge") == 0 && i + 1 < argc) {
            g_bridge_jar = argv[++i];
        } else if (strcmp(argv[i], "--help") == 0 || strcmp(argv[i], "-h") == 0) {
            printf("Usage: ds-glasses-agent [--bind 0.0.0.0] [--port 27199] [--udp-port 27200] [--token <16hex>] [--bridge /data/local/tmp/dsw-bridge.jar]\n");
            return 0;
        }
    }

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN); /* Auto-reap async `cmd input_method commit` child processes */

    int kbd_fd = uhid_create_device(
        "ds-workspace Keyboard", "dsw-kbd-01", 0xD501,
        KBD_REPORT_DESC, sizeof(KBD_REPORT_DESC)
    );
    int mouse_fd = uhid_create_device(
        "ds-workspace Mouse", "dsw-mouse-01", 0xD502,
        MOUSE_REPORT_DESC, sizeof(MOUSE_REPORT_DESC)
    );
    int consumer_fd = uhid_create_device(
        "ds-workspace Consumer", "dsw-cons-01", 0xD503,
        CONSUMER_REPORT_DESC, sizeof(CONSUMER_REPORT_DESC)
    );
    if (kbd_fd < 0 || mouse_fd < 0 || consumer_fd < 0) {
        fprintf(stderr, "[glasses-agent] Failed to initialize UHID devices.\n");
        uhid_destroy_device(kbd_fd);
        uhid_destroy_device(mouse_fd);
        uhid_destroy_device(consumer_fd);
        return 1;
    }

    int listen_fd = create_listen_socket(bind_addr, port);
    if (listen_fd < 0) {
        uhid_destroy_device(kbd_fd);
        uhid_destroy_device(mouse_fd);
        uhid_destroy_device(consumer_fd);
        return 1;
    }

    int udp_fd = -1;
    if (udp_port > 0) {
        udp_fd = create_udp_socket(bind_addr, udp_port);
    }

    bool bridge_ok = false;
    if (g_bridge_jar) {
        bridge_ok = bridge_start(g_bridge_jar);
    }

    setvbuf(stdout, NULL, _IOLBF, 0);
    printf(
        "DSW_AGENT_READY bind=%s tcp=%u udp=%u auth=%d bridge=%d pid=%d\n",
        bind_addr, port, udp_fd >= 0 ? udp_port : 0, use_token ? 1 : 0, bridge_ok ? 1 : 0, (int)getpid()
    );

    int client_fd = -1;
    bool client_authed = !use_token;
    uint8_t *rx_buf = (uint8_t *)malloc(RX_BUFFER_SIZE);
    if (!rx_buf) {
        close(listen_fd);
        if (udp_fd >= 0) close(udp_fd);
        uhid_destroy_device(kbd_fd);
        uhid_destroy_device(mouse_fd);
        uhid_destroy_device(consumer_fd);
        return 1;
    }

    size_t rx_len = 0;
    uint64_t last_rx_ms = 0;
    bool inputs_dirty = false;
    bool has_udp_seq = false;
    uint32_t last_udp_seq = 0;

    while (g_running) {
        struct pollfd fds[6];
        int nfds = 0;

        int listen_idx = nfds;
        fds[nfds].fd = listen_fd;   fds[nfds].events = POLLIN; nfds++;
        int kbd_idx = nfds;
        fds[nfds].fd = kbd_fd;      fds[nfds].events = POLLIN; nfds++;
        int mouse_idx = nfds;
        fds[nfds].fd = mouse_fd;    fds[nfds].events = POLLIN; nfds++;
        int cons_idx = nfds;
        fds[nfds].fd = consumer_fd; fds[nfds].events = POLLIN; nfds++;

        int udp_idx = -1;
        if (udp_fd >= 0) {
            udp_idx = nfds;
            fds[nfds].fd = udp_fd;
            fds[nfds].events = POLLIN;
            nfds++;
        }

        int client_idx = -1;
        if (client_fd >= 0) {
            client_idx = nfds;
            fds[nfds].fd = client_fd;
            fds[nfds].events = POLLIN;
            nfds++;
        }

        int ready = poll(fds, (nfds_t)nfds, 250);
        if (ready < 0) {
            if (errno == EINTR) continue;
            break;
        }

        if (fds[kbd_idx].revents & POLLIN) uhid_drain(kbd_fd);
        if (fds[mouse_idx].revents & POLLIN) uhid_drain(mouse_fd);
        if (fds[cons_idx].revents & POLLIN) uhid_drain(consumer_fd);

        if (udp_idx >= 0 && (fds[udp_idx].revents & POLLIN)) {
            drain_udp_packets(
                udp_fd, mouse_fd, use_token, token,
                &has_udp_seq, &last_udp_seq, &last_rx_ms, &inputs_dirty
            );
        }

        if (fds[listen_idx].revents & POLLIN) {
            int new_fd = accept4(listen_fd, NULL, NULL, SOCK_CLOEXEC);
            if (new_fd >= 0) {
                int one = 1;
                setsockopt(new_fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
                apply_low_latency_qos(new_fd);
                if (client_fd >= 0) {
                    release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
                    close(client_fd);
                }
                client_fd = new_fd;
                client_authed = !use_token;
                rx_len = 0;
                has_udp_seq = false;
                last_udp_seq = 0;
                last_rx_ms = monotonic_ms();
                inputs_dirty = false;
                printf("DSW_CLIENT_CONNECTED\n");
            }
        }

        if (client_idx >= 0 && (fds[client_idx].revents & (POLLIN | POLLHUP | POLLERR))) {
            ssize_t n = recv(client_fd, rx_buf + rx_len, RX_BUFFER_SIZE - rx_len, 0);
            if (n <= 0) {
                release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
                close(client_fd);
                client_fd = -1;
                client_authed = !use_token;
                rx_len = 0;
                inputs_dirty = false;
                printf("DSW_CLIENT_DISCONNECTED\n");
            } else {
                rx_len += (size_t)n;
                last_rx_ms = monotonic_ms();
                size_t offset = 0;
                bool drop_client = false;

                while (rx_len - offset >= DSW_FRAME_SIZE) {
                    if (rx_buf[offset] != DSW_PROTO_MAGIC) {
                        offset++;
                        continue;
                    }
                    uint8_t msg = rx_buf[offset + 1];

                    if (!client_authed) {
                        if (msg == DSW_MSG_AUTH && memcmp(&rx_buf[offset + 2], token, DSW_TOKEN_SIZE) == 0) {
                            client_authed = true;
                            send_pong(client_fd);
                            offset += DSW_FRAME_SIZE;
                            continue;
                        }
                        fprintf(stderr, "[glasses-agent] unauthorized TCP client rejected\n");
                        drop_client = true;
                        break;
                    }

                    if (msg == DSW_MSG_AUTH) {
                        if (!use_token || memcmp(&rx_buf[offset + 2], token, DSW_TOKEN_SIZE) == 0) {
                            send_pong(client_fd);
                        }
                        offset += DSW_FRAME_SIZE;
                        continue;
                    }

                    if (msg == DSW_MSG_COMMIT_TEXT) {
                        uint16_t text_len = (uint16_t)rx_buf[offset + 2]
                                          | ((uint16_t)rx_buf[offset + 3] << 8);
                        if (text_len > DSW_MAX_TEXT_LEN) {
                            drop_client = true;
                            break;
                        }
                        if (rx_len - offset < (size_t)DSW_FRAME_SIZE + text_len) {
                            break; /* Wait for remaining UTF-8 bytes */
                        }
                        commit_utf8_text(&rx_buf[offset + DSW_FRAME_SIZE], text_len);
                        offset += (size_t)DSW_FRAME_SIZE + text_len;
                        continue;
                    }

                    handle_fixed_frame(
                        &rx_buf[offset],
                        client_fd,
                        kbd_fd,
                        mouse_fd,
                        consumer_fd,
                        &inputs_dirty
                    );
                    offset += DSW_FRAME_SIZE;
                }

                if (drop_client) {
                    release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
                    close(client_fd);
                    client_fd = -1;
                    client_authed = !use_token;
                    rx_len = 0;
                    inputs_dirty = false;
                } else if (offset > 0) {
                    memmove(rx_buf, rx_buf + offset, rx_len - offset);
                    rx_len -= offset;
                }
            }
        }

        /* Safety watchdog: auto-release stuck keys/buttons if client goes silent. */
        if (client_fd >= 0 && inputs_dirty && (monotonic_ms() - last_rx_ms) > WATCHDOG_TIMEOUT_MS) {
            release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
            inputs_dirty = false;
            printf("DSW_WATCHDOG_RELEASE\n");
        }
    }

    free(rx_buf);
    bridge_stop();
    release_all_inputs(kbd_fd, mouse_fd, consumer_fd);
    if (client_fd >= 0) close(client_fd);
    if (udp_fd >= 0) close(udp_fd);
    close(listen_fd);
    uhid_destroy_device(kbd_fd);
    uhid_destroy_device(mouse_fd);
    uhid_destroy_device(consumer_fd);
    printf("DSW_AGENT_STOPPED\n");
    return 0;
}
