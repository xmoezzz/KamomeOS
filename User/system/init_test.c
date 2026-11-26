#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <poll.h>
#include <sys/epoll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/random.h>
#include <sys/select.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>
#define CHECK(x) do { if(!(x)) { dprintf(2,"INIT TEST FAIL line=%d: %s errno=%d\n",__LINE__,#x,errno);return 1; } }while(0)
static void pause_ms(long ms) { struct timespec t={ms/1000,(ms%1000)*1000000};while(nanosleep(&t,&t)<0 && errno==EINTR){} }
static volatile sig_atomic_t signaled;
static void signal_handler(int signal) { (void)signal;signaled=1; }
int main(int argc,char **argv) {
    if(argc==2 && !strcmp(argv[1],"--family")) {
        pid_t child=fork();if(child<0)return 1;
        if(!child) {
            signal(SIGTERM,SIG_IGN);
            int fd=open("/run/service-child",O_WRONLY|O_CREAT|O_TRUNC,0644);
            if(fd<0)_exit(1);dprintf(fd,"%d\n",getpid());close(fd);
        }
        for(;;)pause();
    }
    if(argc==2 && !strcmp(argv[1],"--service")) {
        int fd=open("/run/service-started",O_WRONLY|O_CREAT|O_APPEND,0644);
        if(fd>=0) { dprintf(fd,"%d\n",getpid());close(fd); }
        for(;;)pause();
    }
    if(argc==2 && !strcmp(argv[1],"--once")) {
        int fd=open("/run/oneshot-done",O_WRONLY|O_CREAT|O_TRUNC,0644);
        if(fd<0)return 1;write(fd,"done\n",5);close(fd);return 0;
    }
    CHECK(getpid()>1);
    int result[2];CHECK(pipe(result)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        close(result[0]);pid_t orphan=fork();if(orphan<0)_exit(91);
        if(orphan)_exit(0);
        for(int n=0;n<200 && getppid()!=1;n++)pause_ms(5);
        pid_t values[2]={getpid(),getppid()};
        if(write(result[1],values,sizeof values)!=(ssize_t)sizeof values)_exit(92);
        _exit(values[1]==1?0:93);
    }
    close(result[1]);int status;
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    pid_t values[2];CHECK(read(result[0],values,sizeof values)==(ssize_t)sizeof values);close(result[0]);
    CHECK(values[1]==1);
    for(int n=0;n<200 && kill(values[0],0)==0;n++)pause_ms(5);
    CHECK(kill(values[0],0)<0 && errno==ESRCH);
    puts("PASS init PID 1 adopts and reaps orphan process");
    unsigned char first[64],second[64];
    CHECK(getrandom(first,sizeof first,0)==sizeof first);
    CHECK(getrandom(second,sizeof second,0)==sizeof second);
    CHECK(memcmp(first,second,sizeof first)!=0);
    CHECK(getrandom(first,0,0)==0);
    CHECK(getrandom(first,1,0x80000000)<0 && errno==EINVAL);
    puts("PASS getrandom uses virtio entropy and validates flags");
    int fds[2];CHECK(pipe(fds)==0);
    child=fork();CHECK(child>=0);
    if(!child) { close(fds[0]);pause_ms(30);write(fds[1],"Q",1);_exit(0); }
    close(fds[1]);fd_set readers;FD_ZERO(&readers);FD_SET(fds[0],&readers);
    struct timespec timeout={1,0};
    CHECK(pselect(fds[0]+1,&readers,NULL,NULL,&timeout,NULL)==1 && FD_ISSET(fds[0],&readers));
    char ch;CHECK(read(fds[0],&ch,1)==1 && ch=='Q');close(fds[0]);CHECK(waitpid(child,&status,0)==child);
    struct sigaction action={.sa_handler=signal_handler};sigemptyset(&action.sa_mask);CHECK(sigaction(SIGUSR1,&action,NULL)==0);
    sigset_t blocked,empty,old;sigemptyset(&blocked);sigaddset(&blocked,SIGUSR1);sigemptyset(&empty);
    CHECK(sigprocmask(SIG_BLOCK,&blocked,&old)==0);CHECK(kill(getpid(),SIGUSR1)==0);
    CHECK(pipe(fds)==0 && write(fds[1],"R",1)==1);
    FD_ZERO(&readers);FD_SET(fds[0],&readers);
    CHECK(pselect(fds[0]+1,&readers,NULL,NULL,NULL,&empty)==1 && FD_ISSET(fds[0],&readers) && !signaled);
    struct pollfd ready_poll={.fd=fds[0],.events=POLLIN};
    CHECK(ppoll(&ready_poll,1,NULL,&empty)==1 && (ready_poll.revents&POLLIN) && !signaled);
    int ready_ep=epoll_create1(0);CHECK(ready_ep>=0);
    struct epoll_event ready_event={.events=EPOLLIN,.data.fd=fds[0]};
    CHECK(epoll_ctl(ready_ep,EPOLL_CTL_ADD,fds[0],&ready_event)==0);
    CHECK(epoll_pwait(ready_ep,&ready_event,1,-1,&empty)==1 && (ready_event.events&EPOLLIN) && !signaled);
    sigset_t ready_mask;CHECK(sigprocmask(SIG_SETMASK,NULL,&ready_mask)==0 && sigismember(&ready_mask,SIGUSR1));
    CHECK(close(ready_ep)==0 && close(fds[0])==0 && close(fds[1])==0);
    CHECK(pselect(0,NULL,NULL,NULL,&timeout,&empty)<0 && errno==EINTR && signaled);
    sigset_t current;CHECK(sigprocmask(SIG_SETMASK,NULL,&current)==0 && sigismember(&current,SIGUSR1));
    const struct timespec zero={0,0};
    signaled=0;CHECK(kill(getpid(),SIGUSR1)==0);
    CHECK(pselect(0,NULL,NULL,NULL,&zero,&empty)<0 && errno==EINTR && signaled);
    CHECK(sigprocmask(SIG_SETMASK,NULL,&current)==0 && sigismember(&current,SIGUSR1));
    signaled=0;CHECK(kill(getpid(),SIGUSR1)==0);
    CHECK(ppoll(NULL,0,&zero,&empty)<0 && errno==EINTR && signaled);
    CHECK(sigprocmask(SIG_SETMASK,NULL,&current)==0 && sigismember(&current,SIGUSR1));
    int ep=epoll_create1(EPOLL_CLOEXEC);CHECK(ep>=0);struct epoll_event event;
    signaled=0;CHECK(kill(getpid(),SIGUSR1)==0);
    CHECK(epoll_pwait(ep,&event,1,0,&empty)<0 && errno==EINTR && signaled);close(ep);
    CHECK(sigprocmask(SIG_SETMASK,NULL,&current)==0 && sigismember(&current,SIGUSR1));
    CHECK(sigprocmask(SIG_SETMASK,&old,NULL)==0);
    puts("PASS pselect readiness, atomic signal mask and restoration");
    puts("INIT TESTS PASSED");return 0;
}
