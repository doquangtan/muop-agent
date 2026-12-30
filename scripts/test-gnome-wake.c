// One-shot GNOME wake probe. No key selection or network interface.
#include <fcntl.h>
#include <grp.h>
#include <linux/uinput.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define CHECK(x) do { if ((x) < 0) { perror(#x); return 1; } } while (0)

int main(void) {
#ifdef MUOP_WAKE_SERVICE
    // systemd opens /dev/uinput before dropping privileges (OpenFile).
    const int fd = 3;
#else
    int fd = open("/dev/uinput", O_WRONLY | O_CLOEXEC);
    CHECK(fd);
    if (geteuid() == 0) {
        const char *uid = getenv("PKEXEC_UID");
        if (!uid) uid = getenv("SUDO_UID");
        struct passwd *pw = uid ? getpwuid(strtoul(uid, NULL, 10)) : NULL;
        if (!pw || !pw->pw_uid) return 1;
        CHECK(setgroups(0, NULL));
        CHECK(setgid(pw->pw_gid));
        CHECK(setuid(pw->pw_uid));
    }
#endif
    struct uinput_setup setup = {
        .id = {BUS_USB, 0x1, 0x1, 1}, .name = "Muop wake"
    };
    CHECK(ioctl(fd, UI_SET_EVBIT, EV_KEY));
    // Advertise a keyboard for libinput classification.
    for (int i = KEY_1; i <= KEY_SPACE; i++) CHECK(ioctl(fd, UI_SET_KEYBIT, i));
    CHECK(ioctl(fd, UI_DEV_SETUP, &setup));
    CHECK(ioctl(fd, UI_DEV_CREATE));
#ifdef MUOP_WAKE_SERVICE
    // Allow udev and libinput to discover the keyboard.
    usleep(650000);
#else
    puts("READY");
    fflush(stdout);
    alarm(45);
    if (getchar() != 'W') return 1;
#endif
    for (int down = 1; down >= 0; down--) {
        struct input_event events[] = {
            {.type = EV_KEY, .code = KEY_LEFTSHIFT, .value = down},
            {.type = EV_SYN, .code = SYN_REPORT}
        };
        if (write(fd, events, sizeof events) != sizeof events) return 1;
        usleep(100000);
    }
    CHECK(ioctl(fd, UI_DEV_DESTROY));
#ifdef MUOP_WAKE_SERVICE
    if (write(STDOUT_FILENO, "K", 1) != 1) return 1;
#endif
    return 0;
}
