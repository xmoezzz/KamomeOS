#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "PROCESS CONTROL FAIL line=%d errno=%d\n", __LINE__, errno); exit(1); } } while (0)
#include "futex_wake_op_checks.h"
#include "waitid_checks.h"
static volatile sig_atomic_t notified;
static void notification(int sig) { if (sig == SIGUSR1) notified = 1; }
static void read_all(int fd, void *out, size_t length) {
    char *bytes=out;
    while (length) { ssize_t n=read(fd,bytes,length); if(n<0&&errno==EINTR)continue; CHECK(n>0); bytes+=n;length-=(size_t)n; }
}
static void write_all(int fd, const void *in, size_t length) {
    const char *bytes=in;
    while (length) { ssize_t n=write(fd,bytes,length); if(n<0&&errno==EINTR)continue; CHECK(n>0); bytes+=n;length-=(size_t)n; }
}
static void arm_notification(void) {
    struct sigaction action={0};action.sa_handler=notification;sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1,&action,0)==0);
    CHECK(prctl(PR_SET_PDEATHSIG,SIGUSR1)==0);
    int value=-1;CHECK(prctl(PR_GET_PDEATHSIG,&value)==0&&value==SIGUSR1);
}
static void await_notification(pid_t expected_parent) {
    for(int i=0;i<500&&!notified;++i)usleep(1000);
    CHECK(notified&&getppid()==expected_parent);
}
static int thread_ready[2];static pid_t thread_child;static pid_t original_parent;
static void *creating_thread(void *unused) {
    (void)unused;
    thread_child=fork();CHECK(thread_child>=0);
    if(thread_child==0){
        arm_notification();char ready=1;write_all(thread_ready[1],&ready,1);
        await_notification(original_parent);_exit(43);
    }
    char ready=0;read_all(thread_ready[0],&ready,1);CHECK(ready==1);
    return 0;
}
int main(void) {
    alarm(10);
    int oom=open("/proc/self/oom_score_adj",O_RDWR|O_CLOEXEC);CHECK(oom>=0);
    const char adjustment[]="0";CHECK(write(oom,adjustment,sizeof(adjustment))==(ssize_t)sizeof(adjustment));
    char actual[4]={0};CHECK(pread(oom,actual,sizeof(actual),0)==2&&actual[0]=='0'&&actual[1]=='\n');
    const char invalid[]="1001";errno=0;CHECK(write(oom,invalid,sizeof(invalid))==-1&&errno==EINVAL);
    CHECK(pread(oom,actual,sizeof(actual),0)==2&&actual[0]=='0'&&close(oom)==0);
    puts("PASS PROCESS CONTROL NUL-terminated OOM parameter and invalid-write rollback");
    int state=-1;CHECK(prctl(PR_GET_CHILD_SUBREAPER,&state)==0&&state==0);
    CHECK(prctl(PR_SET_CHILD_SUBREAPER,1)==0);
    CHECK(prctl(PR_GET_CHILD_SUBREAPER,&state)==0&&state==1);
    int identities[2],release[2];CHECK(pipe(identities)==0&&pipe(release)==0);
    original_parent=getpid();pid_t middle=fork();CHECK(middle>=0);
    if(middle==0){
        state=-1;CHECK(prctl(PR_GET_CHILD_SUBREAPER,&state)==0&&state==0);
        pid_t child=fork();CHECK(child>=0);
        if(child==0){
            arm_notification();pid_t me=getpid();write_all(identities[1],&me,sizeof(me));
            await_notification(original_parent);
            pid_t probe=fork();CHECK(probe>=0);
            if(probe==0){int signal=-1;CHECK(prctl(PR_GET_PDEATHSIG,&signal)==0&&signal==0);_exit(0);}
            int status;CHECK(waitpid(probe,&status,0)==probe&&WIFEXITED(status)&&WEXITSTATUS(status)==0);_exit(42);
        }
        char ready;read_all(release[0],&ready,1);_exit(0);
    }
    pid_t orphan;read_all(identities[0],&orphan,sizeof(orphan));
    char ready=1;write_all(release[1],&ready,1);
    int status;CHECK(waitpid(middle,&status,0)==middle&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    CHECK(waitpid(orphan,&status,0)==orphan&&WIFEXITED(status)&&WEXITSTATUS(status)==42);
    CHECK(close(identities[0])==0&&close(identities[1])==0&&close(release[0])==0&&close(release[1])==0);
    puts("PASS PROCESS CONTROL parent-death delivery, subreaper adoption, wait status and noninheritance");
    CHECK(pipe(thread_ready)==0);pthread_t creator;
    CHECK(pthread_create(&creator,0,creating_thread,0)==0);
    CHECK(pthread_join(creator,0)==0);
    CHECK(waitpid(thread_child,&status,0)==thread_child&&WIFEXITED(status)&&WEXITSTATUS(status)==43);
    CHECK(close(thread_ready[0])==0&&close(thread_ready[1])==0);
    puts("PASS PROCESS CONTROL creating-thread death while parent process remains alive");
    CHECK(prctl(PR_SET_CHILD_SUBREAPER,0)==0);
    CHECK(prctl(PR_GET_CHILD_SUBREAPER,&state)==0&&state==0);
    run_futex_wake_op_checks();
    run_waitid_checks();
    alarm(0);puts("PROCESS CONTROL TESTS PASSED");return 0;
}
