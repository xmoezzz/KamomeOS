#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/sysmacros.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

#ifndef TIOCGPTPEER
#define TIOCGPTPEER 0x5441
#endif
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"DEVPTS FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)

static const char *first="/tmp/devpts-a", *second="/tmp/devpts-b";
static char bytes[8192];

static void raw_mode(int fd) {
    struct termios settings;
    CHECK(tcgetattr(fd,&settings)==0);
    cfmakeraw(&settings); settings.c_cc[VMIN]=1; settings.c_cc[VTIME]=0;
    CHECK(tcsetattr(fd,TCSANOW,&settings)==0);
}

static int open_pair(const char *directory, int *slave) {
    char path[80]; snprintf(path,sizeof(path),"%s/ptmx",directory);
    int master=open(path,O_RDWR|O_NOCTTY|O_NONBLOCK|O_CLOEXEC); CHECK(master>=0);
    unsigned int number=99; int lock=0;
    CHECK(ioctl(master,TIOCGPTN,&number)==0 && number==0);
    number=99;
    CHECK(syscall(SYS_ioctl,master,UINT64_C(0x13579bdf80045430),&number)==0 && number==0);
    CHECK(ioctl(master,TIOCGPTLCK,&lock)==0 && lock==1);
    errno=0; CHECK(ioctl(master,TIOCGPTN,(void *)(uintptr_t)1)==-1 && errno==EFAULT);
    errno=0; CHECK(ioctl(master,TIOCSPTLCK,(void *)(uintptr_t)1)==-1 && errno==EFAULT);
    CHECK(ioctl(master,TIOCGPTLCK,&lock)==0 && lock==1);
    snprintf(path,sizeof(path),"%s/%u",directory,number);
    errno=0; CHECK(open(path,O_RDWR|O_NOCTTY|O_NONBLOCK)==-1 && errno==EIO);
    lock=0; CHECK(ioctl(master,TIOCSPTLCK,&lock)==0);
    CHECK(ioctl(master,TIOCGPTLCK,&lock)==0 && lock==0);
    *slave=ioctl(master,TIOCGPTPEER,O_RDWR|O_NOCTTY|O_NONBLOCK|O_CLOEXEC);
    CHECK(*slave>=0 && (fcntl(*slave,F_GETFD)&FD_CLOEXEC) && (fcntl(*slave,F_GETFL)&O_NONBLOCK));
    struct stat st; CHECK(fstat(*slave,&st)==0 && S_ISCHR(st.st_mode)
        && (st.st_mode&0777)==0620 && st.st_gid==5
        && major(st.st_rdev)==136 && minor(st.st_rdev)==0);
    raw_mode(*slave);
    return master;
}

static void isolated_data(int master, int slave, int other_master, int other_slave) {
    CHECK(write(master,"first",5)==5 && read(slave,bytes,sizeof(bytes))==5 && memcmp(bytes,"first",5)==0);
    errno=0; CHECK(read(other_slave,bytes,sizeof(bytes))==-1 && errno==EAGAIN);
    CHECK(write(other_slave,"other",5)==5 && read(other_master,bytes,sizeof(bytes))==5 && memcmp(bytes,"other",5)==0);
    errno=0; CHECK(read(master,bytes,sizeof(bytes))==-1 && errno==EAGAIN);
    CHECK(write(slave,"reply",5)==5 && read(master,bytes,sizeof(bytes))==5 && memcmp(bytes,"reply",5)==0);
    struct winsize size={.ws_row=47,.ws_col=123,.ws_xpixel=984,.ws_ypixel=752}, seen={0};
    CHECK(ioctl(master,TIOCSWINSZ,&size)==0 && ioctl(slave,TIOCGWINSZ,&seen)==0
        && memcmp(&size,&seen,sizeof(size))==0);
    CHECK(ioctl(other_slave,TIOCGWINSZ,&seen)==0 && seen.ws_row==0 && seen.ws_col==0);
    puts("PASS DEVPTS independent instances, locked slaves, peer descriptors and bidirectional raw bytes");
}

static void line_discipline(int master, int slave) {
    struct termios settings; CHECK(tcgetattr(slave,&settings)==0);
    settings.c_lflag|=ICANON; settings.c_lflag&=~ECHO;
    settings.c_iflag|=ICRNL; settings.c_oflag|=OPOST|ONLCR;
    settings.c_cc[VERASE]=127; settings.c_cc[VEOF]=4;
    CHECK(tcsetattr(slave,TCSANOW,&settings)==0);
    struct pollfd p={.fd=slave,.events=POLLIN};
    CHECK(write(master,"part",4)==4 && poll(&p,1,0)==0);
    CHECK(write(master,"ial\r",4)==4 && poll(&p,1,0)==1
        && read(slave,bytes,sizeof(bytes))==8 && memcmp(bytes,"partial\n",8)==0);
    CHECK(write(master,"ab\177c\n",5)==5 && read(slave,bytes,sizeof(bytes))==3 && memcmp(bytes,"ac\n",3)==0);
    CHECK(write(master,"end\4",4)==4 && read(slave,bytes,sizeof(bytes))==3 && memcmp(bytes,"end",3)==0);
    CHECK(write(master,"\4",1)==1 && read(slave,bytes,sizeof(bytes))==0);
    CHECK(write(slave,"ok\n",3)==3 && read(master,bytes,sizeof(bytes))==4 && memcmp(bytes,"ok\r\n",4)==0);
    raw_mode(slave);
    puts("PASS DEVPTS canonical records, editing, EOF, output conversion and per-pair window size");
}

static void events(int master, int slave) {
    int ep=epoll_create1(EPOLL_CLOEXEC); CHECK(ep>=0);
    struct epoll_event event={.events=EPOLLIN|EPOLLET,.data.u64=0x505459}, result;
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,slave,&event)==0 && epoll_wait(ep,&result,1,0)==0);
    CHECK(write(master,"edge",4)==4 && epoll_wait(ep,&result,1,0)==1
        && result.data.u64==0x505459 && (result.events&EPOLLIN));
    CHECK(epoll_wait(ep,&result,1,0)==0);
    int available=-1; CHECK(ioctl(slave,FIONREAD,&available)==0 && available==4);
    CHECK(read(slave,bytes,sizeof(bytes))==4 && memcmp(bytes,"edge",4)==0);
    CHECK(write(master,"new",3)==3 && epoll_wait(ep,&result,1,0)==1
        && read(slave,bytes,sizeof(bytes))==3 && memcmp(bytes,"new",3)==0);
    event.events=EPOLLIN|EPOLLONESHOT;
    CHECK(epoll_ctl(ep,EPOLL_CTL_MOD,slave,&event)==0 && write(master,"one",3)==3
        && epoll_wait(ep,&result,1,0)==1 && epoll_wait(ep,&result,1,0)==0
        && epoll_ctl(ep,EPOLL_CTL_MOD,slave,&event)==0 && epoll_wait(ep,&result,1,0)==1
        && read(slave,bytes,sizeof(bytes))==3);
    CHECK(close(ep)==0);
    struct pollfd p={.fd=master,.events=POLLOUT}; size_t total=0;
    memset(bytes,'q',sizeof(bytes));
    for (;;) {
        ssize_t n=write(master,bytes,512);
        if (n<0) { CHECK(errno==EAGAIN); break; }
        CHECK(n>0); total+=(size_t)n; CHECK(total<=65536);
    }
    CHECK(total>0 && poll(&p,1,0)==0);
    CHECK(read(slave,bytes,512)==512 && poll(&p,1,0)==1 && (p.revents&POLLOUT));
    total-=512;
    while(total) { ssize_t n=read(slave,bytes,sizeof(bytes)); CHECK(n>0 && (size_t)n<=total); total-=(size_t)n; }
    puts("PASS DEVPTS epoll edge and one-shot readiness, FIONREAD and real queue backpressure");
}

static void process_lifetime(int master, int slave, int other_master, int other_slave) {
    CHECK(close(other_master)==0 && close(other_slave)==0 && umount(second)==0);
    int duplicate=dup(master); CHECK(duplicate>=0 && close(master)==0);
    int replacement=open("/dev/null",O_RDONLY|O_CLOEXEC); CHECK(replacement==master);
    CHECK(fcntl(duplicate,F_SETFL,0)==0 && fcntl(slave,F_SETFL,0)==0);
    pid_t child=fork(); CHECK(child>=0);
    if(child==0) {
        CHECK(close(duplicate)==0 && close(replacement)==0);
        CHECK(read(slave,bytes,3)==3 && memcmp(bytes,"req",3)==0
            && write(slave,"ack",3)==3 && close(slave)==0);
        _exit(0);
    }
    CHECK(close(slave)==0 && write(duplicate,"req",3)==3
        && read(duplicate,bytes,3)==3 && memcmp(bytes,"ack",3)==0);
    int status; CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    errno=0; CHECK(read(duplicate,bytes,1)==-1 && errno==EIO);
    struct pollfd p={.fd=duplicate,.events=POLLIN}; CHECK(poll(&p,1,0)==1 && (p.revents&POLLHUP));
    slave=open("/tmp/devpts-a/0",O_RDWR|O_NOCTTY|O_NONBLOCK|O_CLOEXEC); CHECK(slave>=0);
    CHECK(umount2(first,MNT_DETACH)==0);
    CHECK(write(duplicate,"held",4)==4 && read(slave,bytes,sizeof(bytes))==4 && memcmp(bytes,"held",4)==0);
    CHECK(close(duplicate)==0);
    p=(struct pollfd){.fd=slave,.events=POLLIN}; CHECK(poll(&p,1,0)==1 && (p.revents&POLLHUP));
    CHECK(read(slave,bytes,1)==0);
    errno=0; CHECK(write(slave,"x",1)==-1 && errno==EIO);
    CHECK(close(slave)==0 && close(replacement)==0);
    puts("PASS DEVPTS dup and fork lifetimes, descriptor reuse, detached mounts and final-close hangups");
}

int main(void) {
    CHECK(mkdir(first,0755)==0 && mkdir(second,0755)==0);
    const char *options="newinstance,ptmxmode=0666,mode=0620,gid=5";
    CHECK(mount("devpts",first,"devpts",MS_NOSUID|MS_NOEXEC,options)==0
        && mount("devpts",second,"devpts",MS_NOSUID|MS_NOEXEC,options)==0);
    struct statfs fs; CHECK(statfs(first,&fs)==0 && (unsigned long)fs.f_type==0x1cd1);
    int slave,other_slave,master=open_pair(first,&slave),other_master=open_pair(second,&other_slave);
    isolated_data(master,slave,other_master,other_slave);
    line_discipline(master,slave);
    events(master,slave);
    process_lifetime(master,slave,other_master,other_slave);
    CHECK(rmdir(first)==0 && rmdir(second)==0);
    puts("DEVPTS TESTS PASSED");
    return 0;
}
