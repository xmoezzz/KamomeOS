/* Linux waitid ABI and real process lifecycle regressions.  Included by the
 * process-control guest fixture; WAITID_HOST permits Linux's real pidfds and
 * skips only PID namespace creation when the host denies that privilege. */
#include <stddef.h>
#include <limits.h>
#include <sched.h>
#include <string.h>
#include <sys/resource.h>
#include <sys/syscall.h>
#include <time.h>

_Static_assert(sizeof(siginfo_t)==128,"Linux siginfo_t size");
_Static_assert(offsetof(siginfo_t,si_pid)==16,"Linux siginfo_t child pid");
_Static_assert(offsetof(siginfo_t,si_uid)==20,"Linux siginfo_t child uid");
_Static_assert(offsetof(siginfo_t,si_status)==24,"Linux siginfo_t child status");

static void wi_write(int fd,const void *bytes,size_t count) {
    const char *p=bytes;
    while(count){ssize_t n=write(fd,p,count);if(n<0&&errno==EINTR)continue;CHECK(n>0);p+=n;count-=(size_t)n;}
}
static void wi_read(int fd,void *bytes,size_t count) {
    char *p=bytes;
    while(count){ssize_t n=read(fd,p,count);if(n<0&&errno==EINTR)continue;CHECK(n>0);p+=n;count-=(size_t)n;}
}
static void wi_release(int fd) { const char byte='x';wi_write(fd,&byte,1); }
static void wi_await(int fd) { char byte=0;wi_read(fd,&byte,1);CHECK(byte=='x'); }
static void wi_close_pair(int pair[2]) { CHECK(close(pair[0])==0&&close(pair[1])==0); }
static void wi_information(const siginfo_t *information,pid_t pid,uid_t uid,int cause,int status) {
    CHECK(information->si_signo==SIGCHLD&&information->si_errno==0);
    CHECK(information->si_pid==pid&&information->si_uid==uid);
    CHECK(information->si_code==cause&&information->si_status==status);
}
static void wi_empty(const siginfo_t *information) {
    CHECK(information->si_signo==0&&information->si_errno==0&&information->si_code==0);
    CHECK(information->si_pid==0&&information->si_uid==0&&information->si_status==0);
}
static void wi_error(int type,int id,int options,int expected) {
    errno=0;CHECK(syscall(SYS_waitid,type,id,0,options,0)==-1&&errno==expected);
}
static void wi_peek_and_reap(void) {
    int release[2];CHECK(pipe(release)==0);
    struct rusage before,after,observed,reaped,sentinel;
    CHECK(getrusage(RUSAGE_CHILDREN,&before)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child){
        wi_await(release[0]);
        volatile unsigned long value=1;
        for(unsigned long i=0;i<200000;++i)value=value*33+i;
        (void)value;_exit(37);
    }
    siginfo_t information;memset(&information,0xa5,sizeof(information));
    memset(&observed,0xa5,sizeof(observed));sentinel=observed;
    CHECK(syscall(SYS_waitid,P_PID,child,&information,WEXITED|WNOHANG|WNOWAIT,&observed)==0);
    wi_empty(&information);CHECK(memcmp(&observed,&sentinel,sizeof(observed))==0);
    wi_error(P_PID,0,WEXITED,EINVAL);wi_error(P_PID,-1,WEXITED,EINVAL);
    wi_error(P_PGID,-1,WEXITED,EINVAL);wi_error(9,0,WEXITED,EINVAL);
    wi_error(P_ALL,0,WNOHANG,EINVAL);wi_error(P_ALL,0,0,EINVAL);
    wi_error(P_ALL,0,WEXITED|0x10,EINVAL);
#ifdef WAITID_HOST
    wi_error(3,INT_MAX,WEXITED|WNOHANG,EBADF);
#else
    wi_error(3,INT_MAX,WEXITED|WNOHANG,EINVAL);
#endif
    wi_release(release[1]);
    CHECK(syscall(SYS_waitid,P_PID,child,&information,WEXITED|WNOWAIT,&observed)==0);
    wi_information(&information,child,getuid(),CLD_EXITED,37);
    CHECK(observed.ru_maxrss>=0&&observed.ru_utime.tv_sec>=0&&observed.ru_stime.tv_sec>=0);
    CHECK(observed.ru_utime.tv_usec>=0&&observed.ru_utime.tv_usec<1000000);
    CHECK(observed.ru_stime.tv_usec>=0&&observed.ru_stime.tv_usec<1000000);
    for(int i=0;i<3;++i){
        memset(&information,0xa5,sizeof(information));
        CHECK(waitid(P_ALL,0,&information,WEXITED|WNOWAIT|WNOHANG)==0);
        wi_information(&information,child,getuid(),CLD_EXITED,37);
    }
    CHECK(getrusage(RUSAGE_CHILDREN,&after)==0);
    CHECK(memcmp(&before.ru_utime,&after.ru_utime,sizeof(before.ru_utime))==0);
    CHECK(memcmp(&before.ru_stime,&after.ru_stime,sizeof(before.ru_stime))==0);
    int status=0;CHECK(wait4(child,&status,0,&reaped)==child&&WIFEXITED(status)&&WEXITSTATUS(status)==37);
    CHECK(memcmp(&observed.ru_utime,&reaped.ru_utime,sizeof(reaped.ru_utime))==0);
    CHECK(memcmp(&observed.ru_stime,&reaped.ru_stime,sizeof(reaped.ru_stime))==0);
    CHECK(observed.ru_maxrss==reaped.ru_maxrss&&observed.ru_minflt==reaped.ru_minflt);
    wi_error(P_PID,child,WEXITED|WNOHANG,ECHILD);wi_close_pair(release);
    child=fork();CHECK(child>=0);if(!child)_exit(41);
    CHECK(syscall(SYS_waitid,0x100000001ULL,0x100000000ULL|(unsigned)child,0,
        0x100000000ULL|WEXITED,0)==0);
    wi_error(P_PID,child,WEXITED|WNOHANG,ECHILD);
    puts("PASS WAITID Linux siginfo ABI, nohang, repeated WNOWAIT, rusage, wait4 interoperation and null output");
}
static void wi_stop_continue(void) {
    int release[2];CHECK(pipe(release)==0);
    uid_t child_uid=getuid()==0?123:getuid();
    pid_t child=fork();CHECK(child>=0);
    if(!child){
        if(getuid()==0)CHECK(setresuid(123,123,123)==0);
        CHECK(raise(SIGSTOP)==0);wi_await(release[0]);_exit(52);
    }
    siginfo_t information;
    CHECK(waitid(P_PID,child,&information,WSTOPPED|WNOWAIT)==0);
    wi_information(&information,child,child_uid,CLD_STOPPED,SIGSTOP);
    CHECK(waitid(P_PID,child,&information,WSTOPPED|WNOWAIT|WNOHANG)==0);
    wi_information(&information,child,child_uid,CLD_STOPPED,SIGSTOP);
    CHECK(waitid(P_PID,child,&information,WSTOPPED)==0);
    memset(&information,0xa5,sizeof(information));
    CHECK(waitid(P_PID,child,&information,WSTOPPED|WNOHANG)==0);wi_empty(&information);
    CHECK(kill(child,SIGCONT)==0);
    CHECK(waitid(P_PID,child,&information,WCONTINUED|WNOWAIT)==0);
    wi_information(&information,child,child_uid,CLD_CONTINUED,SIGCONT);
    CHECK(waitid(P_PID,child,&information,WCONTINUED|WNOWAIT|WNOHANG)==0);
    wi_information(&information,child,child_uid,CLD_CONTINUED,SIGCONT);
    int status=0;CHECK(waitpid(child,&status,WCONTINUED)==child&&WIFCONTINUED(status));
    memset(&information,0xa5,sizeof(information));
    CHECK(waitid(P_PID,child,&information,WCONTINUED|WNOHANG)==0);wi_empty(&information);
    wi_release(release[1]);CHECK(waitid(P_PID,child,&information,WEXITED)==0);
    wi_information(&information,child,child_uid,CLD_EXITED,52);wi_close_pair(release);
    child=fork();CHECK(child>=0);if(!child){for(;;)pause();}
    CHECK(kill(child,SIGKILL)==0&&waitid(P_PID,child,&information,WEXITED|WNOWAIT)==0);
    wi_information(&information,child,getuid(),CLD_KILLED,SIGKILL);
    CHECK(waitpid(child,&status,0)==child&&WIFSIGNALED(status)&&WTERMSIG(status)==SIGKILL);
    puts("PASS WAITID stopped and continued event consumption, real child UID and signal exit status");
}
static int wi_owner_ready[2],wi_owner_go[2],wi_child_go[2];
static void *wi_child_owner(void *unused) {
    (void)unused;pid_t child=fork();CHECK(child>=0);
    if(!child){wi_await(wi_child_go[0]);_exit(60);}
    wi_write(wi_owner_ready[1],&child,sizeof(child));wi_await(wi_owner_go[0]);
    siginfo_t information;CHECK(waitid(P_PID,child,&information,WEXITED|0x20000000)==0);
    wi_information(&information,child,getuid(),CLD_EXITED,60);return 0;
}
static void wi_selection(void) {
    int release[2];CHECK(pipe(release)==0);
    pid_t selected=fork();CHECK(selected>=0);
    if(!selected){wi_await(release[0]);_exit(61);}
    CHECK(setpgid(selected,selected)==0);
    pid_t other=fork();CHECK(other>=0);if(!other)_exit(62);
    siginfo_t information;CHECK(waitid(P_PID,other,&information,WEXITED|WNOWAIT)==0);
    CHECK(waitid(P_PGID,selected,&information,WEXITED|WNOHANG)==0);wi_empty(&information);
    wi_release(release[1]);CHECK(waitid(P_PGID,selected,&information,WEXITED)==0);
    wi_information(&information,selected,getuid(),CLD_EXITED,61);
    CHECK(waitid(P_PGID,0,&information,WEXITED)==0);
    wi_information(&information,other,getuid(),CLD_EXITED,62);wi_close_pair(release);
    CHECK(pipe(wi_owner_ready)==0&&pipe(wi_owner_go)==0&&pipe(wi_child_go)==0);
    pthread_t owner;CHECK(pthread_create(&owner,0,wi_child_owner,0)==0);
    pid_t child;wi_read(wi_owner_ready[0],&child,sizeof(child));
    wi_error(P_PID,child,WEXITED|WNOHANG|0x20000000,ECHILD);
    wi_error(P_PID,child,WEXITED|WNOHANG|0x80000000u,ECHILD);
    CHECK(waitid(P_PID,child,&information,WEXITED|WNOHANG|0xC0000000u)==0);wi_empty(&information);
    CHECK(waitid(P_PID,child,&information,WEXITED|WNOHANG)==0);wi_empty(&information);
    wi_release(wi_child_go[1]);wi_release(wi_owner_go[1]);CHECK(pthread_join(owner,0)==0);
    wi_error(P_ALL,0,WEXITED|WNOHANG,ECHILD);
    wi_close_pair(wi_owner_ready);wi_close_pair(wi_owner_go);wi_close_pair(wi_child_go);
    puts("PASS WAITID process-group selection and Linux per-thread and clone child filters");
}
static void wi_pid_namespace(void) {
    int outcome[2];CHECK(pipe(outcome)==0);
    pid_t outer=fork();CHECK(outer>=0);
    if(!outer){
        if(unshare(CLONE_NEWPID)<0){
#ifdef WAITID_HOST
            if(errno==EPERM||errno==EINVAL){wi_write(outcome[1],"s",1);_exit(0);}
#endif
            CHECK(0);
        }
        pid_t init=fork();CHECK(init>=0);
        if(!init){
            CHECK(getpid()==1);pid_t child=fork();CHECK(child>=0);
            if(!child){CHECK(getpid()==2&&getppid()==1);_exit(67);}
            CHECK(child==2);siginfo_t information;
            CHECK(waitid(P_PID,2,&information,WEXITED|WNOWAIT)==0);
            wi_information(&information,2,getuid(),CLD_EXITED,67);
            CHECK(waitid(P_ALL,0,&information,WEXITED)==0);
            wi_information(&information,2,getuid(),CLD_EXITED,67);
            wi_error(P_ALL,0,WEXITED|WNOHANG,ECHILD);_exit(68);
        }
        siginfo_t information;CHECK(waitid(P_PID,init,&information,WEXITED)==0);
        wi_information(&information,init,getuid(),CLD_EXITED,68);
        wi_write(outcome[1],"p",1);_exit(0);
    }
    char result;wi_read(outcome[0],&result,1);siginfo_t information;
    CHECK(waitid(P_PID,outer,&information,WEXITED)==0);
    wi_information(&information,outer,getuid(),CLD_EXITED,0);wi_close_pair(outcome);
#ifdef WAITID_HOST
    if(result=='s'){puts("HOST SKIP WAITID PID namespace privilege unavailable");return;}
#endif
    CHECK(result=='p');
    puts("PASS WAITID namespace-visible child identities and nested init reaping");
}

static volatile sig_atomic_t wi_signal_count,wi_signal_release,wi_signal_failed;
static int wi_signal_fd=-1;
static void wi_signal_handler(int signal) {
    int saved=errno;
    if(signal==SIGUSR2){
        ++wi_signal_count;
        if(wi_signal_release&&write(wi_signal_fd,"x",1)!=1)wi_signal_failed=1;
    }
    errno=saved;
}
static void wi_wait_until_blocked(pid_t parent) {
    char path[64];CHECK(snprintf(path,sizeof(path),"/proc/%d/stat",(int)parent)>0);
    struct timespec before,now;CHECK(clock_gettime(CLOCK_MONOTONIC,&before)==0);
    for(;;){
        int fd=open(path,O_RDONLY|O_CLOEXEC);CHECK(fd>=0);
        char text[512];ssize_t count=read(fd,text,sizeof(text)-1);CHECK(count>0&&close(fd)==0);
        text[count]=0;char *end=strrchr(text,')');CHECK(end&&end[1]==' ');
        if(end[2]=='S')return;
        CHECK(clock_gettime(CLOCK_MONOTONIC,&now)==0&&now.tv_sec-before.tv_sec<3);
        CHECK(sched_yield()==0);
    }
}
static void wi_interrupted_wait(void) {
    struct sigaction previous,action={0};action.sa_handler=wi_signal_handler;sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR2,0,&previous)==0);
    for(int restart=0;restart<2;++restart){
        int start[2],release[2];CHECK(pipe(start)==0&&pipe(release)==0);
        wi_signal_count=0;wi_signal_failed=0;wi_signal_release=restart;wi_signal_fd=release[1];
        action.sa_flags=restart?SA_RESTART:0;CHECK(sigaction(SIGUSR2,&action,0)==0);
        pid_t parent=getpid(),child=fork();CHECK(child>=0);
        if(!child){
            wi_await(start[0]);wi_wait_until_blocked(parent);CHECK(kill(parent,SIGUSR2)==0);
            wi_await(release[0]);_exit(71+restart);
        }
        wi_release(start[1]);siginfo_t information;errno=0;
        int result=waitid(P_PID,child,&information,WEXITED);
        if(!restart){
            CHECK(result==-1&&errno==EINTR&&wi_signal_count==1);
            wi_release(release[1]);CHECK(waitid(P_PID,child,&information,WEXITED)==0);
        }else CHECK(result==0&&wi_signal_count==1&&!wi_signal_failed);
        wi_information(&information,child,getuid(),CLD_EXITED,71+restart);
        wi_close_pair(start);wi_close_pair(release);
    }
    wi_signal_fd=-1;wi_signal_release=0;CHECK(sigaction(SIGUSR2,&previous,0)==0);
    puts("PASS WAITID real blocked waits, EINTR and SA_RESTART with signal delivery");
}
static void run_waitid_checks(void) {
    wi_peek_and_reap();wi_stop_continue();wi_selection();wi_pid_namespace();wi_interrupted_wait();
}
