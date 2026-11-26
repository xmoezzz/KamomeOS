#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <mqueue.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"MQUEUE FAIL line=%d pid=%d errno=%d\n",__LINE__,(int)getpid(),errno); exit(1); } } while (0)
static const char *name="/kamome-queue";
static mqd_t queue;
static volatile sig_atomic_t notifications,notify_code,notify_pid,notify_uid,notify_value;
static volatile sig_atomic_t interrupts;
static int interrupted_fd=-1;
static atomic_int waiter_tid;
static mqd_t waiter_queue;

static void notified(int signal,siginfo_t *information,void *context) {
    (void)signal;(void)context;
    notify_code=information->si_code;notify_pid=information->si_pid;
    notify_uid=information->si_uid;notify_value=information->si_value.sival_int;
    notifications++;
}
static void interrupted(int signal) {
    (void)signal;interrupts++;
    if(interrupted_fd>=0) { int saved=errno;(void)write(interrupted_fd,"s",1);errno=saved; }
}
static void reap(pid_t child) {
    int status;pid_t result;
    do {result=waitpid(child,&status,0);} while(result<0&&errno==EINTR);
    CHECK(result==child&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
}
static void blocked(pid_t tid) {
    char path[64],data[512];snprintf(path,sizeof(path),"/proc/%ld/stat",(long)tid);
    for(int i=0;i<3000;i++) {
        int fd=open(path,O_RDONLY);CHECK(fd>=0);
        ssize_t length=read(fd,data,sizeof(data)-1);CHECK(close(fd)==0&&length>0);
        data[length]=0;char *end=strrchr(data,')');
        if(end&&end[1]==' '&&end[2]=='S')return;
        usleep(1000);
    }
    CHECK(0);
}
static void receive(mqd_t descriptor,const char *expected,unsigned expected_priority) {
    char data[32];unsigned priority=0;
    ssize_t result=mq_receive(descriptor,data,sizeof(data),&priority);
    CHECK(result==(ssize_t)strlen(expected)&&memcmp(data,expected,(size_t)result)==0&&priority==expected_priority);
}
static void nonblocking(int enable) {
    struct mq_attr attr={.mq_flags=enable?O_NONBLOCK:0};CHECK(mq_setattr(queue,&attr,0)==0);
}
static void wait_notification(int wanted) {
    for(int i=0;i<3000&&notifications!=wanted;i++)usleep(1000);
    CHECK(notifications==wanted);
}
static void register_notification(int value) {
    struct sigevent event={.sigev_notify=SIGEV_SIGNAL,.sigev_signo=SIGUSR1};
    event.sigev_value.sival_int=value;CHECK(mq_notify(queue,&event)==0);
}

static void basic(void) {
    struct mq_attr attr={.mq_maxmsg=3,.mq_msgsize=32};
    queue=mq_open(name,O_CREAT|O_EXCL|O_RDWR|O_NONBLOCK,0600,&attr);CHECK(queue!=(mqd_t)-1);
    CHECK((fcntl(queue,F_GETFD)&FD_CLOEXEC)!=0&&mq_getattr(queue,&attr)==0
        &&attr.mq_maxmsg==3&&attr.mq_msgsize==32&&attr.mq_curmsgs==0&&attr.mq_flags==O_NONBLOCK);
    errno=0;CHECK(mq_open(name,O_CREAT|O_EXCL|O_RDWR,0600,&attr)==(mqd_t)-1&&errno==EEXIST);
    CHECK(mq_send(queue,"low",3,1)==0&&mq_send(queue,"high-a",6,9)==0&&mq_send(queue,"high-b",6,9)==0);
    errno=0;CHECK(mq_send(queue,"full",4,0)==-1&&errno==EAGAIN);
    struct pollfd poller={.fd=queue,.events=POLLIN|POLLOUT};
    CHECK(poll(&poller,1,0)==1&&poller.revents==POLLIN);
    char data[32];unsigned priority;
    errno=0;CHECK(syscall(SYS_mq_timedreceive,queue,data,sizeof(data),(void *)1,0)==-1&&errno==EFAULT);
    CHECK(mq_getattr(queue,&attr)==0&&attr.mq_curmsgs==3);
    receive(queue,"high-a",9);receive(queue,"high-b",9);receive(queue,"low",1);
    errno=0;CHECK(mq_receive(queue,data,sizeof(data),&priority)==-1&&errno==EAGAIN);
    errno=0;CHECK(mq_send(queue,"bad",3,32768)==-1&&errno==EINVAL);
    CHECK(mq_send(queue,"",0,32767)==0&&mq_receive(queue,data,sizeof(data),&priority)==0&&priority==32767);
    CHECK(mkdir("/tmp/mqueue-test",0755)==0&&mount("mqueue","/tmp/mqueue-test","mqueue",0,0)==0);
    int fd=open("/tmp/mqueue-test/kamome-queue",O_RDONLY);CHECK(fd>=0);
    struct statfs filesystem;CHECK(fstatfs(fd,&filesystem)==0&&(unsigned long)filesystem.f_type==0x19800202UL);
    CHECK(mq_send(queue,"stored",6,4)==0);
    char status[128];ssize_t count=read(fd,status,sizeof(status)-1);CHECK(count>0);status[count]=0;
    CHECK(strstr(status,"QSIZE:6 ")!=0);receive(fd,"stored",4);CHECK(close(fd)==0);
    errno=0;CHECK(mkfifo("/tmp/mqueue-test/fifo",0600)==-1&&errno==EPERM);
    puts("PASS MQUEUE priority, bounded capacity, poll, EFAULT rollback and actual mqueue mount");
}

static void blocking(void) {
    nonblocking(0);
    CHECK(mq_send(queue,"first",5,0)==0&&mq_send(queue,"second",6,0)==0&&mq_send(queue,"third",5,0)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {CHECK(mq_send(queue,"blocked",7,0)==0);_exit(0);}
    blocked(child);receive(queue,"first",0);reap(child);
    receive(queue,"second",0);receive(queue,"third",0);receive(queue,"blocked",0);
    child=fork();CHECK(child>=0);
    if(!child) {receive(queue,"wake",12);_exit(0);}
    blocked(child);CHECK(mq_send(queue,"wake",4,12)==0);reap(child);
    struct timespec deadline;CHECK(clock_gettime(CLOCK_REALTIME,&deadline)==0);
    deadline.tv_nsec+=30000000;if(deadline.tv_nsec>=1000000000){deadline.tv_sec++;deadline.tv_nsec-=1000000000;}
    char data[32];errno=0;CHECK(mq_timedreceive(queue,data,sizeof(data),0,&deadline)==-1&&errno==ETIMEDOUT);
    puts("PASS MQUEUE blocking send and receive, backpressure and absolute realtime timeout");
}

static void signal_interruption(void) {
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        struct sigaction action={.sa_handler=interrupted};sigemptyset(&action.sa_mask);
        CHECK(sigaction(SIGUSR2,&action,0)==0);
        char data[32];errno=0;CHECK(mq_receive(queue,data,sizeof(data),0)==-1&&errno==EINTR&&interrupts==1);_exit(0);
    }
    blocked(child);CHECK(kill(child,SIGUSR2)==0);reap(child);
    int channel[2];CHECK(pipe(channel)==0);
    child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(close(channel[0])==0);interrupted_fd=channel[1];
        struct sigaction action={.sa_handler=interrupted,.sa_flags=SA_RESTART};sigemptyset(&action.sa_mask);
        CHECK(sigaction(SIGUSR2,&action,0)==0);receive(queue,"restart",7);CHECK(interrupts==1);_exit(0);
    }
    CHECK(close(channel[1])==0);blocked(child);CHECK(kill(child,SIGUSR2)==0);
    char byte;CHECK(read(channel[0],&byte,1)==1&&byte=='s'&&close(channel[0])==0);
    CHECK(mq_send(queue,"restart",7,7)==0);reap(child);
    puts("PASS MQUEUE EINTR and SA_RESTART release and reacquire blocked queue operations");
}

static void notification(void) {
    struct sigaction action={.sa_sigaction=notified,.sa_flags=SA_SIGINFO};sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1,&action,0)==0);register_notification(0x1234);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {CHECK(mq_send(queue,"signal",6,1)==0);_exit(0);}
    reap(child);wait_notification(1);
    CHECK(notify_code==SI_MESGQ&&notify_pid==child&&notify_uid==(int)getuid()&&notify_value==0x1234);
    receive(queue,"signal",1);
    register_notification(22);
    child=fork();CHECK(child>=0);
    if(!child) {receive(queue,"waiting",0);_exit(0);}
    blocked(child);CHECK(mq_send(queue,"waiting",7,0)==0);reap(child);
    CHECK(notifications==1&&mq_send(queue,"notify",6,0)==0);wait_notification(2);
    CHECK(notify_value==22);receive(queue,"notify",0);
    register_notification(33);
    child=fork();CHECK(child>=0);
    if(!child) {receive(queue,"never",0);_exit(1);}
    blocked(child);CHECK(kill(child,SIGKILL)==0);
    int status;CHECK(waitpid(child,&status,0)==child&&WIFSIGNALED(status)&&WTERMSIG(status)==SIGKILL);
    CHECK(mq_send(queue,"after-kill",10,0)==0);wait_notification(3);
    CHECK(notify_value==33);receive(queue,"after-kill",0);
    puts("PASS MQUEUE SI_MESGQ sender identity, one-shot delivery and blocked receiver precedence");
}

static void *waiter(void *argument) {
    (void)argument;atomic_store(&waiter_tid,(int)syscall(SYS_gettid));
    receive(waiter_queue,"retained",6);return 0;
}
static void descriptor_lifetime(void) {
    struct mq_attr attr={.mq_maxmsg=1,.mq_msgsize=32};
    waiter_queue=mq_open("/kamome-lease",O_CREAT|O_EXCL|O_RDONLY,0600,&attr);CHECK(waiter_queue!=(mqd_t)-1);
    mqd_t writer=mq_open("/kamome-lease",O_WRONLY);CHECK(writer!=(mqd_t)-1);
    pthread_t thread;CHECK(pthread_create(&thread,0,waiter,0)==0);
    while(!atomic_load(&waiter_tid))sched_yield();blocked(atomic_load(&waiter_tid));
    int prior=waiter_queue;CHECK(mq_close(waiter_queue)==0);
    int replacement=open("/dev/null",O_RDWR);CHECK(replacement==prior);
    CHECK(mq_unlink("/kamome-lease")==0&&mq_send(writer,"retained",8,6)==0);
    CHECK(pthread_join(thread,0)==0&&mq_close(writer)==0&&close(replacement)==0);
    puts("PASS MQUEUE blocked operation survives FD reuse and unlink across real pthreads");
}

static void isolation(void) {
    int original=open("/proc/self/ns/ipc",O_RDONLY|O_CLOEXEC);CHECK(original>=0);
    struct stat original_stat;CHECK(fstat(original,&original_stat)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(unshare(CLONE_NEWIPC)==0);
        int own=open("/proc/self/ns/ipc",O_RDONLY|O_CLOEXEC);CHECK(own>=0);
        struct stat own_stat;CHECK(fstat(own,&own_stat)==0&&own_stat.st_ino!=original_stat.st_ino&&close(own)==0);
        errno=0;CHECK(mq_open(name,O_RDONLY)==(mqd_t)-1&&errno==ENOENT);
        struct mq_attr attr={.mq_maxmsg=1,.mq_msgsize=32};
        mqd_t isolated=mq_open(name,O_CREAT|O_EXCL|O_RDWR,0600,&attr);CHECK(isolated!=(mqd_t)-1);
        CHECK(mq_send(isolated,"private",7,0)==0&&setns(original,CLONE_NEWIPC)==0);
        mqd_t joined=mq_open(name,O_RDWR);CHECK(joined!=(mqd_t)-1);
        CHECK(mq_send(joined,"joined",6,0)==0);receive(isolated,"private",0);
        CHECK(mq_close(isolated)==0&&mq_close(joined)==0);_exit(0);
    }
    reap(child);receive(queue,"joined",0);CHECK(close(original)==0);
    CHECK(mq_unlink(name)==0);errno=0;CHECK(mq_open(name,O_RDONLY)==(mqd_t)-1&&errno==ENOENT);
    CHECK(mq_send(queue,"unlinked",8,0)==0);receive(queue,"unlinked",0);
    CHECK(mq_close(queue)==0&&umount("/tmp/mqueue-test")==0&&rmdir("/tmp/mqueue-test")==0);
    puts("PASS MQUEUE IPC namespace isolation, setns and unlinked descriptor lifetime");
}

int main(void) {
    alarm(25);CHECK(unshare(CLONE_NEWIPC|CLONE_NEWNS)==0);
    basic();blocking();signal_interruption();notification();descriptor_lifetime();isolation();
    alarm(0);puts("MQUEUE TESTS PASSED");return 0;
}
