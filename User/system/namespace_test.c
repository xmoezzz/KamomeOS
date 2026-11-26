#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <sched.h>
#include <setjmp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"NAMESPACE FAIL line=%d pid=%d errno=%d\n",__LINE__,(int)getpid(),errno); exit(1); } } while(0)
static unsigned char clone_stack[128*1024] __attribute__((aligned(16)));
static unsigned char parent_stack[128*1024] __attribute__((aligned(16)));
static void exact_read(int fd, void *data, size_t length) {
    char *p=data;
    while(length){ssize_t n=read(fd,p,length);if(n<0&&errno==EINTR)continue;CHECK(n>0);p+=n;length-=(size_t)n;}
}
static void exact_write(int fd,const void *data,size_t length) {
    const char *p=data;
    while(length){ssize_t n=write(fd,p,length);if(n<0&&errno==EINTR)continue;CHECK(n>0);p+=n;length-=(size_t)n;}
}
static int waited(pid_t child) {
    int status;pid_t result;
    do{result=waitpid(child,&status,0);}while(result<0&&errno==EINTR);
    CHECK(result==child&&WIFEXITED(status));return WEXITSTATUS(status);
}
static void proc_status(const char *path, pid_t pid, pid_t parent) {
    FILE *file=fopen(path,"r");CHECK(file!=0);
    char data[4096];size_t length=fread(data,1,sizeof(data)-1,file);CHECK(!ferror(file));data[length]=0;CHECK(fclose(file)==0);
    char expected[64];snprintf(expected,sizeof(expected),"\nPid:\t%d\n",(int)pid);CHECK(strstr(data,expected)!=0);
    snprintf(expected,sizeof(expected),"\nPPid:\t%d\n",(int)parent);CHECK(strstr(data,expected)!=0);
}
static volatile sig_atomic_t delivered, sender_pid;
static void signal_received(int signal,siginfo_t *info,void *context) {
    (void)context;if(signal==SIGUSR1){sender_pid=info->si_pid;delivered=1;}
}
static pid_t worker_tid;
static void *namespace_thread(void *argument) {
    (void)argument;CHECK(getpid()==1&&getppid()==0);worker_tid=(pid_t)syscall(SYS_gettid);CHECK(worker_tid>1);return 0;
}
struct namespace_arguments { int report[2],release[2],lifetime[2];pid_t outside;char hostname[65]; };
static int namespace_init(void *opaque) {
    struct namespace_arguments *a=opaque;
    CHECK(close(a->report[0])==0&&close(a->release[1])==0&&close(a->lifetime[0])==0);
    CHECK(getpid()==1&&syscall(SYS_gettid)==1&&getppid()==0);
    struct utsname before,after;CHECK(uname(&before)==0&&strcmp(before.nodename,a->hostname)==0);
    CHECK(sethostname("guest-namespace",15)==0&&setdomainname("namespace.invalid",17)==0);
    CHECK(uname(&after)==0&&strcmp(after.nodename,"guest-namespace")==0&&strcmp(after.domainname,"namespace.invalid")==0);
    CHECK(mount("proc","/proc","proc",MS_RDONLY|MS_NOSUID|MS_NODEV|MS_NOEXEC,0)==0);
    proc_status("/proc/self/status",1,0);proc_status("/proc/1/status",1,0);
    char link[32];ssize_t count=readlink("/proc/self",link,sizeof(link));CHECK(count==1&&link[0]=='1');
    if(a->outside>1){errno=0;CHECK(kill(a->outside,0)==-1&&errno==ESRCH);}
    pid_t child=fork();CHECK(child>=0);
    if(child==0){CHECK(getpid()==2&&getppid()==1);_exit(21);}
    CHECK(child==2&&waited(child)==21);
    pthread_t worker;CHECK(pthread_create(&worker,0,namespace_thread,0)==0);CHECK(pthread_join(worker,0)==0&&worker_tid>2);
    int orphan_pipe[2];CHECK(pipe(orphan_pipe)==0);
    pid_t middle=fork();CHECK(middle>0||middle==0);
    if(middle==0){
        pid_t orphan=fork();CHECK(orphan>=0);
        if(orphan==0){
            pid_t me=getpid();exact_write(orphan_pipe[1],&me,sizeof(me));
            for(int i=0;i<500&&getppid()!=1;i++)usleep(1000);
            CHECK(getppid()==1);_exit(23);
        }
        _exit(0);
    }
    pid_t orphan;exact_read(orphan_pipe[0],&orphan,sizeof(orphan));CHECK(orphan>middle);
    CHECK(waited(middle)==0&&waited(orphan)==23);CHECK(close(orphan_pipe[0])==0&&close(orphan_pipe[1])==0);
    child=fork();CHECK(child>=0);if(child==0){CHECK(kill(1,SIGTERM)==0);_exit(0);}CHECK(waited(child)==0);
    struct sigaction action={0};action.sa_sigaction=signal_received;action.sa_flags=SA_SIGINFO;sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1,&action,0)==0);
    child=fork();CHECK(child>=0);if(child==0){CHECK(kill(1,SIGUSR1)==0);_exit(0);}CHECK(waited(child)==0);
    CHECK(delivered&&sender_pid==child);
    child=fork();CHECK(child>=0);
    if(child==0){char alive='K';exact_write(a->lifetime[1],&alive,1);for(;;)pause();}
    CHECK(close(a->lifetime[1])==0);
    char complete='R';exact_write(a->report[1],&complete,1);
    char release;exact_read(a->release[0],&release,1);CHECK(release=='X');
    return 0; // Kernel must kill the still-live descendant and close its pipe.
}
struct parent_arguments {int report;pid_t expected;};
static int parent_clone(void *opaque) {
    struct parent_arguments *a=opaque;pid_t observed=getppid();exact_write(a->report,&observed,sizeof(observed));CHECK(observed==a->expected);return 31;
}
static void test_clone_parent(void) {
    int identities[2],parents[2];CHECK(pipe(identities)==0&&pipe(parents)==0);
    pid_t original=getpid(),middle=fork();CHECK(middle>=0);
    if(middle==0){
        struct parent_arguments a={parents[1],original};
        pid_t child=clone(parent_clone,parent_stack+sizeof(parent_stack),CLONE_PARENT|SIGCHLD,&a);CHECK(child>0);
        exact_write(identities[1],&child,sizeof(child));_exit(0);
    }
    pid_t adopted,observed;exact_read(identities[0],&adopted,sizeof(adopted));exact_read(parents[0],&observed,sizeof(observed));
    CHECK(observed==original&&waited(middle)==0&&waited(adopted)==31);
    for(int i=0;i<2;i++){CHECK(close(identities[i])==0&&close(parents[i])==0);}
    puts("PASS NAMESPACE clone stack, parent selection and host wait");
}

// runc 1.5.3 nsexec uses a temporary 4 KiB clone stack, then longjmps
// back to the original stack. Stage 1 unshares PID namespaces before
// another CLONE_PARENT call makes stage 2 the namespace's PID 1.
struct runc_clone_stack {
    unsigned char stack[4096] __attribute__((aligned(16)));
    jmp_buf *environment;
    int stage;
};
static int runc_child(void *opaque) {
    struct runc_clone_stack *frame=opaque;
    longjmp(*frame->environment,frame->stage);
}
static __attribute__((noinline)) pid_t runc_clone_parent(jmp_buf *environment,int stage) {
    struct runc_clone_stack frame={.environment=environment,.stage=stage};
    return clone(runc_child,frame.stack+sizeof(frame.stack),CLONE_PARENT|SIGCHLD,&frame);
}
struct runc_stage_report {int stage;pid_t child,parent;};
static void test_runc_clone_stages(void) {
    int reports[2],release[2];CHECK(pipe(reports)==0&&pipe(release)==0);
    struct utsname host;CHECK(uname(&host)==0);
    pid_t original=getpid(),stage0=fork();CHECK(stage0>=0);
    if(stage0==0) {
        jmp_buf environment;
        switch(setjmp(environment)) {
        case 0: {
            pid_t child=runc_clone_parent(&environment,1);CHECK(child>0);
            struct runc_stage_report report={0,child,getppid()};
            exact_write(reports[1],&report,sizeof(report));_exit(22);
        }
        case 1: {
            CHECK(getppid()==original&&unshare(CLONE_NEWPID|CLONE_NEWUTS)==0);
            CHECK(sethostname("runc-clone-profile",18)==0);
            pid_t child=runc_clone_parent(&environment,2);CHECK(child>0);
            struct runc_stage_report report={1,child,getppid()};
            exact_write(reports[1],&report,sizeof(report));_exit(23);
        }
        case 2: {
            CHECK(getpid()==1&&getppid()==0&&setsid()==1);
            struct utsname own;CHECK(uname(&own)==0&&strcmp(own.nodename,"runc-clone-profile")==0);
            struct runc_stage_report report={2,getpid(),getppid()};
            exact_write(reports[1],&report,sizeof(report));
            char byte;exact_read(release[0],&byte,1);CHECK(byte=='X');_exit(24);
        }
        default:CHECK(0);
        }
    }
    struct runc_stage_report stages[3];unsigned seen=0;
    for(int i=0;i<3;i++) {
        struct runc_stage_report report;exact_read(reports[0],&report,sizeof(report));
        CHECK(report.stage>=0&&report.stage<3&&!(seen&(1U<<report.stage)));
        seen|=1U<<report.stage;stages[report.stage]=report;
    }
    CHECK(seen==7&&stages[0].parent==original&&stages[1].parent==original
        &&stages[2].child==1&&stages[2].parent==0);
    CHECK(waited(stage0)==22&&waited(stages[0].child)==23);
    char byte='X';exact_write(release[1],&byte,1);CHECK(waited(stages[1].child)==24);
    struct utsname after;CHECK(uname(&after)==0&&strcmp(host.nodename,after.nodename)==0);
    for(int i=0;i<2;i++){CHECK(close(reports[i])==0&&close(release[i])==0);}
    puts("PASS NAMESPACE runc temporary clone stacks, longjmp and two-stage PID1 parent selection");
}
static void test_unshare(void) {
    pid_t helper=fork();CHECK(helper>=0);
    if(helper==0){
        pid_t before=getpid();CHECK(unshare(CLONE_NEWPID|CLONE_NEWUTS|CLONE_NEWNS)==0);CHECK(getpid()==before);
        errno=0;CHECK(unshare(CLONE_NEWPID)==-1&&errno==EINVAL);
        pid_t init=fork();CHECK(init>=0);
        if(init==0){CHECK(getpid()==1&&getppid()==0);_exit(17);}
        CHECK(init!=1&&waited(init)==17);
        errno=0;CHECK(fork()==-1&&errno==ENOMEM);_exit(0);
    }
    CHECK(waited(helper)==0);puts("PASS NAMESPACE unshare future children and dead-init ENOMEM");
}
int main(void) {
    alarm(20);test_clone_parent();test_runc_clone_stages();
    struct namespace_arguments a;CHECK(pipe(a.report)==0&&pipe(a.release)==0&&pipe(a.lifetime)==0);
    struct utsname original,after;CHECK(uname(&original)==0);memcpy(a.hostname,original.nodename,sizeof(a.hostname));a.outside=getpid();
    pid_t init=clone(namespace_init,clone_stack+sizeof(clone_stack),CLONE_NEWPID|CLONE_NEWUTS|CLONE_NEWNS|SIGCHLD,&a);CHECK(init>0);
    CHECK(close(a.report[1])==0&&close(a.release[0])==0&&close(a.lifetime[1])==0);
    char complete;exact_read(a.report[0],&complete,1);CHECK(complete=='R');
    CHECK(uname(&after)==0&&strcmp(after.nodename,original.nodename)==0&&strcmp(after.domainname,original.domainname)==0);
    char path[64];snprintf(path,sizeof(path),"/proc/%d/status",(int)init);proc_status(path,init,getpid());
    puts("PASS NAMESPACE PID hierarchy, proc view and UTS isolation");
    puts("PASS NAMESPACE local waits, threads, adoption and signal IDs");
    char alive;exact_read(a.lifetime[0],&alive,1);CHECK(alive=='K');char release='X';exact_write(a.release[1],&release,1);
    CHECK(waited(init)==0);ssize_t count;do{count=read(a.lifetime[0],&alive,1);}while(count<0&&errno==EINTR);CHECK(count==0);
    CHECK(close(a.report[0])==0&&close(a.release[1])==0&&close(a.lifetime[0])==0);
    puts("PASS NAMESPACE PID1 death kills descendants and releases descriptors");
    test_unshare();alarm(0);puts("NAMESPACE TESTS PASSED");return 0;
}
