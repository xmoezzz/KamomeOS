#include <stddef.h>

int dynamic_value = 17;
static int initialized;
static _Thread_local int local_value = 41;
static _Thread_local unsigned char local_zero[33];

__attribute__((constructor)) static void start(void) { initialized = 1; }
int dynamic_add(int value) { return initialized ? dynamic_value + value : -1; }
int dynamic_tls(void) { return local_value; }
void dynamic_set_tls(int value) { local_value = value; }
int dynamic_zero_tls(void) {
    for (size_t i = 0; i < sizeof local_zero; ++i) if (local_zero[i]) return 0;
    return 1;
}
