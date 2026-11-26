#include "posix.h"

extern void _start(void);

int main(int argc,char **argv,char **envp) {
    uint64_t thread_pointer;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(thread_pointer));
    if(thread_pointer!=0)return 90;
    if(argc!=6 || strcmp(argv[1],"hello"))return 81;
    int keep=(int)parse_decimal(argv[2]),drop=(int)parse_decimal(argv[3]);
    if(fcntl(keep,F_GETFD)<0)return 82;
    if(fcntl(drop,F_GETFD)!=-1 || errno!=EBADF)return 83;
    char bytes[4];
    if(read(keep,bytes,4)!=4 || memcmp(bytes,"kept",4))return 84;
    if(!envp || !envp[0] || strcmp(envp[0],"KAMOME_TEST=yes") || envp[1])return 85;
    if(environ!=envp)return 86;
    char cwd[256];
    if(!getcwd(cwd,sizeof(cwd)) || strcmp(cwd,argv[4]))return 87;
    if(getpid()!=parse_decimal(argv[5]))return 88;
    const uintptr_t *auxiliary=(const uintptr_t *)(envp+2);
    int pages=0,entry=0,terminated=0;
    uintptr_t random_address=0;
    // Permit additional ABI entries while still rejecting a missing terminator.
    for(size_t i=0;i<64;i++) {
        uintptr_t type=auxiliary[i*2],value=auxiliary[i*2+1];
        if(type==0){terminated=1;break;}
        if(type==6 && value==4096)pages=1;
        if(type==9 && value==(uintptr_t)&_start)entry=1;
        if(type==25)random_address=value;
    }
    if(!pages || !entry || !terminated || !random_address || (random_address&15))return 89;
    // Volatile loads prove the complete AT_RANDOM block is readable. Its byte
    // values are intentionally unrestricted; this is an ABI, not entropy test.
    for(size_t i=0;i<16;i++)(void)((const volatile unsigned char *)random_address)[i];
    print_line("PASS exec child: argv, envp, auxv, same PID, inherited descriptor, CLOEXEC");
    return 37;
}
