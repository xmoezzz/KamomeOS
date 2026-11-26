#define _GNU_SOURCE 1
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <unistd.h>
#include <signal.h>
#include <termios.h>
#include <dirent.h>
#include <sys/ioctl.h>
#include <sys/auxv.h>
#include <sys/stat.h>
#include <sys/wait.h>

static _Thread_local int local_number=1234;
static volatile sig_atomic_t delivered;

static void fail(const char *what,int line) {
    fprintf(stderr,"LIBC FAIL line=%d errno=%d: %s\n",line,errno,what);
    _exit(1);
}
#define CHECK(x) do { if(!(x))fail(#x,__LINE__); } while(0)
static void handler(int signal) {
    if(signal==SIGUSR1){delivered++;local_number++;}
}

int main(void) {
    CHECK(getauxval(AT_PAGESZ)==4096 && sysconf(_SC_PAGESIZE)==4096);
    CHECK(getauxval(AT_PHDR)>=0x100000000UL && getauxval(AT_PHNUM)>=6);
    CHECK(local_number==1234);
    unsigned char *memory=calloc(1024,32);
    CHECK(memory && memory[0]==0 && memory[32767]==0);
    memset(memory,0x5a,32768);
    memory=realloc(memory,65536);
    CHECK(memory && memory[0]==0x5a && memory[32767]==0x5a);
    free(memory);
    errno=0;
    CHECK(open("/does-not-exist",O_RDONLY)==-1 && errno==ENOENT);
    char formatted[64];
    CHECK(snprintf(formatted,sizeof(formatted),"%s %d %.2f","musl",42,1.25)==12);
    CHECK(strcmp(formatted,"musl 42 1.25")==0);
    puts("PASS musl auxv, initialized TLS, allocator, errno, formatted stdio");

    char path[80];
    snprintf(path,sizeof(path),"/tmp/libc-test-%ld",(long)getpid());
    FILE *file=fopen(path,"w+");
    CHECK(file && fprintf(file,"upstream libc %d\n",73)==17);
    CHECK(fflush(file)==0 && fseek(file,0,SEEK_SET)==0);
    char line[64];
    CHECK(fgets(line,sizeof(line),file) && strcmp(line,"upstream libc 73\n")==0);
    CHECK(fclose(file)==0 && unlink(path)==0);
    DIR *directory=opendir("/bin");
    CHECK(directory);
    int found=0;struct dirent *entry;
    while((entry=readdir(directory)))if(strcmp(entry->d_name,"sh")==0)found=1;
    CHECK(found && closedir(directory)==0);
    puts("PASS musl FILE streams and directory streams");

    pid_t child=fork();
    CHECK(child>=0);
    if(child==0){CHECK(local_number==1234);local_number=777;CHECK(gettid()==getpid());_exit(23);}
    int status;
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==23);
    CHECK(local_number==1234);
    struct sigaction action={0};
    action.sa_handler=handler;action.sa_flags=SA_RESTART;
    sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1,&action,NULL)==0);
    CHECK(kill(getpid(),SIGUSR1)==0 && delivered==1 && local_number==1235);
    sigset_t blocked,previous,pending;
    sigemptyset(&blocked);sigaddset(&blocked,SIGUSR1);
    CHECK(sigprocmask(SIG_BLOCK,&blocked,&previous)==0);
    CHECK(kill(getpid(),SIGUSR1)==0 && delivered==1);
    CHECK(sigpending(&pending)==0 && sigismember(&pending,SIGUSR1)==1);
    CHECK(sigprocmask(SIG_SETMASK,&previous,NULL)==0 && delivered==2 && local_number==1236);
    puts("PASS musl fork TLS isolation, sigaction, mask, pending delivery");

    pid_t foreground=tcgetpgrp(STDIN_FILENO);
    CHECK(foreground==getpgrp());
    child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(ioctl(STDIN_FILENO,TIOCNOTTY)==0);
        errno=0;
        CHECK(tcgetpgrp(STDIN_FILENO)==-1 && errno==ENOTTY);
        _exit(0);
    }
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(tcgetpgrp(STDIN_FILENO)==foreground);

    struct termios original,observed;
    CHECK(tcgetattr(STDIN_FILENO,&original)==0);
    child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(setpgid(0,0)==0);
        struct sigaction default_action={0};
        default_action.sa_handler=SIG_DFL;sigemptyset(&default_action.sa_mask);
        CHECK(sigaction(SIGTTOU,&default_action,NULL)==0);
        sigset_t one;sigemptyset(&one);sigaddset(&one,SIGTTOU);
        CHECK(sigprocmask(SIG_UNBLOCK,&one,NULL)==0);
        struct termios changed=original;
        changed.c_lflag^=ECHONL;
        CHECK(tcsetattr(STDIN_FILENO,TCSANOW,&changed)==0);
        _exit(0);
    }
    CHECK(waitpid(child,&status,WUNTRACED)==child && WIFSTOPPED(status) && WSTOPSIG(status)==SIGTTOU);
    sigset_t tty_blocked,tty_previous;
    sigemptyset(&tty_blocked);sigaddset(&tty_blocked,SIGTTOU);
    CHECK(sigprocmask(SIG_BLOCK,&tty_blocked,&tty_previous)==0);
    CHECK(tcsetpgrp(STDIN_FILENO,child)==0 && kill(child,SIGCONT)==0);
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(tcgetattr(STDIN_FILENO,&observed)==0 && observed.c_lflag==(original.c_lflag^ECHONL));
    CHECK(tcsetpgrp(STDIN_FILENO,foreground)==0);
    CHECK(tcsetattr(STDIN_FILENO,TCSANOW,&original)==0);
    CHECK(sigprocmask(SIG_SETMASK,&tty_previous,NULL)==0);
    puts("PASS musl controlling tty detach and background TCSETS stop/resume");
    puts("LIBC TESTS PASSED");
    return 0;
}
