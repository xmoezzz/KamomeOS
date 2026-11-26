#define _GNU_SOURCE 1
#include <pthread.h>
#include <semaphore.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <unistd.h>
#include <sched.h>
#include <time.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <sys/select.h>

#define WORKERS 40
static _Thread_local int local_number = 1234;
static _Thread_local volatile sig_atomic_t local_usr1, local_usr2;
static pid_t process_id;
static pthread_key_t key;
static pthread_once_t once = PTHREAD_ONCE_INIT;
static pthread_barrier_t barrier;
static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t condition = PTHREAD_COND_INITIALIZER;
static pthread_cond_t ready_condition = PTHREAD_COND_INITIALIZER;
static pthread_rwlock_t rwlock = PTHREAD_RWLOCK_INITIALIZER;
static sem_t completed, control;
static atomic_int destructors, once_calls, cleanup_calls;
static atomic_int wait_interrupts, wait_timeouts;
static int counter, ready, released, rw_value;
static pid_t tids[WORKERS];
static char directory_path[80];
static int shared_fd;

static void fail(const char *what, int line) {
    fprintf(stderr, "PTHREAD FAIL line=%d errno=%d tid=%ld: %s\n", line, errno, (long)gettid(), what);
    _exit(1);
}
#define CHECK(x) do { if (!(x)) fail(#x, __LINE__); } while (0)
static void wait_sem(sem_t *s) { int r; do { r=sem_wait(s); } while(r<0 && errno==EINTR); CHECK(r==0); }
static void join_ok(pthread_t thread, uintptr_t expected) {
    void *result=0;
    CHECK(pthread_join(thread,&result)==0 && (uintptr_t)result==expected);
}
static void destructor(void *p) { CHECK((uintptr_t)p>=1); atomic_fetch_add(&destructors,1); }
static void once_init(void) { atomic_fetch_add(&once_calls,1); }
static struct timespec after_ms(long ms) {
    struct timespec t; CHECK(clock_gettime(CLOCK_REALTIME,&t)==0);
    t.tv_nsec+=ms*1000000;
    if(t.tv_nsec>=1000000000){t.tv_sec+=t.tv_nsec/1000000000;t.tv_nsec%=1000000000;}
    return t;
}

struct protocol_mutex_case {
    pthread_mutex_t mutex;
    sem_t attempted, proceed, still_locked;
    int recursive, value;
};
static void *protocol_mutex_worker(void *argument) {
    struct protocol_mutex_case *test=argument;
    CHECK(pthread_mutex_trylock(&test->mutex)==EBUSY);
    struct timespec deadline=after_ms(5);
    CHECK(pthread_mutex_timedlock(&test->mutex,&deadline)==ETIMEDOUT);
    CHECK(sem_post(&test->attempted)==0);
    wait_sem(&test->proceed);
    if(test->recursive) {
        /* The main task has released one of its two recursive acquisitions. */
        CHECK(pthread_mutex_trylock(&test->mutex)==EBUSY);
        CHECK(sem_post(&test->still_locked)==0);
    }
    CHECK(pthread_mutex_lock(&test->mutex)==0);
    if(test->recursive)CHECK(pthread_mutex_lock(&test->mutex)==0);
    test->value=37;
    if(test->recursive)CHECK(pthread_mutex_unlock(&test->mutex)==0);
    CHECK(pthread_mutex_unlock(&test->mutex)==0);
    return 0;
}
static void protocol_mutex_contention(const pthread_mutexattr_t *attr,int recursive) {
    struct protocol_mutex_case test={.recursive=recursive};
    CHECK(pthread_mutex_init(&test.mutex,attr)==0);
    CHECK(sem_init(&test.attempted,0,0)==0 && sem_init(&test.proceed,0,0)==0
          && sem_init(&test.still_locked,0,0)==0);
    CHECK(pthread_mutex_lock(&test.mutex)==0);
    if(recursive)CHECK(pthread_mutex_lock(&test.mutex)==0);
    pthread_t worker;CHECK(pthread_create(&worker,0,protocol_mutex_worker,&test)==0);
    wait_sem(&test.attempted);
    if(recursive)CHECK(pthread_mutex_unlock(&test.mutex)==0);
    CHECK(sem_post(&test.proceed)==0);
    if(recursive)wait_sem(&test.still_locked);
    CHECK(test.value==0 && pthread_mutex_unlock(&test.mutex)==0);
    join_ok(worker,0);
    CHECK(test.value==37 && pthread_mutex_destroy(&test.mutex)==0);
    CHECK(sem_destroy(&test.attempted)==0 && sem_destroy(&test.proceed)==0
          && sem_destroy(&test.still_locked)==0);
}
static void priority_protocol_checks(void) {
    pthread_mutexattr_t attr,saved;
    CHECK(pthread_mutexattr_init(&attr)==0
          && pthread_mutexattr_settype(&attr,PTHREAD_MUTEX_RECURSIVE)==0);
    memcpy(&saved,&attr,sizeof attr);
    volatile uint32_t probe=0;
    errno=0;
    long raw=syscall(SYS_futex,&probe,6,0,0,0,0);
    int raw_errno=errno;
    int first=pthread_mutexattr_setprotocol(&attr,PTHREAD_PRIO_INHERIT);
    int second=pthread_mutexattr_setprotocol(&attr,PTHREAD_PRIO_INHERIT);
    /* Print actual values before assertions, including on the old kernel. */
    printf("PTHREAD PI PROBE raw_result=%ld raw_errno=%d inherit_first=%d inherit_second=%d\n",
           raw,raw_errno,first,second);
    CHECK(fflush(stdout)==0);
    CHECK(raw==-1 && raw_errno==ENOTSUP && probe==0);
    CHECK(first==ENOTSUP && second==ENOTSUP && memcmp(&attr,&saved,sizeof attr)==0);
    int protocol=-1,type=-1;
    CHECK(pthread_mutexattr_getprotocol(&attr,&protocol)==0 && protocol==PTHREAD_PRIO_NONE);
    CHECK(pthread_mutexattr_gettype(&attr,&type)==0 && type==PTHREAD_MUTEX_RECURSIVE);
    CHECK(pthread_mutexattr_setprotocol(&attr,PTHREAD_PRIO_PROTECT)==ENOTSUP
          && memcmp(&attr,&saved,sizeof attr)==0);
    CHECK(pthread_mutexattr_setprotocol(&attr,PTHREAD_PRIO_NONE)==0
          && memcmp(&attr,&saved,sizeof attr)==0);

    /* Kamome explicitly rejects recognized optional PI commands. These are
       capability tests, not a claim of Linux CONFIG_FUTEX_PI=n errno parity. */
    const unsigned operations[]={6,7,8,11,12,13};
    for(size_t i=0;i<sizeof operations/sizeof operations[0];i++) {
        for(unsigned private_flag=0;private_flag<=128;private_flag+=128) {
            volatile uint32_t word=0x13579bdf,other=0x2468ace0;
            errno=0;
            CHECK(syscall(SYS_futex,&word,operations[i]|private_flag,0,0,&other,0)==-1
                  && errno==ENOTSUP && word==0x13579bdf && other==0x2468ace0);
        }
    }
    for(unsigned operation=11;operation<=13;operation+=2) {
        volatile uint32_t word=0,other=0;
        errno=0;
        CHECK(syscall(SYS_futex,&word,operation|128|256,0,0,&other,0)==-1
              && errno==ENOTSUP && word==0 && other==0);
    }
    volatile uint32_t unknown=0x76543210;
    errno=0;
    CHECK(syscall(SYS_futex,&unknown,127,0,0,0,0)==-1 && errno==ENOSYS && unknown==0x76543210);
    puts("PASS PTHREAD unsupported PI reports ENOTSUP without changing attributes or futex words");

    protocol_mutex_contention(&attr,1);
    CHECK(pthread_mutexattr_destroy(&attr)==0);
    CHECK(pthread_mutexattr_init(&attr)==0
          && pthread_mutexattr_setprotocol(&attr,PTHREAD_PRIO_INHERIT)==ENOTSUP);
    CHECK(pthread_mutexattr_getprotocol(&attr,&protocol)==0 && protocol==PTHREAD_PRIO_NONE);
    protocol_mutex_contention(&attr,0);
    CHECK(pthread_mutexattr_destroy(&attr)==0);
    puts("PASS PTHREAD ordinary and recursive mutex contention after rejected PI");
}
static void *many_worker(void *argument) {
    uintptr_t index=(uintptr_t)argument;
    CHECK(getpid()==process_id && gettid()!=process_id);
    tids[index]=gettid();
    CHECK(local_number==1234 && local_usr1==0 && local_usr2==0);
    local_number=(int)index+7000;
    CHECK(pthread_setspecific(key,(void *)(index+1))==0);
    CHECK(pthread_once(&once,once_init)==0);
    errno=(int)index+200;
    int r=pthread_barrier_wait(&barrier);
    CHECK(r==0 || r==PTHREAD_BARRIER_SERIAL_THREAD);
    CHECK(errno==(int)index+200 && local_number==(int)index+7000);
    for(int i=0;i<30;i++) {
        CHECK(pthread_mutex_lock(&lock)==0);
        int previous=counter;
        if(i%7==0)CHECK(sched_yield()==0);
        counter=previous+1;
        CHECK(pthread_mutex_unlock(&lock)==0);
    }
    CHECK(sem_post(&completed)==0);
    return (void *)(index+0x1000);
}
static void *condition_worker(void *unused) {
    (void)unused;
    CHECK(pthread_mutex_lock(&lock)==0);
    ready++;
    CHECK(pthread_cond_signal(&ready_condition)==0);
    while(!released)CHECK(pthread_cond_wait(&condition,&lock)==0);
    counter++;
    CHECK(pthread_mutex_unlock(&lock)==0);
    return 0;
}
static void *rw_worker(void *unused) {
    (void)unused;
    for(int i=0;i<25;i++) {
        CHECK(pthread_rwlock_wrlock(&rwlock)==0);rw_value++;
        CHECK(pthread_rwlock_unlock(&rwlock)==0);
        CHECK(pthread_rwlock_rdlock(&rwlock)==0);CHECK(rw_value>0);
        CHECK(pthread_rwlock_unlock(&rwlock)==0);
    }
    return 0;
}
static void *fs_worker(void *unused) {
    (void)unused;
    CHECK(chdir(directory_path)==0);
    CHECK(write(shared_fd,"worker",6)==6 && close(shared_fd)==0);
    umask(0027);
    return 0;
}
static void *detached_worker(void *unused) {
    (void)unused;
    CHECK(local_number==1234);
    CHECK(sem_post(&completed)==0);
    return 0;
}
static void cleanup(void *unused) { (void)unused; atomic_fetch_add(&cleanup_calls,1); }
static void *cancel_worker(void *unused) {
    (void)unused;
    CHECK(pthread_setspecific(key,(void *)900)==0);
    pthread_cleanup_push(cleanup,0);
    CHECK(sem_post(&completed)==0);
    wait_sem(&control);
    pthread_cleanup_pop(1);
    return 0;
}
static void signal_handler(int signal) {
    if(signal==SIGUSR1)local_usr1++;
    if(signal==SIGUSR2)local_usr2++;
}
static void *signal_worker(void *unused) {
    (void)unused;
    sigset_t set,observed;
    CHECK(pthread_sigmask(SIG_SETMASK,0,&observed)==0);
    CHECK(sigismember(&observed,SIGUSR1)==1 && sigismember(&observed,SIGUSR2)==1);
    struct sigaction action={0}; action.sa_handler=signal_handler;sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR2,&action,0)==0);
    sigemptyset(&set);sigaddset(&set,SIGUSR1);
    CHECK(pthread_sigmask(SIG_UNBLOCK,&set,0)==0 && local_usr1==1);
    CHECK(sem_post(&completed)==0);
    wait_sem(&control);
    CHECK(sigpending(&observed)==0 && sigismember(&observed,SIGUSR2)==1);
    CHECK(sigismember(&observed,SIGUSR1)==0 && local_usr2==0);
    sigemptyset(&set);sigaddset(&set,SIGUSR2);
    CHECK(pthread_sigmask(SIG_UNBLOCK,&set,0)==0 && local_usr2==1);
    return 0;
}
static void *fork_worker(void *unused) {
    (void)unused;
    local_number=419;
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(getpid()==gettid() && getppid()==process_id && local_number==419);
        _exit(31);
    }
    int status=0;
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==31);
    CHECK(getpid()==process_id && local_number==419);
    return 0;
}
static void *masked_waiter(void *unused) {
    (void)unused;
    sigset_t mask,observed;CHECK(pthread_sigmask(SIG_SETMASK,0,&mask)==0);
    CHECK(sigismember(&mask,SIGUSR1)==1);sigdelset(&mask,SIGUSR1);
    CHECK(sem_post(&completed)==0);
    struct timespec timeout={0,60000000};errno=0;
    int result=pselect(0,0,0,0,&timeout,&mask);
    if(result==-1){CHECK(errno==EINTR && local_usr1==1);atomic_fetch_add(&wait_interrupts,1);}
    else {CHECK(result==0 && local_usr1==0);atomic_fetch_add(&wait_timeouts,1);}
    CHECK(pthread_sigmask(SIG_SETMASK,0,&observed)==0 && sigismember(&observed,SIGUSR1)==1);
    timeout.tv_nsec=0;CHECK(pselect(0,0,0,0,&timeout,&mask)==0);
    CHECK(pthread_sigmask(SIG_SETMASK,0,&observed)==0 && sigismember(&observed,SIGUSR1)==1);
    return 0;
}
static void *exec_worker(void *unused) {
    (void)unused;
    char expected[32];snprintf(expected,sizeof expected,"%ld",(long)getpid());
    execl("/bin/pthread-test","pthread-test","--exec-child",expected,(char *)0);
    fail("worker exec",__LINE__);
    return 0;
}
static void *leader_survivor(void *unused) {
    (void)unused;
    CHECK(usleep(30000)==0);
    CHECK(getpid()==process_id && gettid()!=process_id && local_number==1234);
    int fd=open("/dev/null",O_WRONLY);CHECK(fd>=0 && write(fd,"x",1)==1 && close(fd)==0);
    _exit(37);
}
static void *group_exiter(void *unused) { (void)unused; _exit(41); }
static void *fault_worker(void *unused) { (void)unused; *(volatile int *)(uintptr_t)1=7; return 0; }
static void wait_child(pid_t child,int status_code,int signal) {
    int status=0;
    CHECK(waitpid(child,&status,0)==child);
    if(signal)CHECK(WIFSIGNALED(status) && WTERMSIG(status)==signal);
    else CHECK(WIFEXITED(status) && WEXITSTATUS(status)==status_code);
}

int main(int argc,char **argv) {
    if(argc==3 && strcmp(argv[1],"--exec-child")==0) {
        CHECK(getpid()==atoi(argv[2]) && getpid()==gettid() && local_number==1234);
        return 29;
    }
    process_id=getpid();CHECK(process_id==gettid());
    priority_protocol_checks();
    CHECK(pthread_key_create(&key,destructor)==0);
    CHECK(sem_init(&completed,0,0)==0 && sem_init(&control,0,0)==0);
    CHECK(pthread_barrier_init(&barrier,0,WORKERS+1)==0);
    local_number=9000;
    pthread_t threads[WORKERS];
    for(uintptr_t i=0;i<WORKERS;i++)CHECK(pthread_create(&threads[i],0,many_worker,(void *)i)==0);
    int br=pthread_barrier_wait(&barrier);CHECK(br==0 || br==PTHREAD_BARRIER_SERIAL_THREAD);
    for(int i=0;i<WORKERS;i++)wait_sem(&completed);
    for(int i=0;i<WORKERS;i++)join_ok(threads[i],(uintptr_t)i+0x1000);
    CHECK(counter==WORKERS*30 && atomic_load(&destructors)==WORKERS && atomic_load(&once_calls)==1);
    for(int i=0;i<WORKERS;i++)for(int j=0;j<i;j++)CHECK(tids[i]!=tids[j]);
    CHECK(local_number==9000 && pthread_getspecific(key)==0 && pthread_barrier_destroy(&barrier)==0);
    puts("PASS PTHREAD 40 concurrent tasks, TID/TGID, TLS, errno, keys, once, barrier, mutex, semaphore");

    counter=0;
    for(int i=0;i<5;i++)CHECK(pthread_create(&threads[i],0,condition_worker,0)==0);
    CHECK(pthread_mutex_lock(&lock)==0);
    while(ready!=5)CHECK(pthread_cond_wait(&ready_condition,&lock)==0);
    released=1;CHECK(pthread_cond_broadcast(&condition)==0);
    CHECK(pthread_mutex_unlock(&lock)==0);
    for(int i=0;i<5;i++)join_ok(threads[i],0);
    CHECK(counter==5 && pthread_mutex_lock(&lock)==0);
    struct timespec deadline=after_ms(20);
    CHECK(pthread_cond_timedwait(&condition,&lock,&deadline)==ETIMEDOUT);
    CHECK(pthread_mutex_trylock(&lock)==EBUSY && pthread_mutex_unlock(&lock)==0);
    deadline=after_ms(20);errno=0;
    CHECK(sem_timedwait(&completed,&deadline)==-1 && errno==ETIMEDOUT);
    for(int i=0;i<4;i++)CHECK(pthread_create(&threads[i],0,rw_worker,0)==0);
    for(int i=0;i<4;i++)join_ok(threads[i],0);
    CHECK(rw_value==100);
    pthread_mutexattr_t ma;pthread_mutex_t recursive,errorcheck;
    CHECK(pthread_mutexattr_init(&ma)==0 && pthread_mutexattr_settype(&ma,PTHREAD_MUTEX_RECURSIVE)==0);
    CHECK(pthread_mutex_init(&recursive,&ma)==0 && pthread_mutex_lock(&recursive)==0 && pthread_mutex_lock(&recursive)==0);
    CHECK(pthread_mutex_unlock(&recursive)==0 && pthread_mutex_unlock(&recursive)==0 && pthread_mutex_destroy(&recursive)==0);
    CHECK(pthread_mutexattr_settype(&ma,PTHREAD_MUTEX_ERRORCHECK)==0 && pthread_mutex_init(&errorcheck,&ma)==0);
    CHECK(pthread_mutex_lock(&errorcheck)==0 && pthread_mutex_lock(&errorcheck)==EDEADLK);
    CHECK(pthread_mutex_unlock(&errorcheck)==0 && pthread_mutex_destroy(&errorcheck)==0 && pthread_mutexattr_destroy(&ma)==0);
    puts("PASS PTHREAD condition signal/broadcast requeue, timed waits, rwlock, recursive/errorcheck mutexes");

    char original[256],path[120],contents[8]={0};CHECK(getcwd(original,sizeof original)!=0);
    snprintf(directory_path,sizeof directory_path,"/tmp/pthread-%ld",(long)process_id);
    CHECK(mkdir(directory_path,0700)==0);
    snprintf(path,sizeof path,"%s/file",directory_path);
    shared_fd=open(path,O_CREAT|O_RDWR|O_TRUNC,0600);CHECK(shared_fd>=0);
    mode_t oldmask=umask(0022);
    CHECK(pthread_create(&threads[0],0,fs_worker,0)==0);join_ok(threads[0],0);
    char observed[256];CHECK(getcwd(observed,sizeof observed)!=0 && strcmp(observed,directory_path)==0);
    errno=0;CHECK(read(shared_fd,contents,1)==-1 && errno==EBADF);
    CHECK(umask(oldmask)==0027);
    int fd=open("file",O_RDONLY);CHECK(fd>=0 && read(fd,contents,6)==6 && strcmp(contents,"worker")==0 && close(fd)==0);
    CHECK(unlink("file")==0 && chdir(original)==0 && rmdir(directory_path)==0);
    puts("PASS PTHREAD shared file table, cwd and umask");

    pthread_attr_t attr;CHECK(pthread_attr_init(&attr)==0 && pthread_attr_setdetachstate(&attr,PTHREAD_CREATE_DETACHED)==0);
    for(int i=0;i<96;i++) { CHECK(pthread_create(&threads[0],&attr,detached_worker,0)==0);wait_sem(&completed); }
    CHECK(pthread_attr_destroy(&attr)==0 && usleep(20000)==0);
    CHECK(pthread_create(&threads[0],0,cancel_worker,0)==0);wait_sem(&completed);
    CHECK(pthread_cancel(threads[0])==0);join_ok(threads[0],(uintptr_t)PTHREAD_CANCELED);
    CHECK(atomic_load(&cleanup_calls)==1 && atomic_load(&destructors)==WORKERS+1);
    puts("PASS PTHREAD detached task/stack reclamation, deferred cancellation and cleanup");

    struct sigaction action={0},observed_action={0};action.sa_handler=signal_handler;sigemptyset(&action.sa_mask);
    CHECK(sigaction(SIGUSR1,&action,0)==0);
    sigset_t blocked,previous,pending;sigemptyset(&blocked);sigaddset(&blocked,SIGUSR1);sigaddset(&blocked,SIGUSR2);
    CHECK(pthread_sigmask(SIG_BLOCK,&blocked,&previous)==0);
    CHECK(kill(process_id,SIGUSR1)==0 && local_usr1==0);
    CHECK(pthread_create(&threads[0],0,signal_worker,0)==0);wait_sem(&completed);
    CHECK(sigaction(SIGUSR2,0,&observed_action)==0 && observed_action.sa_handler==signal_handler);
    CHECK(pthread_kill(threads[0],SIGUSR2)==0 && pthread_kill(pthread_self(),SIGUSR1)==0);
    CHECK(sigpending(&pending)==0 && sigismember(&pending,SIGUSR1)==1 && sigismember(&pending,SIGUSR2)==0);
    CHECK(sem_post(&control)==0);join_ok(threads[0],0);
    CHECK(local_usr1==0 && local_usr2==0 && pthread_sigmask(SIG_SETMASK,&previous,0)==0 && local_usr1==1);
    errno=0;CHECK(syscall(SYS_tgkill,process_id+1000000,gettid(),0)==-1 && errno==ESRCH);
    puts("PASS PTHREAD shared dispositions, inherited/per-task masks, process pending delivery and tgkill");

    sigemptyset(&blocked);sigaddset(&blocked,SIGUSR1);
    CHECK(pthread_sigmask(SIG_BLOCK,&blocked,&previous)==0);
    for(int i=0;i<2;i++)CHECK(pthread_create(&threads[i],0,masked_waiter,0)==0);
    for(int i=0;i<2;i++)wait_sem(&completed);
    CHECK(usleep(10000)==0 && kill(process_id,SIGUSR1)==0);
    for(int i=0;i<2;i++)join_ok(threads[i],0);
    CHECK(atomic_load(&wait_interrupts)==1 && atomic_load(&wait_timeouts)==1);
    CHECK(pthread_sigmask(SIG_SETMASK,&previous,0)==0);
    puts("PASS PTHREAD shared signal claims one pselect waiter and restores every mask");

    CHECK(pthread_create(&threads[0],0,fork_worker,0)==0);join_ok(threads[0],0);
    CHECK(local_number==9000);
    pid_t child=fork();CHECK(child>=0);
    if(!child) { CHECK(pthread_create(&threads[0],0,exec_worker,0)==0);for(;;)pause(); }
    wait_child(child,29,0);
    child=fork();CHECK(child>=0);
    if(!child) { process_id=getpid();CHECK(pthread_create(&threads[0],0,leader_survivor,0)==0);pthread_exit(0); }
    wait_child(child,37,0);
    child=fork();CHECK(child>=0);
    if(!child) { CHECK(pthread_create(&threads[0],0,group_exiter,0)==0);for(;;)pause(); }
    wait_child(child,41,0);
    child=fork();CHECK(child>=0);
    if(!child) { CHECK(pthread_create(&threads[0],0,fault_worker,0)==0);for(;;)pause(); }
    wait_child(child,0,SIGSEGV);
    puts("PASS PTHREAD worker fork/exec, leader exit survival, exit_group and fatal group termination");

    unsigned char *stack=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);CHECK(stack!=MAP_FAILED);
    int tid=0;unsigned long flags=0x007d0f00;
    errno=0;CHECK(syscall(SYS_clone,flags,3,&tid,0,&tid)==-1 && errno==EINVAL);
    errno=0;CHECK(syscall(SYS_clone,flags,stack+4080,(void *)1,0,&tid)==-1 && errno==EFAULT);
    errno=0;CHECK(syscall(SYS_clone,flags|0x10000000,stack+4080,&tid,0,&tid)==-1 && errno==ENOSYS);
    CHECK(munmap(stack,4096)==0);
    CHECK(pthread_key_delete(key)==0 && pthread_cond_destroy(&condition)==0 && pthread_cond_destroy(&ready_condition)==0);
    CHECK(pthread_mutex_destroy(&lock)==0 && pthread_rwlock_destroy(&rwlock)==0);
    CHECK(sem_destroy(&completed)==0 && sem_destroy(&control)==0);
    puts("PASS PTHREAD clone rejects invalid flags/pointers without partial tasks");
    puts("PTHREAD TESTS PASSED");
    return 0;
}
