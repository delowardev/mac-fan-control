#include "smc.h"
#include <IOKit/IOKitLib.h>
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

// This lives in C because the SMC driver expects this exact C struct layout.
typedef struct {
    uint32_t key;
    uint8_t version[8];
    uint8_t power_limits[16];
    struct {
        uint32_t size;
        uint32_t type;
        uint8_t attributes;
    } info;
    uint8_t result;
    uint8_t status;
    uint8_t command;
    uint32_t index;
    uint8_t bytes[32];
} Packet;
_Static_assert(sizeof(Packet) == 80, "SMC packet must be 80 bytes");

enum { SELECTOR = 2, CMD_READ = 5, CMD_WRITE = 6, CMD_KEY_AT = 8, CMD_INFO = 9 };

static io_connect_t connection;

static uint32_t encode(const char *s) {
    return (uint32_t)(uint8_t)s[0] << 24 | (uint32_t)(uint8_t)s[1] << 16 |
           (uint32_t)(uint8_t)s[2] << 8 | (uint32_t)(uint8_t)s[3];
}

static void decode(uint32_t code, char out[5]) {
    for (int i = 0; i < 4; i++) out[i] = (char)(code >> (24 - 8 * i));
    out[4] = 0;
}

static bool call(const Packet *in, Packet *out) {
    size_t size = sizeof *out;
    memset(out, 0, size);
    return IOConnectCallStructMethod(connection, SELECTOR, in, sizeof *in, out, &size) == KERN_SUCCESS &&
           out->result == 0;
}

static bool key_info(const char *key, Packet *in, Packet *out) {
    if (strlen(key) != 4) return false;
    memset(in, 0, sizeof *in);
    in->key = encode(key);
    in->command = CMD_INFO;
    return call(in, out) && out->info.size <= sizeof out->bytes;
}

bool smc_open(void) {
    if (connection) return true;
    io_service_t service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"));
    if (!service) return false;
    kern_return_t status = IOServiceOpen(service, mach_task_self(), 0, &connection);
    IOObjectRelease(service);
    return status == KERN_SUCCESS;
}

bool smc_key_at(uint32_t index, char name[5]) {
    Packet in = {0}, out;
    in.command = CMD_KEY_AT;
    in.index = index;
    if (!call(&in, &out)) return false;
    decode(out.key, name);
    return true;
}

bool smc_read(const char *key, uint8_t bytes[32], uint32_t *size, char type[5]) {
    Packet in, out;
    if (!key_info(key, &in, &out)) return false;
    *size = out.info.size;
    decode(out.info.type, type);
    in.info.size = out.info.size;
    in.command = CMD_READ;
    if (!call(&in, &out)) return false;
    memcpy(bytes, out.bytes, sizeof out.bytes);
    return true;
}

bool smc_write_fan(const char *key, const uint8_t *bytes, uint32_t size) {
    if (strlen(key) != 4 || key[0] != 'F' || key[1] < '0' || key[1] > '9') return false;
    if (strcmp(key + 2, "Md") != 0 && strcmp(key + 2, "Tg") != 0) return false;
    Packet in, out;
    if (!key_info(key, &in, &out) || out.info.size != size) return false;
    in.info.size = size;
    in.command = CMD_WRITE;
    memcpy(in.bytes, bytes, size);
    return call(&in, &out);
}

static volatile sig_atomic_t stop_requested;
static void on_stop(int number) { (void)number; stop_requested = 1; }

void term_catch_signals(void) {
    struct sigaction action = {0};
    action.sa_handler = on_stop;
    sigemptyset(&action.sa_mask);
    sigaction(SIGINT, &action, NULL);
    sigaction(SIGTERM, &action, NULL);
    sigaction(SIGHUP, &action, NULL);
    sigaction(SIGQUIT, &action, NULL);
    // Suspending would freeze a timed run with the fans still in manual mode.
    signal(SIGTSTP, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);
}

bool term_stop_requested(void) { return stop_requested != 0; }

int term_read_byte(int timeout_ms) {
    fd_set set;
    FD_ZERO(&set);
    FD_SET(STDIN_FILENO, &set);
    struct timeval timeout = {timeout_ms / 1000, (timeout_ms % 1000) * 1000};
    int ready = select(STDIN_FILENO + 1, &set, NULL, NULL, &timeout);
    if (ready == 0 || (ready < 0 && errno == EINTR)) return -1;
    if (ready < 0) return -2;
    uint8_t byte;
    ssize_t count = read(STDIN_FILENO, &byte, 1);
    if (count == 1) return byte;
    return count < 0 && errno == EINTR ? -1 : -2;
}

bool term_can_write(void) {
    fd_set set;
    FD_ZERO(&set);
    FD_SET(STDOUT_FILENO, &set);
    struct timeval now = {0};
    return select(STDOUT_FILENO + 1, NULL, &set, NULL, &now) == 1;
}

static struct termios saved;
static bool raw, has_saved;

bool term_raw_on(void) {
    if (raw) return true;
    // Only the first time: a run that was force-quit could have left the terminal raw.
    if (!has_saved && tcgetattr(STDIN_FILENO, &saved) != 0) return false;
    has_saved = true;
    struct termios next = saved;
    next.c_lflag &= ~(tcflag_t)(ICANON | ECHO | ISIG | IEXTEN);
    next.c_cc[VMIN] = 1;
    next.c_cc[VTIME] = 0;
    // Flush, so keys pressed while another program was running aren't acted on.
    raw = tcsetattr(STDIN_FILENO, TCSAFLUSH, &next) == 0;
    return raw;
}

void term_raw_off(void) {
    if (raw) tcsetattr(STDIN_FILENO, TCSADRAIN, &saved);
    raw = false;
}

void term_size(int *columns, int *rows) {
    struct winsize size = {0};
    bool known = ioctl(STDOUT_FILENO, TIOCGWINSZ, &size) == 0;
    *columns = known && size.ws_col ? size.ws_col : 80;
    *rows = known && size.ws_row ? size.ws_row : 24;
}

int term_run(char *const argv[]) {
    extern char **environ;
    // Ignored signals carry over to the new program, so give it the defaults.
    sigset_t defaults;
    sigemptyset(&defaults);
    int numbers[] = {SIGINT, SIGQUIT, SIGTERM, SIGHUP, SIGTSTP, SIGPIPE};
    for (int i = 0; i < 6; i++) sigaddset(&defaults, numbers[i]);
    posix_spawnattr_t attributes;
    posix_spawnattr_init(&attributes);
    posix_spawnattr_setsigdefault(&attributes, &defaults);
    posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGDEF);

    signal(SIGINT, SIG_IGN);
    signal(SIGQUIT, SIG_IGN);
    pid_t child;
    int status = -1;
    if (posix_spawn(&child, argv[0], NULL, &attributes, argv, environ) == 0) {
        while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
        status = WIFEXITED(status) ? WEXITSTATUS(status) : -1;
    }
    posix_spawnattr_destroy(&attributes);
    term_catch_signals();
    return status;
}
