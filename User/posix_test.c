#include "posix.h"

static volatile uint64_t private_value=0x123456789abcdef0UL;
static char working_directory[128];
#define PARENT_THREAD_POINTER 0x1122334455667788UL
#define CHILD_THREAD_POINTER 0x8877665544332211UL

// Linux AArch64 wait4 rusage layout; the small libc wrapper exposes waitpid only.
struct wait_usage {
    struct timeval user_time, system_time;
    long maximum_resident_kb;
    long counters[13];
};
_Static_assert(sizeof(struct wait_usage)==144, "AArch64 rusage size");

static uint64_t thread_pointer(void) {
    uint64_t value;
    __asm__ volatile("mrs %0, tpidr_el0" : "=r"(value));
    return value;
}
static void set_thread_pointer(uint64_t value) {
    __asm__ volatile("msr tpidr_el0, %0" : : "r"(value) : "memory");
}

static void fail(const char *expression,int line) {
    int saved=errno;
    print("FAIL POSIX line=");print_number(line);print(" errno=");print_number(saved);
    print(" check=");print_line(expression);
    _exit(1);
}
#define CHECK(expression) do { if(!(expression))fail(#expression,__LINE__); } while(0)

static void expect_exit(pid_t child,int expected) {
    int status=-1;
    CHECK(child>0);
    CHECK(waitpid(child,&status,0)==child);
    if(!WIFEXITED(status) || WEXITSTATUS(status)!=expected) {
        print("unexpected child status=");print_number(status);
        print(" expected exit=");print_number(expected);print("\n");
    }
    CHECK(WIFEXITED(status) && WEXITSTATUS(status)==expected);
}

static void identity_and_clock(void) {
    CHECK(getpid()>0 && gettid()==getpid() && getppid()>=0);
    CHECK(getuid()==0 && geteuid()==0 && getgid()==0 && getegid()==0);
    struct utsname name;
    CHECK(uname(&name)==0 && name.sysname[0] && !strcmp(name.machine,"aarch64"));
    struct timespec before,after,delay={0,20000000};
    CHECK(clock_gettime(CLOCK_MONOTONIC,&before)==0);
    CHECK(nanosleep(&delay,NULL)==0);
    CHECK(clock_gettime(CLOCK_MONOTONIC,&after)==0);
    int64_t elapsed=(after.tv_sec-before.tv_sec)*1000000000L+after.tv_nsec-before.tv_nsec;
    CHECK(elapsed>=20000000);
    CHECK(after.tv_nsec>=0 && after.tv_nsec<1000000000L);
    delay.tv_nsec=1000000000L;
    CHECK(nanosleep(&delay,NULL)==-1 && errno==EINVAL);
    struct timespec past={0,0};
    CHECK(clock_nanosleep(CLOCK_MONOTONIC,TIMER_ABSTIME,&past,(struct timespec *)1)==0);
    errno=EBADF;
    CHECK(clock_nanosleep(CLOCK_MONOTONIC,0,&delay,NULL)==EINVAL && errno==EBADF);
    struct timeval now;
    CHECK(gettimeofday(&now,NULL)==0 && now.tv_usec>=0 && now.tv_usec<1000000);
    CHECK(sched_yield()==0);
    CHECK(isatty(1)==1);
    CHECK(kill(getpid(),0)==0);
    CHECK(raw_syscall(99999,0,0,0,0,0,0)==-ENOSYS);
    CHECK(raw_syscall(198,10,1,0,0,0,0)==-97); // IPv6 is not implemented; Unix and IPv4 loopback streams are real.
    CHECK(raw_syscall(134,0,0,0,8,0,0)==-EINVAL); // signal zero is invalid for sigaction.
    print_line("PASS POSIX identity, clocks, sleep, errno, unsupported calls");
}

static void scheduling_and_cpu_clocks(void) {
    enum { CLOCK_PROCESS_CPU=2, CLOCK_THREAD_CPU=3 };
    struct timespec start, end, resolution;
    CHECK(clock_gettime(CLOCK_THREAD_CPU, &start) == 0);
    for (volatile unsigned i = 0; i < 100000; i++) { }
    CHECK(clock_gettime(CLOCK_THREAD_CPU, &end) == 0);
    CHECK(end.tv_sec > start.tv_sec || (end.tv_sec == start.tv_sec && end.tv_nsec > start.tv_nsec));
    CHECK(clock_gettime(CLOCK_PROCESS_CPU, &start) == 0);
    CHECK(start.tv_sec > end.tv_sec || (start.tv_sec == end.tv_sec && start.tv_nsec >= end.tv_nsec));
    CHECK(raw_syscall(114, CLOCK_THREAD_CPU, (long)&resolution, 0, 0, 0, 0) == 0);
    CHECK(resolution.tv_sec == 0 && resolution.tv_nsec > 0);
    const int encoded_process_clock = (int)((~(unsigned)getpid() << 3) | 2u);
    CHECK(clock_gettime(encoded_process_clock, &end) == 0);
    CHECK(end.tv_sec > start.tv_sec || (end.tv_sec == start.tv_sec && end.tv_nsec >= start.tv_nsec));

    int priority = -1;
    CHECK(raw_syscall(120, 0, 0, 0, 0, 0, 0) == 0);
    CHECK(raw_syscall(121, 0, (long)&priority, 0, 0, 0, 0) == 0 && priority == 0);
    CHECK(raw_syscall(118, 0, (long)&priority, 0, 0, 0, 0) == 0);
    CHECK(raw_syscall(119, 0, 0, (long)&priority, 0, 0, 0) == 0);
    CHECK(raw_syscall(125, 0, 0, 0, 0, 0, 0) == 0 && raw_syscall(126, 0, 0, 0, 0, 0, 0) == 0);
    CHECK(raw_syscall(127, 0, (long)&resolution, 0, 0, 0, 0) == 0);
    CHECK(resolution.tv_sec == 0 && resolution.tv_nsec > 0);
    priority = 1;
    CHECK(raw_syscall(118, 0, (long)&priority, 0, 0, 0, 0) == -EINVAL);
    CHECK(raw_syscall(119, 0, 1, (long)&priority, 0, 0, 0) == -EINVAL);
    CHECK(raw_syscall(121, 0, 1, 0, 0, 0, 0) == -EFAULT);
    print_line("PASS POSIX CPU clocks and normal scheduling policy");
}

struct kernel_timer_event {
    uint64_t value;
    int signal, notification, tid;
    unsigned char padding[44];
};
struct kernel_timer_spec { struct timespec interval, value; };
_Static_assert(sizeof(struct kernel_timer_event) == 64, "AArch64 sigevent layout");

static volatile int timer_deliveries, timer_expected, timer_overrun;
static volatile int signal_timer_id;
static const uint64_t timer_payload = 0x123456789abcdef0ul;

static void timer_handler(int signal, const unsigned char *information, void *context) {
    (void)context;
    CHECK(signal == timer_expected && *(const int *)(information + 8) == -2);
    CHECK(*(const int *)(information + 16) == signal_timer_id);
    CHECK(*(const uint64_t *)(information + 24) == timer_payload);
    timer_overrun = *(const int *)(information + 20);
    CHECK(raw_syscall(109, signal_timer_id, 0, 0, 0, 0, 0) == timer_overrun);
    struct kernel_timer_spec disabled = {0};
    CHECK(raw_syscall(110, signal_timer_id, 0, (long)&disabled, 0, 0, 0) == 0);
    timer_deliveries++;
}

static void posix_timers(void) {
    const int usr1 = 10, usr2 = 12;
    struct kernel_timer_event event = {.value = timer_payload, .signal = usr1};
    struct kernel_timer_spec repeating = {{0, 10000000}, {0, 10000000}}, current;
    uint64_t action[4] = {(uint64_t)timer_handler, 4, 0, 0};
    CHECK(raw_syscall(134, usr1, (long)action, 0, 8, 0, 0) == 0);
    CHECK(raw_syscall(134, usr2, (long)action, 0, 8, 0, 0) == 0);
    CHECK(raw_syscall(107, CLOCK_MONOTONIC, (long)&event, 1, 0, 0, 0) == -EFAULT);
    CHECK(raw_syscall(107, CLOCK_MONOTONIC, (long)&event, (long)&signal_timer_id, 0, 0, 0) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        CHECK(raw_syscall(108, signal_timer_id, (long)&current, 0, 0, 0, 0) == -EINVAL);
        _exit(0);
    }
    expect_exit(child, 0);

    timer_expected = usr1;
    uint64_t mask = 1ul << (usr1 - 1), pending = 0;
    CHECK(raw_syscall(135, 0, (long)&mask, 0, 8, 0, 0) == 0);
    CHECK(raw_syscall(110, signal_timer_id, 0, (long)&repeating, (long)&current, 0, 0) == 0);
    CHECK(current.value.tv_sec == 0 && current.value.tv_nsec == 0);
    struct timespec pause = {0, 70000000};
    CHECK(nanosleep(&pause, NULL) == 0 && timer_deliveries == 0);
    CHECK(raw_syscall(136, (long)&pending, 8, 0, 0, 0, 0) == 0 && (pending & mask) != 0);
    CHECK(raw_syscall(135, 1, (long)&mask, 0, 8, 0, 0) == 0);
    CHECK(timer_deliveries == 1 && timer_overrun >= 3);
    CHECK(raw_syscall(108, signal_timer_id, (long)&current, 0, 0, 0, 0) == 0);
    CHECK(current.value.tv_sec == 0 && current.value.tv_nsec == 0);
    CHECK(raw_syscall(111, signal_timer_id, 0, 0, 0, 0, 0) == 0);
    CHECK(raw_syscall(111, signal_timer_id, 0, 0, 0, 0, 0) == -EINVAL);

    timer_expected = usr2;
    event = (struct kernel_timer_event){.value = timer_payload, .signal = usr2, .notification = 4, .tid = gettid()};
    CHECK(raw_syscall(107, CLOCK_MONOTONIC, (long)&event, (long)&signal_timer_id, 0, 0, 0) == 0);
    struct kernel_timer_spec past = {{0, 0}, {0, 1}};
    CHECK(raw_syscall(110, signal_timer_id, TIMER_ABSTIME, (long)&past, 0, 0, 0) == 0);
    // A past deadline may be serviced by the next hardware tick.
    int slept = nanosleep(&pause, NULL);
    CHECK(slept == 0 || (slept == -1 && errno == EINTR));
    CHECK(timer_deliveries == 2 && timer_overrun == 0);
    CHECK(raw_syscall(111, signal_timer_id, 0, 0, 0, 0, 0) == 0);

    event = (struct kernel_timer_event){.notification = 1};
    CHECK(raw_syscall(107, CLOCK_REALTIME, (long)&event, (long)&signal_timer_id, 0, 0, 0) == 0);
    CHECK(raw_syscall(110, signal_timer_id, TIMER_ABSTIME, (long)&past, 0, 0, 0) == 0);
    CHECK(nanosleep(&pause, NULL) == 0 && timer_deliveries == 2);
    CHECK(raw_syscall(108, signal_timer_id, (long)&current, 0, 0, 0, 0) == 0);
    CHECK(current.value.tv_sec == 0 && current.value.tv_nsec == 0);
    CHECK(raw_syscall(111, signal_timer_id, 0, 0, 0, 0, 0) == 0);
    print_line("PASS POSIX timers, blocked-signal overruns, directed notification and deletion");
}

static void directories_and_files(void) {
    char pid[24];decimal_string((unsigned long)getpid(),pid);
    const char prefix[]="/tmp/posix-";
    memcpy(working_directory,prefix,sizeof(prefix)-1);
    memcpy(working_directory+sizeof(prefix)-1,pid,strlen(pid)+1);
    CHECK(mkdir(working_directory,0755)==0);
    CHECK(chdir(working_directory)==0);
    char cwd[256];
    CHECK(getcwd(cwd,sizeof(cwd))==cwd && !strcmp(cwd,working_directory));
    CHECK(getcwd(cwd,2)==NULL && errno==ERANGE);
    CHECK(mkdir("sub",0755)==0);
    int directory=open("sub",O_RDONLY|O_DIRECTORY);
    CHECK(directory>=0);
    int relative=openat(directory,"../data",O_CREAT|O_EXCL|O_RDWR,0600u);
    CHECK(relative>=0);
    CHECK(open("data",O_CREAT|O_EXCL|O_RDWR,0600u)==-1 && errno==EEXIST);
    CHECK(write(relative,"abcdef",6)==6);
    CHECK(lseek(relative,0,SEEK_SET)==0);
    char buffer[64]={0};
    CHECK(read(relative,buffer,2)==2 && !memcmp(buffer,"ab",2));
    int copy=dup(relative);
    CHECK(copy>=0 && copy!=relative);
    CHECK(fcntl(copy,F_SETFL,O_APPEND)==0 && (fcntl(relative,F_GETFL)&O_APPEND));
    CHECK(fcntl(copy,F_SETFL,0)==0 && !(fcntl(relative,F_GETFL)&O_APPEND));
    CHECK(fcntl(copy,F_SETFD,FD_CLOEXEC)==0 && fcntl(relative,F_GETFD)==0);
    CHECK(read(copy,buffer,2)==2 && !memcmp(buffer,"cd",2));
    CHECK(lseek(relative,0,SEEK_CUR)==4);
    CHECK(pread(copy,buffer,2,0)==2 && !memcmp(buffer,"ab",2));
    CHECK(lseek(relative,0,SEEK_CUR)==4);
    CHECK(pwrite(relative,"Z",1,3)==1);
    CHECK(lseek(copy,0,SEEK_END)==6 && write(copy,"XY",2)==2);
    CHECK(close(copy)==0);
    struct stat status;
    CHECK(fstat(relative,&status)==0 && S_ISREG(status.st_mode) && status.st_size==8);
    CHECK((status.st_mode&0777)==0600);
    CHECK(fsync(relative)==0 && fdatasync(relative)==0);
    int append=open("data",O_WRONLY|O_APPEND);
    CHECK(append>=0 && lseek(append,0,SEEK_SET)==0 && write(append,"!",1)==1);
    CHECK(close(append)==0 && fstat(relative,&status)==0 && status.st_size==9);
    CHECK(ftruncate(relative,12)==0);
    CHECK(pread(relative,buffer,4,8)==4 && buffer[0]=='!' && buffer[1]==0 && buffer[2]==0 && buffer[3]==0);
    CHECK(truncate("data",5)==0 && fstat(relative,&status)==0 && status.st_size==5);
    CHECK(access("data",F_OK)==0);
    CHECK(dup2(relative,relative)==relative);
    int exact=dup2(relative,20);
    CHECK(exact==20 && fcntl(exact,F_GETFD)==0);
    CHECK(close(exact)==0);
    CHECK(dup3(relative,relative,0)==-1 && errno==EINVAL);

    // Removing a name does not invalidate an existing open description.
    CHECK(unlink("data")==0);
    CHECK(open("data",O_RDONLY)==-1 && errno==ENOENT);
    CHECK(fstat(relative,&status)==0 && status.st_nlink==0);
    CHECK(pread(relative,buffer,5,0)==5 && !memcmp(buffer,"abcZe",5));
    CHECK(close(relative)==0);
    int renamed=open("old",O_CREAT|O_RDWR,0644u);
    CHECK(renamed>=0 && write(renamed,"rename",6)==6 && close(renamed)==0);
    CHECK(rename("old","new")==0 && stat("new",&status)==0 && status.st_size==6);
    CHECK(stat("old",&status)==-1 && errno==ENOENT);
    CHECK(link("new","alias")==0);
    struct stat alias_status;
    CHECK(stat("new",&status)==0 && stat("alias",&alias_status)==0);
    CHECK(status.st_ino==alias_status.st_ino && status.st_nlink==2);
    CHECK(unlink("alias")==0 && stat("new",&status)==0 && status.st_nlink==1);
    CHECK(rmdir(".")==-1);
    CHECK(rmdir(working_directory)==-1 && errno==ENOTEMPTY);

    int top=open(".",O_RDONLY|O_DIRECTORY);
    CHECK(top>=0);
    unsigned char entries[1024];
    ssize_t count=getdents64(top,entries,sizeof(entries));
    CHECK(count>0);
    int saw_sub=0,saw_new=0;
    for(size_t at=0;at<(size_t)count;) {
        struct linux_dirent64 *entry=(struct linux_dirent64 *)(entries+at);
        CHECK(entry->d_reclen>=24 && !(entry->d_reclen&7) && at+entry->d_reclen<=(size_t)count);
        if(!strcmp(entry->d_name,"sub"))saw_sub=1;
        if(!strcmp(entry->d_name,"new"))saw_new=1;
        at+=entry->d_reclen;
    }
    CHECK(saw_sub && saw_new);
    CHECK(fchdir(directory)==0 && getcwd(cwd,sizeof(cwd))==cwd);
    CHECK(!strcmp(cwd+strlen(working_directory),"/sub"));
    CHECK(fchdir(top)==0 && getcwd(cwd,sizeof(cwd))==cwd && !strcmp(cwd,working_directory));

    mode_t previous_mask=umask(0027);
    int masked=open("masked",O_CREAT|O_EXCL|O_RDWR,0777u);
    CHECK(masked>=0 && fstat(masked,&status)==0 && (status.st_mode&0777)==0750);
    CHECK(umask(previous_mask)==0027);
    CHECK(fchmod(masked,0640)==0 && fstat(masked,&status)==0 && (status.st_mode&0777)==0640);
    CHECK(chmod("masked",0604)==0 && stat("masked",&status)==0 && (status.st_mode&0777)==0604);
    CHECK(fchmodat(directory,"../masked",0660,0)==0 && fstat(masked,&status)==0 && (status.st_mode&0777)==0660);
    struct iovec pieces[2]={{"ab",2},{"CDE",3}};
    CHECK(writev(masked,pieces,2)==5 && lseek(masked,0,SEEK_SET)==0);
    char first[2],second[3];
    pieces[0].iov_base=first;pieces[0].iov_len=sizeof(first);
    pieces[1].iov_base=second;pieces[1].iov_len=sizeof(second);
    CHECK(readv(masked,pieces,2)==5 && !memcmp(first,"ab",2) && !memcmp(second,"CDE",3));
    CHECK(lseek(masked,0,SEEK_CUR)==5);
    CHECK(close(masked)==0 && unlink("masked")==0);
    CHECK(close(top)==0 && close(directory)==0);
    CHECK(unlink("new")==0 && rmdir("sub")==0);
    CHECK(close(-1)==-1 && errno==EBADF);
    CHECK(open("missing/child",O_CREAT|O_RDWR,0600u)==-1 && errno==ENOENT);
    print_line("PASS POSIX paths, directories, files, dup offsets, append, unlink lifetime");
}

static void fork_and_pipe(void) {
    int fd=open("fork-offset",O_CREAT|O_TRUNC|O_RDWR,0600u);
    CHECK(fd>=0 && write(fd,"abcdef",6)==6 && lseek(fd,0,SEEK_SET)==0);
    int resource_exit[2];
    CHECK(pipe(resource_exit)==0);
    pid_t parent=getpid();
    pid_t child=fork();
    CHECK(child>=0);
    if(child==0) {
        CHECK(close(resource_exit[0])==0);
        char data[2];
        CHECK(getpid()!=parent && getppid()==parent);
        CHECK(thread_pointer()==PARENT_THREAD_POINTER);
        set_thread_pointer(CHILD_THREAD_POINTER);
        struct timespec tls_delay={0,20000000};
        CHECK(sched_yield()==0 && nanosleep(&tls_delay,NULL)==0);
        CHECK(thread_pointer()==CHILD_THREAD_POINTER);
        private_value=999;
        CHECK(read(fd,data,2)==2 && !memcmp(data,"ab",2));
        _exit(23);
    }
    CHECK(close(resource_exit[1])==0);
    char exit_byte;
    // The child's write end closes only at exit. EOF lets us test an unreaped
    // child without relying on emulator speed or a timed sleep in the parent.
    CHECK(read(resource_exit[0],&exit_byte,1)==0 && close(resource_exit[0])==0);
    int resource_status=-1;
    CHECK(raw_syscall(260,child,(long)&resource_status,0,1,0,0)==-EFAULT);
    CHECK(resource_status==-1);
    struct {
        uint64_t before;
        struct wait_usage value;
        uint64_t after;
    } usage;
    usage.before=0x0123456789abcdefUL;
    usage.after=0xfedcba9876543210UL;
    memset(&usage.value,0xa5,sizeof(usage.value));
    CHECK(raw_syscall(260,child,(long)&resource_status,0,(long)&usage.value,0,0)==child);
    CHECK(WIFEXITED(resource_status) && WEXITSTATUS(resource_status)==23);
    CHECK(usage.before==0x0123456789abcdefUL && usage.after==0xfedcba9876543210UL);
    CHECK(usage.value.user_time.tv_sec>=0 && usage.value.user_time.tv_usec>=0 && usage.value.user_time.tv_usec<1000000);
    CHECK(usage.value.system_time.tv_sec>=0 && usage.value.system_time.tv_usec>=0 && usage.value.system_time.tv_usec<1000000);
    CHECK(usage.value.maximum_resident_kb>0);
    for(size_t i=0;i<sizeof(usage.value.counters)/sizeof(usage.value.counters[0]);i++)
        CHECK(usage.value.counters[i]>=0);
    CHECK(waitpid(child,&resource_status,0)==-1 && errno==ECHILD);
    print_line("PASS POSIX wait4 rusage, EFAULT without reaping, exact output bounds");
    CHECK(private_value==0x123456789abcdef0UL);
    CHECK(thread_pointer()==PARENT_THREAD_POINTER);
    char data[32];
    CHECK(read(fd,data,2)==2 && !memcmp(data,"cd",2));
    CHECK(close(fd)==0 && unlink("fork-offset")==0);

    int channels[2],start_gate[2];
    CHECK(pipe(channels)==0 && pipe(start_gate)==0);
    child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(channels[0])==0 && close(start_gate[1])==0);
        char permission;
        CHECK(read(start_gate[0],&permission,1)==1 && permission=='G');
        CHECK(close(start_gate[0])==0);
        struct timespec delay={0,20000000};
        CHECK(nanosleep(&delay,NULL)==0);
        CHECK(write(channels[1],"pipe!",5)==5);
        CHECK(close(channels[1])==0);
        _exit(31);
    }
    CHECK(close(channels[1])==0 && close(start_gate[0])==0);
    int pending=-1;
    // The child cannot exit before the parent opens the gate. WNOHANG is tested
    // without assuming a particular emulator speed or host scheduling latency.
    CHECK(waitpid(child,&pending,WNOHANG)==0);
    CHECK(write(start_gate[1],"G",1)==1 && close(start_gate[1])==0);
    struct pollfd waiter={channels[0],POLLIN,0};
    CHECK(poll(&waiter,1,1000)==1 && (waiter.revents&POLLIN));
    CHECK(read(channels[0],data,5)==5 && !memcmp(data,"pipe!",5));
    CHECK(read(channels[0],data,sizeof(data))==0);
    CHECK(close(channels[0])==0);
    expect_exit(child,31);
    CHECK(waitpid(child,&pending,0)==-1 && errno==ECHILD);

    CHECK(pipe2(channels,O_NONBLOCK|O_CLOEXEC)==0);
    CHECK((fcntl(channels[0],F_GETFD)&FD_CLOEXEC)!=0);
    CHECK(read(channels[0],data,1)==-1 && errno==EAGAIN);
    CHECK(lseek(channels[0],0,SEEK_SET)==-1 && errno==ESPIPE);
    CHECK(close(channels[1])==0 && read(channels[0],data,1)==0 && close(channels[0])==0);
    print_line("PASS POSIX fork isolation, shared file offsets, pipe, poll, waitpid");
}

static void execute_program(void) {
    int keep=open("exec-keep",O_CREAT|O_TRUNC|O_RDWR,0600u);
    int drop=open("exec-drop",O_CREAT|O_TRUNC|O_RDWR|O_CLOEXEC,0600u);
    CHECK(keep>=0 && drop>=0 && write(keep,"kept",4)==4 && lseek(keep,0,SEEK_SET)==0);
    CHECK((fcntl(drop,F_GETFD)&FD_CLOEXEC)!=0);
    char *bad_arguments[]={"invalid-image",NULL};
    char *empty_environment[]={NULL};
    int invalid=open("exec-invalid",O_CREAT|O_TRUNC|O_WRONLY,0700u);
    CHECK(invalid>=0 && write(invalid,"not an ELF",10)==10 && close(invalid)==0);
    pid_t original_pid=getpid();
    CHECK(execve("/bin/does-not-exist",bad_arguments,empty_environment)==-1 && errno==ENOENT);
    CHECK(chmod("exec-invalid",0600)==0);
    CHECK(execve("exec-invalid",bad_arguments,empty_environment)==-1 && errno==EACCES);
    CHECK((fcntl(drop,F_GETFD)&FD_CLOEXEC)!=0 && getpid()==original_pid);
    CHECK(chmod("exec-invalid",0700)==0);
    CHECK(execve("exec-invalid",bad_arguments,empty_environment)==-1 && errno==ENOEXEC);
    CHECK(unlink("exec-invalid")==0);
    CHECK((fcntl(drop,F_GETFD)&FD_CLOEXEC)!=0);
    char keep_text[24],drop_text[24];
    decimal_string((unsigned long)keep,keep_text);decimal_string((unsigned long)drop,drop_text);
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        char same_pid[24];decimal_string((unsigned long)getpid(),same_pid);
        char *arguments[]={"exec-child","hello",keep_text,drop_text,working_directory,same_pid,NULL};
        char *environment[]={"KAMOME_TEST=yes",NULL};
        execve("/bin/exec-child",arguments,environment);
        _exit(126);
    }
    expect_exit(child,37);
    CHECK(close(keep)==0 && close(drop)==0);
    CHECK(unlink("exec-keep")==0 && unlink("exec-drop")==0);
    print_line("PASS POSIX execve image replacement, argv, envp, CLOEXEC");
}

static void vector_pipe_semantics(void) {
    unsigned char fill[4096],received[4096];
    memset(fill,'P',sizeof(fill));
    struct iovec output[2]={{"ABC",3},{"DEFGH",5}};
    int pipefd[2];
    CHECK(pipe2(pipefd,O_NONBLOCK)==0);
    CHECK(write(pipefd[1],fill,4092)==4092);
    // Only four bytes remain. This entire eight-byte write is <= PIPE_BUF:
    // none of the first vector may escape if the full aggregate cannot fit.
    CHECK(writev(pipefd[1],output,2)==-1 && errno==EAGAIN);
    CHECK(read(pipefd[0],received,sizeof(received))==4092 && !memcmp(received,fill,4092));
    CHECK(read(pipefd[0],received,1)==-1 && errno==EAGAIN);
    CHECK(close(pipefd[0])==0 && close(pipefd[1])==0);

    int reply[2];
    CHECK(pipe(pipefd)==0 && pipe(reply)==0);
    CHECK(write(pipefd[1],fill,sizeof(fill))==(ssize_t)sizeof(fill));
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(pipefd[1])==0 && close(reply[0])==0);
        struct timespec delay={0,20000000};
        CHECK(nanosleep(&delay,NULL)==0);
        CHECK(read(pipefd[0],received,sizeof(received))==(ssize_t)sizeof(received));
        CHECK(!memcmp(received,fill,sizeof(fill)));
        char first[3],second[5];
        struct iovec input[2]={{first,sizeof(first)},{second,sizeof(second)}};
        CHECK(readv(pipefd[0],input,2)==8);
        CHECK(!memcmp(first,"ABC",3) && !memcmp(second,"DEFGH",5));
        CHECK(close(pipefd[0])==0 && nanosleep(&delay,NULL)==0);
        CHECK(writev(reply[1],output,2)==8 && close(reply[1])==0);
        _exit(41);
    }
    CHECK(close(pipefd[0])==0 && close(reply[1])==0);
    CHECK(writev(pipefd[1],output,2)==8 && close(pipefd[1])==0);
    char first[3],second[5];
    struct iovec input[2]={{first,sizeof(first)},{second,sizeof(second)}};
    CHECK(readv(reply[0],input,2)==8);
    CHECK(!memcmp(first,"ABC",3) && !memcmp(second,"DEFGH",5));
    CHECK(read(reply[0],received,1)==0 && close(reply[0])==0);
    expect_exit(child,41);

    CHECK(pipe(pipefd)==0 && close(pipefd[0])==0);
    child=fork();CHECK(child>=0);
    if(child==0) { writev(pipefd[1],output,2);_exit(99); }
    CHECK(close(pipefd[1])==0);
    int status=-1;
    CHECK(waitpid(child,&status,0)==child && WIFSIGNALED(status) && WTERMSIG(status)==SIGPIPE);
    print_line("PASS POSIX vector pipe atomicity, blocking I/O, default SIGPIPE");
}

static void fault_child(const char *mode) {
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        char *arguments[]={"fault-test",(char *)mode,NULL};
        char *environment[]={NULL};
        execve("/bin/fault-test",arguments,environment);
        _exit(126);
    }
    int status=-1;
    CHECK(waitpid(child,&status,0)==child && WIFSIGNALED(status) && WTERMSIG(status)==SIGSEGV);
}

static void virtual_memory(void) {
    unsigned char *mapping=mmap(NULL,8192,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(mapping!=MAP_FAILED && !((uintptr_t)mapping&4095));
    CHECK(mapping[0]==0 && mapping[4096]==0);
    mapping[0]=0x5a;mapping[4096]=0xa5;
    pid_t child=fork();CHECK(child>=0);
    if(child==0) { CHECK(mapping[0]==0x5a);mapping[0]=0x33;_exit(0); }
    expect_exit(child,0);
    CHECK(mapping[0]==0x5a);
    CHECK(mprotect(mapping,4096,PROT_READ)==0 && mapping[0]==0x5a);
    child=fork();CHECK(child>=0);
    if(child==0) { *(volatile unsigned char *)mapping=0x44;_exit(99); }
    int status=-1;
    CHECK(waitpid(child,&status,0)==child && WIFSIGNALED(status) && WTERMSIG(status)==SIGSEGV);
    CHECK(mprotect(mapping,4096,PROT_READ|PROT_WRITE)==0);
    mapping[0]=0x6b;
    CHECK(mprotect(mapping,4096,PROT_READ|PROT_WRITE|PROT_EXEC)==-1 && (errno==EPERM || errno==EACCES || errno==EINVAL));
    CHECK(mprotect(mapping+4096,4096,PROT_NONE)==0);
    CHECK(write(1,mapping+4090,12)==-1 && errno==EFAULT);
    CHECK(write(1,(const void *)0x40080000UL,8)==-1 && errno==EFAULT);
    CHECK(write(1,(const void *)0x108010000UL,8)==-1 && errno==EFAULT);
    struct stat file_status;
    CHECK(stat((const char *)0x40080000UL,&file_status)==-1 && errno==EFAULT);
    CHECK(munmap(mapping,8192)==0);
    CHECK(write(1,mapping,1)==-1 && errno==EFAULT);

    void *old=sbrk(0);
    CHECK(old!=(void *)-1);
    CHECK(sbrk(4096)==old);
    *(volatile unsigned char *)old=0x21;
    CHECK(*(volatile unsigned char *)old==0x21 && brk(old)==0);

    // Exhaust the real page pool, irrespective of the configured RAM size.
    // Failed eager mappings must roll back while every older map stays intact.
    // Protect only this intentional exhaustion probe from OOM victim selection;
    // the actual per-task setting is read back and restored after all unmaps.
    int oom=open("/proc/self/oom_score_adj",O_RDWR|O_CLOEXEC);
    CHECK(oom>=0);
    char saved_adjustment[16],actual_adjustment[16];
    ssize_t saved_length=pread(oom,saved_adjustment,sizeof saved_adjustment,0);
    CHECK(saved_length>0 && saved_length<(ssize_t)sizeof saved_adjustment);
    CHECK(write(oom,"-1000",5)==5);
    CHECK(pread(oom,actual_adjustment,sizeof actual_adjustment,0)==6 && !memcmp(actual_adjustment,"-1000\n",6));
    const size_t large_bytes=16*1024*1024;
    unsigned char *large[64];
    const size_t large_limit=sizeof large/sizeof large[0];
    size_t allocated=0;
    while(allocated<large_limit) {
        unsigned char *next=mmap(NULL,large_bytes,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|0x8000,-1,0);
        if(next==MAP_FAILED) { CHECK(errno==ENOMEM);break; }
        CHECK(next[0]==0 && next[large_bytes-1]==0);
        next[0]=0x71;next[large_bytes-1]=0x93;
        large[allocated++]=next;
    }
    CHECK(allocated>32 && allocated<large_limit);
    for(size_t i=0;i<allocated;i++) {
        CHECK(large[i][0]==0x71 && large[i][large_bytes-1]==0x93);
        CHECK(munmap(large[i],large_bytes)==0);
    }
    unsigned char *reused=mmap(NULL,4096,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(reused!=MAP_FAILED && reused[0]==0 && reused[4095]==0);
    reused[0]=0xab;
    CHECK(munmap(reused,4096)==0);
    CHECK(write(oom,saved_adjustment,(size_t)saved_length)==saved_length);
    CHECK(pread(oom,actual_adjustment,sizeof actual_adjustment,0)==saved_length && !memcmp(actual_adjustment,saved_adjustment,(size_t)saved_length));
    CHECK(close(oom)==0);
    print_line("PASS MMU per-process OOM protection and original adjustment restoration");
    print_line("PASS MMU page pool exhaustion, atomic rollback, zeroed reuse");
    fault_child("kernel");
    fault_child("unmapped");
    fault_child("writecode");
    fault_child("execute-data");
    print_line("PASS MMU private mappings, protection, W^X, EFAULT, fault containment");
}

static void terminate_child(void) {
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        volatile uint64_t work=1;
        for(;;)work=work*1664525+1013904223;
    }
    struct timespec delay={0,20000000};
    CHECK(nanosleep(&delay,NULL)==0 && kill(child,0)==0 && kill(child,SIGTERM)==0);
    int status=-1;
    CHECK(waitpid(child,&status,0)==child && WIFSIGNALED(status) && WTERMSIG(status)==SIGTERM);
    CHECK(kill(child,0)==-1 && errno==ESRCH);
    print_line("PASS POSIX default signal termination and preemptive user process");
}

static void record_locks(void) {
    int fd = open("record-locks", O_CREAT | O_EXCL | O_RDWR, 0600u);
    CHECK(fd >= 0 && write(fd, "0123456789abcdef0123456789abcdef", 32) == 32);
    struct flock lock = {F_WRLCK, SEEK_SET, 0, 16, 0};
    CHECK(fcntl(fd, F_SETLK, &lock) == 0);
    lock = (struct flock){F_UNLCK, SEEK_SET, 4, 4, 0};
    CHECK(fcntl(fd, F_SETLK, &lock) == 0);
    lock = (struct flock){F_RDLCK, SEEK_END, -16, -8, 0};
    CHECK(fcntl(fd, F_SETLK, &lock) == 0);

    int ready[2];
    CHECK(pipe(ready) == 0);
    int duplicate = dup(fd);
    CHECK(duplicate >= 0);
    pid_t owner = getpid();
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        // A forked child shares the description, but does not own the lock.
        CHECK(close(duplicate) == 0 && close(ready[0]) == 0);
        lock = (struct flock){F_WRLCK, SEEK_SET, 0, 1, 0};
        CHECK(fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type == F_WRLCK && lock.l_pid == owner);
        CHECK(lock.l_start == 0 && lock.l_len == 4 && lock.l_whence == SEEK_SET);
        lock = (struct flock){F_WRLCK, SEEK_SET, 4, 4, 0};
        CHECK(fcntl(fd, F_SETLK, &lock) == 0);
        lock = (struct flock){F_RDLCK, SEEK_SET, 8, 8, 0};
        CHECK(fcntl(fd, F_SETLK, &lock) == 0);
        lock.l_type = F_WRLCK;
        CHECK(fcntl(fd, F_GETLK, &lock) == 0 && lock.l_type == F_RDLCK && lock.l_pid == owner);
        CHECK(lock.l_start == 8 && lock.l_len == 8);
        lock = (struct flock){F_WRLCK, SEEK_SET, 0, 1, 0};
        CHECK(fcntl(fd, F_SETLK, &lock) == -1 && errno == EAGAIN);
        CHECK(write(ready[1], "r", 1) == 1);
        CHECK(fcntl(fd, F_SETLKW, &lock) == 0);
        _exit(0);
    }

    CHECK(close(ready[1]) == 0);
    char state;
    CHECK(read(ready[0], &state, 1) == 1 && state == 'r');
    int status = -1;
    CHECK(waitpid(child, &status, WNOHANG) == 0);
    CHECK(close(duplicate) == 0);
    expect_exit(child, 0);
    lock = (struct flock){F_WRLCK, SEEK_SET, 0, 0, 0};
    CHECK(fcntl(fd, F_SETLK, &lock) == 0);
    CHECK(fcntl(fd, F_SETLK, (struct flock *)1) == -1 && errno == EFAULT);
    CHECK(close(ready[0]) == 0 && close(fd) == 0 && unlink("record-locks") == 0);
    print_line("PASS POSIX byte-range locks, fork ownership, blocking, close and exit release");
}

static void record_lock_deadlock(void) {
    int fd = open("record-deadlock", O_CREAT | O_EXCL | O_RDWR, 0600u);
    CHECK(fd >= 0);
    struct flock lock = {F_WRLCK, SEEK_SET, 0, 1, 0};
    CHECK(fcntl(fd, F_SETLK, &lock) == 0);
    int ready[2];
    CHECK(pipe(ready) == 0);
    pid_t child = fork();
    CHECK(child >= 0);
    if (child == 0) {
        lock.l_start = 1;
        CHECK(fcntl(fd, F_SETLK, &lock) == 0);
        CHECK(write(ready[1], "r", 1) == 1);
        lock.l_start = 0;
        int result = fcntl(fd, F_SETLKW, &lock);
        CHECK(result == 0 || (result == -1 && errno == EDEADLK));
        _exit(result == 0 ? 0 : 35);
    }
    char state;
    CHECK(close(ready[1]) == 0 && read(ready[0], &state, 1) == 1 && state == 'r');
    lock.l_start = 1;
    int result = fcntl(fd, F_SETLKW, &lock);
    CHECK(result == 0 || (result == -1 && errno == EDEADLK));
    CHECK(close(fd) == 0);
    expect_exit(child, result == 0 ? 35 : 0);
    CHECK(close(ready[0]) == 0 && unlink("record-deadlock") == 0);
    print_line("PASS POSIX blocking record lock deadlock detection");
}

int main(int argc,char **argv,char **envp) {
    (void)argv;(void)envp;
    CHECK(argc>=1);
    CHECK(thread_pointer()==0);
    set_thread_pointer(PARENT_THREAD_POINTER);
    print_line("Kamome EL0 POSIX test program");
    identity_and_clock();
    scheduling_and_cpu_clocks();
    posix_timers();
    directories_and_files();
    record_locks();
    record_lock_deadlock();
    fork_and_pipe();
    vector_pipe_semantics();
    execute_program();
    virtual_memory();
    terminate_child();
    CHECK(thread_pointer()==PARENT_THREAD_POINTER);
    print_line("PASS MMU thread pointer fork inheritance, switch isolation, exec reset");
    CHECK(chdir("/")==0 && rmdir(working_directory)==0);
    print_line("POSIX TESTS PASSED");
    return 0;
}
