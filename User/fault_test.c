#include "posix.h"

int main(int argc,char **argv,char **envp) {
    (void)envp;
    const char *mode=argc>1?argv[1]:"kernel";
    print("FAULT TEST: ");print_line(mode);
    if(!strcmp(mode,"kernel")) {
        volatile uint64_t value=*(volatile uint64_t *)0x40080000UL;
        (void)value;
    } else if(!strcmp(mode,"unmapped")) {
        volatile uint64_t value=*(volatile uint64_t *)0x108010000UL;
        (void)value;
    } else if(!strcmp(mode,"writecode")) {
        *(volatile unsigned char *)(uintptr_t)&main=0;
    } else if(!strcmp(mode,"execute-data")) {
        volatile uint32_t instruction=0xd65f03c0u; // RET, on a non-executable stack.
        void (*entry)(void)=(void (*)(void))(uintptr_t)&instruction;
        entry();
    } else return 98;
    print_line("FAIL MMU: forbidden access returned");
    return 99;
}
