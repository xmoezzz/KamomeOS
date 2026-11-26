#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysmacros.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"DEVICE FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
static const char *base = "/tmp/device-test";
static const char *fifo = "/tmp/device-test/fifo";
static volatile sig_atomic_t signals_seen;
static int signal_fd = -1;

static void received(int value) {
    (void)value; signals_seen++;
    if (signal_fd >= 0) {
        int saved = errno;
        (void)write(signal_fd,"s",1);
        errno = saved;
    }
}
static void reap(pid_t child) {
    int status = 0; CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
}
static void blocked(pid_t child) {
    char name[64], bytes[512];
    CHECK(snprintf(name,sizeof(name),"/proc/%ld/stat",(long)child)>0);
    for (int i=0;i<2000;i++) {
        int fd=open(name,O_RDONLY);
        if (fd>=0) {
            ssize_t length=read(fd,bytes,sizeof(bytes)-1);CHECK(close(fd)==0);
            if (length>0) {
                bytes[length]=0;char *end=strrchr(bytes,')');
                if (end && end[1]==' ' && end[2]=='S') return;
            }
        }
        usleep(1000);
    }
    CHECK(0);
}
static int writer(void) {
    for (int i=0;i<2000;i++) {
        int fd=open(fifo,O_WRONLY|O_NONBLOCK);
        if (fd>=0) return fd;
        CHECK(errno==ENXIO);usleep(1000);
    }
    CHECK(0);return -1;
}
static void exact_read(int fd, void *output, size_t count) {
    unsigned char *p=output;
    while (count) {
        ssize_t amount=read(fd,p,count);
        if (amount<0 && errno==EINTR) continue;
        CHECK(amount>0);p+=amount;count-=(size_t)amount;
    }
}
static void control(const char *name, const char *text) {
    int fd=open(name,O_WRONLY);CHECK(fd>=0);
    size_t length=strlen(text);CHECK(write(fd,text,length)==(ssize_t)length && close(fd)==0);
}

static void devices(void) {
    CHECK(mkdir(base,0755)==0);
    CHECK(mknod("/tmp/device-test/null",S_IFCHR|0666,makedev(1,3))==0);
    CHECK(mknod("/tmp/device-test/zero",S_IFCHR|0666,makedev(1,5))==0);
    CHECK(mknod("/tmp/device-test/full",S_IFCHR|0666,makedev(1,7))==0);
    CHECK(mknod("/tmp/device-test/random",S_IFCHR|0666,makedev(1,8))==0);
    CHECK(mknod("/tmp/device-test/urandom",S_IFCHR|0666,makedev(1,9))==0);
    CHECK(mknod("/tmp/device-test/tty",S_IFCHR|0666,makedev(5,0))==0);
    CHECK(mknod("/tmp/device-test/block",S_IFBLK|0600,makedev(0xabc,0xabcde))==0);
    struct stat metadata;
    CHECK(stat("/tmp/device-test/full",&metadata)==0 && S_ISCHR(metadata.st_mode)
        && major(metadata.st_rdev)==1 && minor(metadata.st_rdev)==7);
    CHECK(stat("/tmp/device-test/block",&metadata)==0 && S_ISBLK(metadata.st_mode)
        && major(metadata.st_rdev)==0xabc && minor(metadata.st_rdev)==0xabcde);
    errno=0;CHECK(open("/tmp/device-test/block",O_RDONLY)==-1 && errno==ENXIO);
    char bytes[64];memset(bytes,0xa5,sizeof(bytes));
    int fd=open("/tmp/device-test/null",O_RDWR);CHECK(fd>=0);
    CHECK(write(fd,"discard",7)==7 && read(fd,bytes,1)==0 && close(fd)==0);
    fd=open("/tmp/device-test/zero",O_RDWR);CHECK(fd>=0 && read(fd,bytes,sizeof(bytes))==(ssize_t)sizeof(bytes));
    for (size_t i=0;i<sizeof(bytes);i++) CHECK(bytes[i]==0);
    CHECK(write(fd,"discard",7)==7 && close(fd)==0);
    fd=open("/tmp/device-test/full",O_RDWR);CHECK(fd>=0);
    errno=0;CHECK(write(fd,"x",1)==-1 && errno==ENOSPC);
    CHECK(read(fd,bytes,sizeof(bytes))==(ssize_t)sizeof(bytes) && lseek(fd,100,SEEK_SET)==0 && close(fd)==0);
    fd=open("/tmp/device-test/tty",O_RDWR|O_NOCTTY);CHECK(fd>=0);
    struct winsize window;CHECK(ioctl(fd,TIOCGWINSZ,&window)==0 && window.ws_row>0 && window.ws_col>0 && close(fd)==0);
    fd=open("/tmp/device-test/random",O_RDONLY);CHECK(fd>=0);exact_read(fd,bytes,32);CHECK(close(fd)==0);
    fd=open("/tmp/device-test/urandom",O_RDWR);CHECK(fd>=0);exact_read(fd,bytes+32,32);
    CHECK(memcmp(bytes,bytes+32,32)!=0);
    errno=0;CHECK(write(fd,"seed",4)==-1 && errno==EOPNOTSUPP && close(fd)==0);
    CHECK(symlink(base,"/tmp/device-alias")==0);
    CHECK(mknod("/tmp/device-alias/via-link",S_IFCHR|0600,makedev(1,3))==0);
    CHECK(stat("/tmp/device-test/via-link",&metadata)==0 && major(metadata.st_rdev)==1 && minor(metadata.st_rdev)==3);
    CHECK(unlink("/tmp/device-test/via-link")==0 && unlink("/tmp/device-alias")==0);
    puts("PASS DEVICES mknodat, real rdev, null/zero/full/tty and virtio entropy");
}

static void fifo_io(void) {
    CHECK(mkfifo(fifo,0666)==0);
    errno=0;CHECK(open(fifo,O_WRONLY|O_NONBLOCK)==-1 && errno==ENXIO);
    int fd=open(fifo,O_RDONLY|O_NONBLOCK);CHECK(fd>=0);
    char bytes[8]={0};CHECK(read(fd,bytes,1)==0);
    struct pollfd poller={.fd=fd,.events=POLLIN};CHECK(poll(&poller,1,0)==0 && close(fd)==0);
    fd=open(fifo,O_RDWR);CHECK(fd>=0 && write(fd,"self",4)==4 && read(fd,bytes,4)==4 && memcmp(bytes,"self",4)==0 && close(fd)==0);
    pid_t child=fork();CHECK(child>=0);
    if (!child) {
        int reader=open(fifo,O_RDONLY|O_CLOEXEC);CHECK(reader>=0 && (fcntl(reader,F_GETFD)&FD_CLOEXEC));
        char result[4];exact_read(reader,result,sizeof(result));
        CHECK(memcmp(result,"data",4)==0 && close(reader)==0);_exit(0);
    }
    fd=writer();CHECK(write(fd,"data",4)==4 && close(fd)==0);reap(child);
    child=fork();CHECK(child>=0);
    if (!child) {
        int output=open(fifo,O_WRONLY);CHECK(output>=0 && write(output,"back",4)==4 && close(output)==0);_exit(0);
    }
    fd=open(fifo,O_RDONLY|O_NONBLOCK);CHECK(fd>=0);
    poller=(struct pollfd){.fd=fd,.events=POLLIN};
    CHECK(poll(&poller,1,3000)>0 && (poller.revents&POLLIN));
    CHECK(read(fd,bytes,4)==4 && memcmp(bytes,"back",4)==0);reap(child);
    poller=(struct pollfd){.fd=fd,.events=POLLIN};
    CHECK(poll(&poller,1,0)>0 && (poller.revents&POLLHUP) && read(fd,bytes,1)==0 && close(fd)==0);
    puts("PASS FIFO real blocking reader/writer rendezvous, O_RDWR, data, EOF and poll");
}

static void fifo_signals(void) {
    pid_t child=fork();CHECK(child>=0);
    if (!child) {
        struct sigaction action={.sa_handler=received};sigemptyset(&action.sa_mask);
        CHECK(sigaction(SIGUSR1,&action,0)==0);
        errno=0;CHECK(open(fifo,O_RDONLY)==-1 && errno==EINTR && signals_seen==1);_exit(0);
    }
    blocked(child);CHECK(kill(child,SIGUSR1)==0);reap(child);
    errno=0;CHECK(open(fifo,O_WRONLY|O_NONBLOCK)==-1 && errno==ENXIO);
    int notification[2];CHECK(pipe(notification)==0);
    child=fork();CHECK(child>=0);
    if (!child) {
        CHECK(close(notification[0])==0);signal_fd=notification[1];
        struct sigaction action={.sa_handler=received,.sa_flags=SA_RESTART};sigemptyset(&action.sa_mask);
        CHECK(sigaction(SIGUSR1,&action,0)==0);
        int fd=open(fifo,O_RDONLY);CHECK(fd>=0 && signals_seen==1);
        char byte=0;exact_read(fd,&byte,1);CHECK(byte=='R' && close(fd)==0 && close(signal_fd)==0);_exit(0);
    }
    CHECK(close(notification[1])==0);blocked(child);CHECK(kill(child,SIGUSR1)==0);
    char byte=0;exact_read(notification[0],&byte,1);CHECK(byte=='s' && close(notification[0])==0);
    int fd=writer();CHECK(write(fd,"R",1)==1 && close(fd)==0);reap(child);
    child=fork();CHECK(child>=0);
    if (!child) { int output=open(fifo,O_WRONLY);if(output>=0)close(output);_exit(2); }
    blocked(child);CHECK(kill(child,SIGKILL)==0);
    int status=0;CHECK(waitpid(child,&status,0)==child && WIFSIGNALED(status) && WTERMSIG(status)==SIGKILL);
    fd=open(fifo,O_RDONLY|O_NONBLOCK);CHECK(fd>=0 && read(fd,&byte,1)==0 && close(fd)==0);
    errno=0;CHECK(open(fifo,O_WRONLY|O_NONBLOCK)==-1 && errno==ENXIO);
    puts("PASS FIFO EINTR, SA_RESTART and killed-opener cancellation without leaked endpoints");
}

static void permission(void) {
    const char *group="/sys/fs/cgroup/devices/device-test";CHECK(mkdir(group,0755)==0);
    pid_t child=fork();CHECK(child>=0);
    if (!child) {
        char pid[32];CHECK(snprintf(pid,sizeof(pid),"%ld",(long)getpid())>0);
        control("/sys/fs/cgroup/devices/device-test/cgroup.procs",pid);
        control("/sys/fs/cgroup/devices/device-test/devices.deny","a");
        control("/sys/fs/cgroup/devices/device-test/devices.allow","c 1:3 r");
        errno=0;CHECK(mknod("/tmp/device-test/limited",S_IFCHR|0666,makedev(1,3))==-1 && errno==EPERM);
        control("/sys/fs/cgroup/devices/device-test/devices.allow","c 1:3 m");
        CHECK(mknod("/tmp/device-test/limited",S_IFCHR|0666,makedev(1,3))==0);
        int fd=open("/tmp/device-test/limited",O_RDONLY);CHECK(fd>=0 && close(fd)==0);
        errno=0;CHECK(open("/tmp/device-test/limited",O_WRONLY)==-1 && errno==EPERM);
        errno=0;CHECK(mknod("/tmp/device-test/denied",S_IFCHR|0666,makedev(1,5))==-1 && errno==EPERM);
        struct { uint32_t version; int32_t pid; } header={0x20080522,0};
        struct { uint32_t effective,permitted,inheritable; } caps[2];
        CHECK(syscall(SYS_capget,&header,caps)==0);caps[0].effective&=~(1u<<27);
        CHECK(syscall(SYS_capset,&header,caps)==0);
        errno=0;CHECK(mknod("/tmp/device-test/denied",S_IFCHR|0666,makedev(1,3))==-1 && errno==EPERM);
        CHECK(mkfifo("/tmp/device-test/unprivileged-fifo",0600)==0);_exit(0);
    }
    reap(child);CHECK(rmdir(group)==0);
    CHECK(unlink("/tmp/device-test/limited")==0 && unlink("/tmp/device-test/unprivileged-fifo")==0);
    puts("PASS DEVICES capability and devices cgroup independently enforce create/read/write");
}

int main(void) {
    alarm(30);devices();fifo_io();fifo_signals();permission();
    const char *names[]={"null","zero","full","random","urandom","tty","block","fifo"};
    for (size_t i=0;i<sizeof(names)/sizeof(names[0]);i++) {
        char name[96];CHECK(snprintf(name,sizeof(name),"%s/%s",base,names[i])>0);CHECK(unlink(name)==0);
    }
    CHECK(rmdir(base)==0);alarm(0);puts("DEVICE TESTS PASSED");return 0;
}
