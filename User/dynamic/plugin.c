#include <stddef.h>

extern int dynamic_value;
extern int dynamic_add(int);
static int *relocated_data = &dynamic_value;
static int (*relocated_function)(int) = dynamic_add;
static int initialized;
static _Thread_local int local_value = 73;
static _Thread_local unsigned char local_zero[513];

__attribute__((constructor)) static void start(void) { initialized = dynamic_add(6); }
int plugin_value(void) { return initialized + *relocated_data + relocated_function(2); }
int plugin_tls(void) { return local_value; }
void plugin_set_tls(int value) { local_value = value; }
int plugin_zero_tls(void) {
    for (size_t i = 0; i < sizeof local_zero; ++i) if (local_zero[i]) return 0;
    return 1;
}
