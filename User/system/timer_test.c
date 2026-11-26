#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/epoll.h>
#include <sys/timerfd.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#define CHECK(x) do { if(!(x)){dprintf(2,"TIMER TEST FAIL line=%d: %s errno=%d\n",__LINE__,#x,errno);return 1;} }while(0)
int main(void) {
    int fd=timerfd_create(CLOCK_MONOTONIC,TFD_NONBLOCK|TFD_CLOEXEC);CHECK(fd>=0);
    CHECK(fcntl(fd,F_GETFL)&O_NONBLOCK);CHECK(fcntl(fd,F_GETFD)&FD_CLOEXEC);
    uint64_t count=0;CHECK(read(fd,&count,8)<0 && errno==EAGAIN);
    CHECK(read(fd,&count,7)<0 && errno==EINVAL);CHECK(write(fd,&count,8)<0 && errno==EINVAL);
    struct itimerspec timer={{0,5000000},{0,10000000}},old,value;
    CHECK(timerfd_settime(fd,0,&timer,&old)==0 && old.it_value.tv_sec==0 && old.it_value.tv_nsec==0);
    int ep=epoll_create1(EPOLL_CLOEXEC);CHECK(ep>=0);
    struct epoll_event event={.events=EPOLLIN,.data.u64=0x123456789ULL};
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,fd,&event)==0);
    struct epoll_event result;CHECK(epoll_wait(ep,&result,1,1000)==1 && result.events&EPOLLIN && result.data.u64==event.data.u64);
    CHECK(read(fd,&count,8)==8 && count>=1);
    struct timespec delay={0,40000000};CHECK(nanosleep(&delay,NULL)==0);
    CHECK(read(fd,&count,8)==8 && count>=4);
    CHECK(timerfd_gettime(fd,&value)==0 && value.it_interval.tv_nsec==5000000 && value.it_value.tv_sec==0);
    timer.it_value.tv_nsec=1000000000;CHECK(timerfd_settime(fd,0,&timer,NULL)<0 && errno==EINVAL);
    CHECK(timerfd_gettime(fd,&value)==0 && value.it_interval.tv_nsec==5000000);
    timer=(struct itimerspec){0};CHECK(timerfd_settime(fd,0,&timer,&old)==0 && old.it_interval.tv_nsec==5000000);
    CHECK(read(fd,&count,8)<0 && errno==EAGAIN);CHECK(epoll_wait(ep,&result,1,0)==0);
    puts("PASS timerfd periodic expiration counts, epoll readiness and atomic validation");
    timer.it_value.tv_nsec=1;CHECK(timerfd_settime(fd,TFD_TIMER_ABSTIME,&timer,NULL)==0);
    CHECK(read(fd,&count,8)==8 && count==1);
    int duplicate=dup(fd);CHECK(duplicate>=0);CHECK(close(fd)==0);
    timer.it_value.tv_nsec=10000000;CHECK(timerfd_settime(duplicate,0,&timer,NULL)==0);
    CHECK(epoll_wait(ep,&result,1,1000)==1);CHECK(read(duplicate,&count,8)==8 && count==1);
    CHECK(close(duplicate)==0 && close(ep)==0);
    fd=timerfd_create(CLOCK_MONOTONIC,0);CHECK(fd>=0);
    CHECK(timerfd_settime(fd,0,&timer,NULL)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) { uint64_t value=0;_exit(read(fd,&value,8)==8 && value==1?0:91); }
    int status;CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(fcntl(fd,F_SETFL,O_NONBLOCK)==0);CHECK(read(fd,&count,8)<0 && errno==EAGAIN);CHECK(close(fd)==0);
    CHECK(timerfd_create(CLOCK_PROCESS_CPUTIME_ID,0)<0 && errno==EINVAL);
    struct timespec resolution;CHECK(clock_getres(CLOCK_MONOTONIC,&resolution)==0 && resolution.tv_sec==0 && resolution.tv_nsec==1000000);
    puts("PASS timerfd absolute deadlines, dup/fork lifetime and blocking read");
    puts("TIMER TESTS PASSED");return 0;
}
