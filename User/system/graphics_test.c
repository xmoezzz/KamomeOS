#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fb.h>
#include <linux/input.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/sysmacros.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"GRAPHICS FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
#define ERROR(x,e) do { errno=0; CHECK((x)==-1 && errno==(e)); } while (0)

_Static_assert(sizeof(struct fb_fix_screeninfo)==80,"AArch64 fbdev fixed ABI");
_Static_assert(sizeof(struct fb_var_screeninfo)==160,"Linux fbdev variable ABI");
_Static_assert(sizeof(struct input_event)==24,"AArch64 evdev ABI");

static volatile uint32_t *pixels;
static size_t framebuffer_size;

static int is_set(const unsigned char *bits, unsigned int number) {
    return (bits[number/8]>>(number%8))&1;
}

static void framebuffer(void) {
    int fd=open("/dev/fb0",O_RDWR|O_CLOEXEC); CHECK(fd>=0);
    struct stat st; CHECK(fstat(fd,&st)==0 && S_ISCHR(st.st_mode)
        && major(st.st_rdev)==29 && minor(st.st_rdev)==0);
    struct fb_fix_screeninfo fixed;
    struct fb_var_screeninfo variable;
    CHECK(ioctl(fd,FBIOGET_FSCREENINFO,&fixed)==0
        && ioctl(fd,FBIOGET_VSCREENINFO,&variable)==0);
    CHECK(variable.xres==1024 && variable.yres==768
        && variable.xres_virtual==1024 && variable.yres_virtual==768
        && variable.xoffset==0 && variable.yoffset==0 && variable.bits_per_pixel==32
        && variable.red.offset==16 && variable.red.length==8
        && variable.green.offset==8 && variable.green.length==8
        && variable.blue.offset==0 && variable.blue.length==8
        && variable.transp.length==0 && fixed.line_length==4096
        && fixed.type==FB_TYPE_PACKED_PIXELS && fixed.visual==FB_VISUAL_TRUECOLOR
        && fixed.smem_len==4096*768);
    ERROR(ioctl(fd,FBIOGET_VSCREENINFO,(void *)(uintptr_t)1),EFAULT);
    framebuffer_size=fixed.smem_len;
    pixels=mmap(NULL,framebuffer_size,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    CHECK(pixels!=MAP_FAILED);
    errno=0; CHECK(mmap(NULL,4096,PROT_READ,MAP_PRIVATE,fd,0)==MAP_FAILED && errno==EINVAL);
    errno=0; CHECK(mmap(NULL,4096,PROT_READ|PROT_EXEC,MAP_SHARED,fd,0)==MAP_FAILED && errno==EACCES);
    errno=0; CHECK(mmap(NULL,4096,PROT_READ,MAP_SHARED,fd,(off_t)framebuffer_size)==MAP_FAILED && errno==EINVAL);
    pixels[0]=0x00112233;
    errno=0; CHECK(mmap((void *)pixels,4096,PROT_READ,MAP_SHARED|MAP_FIXED,fd,0)==MAP_FAILED && errno==EOPNOTSUPP);
    CHECK(pixels[0]==0x00112233);
    ERROR(mprotect((void *)pixels,4096,PROT_READ|PROT_EXEC),EACCES);
    CHECK(close(fd)==0);

    pid_t child=fork(); CHECK(child>=0);
    if(child==0) { CHECK(pixels[0]==0x00112233); pixels[0]=0x00445566; _exit(0); }
    int status; CHECK(waitpid(child,&status,0)==child && WIFEXITED(status)
        && WEXITSTATUS(status)==0 && pixels[0]==0x00445566);
    fd=open("/dev/fb0",O_RDONLY|O_CLOEXEC); CHECK(fd>=0);
    uint32_t seen=0; CHECK(pread(fd,&seen,sizeof(seen),0)==sizeof(seen) && seen==pixels[0]);
    errno=0; CHECK(mmap(NULL,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0)==MAP_FAILED && errno==EACCES);
    const volatile uint32_t *readonly=mmap(NULL,4096,PROT_READ,MAP_SHARED,fd,0);
    CHECK(readonly!=MAP_FAILED && readonly[0]==pixels[0] && close(fd)==0);
    ERROR(mprotect((void *)readonly,4096,PROT_READ|PROT_WRITE),EACCES);
    pixels[0]=0x00778899; CHECK(readonly[0]==0x00778899 && munmap((void *)readonly,4096)==0);

    const uint32_t colors[]={0x00e04040,0x0040c060,0x004070e0,0x00e0c040};
    for(unsigned int y=0;y<768;y++)
        for(unsigned int x=0;x<1024;x++) pixels[y*1024+x]=colors[(y>=384)*2+(x>=512)];
    fd=open("/dev/fb0",O_RDWR|O_CLOEXEC); CHECK(fd>=0);
    CHECK(ioctl(fd,FBIOPAN_DISPLAY,&variable)==0);
    variable.xoffset=1; ERROR(ioctl(fd,FBIOPAN_DISPLAY,&variable),EINVAL);
    variable.xoffset=0; variable.bits_per_pixel=16; ERROR(ioctl(fd,FBIOPUT_VSCREENINFO,&variable),EINVAL);
    CHECK(close(fd)==0);
    puts("PASS GRAPHICS framebuffer ABI, real shared pixels, fork, close and mapping permissions");
}

static int open_input(const char *path, unsigned int minor_number) {
    int fd=open(path,O_RDONLY|O_NONBLOCK|O_CLOEXEC); CHECK(fd>=0);
    struct stat st; CHECK(fstat(fd,&st)==0 && S_ISCHR(st.st_mode)
        && major(st.st_rdev)==13 && minor(st.st_rdev)==minor_number);
    int version=0; struct input_id id={0}; char name[128]={0};
    CHECK(ioctl(fd,EVIOCGVERSION,&version)==0 && version==EV_VERSION
        && ioctl(fd,EVIOCGID,&id)==0 && id.bustype==BUS_VIRTUAL
        && ioctl(fd,EVIOCGNAME(sizeof(name)),name)>0 && name[0]!=0);
    ERROR(ioctl(fd,EVIOCGVERSION,(void *)(uintptr_t)1),EFAULT);
    struct input_event event;
    ERROR(read(fd,&event,sizeof(event)),EAGAIN);
    ERROR(read(fd,&event,sizeof(event)-1),EINVAL);
    ERROR(lseek(fd,0,SEEK_SET),ESPIPE);
    return fd;
}

static void key_state(int fd, unsigned int code, int pressed) {
    unsigned char keys[(KEY_MAX+8)/8]={0};
    CHECK(ioctl(fd,EVIOCGKEY(sizeof(keys)),keys)>0 && is_set(keys,code)==pressed);
}

static void expect_event(int fd, unsigned int type, unsigned int code, int value) {
    for(int attempt=0;attempt<32;attempt++) {
        struct pollfd poller={.fd=fd,.events=POLLIN};
        CHECK(poll(&poller,1,5000)==1 && (poller.revents&POLLIN));
        struct input_event events[32]; ssize_t size=read(fd,events,sizeof(events));
        CHECK(size>0 && size%(ssize_t)sizeof(events[0])==0);
        for(ssize_t i=0;i<size/(ssize_t)sizeof(events[0]);i++) {
            CHECK(events[i].time.tv_sec>=0 && events[i].time.tv_usec>=0 && events[i].time.tv_usec<1000000
                && !(events[i].type==EV_SYN && events[i].code==SYN_DROPPED));
            if(events[i].type==type && events[i].code==code) { CHECK(events[i].value==value); return; }
        }
    }
    CHECK(0);
}

static void drained(int fd) {
    struct input_event event[32];
    for(int attempt=0;attempt<16;attempt++) {
        ssize_t size=read(fd,event,sizeof(event));
        if(size<0) { CHECK(errno==EAGAIN); return; }
        CHECK(size>0 && size%(ssize_t)sizeof(event[0])==0);
        for(ssize_t i=0;i<size/(ssize_t)sizeof(event[0]);i++) CHECK(event[i].type==EV_SYN);
    }
    CHECK(0);
}

static void keyboard(void) {
    int first=open_input("/dev/input/event0",64), second=open_input("/dev/input/event0",64);
    unsigned char bits[128]={0};
    CHECK(ioctl(first,EVIOCGBIT(0,sizeof(bits)),bits)>0 && is_set(bits,EV_KEY));
    CHECK(ioctl(first,EVIOCGBIT(EV_KEY,sizeof(bits)),bits)>0 && is_set(bits,KEY_A) && is_set(bits,KEY_Z));
    int clock=CLOCK_MONOTONIC; CHECK(ioctl(first,EVIOCSCLOCKID,&clock)==0);
    int duplicate=dup(first); CHECK(duplicate>=0);
    int ep=epoll_create1(EPOLL_CLOEXEC); CHECK(ep>=0);
    struct epoll_event event={.events=EPOLLIN,.data.u32=1}, ready[2];
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,first,&event)==0);
    event.data.u32=2; CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,second,&event)==0 && epoll_wait(ep,ready,2,0)==0);
    puts("GRAPHICS KEY A DOWN READY");
    CHECK(epoll_wait(ep,ready,2,5000)==2 && (ready[0].events&EPOLLIN) && (ready[1].events&EPOLLIN)
        && (ready[0].data.u32|ready[1].data.u32)==3);
    expect_event(first,EV_KEY,KEY_A,1); drained(duplicate);
    expect_event(second,EV_KEY,KEY_A,1); key_state(first,KEY_A,1);
    puts("GRAPHICS KEY A UP READY");
    expect_event(first,EV_KEY,KEY_A,0); expect_event(second,EV_KEY,KEY_A,0);
    key_state(second,KEY_A,0); drained(first); drained(second); CHECK(close(ep)==0);
    puts("PASS GRAPHICS evdev identity, capabilities, epoll, independent opens and shared dup cursor");

    CHECK(ioctl(first,EVIOCGRAB,1)==0);
    ERROR(ioctl(second,EVIOCGRAB,1),EBUSY); ERROR(ioctl(second,EVIOCGRAB,0),EINVAL);
    CHECK(close(first)==0);
    puts("GRAPHICS KEY B DOWN READY");
    expect_event(duplicate,EV_KEY,KEY_B,1);
    struct input_event blocked; ERROR(read(second,&blocked,sizeof(blocked)),EAGAIN);
    key_state(second,KEY_B,1);
    puts("GRAPHICS KEY B UP READY");
    expect_event(duplicate,EV_KEY,KEY_B,0); ERROR(read(second,&blocked,sizeof(blocked)),EAGAIN);
    CHECK(close(duplicate)==0);
    first=open_input("/dev/input/event0",64);
    puts("GRAPHICS KEY C DOWN READY");
    expect_event(first,EV_KEY,KEY_C,1); expect_event(second,EV_KEY,KEY_C,1);
    puts("GRAPHICS KEY C UP READY");
    expect_event(first,EV_KEY,KEY_C,0); expect_event(second,EV_KEY,KEY_C,0);
    key_state(second,KEY_C,0); CHECK(close(first)==0 && close(second)==0);
    puts("PASS GRAPHICS exclusive input grab, ownership checks and automatic final-close release");
}

static void mouse(void) {
    int fd=open_input("/dev/input/event1",65);
    unsigned char bits[128]={0};
    CHECK(ioctl(fd,EVIOCGBIT(0,sizeof(bits)),bits)>0 && is_set(bits,EV_REL));
    CHECK(ioctl(fd,EVIOCGBIT(EV_REL,sizeof(bits)),bits)>0 && is_set(bits,REL_X) && is_set(bits,REL_Y));
    CHECK(ioctl(fd,EVIOCGBIT(EV_KEY,sizeof(bits)),bits)>0 && is_set(bits,BTN_LEFT));
    puts("GRAPHICS MOUSE DOWN READY");
    int x=0,y=0,button=0;
    for(int attempt=0;attempt<32 && (!x || !y || !button);attempt++) {
        struct pollfd poller={.fd=fd,.events=POLLIN}; CHECK(poll(&poller,1,5000)==1 && (poller.revents&POLLIN));
        struct input_event events[32]; ssize_t size=read(fd,events,sizeof(events));
        CHECK(size>0 && size%(ssize_t)sizeof(events[0])==0);
        for(ssize_t i=0;i<size/(ssize_t)sizeof(events[0]);i++) {
            if(events[i].type==EV_REL && events[i].code==REL_X) x+=events[i].value;
            if(events[i].type==EV_REL && events[i].code==REL_Y) y+=events[i].value;
            if(events[i].type==EV_KEY && events[i].code==BTN_LEFT) { CHECK(events[i].value==1); button=1; }
            CHECK(!(events[i].type==EV_SYN && events[i].code==SYN_DROPPED));
        }
    }
    CHECK(x==37 && y==19 && button==1); key_state(fd,BTN_LEFT,1);
    puts("GRAPHICS MOUSE UP READY");
    expect_event(fd,EV_KEY,BTN_LEFT,0); key_state(fd,BTN_LEFT,0); CHECK(close(fd)==0);
    puts("PASS GRAPHICS real relative mouse movement, button events and current input state");
}

int main(void) {
    setvbuf(stdout,NULL,_IONBF,0);
    framebuffer(); keyboard(); mouse();
    CHECK(munmap((void *)pixels,4096)==0 && munmap((void *)(pixels+1024),framebuffer_size-4096)==0);
    puts("GRAPHICS TESTS PASSED");
    return 0;
}
