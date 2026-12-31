#ifndef CSMC_H
#define CSMC_H
#include <stdbool.h>
#include <stdint.h>

bool smc_open(void);

/// Name of the key at `index`, as four characters plus NUL.
bool smc_key_at(uint32_t index, char name[5]);

/// Reads a key. `type` is the four-character SMC type, such as "flt ".
bool smc_read(const char *key, uint8_t bytes[32], uint32_t *size, char type[5]);

/// Writes a key. Refuses everything except fan mode (F?Md) and fan target (F?Tg).
bool smc_write_fan(const char *key, const uint8_t *bytes, uint32_t size);

/// INT, TERM, HUP and QUIT set a flag; TSTP and PIPE are ignored.
void term_catch_signals(void);
bool term_stop_requested(void);

/// Waits for one byte on stdin: the byte, -1 on timeout, -2 on end of input.
int term_read_byte(int timeout_ms);

/// False while stdout can't take more output, for example after Ctrl-S.
bool term_can_write(void);

/// Turns line editing, echo and signal keys off. Output processing stays on.
bool term_raw_on(void);
void term_raw_off(void);
void term_size(int *columns, int *rows);


/// Runs a program in this terminal and waits for it. Ctrl-C reaches only that program.
/// Returns its exit status, or -1 if it couldn't start or was killed.
int term_run(char *const argv[]);

#endif
