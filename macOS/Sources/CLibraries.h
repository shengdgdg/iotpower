#include <lz4.h>
#include <lz4frame.h>
#include <libusb.h>
#include <IOKit/serial/ioss.h>
#include <sys/ioctl.h>
#include <termios.h>

static inline int iot_configure_serial_mode(int fd, int bootloader) {
    struct termios options;
    if (ioctl(fd, TIOCEXCL) < 0 || tcgetattr(fd, &options) < 0) return -1;
    cfmakeraw(&options);
    options.c_cflag &= ~(PARENB | CSTOPB | CSIZE | CRTSCTS);
    options.c_cflag |= CLOCAL | CREAD | CS8;
    if (bootloader) {
        options.c_cflag |= PARENB;
        options.c_cflag &= ~PARODD;
        options.c_iflag |= INPCK;
    }
    if (cfsetspeed(&options, B115200) < 0 || tcsetattr(fd, TCSANOW, &options) < 0) return -1;
    speed_t speed = 921600;
    if (!bootloader && ioctl(fd, IOSSIOSPEED, &speed) < 0) return -1;
    return tcflush(fd, TCIOFLUSH);
}

static inline int iot_configure_serial(int fd) {
    return iot_configure_serial_mode(fd, 0);
}

static inline int iot_serial_rts(int fd, int enabled) {
    int bits = TIOCM_RTS;
    return ioctl(fd, enabled ? TIOCMBIS : TIOCMBIC, &bits);
}
