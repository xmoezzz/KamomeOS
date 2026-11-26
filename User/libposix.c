#include "posix.h"

int errno;
char **environ;

// AArch64 Linux syscall ABI: x8 number, x0..x5 arguments, x0 result.
long raw_syscall(long number, long a0, long a1, long a2, long a3, long a4, long a5) {
    register long x8 __asm__("x8") = number;
    register long x0 __asm__("x0") = a0;
    register long x1 __asm__("x1") = a1;
    register long x2 __asm__("x2") = a2;
    register long x3 __asm__("x3") = a3;
    register long x4 __asm__("x4") = a4;
    register long x5 __asm__("x5") = a5;
    __asm__ volatile("svc #0" : "+r"(x0) : "r"(x8), "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5) : "memory", "cc");
    return x0;
}

static long result(long value) {
    if ((unsigned long)value >= (unsigned long)-4095) { errno = (int)-value; return -1; }
    return value;
}
#define CALL0(n) result(raw_syscall(n,0,0,0,0,0,0))
#define CALL1(n,a) result(raw_syscall(n,(long)(a),0,0,0,0,0))
#define CALL2(n,a,b) result(raw_syscall(n,(long)(a),(long)(b),0,0,0,0))
#define CALL3(n,a,b,c) result(raw_syscall(n,(long)(a),(long)(b),(long)(c),0,0,0))
#define CALL4(n,a,b,c,d) result(raw_syscall(n,(long)(a),(long)(b),(long)(c),(long)(d),0,0))

int open(const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) { va_list args; va_start(args,flags); mode=va_arg(args,unsigned int); va_end(args); }
    return (int)CALL4(56,AT_FDCWD,path,flags,mode);
}
int openat(int directory, const char *path, int flags, ...) {
    mode_t mode = 0;
    if (flags & O_CREAT) { va_list args; va_start(args,flags); mode=va_arg(args,unsigned int); va_end(args); }
    return (int)CALL4(56,directory,path,flags,mode);
}
int close(int fd) { return (int)CALL1(57,fd); }
ssize_t read(int fd,void *buffer,size_t count) { return CALL3(63,fd,buffer,count); }
ssize_t write(int fd,const void *buffer,size_t count) { return CALL3(64,fd,buffer,count); }
ssize_t readv(int fd,const struct iovec *vectors,int count) { return CALL3(65,fd,vectors,count); }
ssize_t writev(int fd,const struct iovec *vectors,int count) { return CALL3(66,fd,vectors,count); }
ssize_t pread(int fd,void *buffer,size_t count,off_t offset) { return CALL4(67,fd,buffer,count,offset); }
ssize_t pwrite(int fd,const void *buffer,size_t count,off_t offset) { return CALL4(68,fd,buffer,count,offset); }
off_t lseek(int fd,off_t offset,int whence) { return CALL3(62,fd,offset,whence); }
int dup(int fd) { return (int)CALL1(23,fd); }
int dup3(int oldfd,int newfd,int flags) { return (int)CALL3(24,oldfd,newfd,flags); }
int dup2(int oldfd,int newfd) {
    if (oldfd==newfd) return fcntl(oldfd,F_GETFD)<0 ? -1 : oldfd;
    return dup3(oldfd,newfd,0);
}
int fcntl(int fd,int command,...) {
    long argument=0;
    if (command==F_DUPFD || command==F_DUPFD_CLOEXEC || command==F_SETFD || command==F_SETFL) {
        va_list args; va_start(args,command); argument=va_arg(args,int); va_end(args);
    } else if (command==F_GETLK || command==F_SETLK || command==F_SETLKW) {
        va_list args; va_start(args,command); argument=(long)va_arg(args,struct flock *); va_end(args);
    }
    return (int)CALL3(25,fd,command,argument);
}
int stat(const char *path,struct stat *out) { return (int)CALL4(79,AT_FDCWD,path,out,0); }
int fstat(int fd,struct stat *out) { return (int)CALL2(80,fd,out); }
int fstatat(int fd,const char *path,struct stat *out,int flags) { return (int)CALL4(79,fd,path,out,flags); }
int mkdir(const char *path,mode_t mode) { return (int)CALL3(34,AT_FDCWD,path,mode); }
int mkdirat(int fd,const char *path,mode_t mode) { return (int)CALL3(34,fd,path,mode); }
int unlink(const char *path) { return (int)CALL3(35,AT_FDCWD,path,0); }
int unlinkat(int fd,const char *path,int flags) { return (int)CALL3(35,fd,path,flags); }
int rmdir(const char *path) { return (int)CALL3(35,AT_FDCWD,path,AT_REMOVEDIR); }
int rename(const char *oldpath,const char *newpath) { return (int)CALL4(38,AT_FDCWD,oldpath,AT_FDCWD,newpath); }
int renameat(int olddir,const char *oldpath,int newdir,const char *newpath) { return (int)CALL4(38,olddir,oldpath,newdir,newpath); }
int linkat(int olddir,const char *oldpath,int newdir,const char *newpath,int flags) {
    return (int)result(raw_syscall(37,olddir,(long)oldpath,newdir,(long)newpath,flags,0));
}
int link(const char *oldpath,const char *newpath) { return linkat(AT_FDCWD,oldpath,AT_FDCWD,newpath,0); }
int truncate(const char *path,off_t length) { return (int)CALL2(45,path,length); }
int ftruncate(int fd,off_t length) { return (int)CALL2(46,fd,length); }
int chmod(const char *path,mode_t mode) { return (int)CALL3(53,AT_FDCWD,path,mode); }
int fchmod(int fd,mode_t mode) { return (int)CALL2(52,fd,mode); }
int fchmodat(int fd,const char *path,mode_t mode,int flags) {
    // Linux fchmodat(53) has no flags argument; nonzero flags need another ABI.
    if(flags!=0){errno=ENOTSUP;return -1;}
    return (int)CALL3(53,fd,path,mode);
}
mode_t umask(mode_t mask) { return (mode_t)CALL1(166,mask); }
int access(const char *path,int mode) { return (int)CALL3(48,AT_FDCWD,path,mode); }
int chdir(const char *path) { return (int)CALL1(49,path); }
int fchdir(int fd) { return (int)CALL1(50,fd); }
char *getcwd(char *buffer,size_t size) { return CALL2(17,buffer,size)<0 ? NULL : buffer; }
ssize_t getdents64(int fd,void *buffer,size_t count) { return CALL3(61,fd,buffer,count); }
int pipe2(int descriptors[2],int flags) { return (int)CALL2(59,descriptors,flags); }
int pipe(int descriptors[2]) { return pipe2(descriptors,0); }
int poll(struct pollfd *fds,nfds_t count,int timeout_ms) {
    struct timespec duration={timeout_ms/1000,(timeout_ms%1000)*1000000L};
    return (int)result(raw_syscall(73,(long)fds,(long)count,timeout_ms<0?0:(long)&duration,0,8,0));
}
int fsync(int fd) { return (int)CALL1(82,fd); }
int fdatasync(int fd) { return (int)CALL1(83,fd); }
int ioctl(int fd,unsigned long request,void *argument) { return (int)CALL3(29,fd,request,argument); }
int isatty(int fd) { unsigned char termios[36]; return ioctl(fd,0x5401,termios)==0; }
pid_t fork(void) { return (pid_t)result(raw_syscall(220,SIGCHLD,0,0,0,0,0)); }
int execve(const char *path,char *const argv[],char *const envp[]) { return (int)CALL3(221,path,argv,envp); }
pid_t waitpid(pid_t pid,int *status,int options) { return (pid_t)CALL4(260,pid,status,options,0); }
pid_t getpid(void) { return (pid_t)CALL0(172); }
pid_t getppid(void) { return (pid_t)CALL0(173); }
pid_t gettid(void) { return (pid_t)CALL0(178); }
uid_t getuid(void) { return (uid_t)CALL0(174); }
uid_t geteuid(void) { return (uid_t)CALL0(175); }
gid_t getgid(void) { return (gid_t)CALL0(176); }
gid_t getegid(void) { return (gid_t)CALL0(177); }
int kill(pid_t pid,int signal) { return (int)CALL2(129,pid,signal); }
int uname(struct utsname *out) { return (int)CALL1(160,out); }
int clock_gettime(int clock,struct timespec *out) { return (int)CALL2(113,clock,out); }
int clock_nanosleep(int clock,int flags,const struct timespec *request,struct timespec *remaining) {
    // POSIX clock_nanosleep returns the error number directly, without errno.
    long value=raw_syscall(115,clock,flags,(long)request,(long)remaining,0,0);
    return value<0 ? (int)-value : (int)value;
}
int gettimeofday(struct timeval *out,void *timezone) { return (int)CALL2(169,out,timezone); }
int nanosleep(const struct timespec *request,struct timespec *remaining) { return (int)CALL2(101,request,remaining); }
int sched_yield(void) { return (int)CALL0(124); }
void *mmap(void *address,size_t length,int protection,int flags,int fd,off_t offset) {
    return (void *)result(raw_syscall(222,(long)address,(long)length,protection,flags,fd,offset));
}
int munmap(void *address,size_t length) { return (int)CALL2(215,address,length); }
int mprotect(void *address,size_t length,int protection) { return (int)CALL3(226,address,length,protection); }
int brk(void *address) {
    long actual=raw_syscall(214,(long)address,0,0,0,0,0);
    if ((uintptr_t)actual < (uintptr_t)address) { errno=ENOMEM; return -1; }
    return 0;
}
void *sbrk(long increment) {
    uintptr_t old=(uintptr_t)raw_syscall(214,0,0,0,0,0,0);
    uintptr_t next=old+(uintptr_t)increment;
    if ((increment>0 && next<old) || (increment<0 && next>old) || brk((void *)next)<0) {
        errno=ENOMEM; return (void *)-1;
    }
    return (void *)old;
}
void _exit(int code) {
    raw_syscall(94,code,0,0,0,0,0);
    for (;;) __asm__ volatile("brk #1");
}

void *memcpy(void *destination,const void *source,size_t count) {
    unsigned char *d=destination; const unsigned char *s=source;
    for(size_t i=0;i<count;i++) d[i]=s[i]; return destination;
}
void *memmove(void *destination,const void *source,size_t count) {
    unsigned char *d=destination; const unsigned char *s=source;
    if((uintptr_t)d<=(uintptr_t)s) for(size_t i=0;i<count;i++)d[i]=s[i];
    else for(size_t i=count;i>0;i--)d[i-1]=s[i-1];
    return destination;
}
void *memset(void *destination,int value,size_t count) {
    unsigned char *d=destination; for(size_t i=0;i<count;i++)d[i]=(unsigned char)value; return destination;
}
int memcmp(const void *left,const void *right,size_t count) {
    const unsigned char *a=left,*b=right;
    for(size_t i=0;i<count;i++)if(a[i]!=b[i])return a[i]-b[i]; return 0;
}
size_t strlen(const char *text) { size_t n=0; while(text[n])n++; return n; }
int strcmp(const char *a,const char *b) { while(*a && *a==*b){a++;b++;} return (unsigned char)*a-(unsigned char)*b; }
int strncmp(const char *a,const char *b,size_t count) {
    for(size_t i=0;i<count;i++){ if(a[i]!=b[i])return (unsigned char)a[i]-(unsigned char)b[i]; if(!a[i])return 0; } return 0;
}
void print(const char *text) {
    size_t remaining=strlen(text);
    while(remaining){ssize_t n=write(1,text,remaining); if(n<=0)return; text+=n; remaining-=(size_t)n;}
}
void decimal_string(unsigned long value,char buffer[24]) {
    char backwards[24]; size_t count=0;
    do{backwards[count++]=(char)('0'+value%10);value/=10;}while(value);
    for(size_t i=0;i<count;i++)buffer[i]=backwards[count-i-1]; buffer[count]=0;
}
void print_number(long number) {
    char buffer[24];
    if(number<0){print("-");decimal_string(0-(unsigned long)number,buffer);}else decimal_string((unsigned long)number,buffer);
    print(buffer);
}
void print_line(const char *text) { print(text); print("\n"); }
long parse_decimal(const char *text) { long n=0; while(*text>='0' && *text<='9')n=n*10+(*text++-'0'); return n; }

extern int main(int argc,char **argv,char **envp);
void __posix_start(int argc,char **argv,char **envp) {
    environ=envp;
    _exit(main(argc,argv,envp));
}
