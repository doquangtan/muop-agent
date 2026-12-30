// Hardened systemd socket-activated uinput helper for GNOME screen unlock.
// systemd opens /dev/uinput as fd 3 via OpenFile=/dev/uinput before dropping
// privileges (DynamicUser=yes, NoNewPrivileges=yes, CapabilityBoundingSet=).
// Never logs received keycodes. Only permits printable ASCII keyboard keys,
// Shift, Space, Backspace, Tab, Escape, and Enter.
#define _DEFAULT_SOURCE
#include <errno.h>
#include <linux/uinput.h>
#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define UINPUT_FD 3
#define DEV_SETTLE_US 650000u
#define WAKE_KEY_HOLD_US 100000u
#define MAX_BATCH_OPS 512u
#define MAX_TOTAL_OPS 1280u
#define MAX_DELAY_10MS 100u
#define SESSION_TIMEOUT_SEC 12u

static volatile sig_atomic_t g_timed_out = 0;

static void on_alarm(int sig) {
    (void)sig;
    g_timed_out = 1;
}

static void wipe_mem(void *ptr, size_t len) {
    volatile uint8_t *p = (volatile uint8_t *)ptr;
    while (len--) {
        *p++ = 0;
    }
}

static int is_allowed_key(uint16_t code) {
    if (code == KEY_ESC || code == KEY_SPACE) return 1;
    if (code >= KEY_1 && code <= KEY_ENTER) return 1;
    if (code >= KEY_A && code <= KEY_RIGHTSHIFT) return 1;
    return 0;
}

static int read_exact(int fd, void *buf, size_t len) {
    uint8_t *p = (uint8_t *)buf;
    size_t got = 0;
    while (got < len) {
        if (g_timed_out) return -1;
        ssize_t n = read(fd, p + got, len - got);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (n == 0) return got == 0 ? 0 : -1;
        got += (size_t)n;
    }
    return 1;
}

static int write_exact(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = write(fd, p + sent, len - sent);
        if (n < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        sent += (size_t)n;
    }
    return 0;
}

static int emit_key(int fd, uint16_t code, int value) {
    struct input_event events[2];
    memset(events, 0, sizeof events);
    events[0].type = EV_KEY;
    events[0].code = code;
    events[0].value = value;
    events[1].type = EV_SYN;
    events[1].code = SYN_REPORT;
    events[1].value = 0;
    return write_exact(fd, events, sizeof events);
}

static void release_pressed(int fd, uint8_t *pressed, size_t count) {
    for (size_t code = 0; code < count; code++) {
        if (pressed[code]) {
            (void)emit_key(fd, (uint16_t)code, 0);
            pressed[code] = 0;
        }
    }
}

static int create_keyboard(int fd) {
    struct uinput_setup setup;
    memset(&setup, 0, sizeof setup);
    setup.id.bustype = BUS_USB;
    setup.id.vendor = 0x1;
    setup.id.product = 0x1;
    setup.id.version = 1;
    memcpy(setup.name, "Muop unlock", sizeof("Muop unlock"));

    if (ioctl(fd, UI_SET_EVBIT, EV_KEY) < 0) return -1;
    // Advertise KEY_ESC..KEY_SPACE so udev/libinput classifies this as ID_INPUT_KEYBOARD.
    // Actual emitted events are restricted by is_allowed_key().
    for (int i = KEY_ESC; i <= KEY_SPACE; i++) {
        if (ioctl(fd, UI_SET_KEYBIT, i) < 0) return -1;
    }
    if (ioctl(fd, UI_DEV_SETUP, &setup) < 0) return -1;
    if (ioctl(fd, UI_DEV_CREATE) < 0) return -1;
    return 0;
}

static int handle_wake(int fd) {
    if (create_keyboard(fd) < 0) return 1;
    usleep(DEV_SETTLE_US);
    int rc = 0;
    if (emit_key(fd, KEY_LEFTSHIFT, 1) < 0) {
        rc = 1;
    } else {
        usleep(WAKE_KEY_HOLD_US);
        if (emit_key(fd, KEY_LEFTSHIFT, 0) < 0) {
            rc = 1;
        } else {
            usleep(WAKE_KEY_HOLD_US);
        }
    }
    if (ioctl(fd, UI_DEV_DESTROY) < 0) rc = 1;
    if (rc == 0) {
        if (write_exact(STDOUT_FILENO, "U", 1) < 0) return 1;
    }
    return rc;
}

static int handle_session(int fd) {
    uint8_t pressed[KEY_SPACE + 1];
    uint8_t batch[MAX_BATCH_OPS * 4u];
    memset(pressed, 0, sizeof pressed);
    memset(batch, 0, sizeof batch);

    if (create_keyboard(fd) < 0) return 1;
    usleep(DEV_SETTLE_US);
    if (g_timed_out || write_exact(STDOUT_FILENO, "R", 1) < 0) {
        (void)ioctl(fd, UI_DEV_DESTROY);
        return 1;
    }

    int rc = 0;
    uint32_t total_ops = 0;
    for (;;) {
        uint8_t cmd = 0;
        int r = read_exact(STDIN_FILENO, &cmd, 1);
        if (r == 0) {
            // Peer closed socket cleanly.
            break;
        }
        if (r < 0) {
            rc = 1;
            break;
        }
        if (cmd == 'Q') {
            release_pressed(fd, pressed, sizeof pressed);
            if (ioctl(fd, UI_DEV_DESTROY) < 0) {
                (void)write_exact(STDOUT_FILENO, "E", 1);
                return 1;
            }
            if (write_exact(STDOUT_FILENO, "U", 1) < 0) return 1;
            return 0;
        }
        if (cmd != 'K') {
            rc = 1;
            break;
        }
        uint8_t len_be[2];
        if (read_exact(STDIN_FILENO, len_be, 2) != 1) {
            rc = 1;
            break;
        }
        uint16_t count = (uint16_t)(((uint16_t)len_be[0] << 8) | len_be[1]);
        if (count == 0 || count > MAX_BATCH_OPS || total_ops + count > MAX_TOTAL_OPS) {
            rc = 1;
            break;
        }
        size_t bytes = (size_t)count * 4u;
        if (read_exact(STDIN_FILENO, batch, bytes) != 1) {
            wipe_mem(batch, bytes);
            rc = 1;
            break;
        }
        // Validate the entire batch before emitting any key event.
        int valid = 1;
        for (uint16_t i = 0; i < count; i++) {
            const uint8_t *e = batch + (size_t)i * 4u;
            uint16_t code = (uint16_t)(((uint16_t)e[0] << 8) | e[1]);
            uint8_t action = e[2];
            uint8_t delay_10ms = e[3];
            if (delay_10ms > MAX_DELAY_10MS) {
                valid = 0;
                break;
            }
            if (action == 0 || action == 1) {
                if (!is_allowed_key(code)) {
                    valid = 0;
                    break;
                }
            } else if (action == 2) {
                if (code != 0) {
                    valid = 0;
                    break;
                }
            } else {
                valid = 0;
                break;
            }
        }
        if (!valid) {
            wipe_mem(batch, bytes);
            rc = 1;
            break;
        }
        for (uint16_t i = 0; i < count; i++) {
            if (g_timed_out) {
                rc = 1;
                break;
            }
            const uint8_t *e = batch + (size_t)i * 4u;
            uint16_t code = (uint16_t)(((uint16_t)e[0] << 8) | e[1]);
            uint8_t action = e[2];
            uint8_t delay_10ms = e[3];
            if (action == 0 || action == 1) {
                if (emit_key(fd, code, action) < 0) {
                    rc = 1;
                    break;
                }
                pressed[code] = action;
            }
            if (delay_10ms > 0) {
                usleep((useconds_t)delay_10ms * 10000u);
            }
        }
        wipe_mem(batch, bytes);
        if (rc != 0) break;
        total_ops += count;
        if (write_exact(STDOUT_FILENO, "A", 1) < 0) {
            rc = 1;
            break;
        }
    }

    release_pressed(fd, pressed, sizeof pressed);
    (void)ioctl(fd, UI_DEV_DESTROY);
    if (rc != 0) {
        (void)write_exact(STDOUT_FILENO, "E", 1);
    }
    return rc;
}

int main(void) {
    signal(SIGPIPE, SIG_IGN);
    struct sigaction sa;
    memset(&sa, 0, sizeof sa);
    sa.sa_handler = on_alarm;
    sigemptyset(&sa.sa_mask);
    sigaction(SIGALRM, &sa, NULL);
    alarm(SESSION_TIMEOUT_SEC);

    uint8_t mode = 0;
    if (read_exact(STDIN_FILENO, &mode, 1) != 1) {
        return 1;
    }
    if (mode == 'W') {
        return handle_wake(UINPUT_FD);
    }
    if (mode == 'S') {
        return handle_session(UINPUT_FD);
    }
    (void)write_exact(STDOUT_FILENO, "E", 1);
    return 1;
}
