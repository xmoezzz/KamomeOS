#define _GNU_SOURCE 1
#include <errno.h>
#include <fcntl.h>
#include <linux/futex.h>
#include <pthread.h>
#include <semaphore.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/sysinfo.h>
#include <sys/wait.h>
#include <time.h>
#include <ucontext.h>
#include <unistd.h>

#ifndef F_SEAL_FUTURE_WRITE
#define F_SEAL_FUTURE_WRITE 16
#endif
#define PAGE 4096UL
#define LIMIT (16UL*1024*1024)
static volatile sig_atomic_t bus_count;
static volatile uintptr_t expected_address;
static void fail(const char *what,int line) {
    fprintf(stderr,"MMAP FAIL line=%d errno=%d: %s\n",line,errno,what);_exit(1);
}
#define CHECK(x) do { if(!(x))fail(#x,__LINE__); } while(0)
static void wait_child(pid_t pid,int signal) {
    int status=0;CHECK(waitpid(pid,&status,0)==pid);
    if(signal && (!WIFSIGNALED(status) || WTERMSIG(status)!=signal))
        fprintf(stderr,"MMAP CHILD pid=%ld expected_signal=%d actual_wait_status=%d\n",(long)pid,signal,status);
    if(signal)CHECK(WIFSIGNALED(status) && WTERMSIG(status)==signal);
    else CHECK(WIFEXITED(status) && WEXITSTATUS(status)==0);
}
static void bus_handler(int signal,siginfo_t *information,void *context) {
    CHECK(signal==SIGBUS && information->si_code==BUS_ADRERR && (uintptr_t)information->si_addr==expected_address);
    ucontext_t *uc=context;CHECK(uc->uc_mcontext.fault_address==expected_address);
    uc->uc_mcontext.pc+=4;bus_count++;
}
static void expect_bus(void *address) {
    expected_address=(uintptr_t)address;sig_atomic_t previous=bus_count;
    __asm__ volatile("ldrb wzr,[%0]"::"r"(address):"memory");
    CHECK(bus_count==previous+1);
}
static int memfd(const char *name,unsigned flags) { return (int)syscall(SYS_memfd_create,name,flags); }
static int seals(int fd,unsigned value) { return fcntl(fd,F_ADD_SEALS,value); }
static void send_fd(int socket,int fd) {
    union { struct cmsghdr align; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } control={0};
    char byte='f';struct iovec iov={&byte,1};
    struct msghdr message={.msg_iov=&iov,.msg_iovlen=1,.msg_control=control.bytes,.msg_controllen=sizeof control.bytes};
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);
    header->cmsg_level=SOL_SOCKET;header->cmsg_type=SCM_RIGHTS;header->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header),&fd,sizeof fd);CHECK(sendmsg(socket,&message,0)==1);
}
static int receive_fd(int socket) {
    union { struct cmsghdr align; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } control={0};
    char byte=0;struct iovec iov={&byte,1};
    struct msghdr message={.msg_iov=&iov,.msg_iovlen=1,.msg_control=control.bytes,.msg_controllen=sizeof control.bytes};
    CHECK(recvmsg(socket,&message,MSG_CMSG_CLOEXEC)==1 && byte=='f');
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);
    CHECK(header && header->cmsg_level==SOL_SOCKET && header->cmsg_type==SCM_RIGHTS && header->cmsg_len==CMSG_LEN(sizeof(int)));
    int fd=-1;memcpy(&fd,CMSG_DATA(header),sizeof fd);return fd;
}
static sem_t waiter_ready;
static int *wait_address;
static int wait_private;
static void *futex_waiter(void *unused) {
    (void)unused;CHECK(sem_post(&waiter_ready)==0);
    struct timespec timeout={1,0};
    CHECK(syscall(SYS_futex,wait_address,FUTEX_WAIT|(wait_private?FUTEX_PRIVATE_FLAG:0),0,&timeout,0,0)==0);
    return 0;
}
static void alias_futex(int *first,int *alias,int private) {
    wait_address=first;wait_private=private;
    pthread_t worker;CHECK(pthread_create(&worker,0,futex_waiter,0)==0);
    CHECK(sem_wait(&waiter_ready)==0 && usleep(10000)==0);
    long result=syscall(SYS_futex,alias,FUTEX_WAKE|(private?FUTEX_PRIVATE_FLAG:0),1,0,0,0);
    CHECK(result==(private?0:1));
    if(private)CHECK(syscall(SYS_futex,first,FUTEX_WAKE|FUTEX_PRIVATE_FLAG,1,0,0,0)==1);
    CHECK(pthread_join(worker,0)==0);
}
static unsigned char large_shared_pattern(size_t offset) {
    return (unsigned char)(1+(offset/PAGE)%127);
}

static unsigned char remap_pattern(size_t offset) {
    return (unsigned char)(1+(offset*17+offset/PAGE)%251);
}
static void remap_guards(unsigned char *span) {
    for(size_t at=0;at<PAGE;at++)CHECK(span[at]==0x6b);
    for(size_t at=3*PAGE;at<8*PAGE;at++)CHECK(span[at]==0x6b);
}
static void remap_shared_file(int fd,off_t file_offset,const char *unlinked_path) {
    // Both byte lengths are deliberately unaligned, as wl_shm pool sizes may
    // be. The old complete VMA occupies two pages; the enlarged VMA needs five.
    const size_t old_size=PAGE+123,new_size=4*PAGE+77,backing_size=6*PAGE;
    CHECK(ftruncate(fd,file_offset+(off_t)backing_size)==0);
    unsigned char *alias=mmap(0,backing_size,PROT_READ|PROT_WRITE,MAP_SHARED,fd,file_offset);
    CHECK(alias!=MAP_FAILED);
    for(size_t at=0;at<backing_size;at++)alias[at]=remap_pattern(at);
    for(size_t page=0;page<6;page++) {
        unsigned char byte=0;const size_t at=page*PAGE+31;
        CHECK(pread(fd,&byte,1,file_offset+(off_t)at)==1 && byte==remap_pattern(at));
    }
    unsigned char *span=mmap(0,8*PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(span!=MAP_FAILED);memset(span,0x6b,8*PAGE);
    unsigned char *original=mmap(span+PAGE,old_size,PROT_READ|PROT_WRITE,
                                  MAP_SHARED|MAP_FIXED,fd,file_offset);
    CHECK(original==span+PAGE && memcmp(original,alias,2*PAGE)==0);
    unsigned char *private=mmap(0,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE,fd,file_offset);
    CHECK(private!=MAP_FAILED);private[0]=0x5b;
    errno=0;CHECK(mremap(private,PAGE,2*PAGE,MREMAP_MAYMOVE)==MAP_FAILED && errno==EOPNOTSUPP);
    CHECK(private[0]==0x5b && alias[0]==remap_pattern(0) && munmap(private,PAGE)==0);
    if(unlinked_path)CHECK(unlink(unlinked_path)==0);
    CHECK(close(fd)==0);

    // An adjacent live private mapping makes growth at the old address
    // impossible. Failure must not consume the source, its lease or blocker.
    CHECK(mremap(original,old_size,old_size,0)==original);
    errno=0;CHECK(mremap(original,old_size,new_size,0)==MAP_FAILED && errno==ENOMEM);
    errno=0;CHECK(mremap(original,old_size,0,0)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mremap(original+1,old_size,new_size,MREMAP_MAYMOVE)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mremap(original,old_size,new_size,8)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mremap(original+PAGE,PAGE,2*PAGE,MREMAP_MAYMOVE)==MAP_FAILED && errno==EOPNOTSUPP);
    errno=0;CHECK(mremap(original,0,new_size,MREMAP_MAYMOVE)==MAP_FAILED && errno==EOPNOTSUPP);
    errno=0;CHECK(mremap(original,old_size,old_size,MREMAP_MAYMOVE|MREMAP_FIXED,span+5*PAGE)
                   ==MAP_FAILED && errno==EOPNOTSUPP);
    // Linux MREMAP_DONTUNMAP is bit 2. It remains explicitly unsupported;
    // the numeric constant also works with older installed musl headers.
    errno=0;CHECK(mremap(original,old_size,old_size,MREMAP_MAYMOVE|4)==MAP_FAILED && errno==EOPNOTSUPP);
    CHECK(memcmp(original,alias,2*PAGE)==0);remap_guards(span);

    unsigned char *moved=mremap(original,old_size,new_size,MREMAP_MAYMOVE);
    CHECK(moved!=MAP_FAILED && moved!=original && memcmp(moved,alias,5*PAGE)==0);
    remap_guards(span);
    unsigned char resident[5]={0};errno=0;
    CHECK(mincore(original,2*PAGE,resident)==-1 && errno==ENOMEM);
    unsigned char *replacement=mmap(original,2*PAGE,PROT_READ|PROT_WRITE,
                                     MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0);
    CHECK(replacement==original);memset(replacement,0xe7,2*PAGE);
    CHECK(moved[0]==remap_pattern(0) && alias[0]==remap_pattern(0));
    moved[0]=0x2d;alias[PAGE+29]=0x3e;
    CHECK(alias[0]==0x2d && moved[PAGE+29]==0x3e);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(moved[0]==0x2d && moved[PAGE+29]==0x3e);
        moved[4*PAGE+71]=0x4f;_exit(0);
    }
    wait_child(child,0);
    CHECK(moved[4*PAGE+71]==0x4f && alias[4*PAGE+71]==0x4f);
    CHECK(munmap(alias,backing_size)==0);

    // The moved mapping is now the only remaining owner of this unlinked,
    // closed file. Shrinking releases its tail; regrowth must retain the file
    // identity and expose the same backing bytes, not anonymous zero copies.
    const size_t small_size=PAGE+17;
    CHECK(mremap(moved,new_size,small_size,0)==moved);
    CHECK(moved[0]==0x2d && moved[PAGE+29]==0x3e);
    errno=0;CHECK(mincore(moved+2*PAGE,3*PAGE,resident)==-1 && errno==ENOMEM);
    unsigned char *tail=mmap(moved+2*PAGE,3*PAGE,PROT_READ|PROT_WRITE,
                              MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0);
    CHECK(tail==moved+2*PAGE);memset(tail,0xa4,3*PAGE);
    CHECK(moved[0]==0x2d && moved[PAGE+29]==0x3e && munmap(tail,3*PAGE)==0);
    CHECK(mremap(moved,small_size,new_size,0)==moved);
    CHECK(moved[0]==0x2d && moved[PAGE+29]==0x3e && moved[4*PAGE+71]==0x4f);
    for(size_t at=0;at<5*PAGE;at++) {
        unsigned char expected=remap_pattern(at);
        if(at==0)expected=0x2d;
        if(at==PAGE+29)expected=0x3e;
        if(at==4*PAGE+71)expected=0x4f;
        CHECK(moved[at]==expected);
    }
    CHECK(replacement[0]==0xe7 && replacement[2*PAGE-1]==0xe7);remap_guards(span);
    CHECK(munmap(moved,5*PAGE)==0 && munmap(span,8*PAGE)==0);
}
static void shared_file_remapping(void) {
    int fd=memfd("mremap-closed",MFD_CLOEXEC|MFD_ALLOW_SEALING);CHECK(fd>=0);
    remap_shared_file(fd,0,0);
    char path[80];int size=snprintf(path,sizeof path,"/tmp/kamome-mremap-%ld",(long)getpid());
    CHECK(size>0 && (size_t)size<sizeof path);
    fd=open(path,O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);CHECK(fd>=0);
    remap_shared_file(fd,(off_t)PAGE,path);
    for(int shared=0;shared<2;shared++) {
        unsigned char *mapping=mmap(0,PAGE,PROT_READ|PROT_WRITE,
                                     (shared?MAP_SHARED:MAP_PRIVATE)|MAP_ANONYMOUS,-1,0);
        CHECK(mapping!=MAP_FAILED);mapping[0]=0x73;mapping[PAGE-1]=0x84;
        errno=0;CHECK(mremap(mapping,PAGE,2*PAGE,MREMAP_MAYMOVE)==MAP_FAILED && errno==EOPNOTSUPP);
        CHECK(mapping[0]==0x73 && mapping[PAGE-1]==0x84 && munmap(mapping,PAGE)==0);
    }
    puts("PASS MMAP mremap shared memfd and regular files, blocked growth and real movement, closed-FD aliases, fork, shrink/regrowth and atomic unsupported failures");
}

// The observer and faulting process exchange only lock-free, shared memory
// until the observer has actually seen an incomplete fault loop. In particular,
// the loop below has no clock_gettime, syscall, sleep, yield or blocking helper.
enum { DEMAND_FAULT_PAGES=16384, DEMAND_OBSERVER_MINIMUM=64 };
struct demand_fault_state {
    uint32_t observer_ready,phase,progress,observer_progress;
};
_Static_assert(__atomic_always_lock_free(sizeof(uint32_t),0),"fault handshake must not call a lock helper");
static _Thread_local volatile uint64_t demand_tls_cookie;
static struct demand_fault_state *demand_signal_state;
static volatile sig_atomic_t demand_signal_count,demand_signal_error;
static volatile sig_atomic_t demand_signal_progress;
static uintptr_t demand_expected_tls;
static pid_t demand_expected_sender;
static const uint64_t demand_parent_cookie=UINT64_C(0x4b414d4f4d453031);
static const uint64_t demand_observer_cookie=UINT64_C(0x4b414d4f4d453032);

static inline uintptr_t demand_tls_register(void) {
    uintptr_t value;
    __asm__ volatile("mrs %0,tpidr_el0":"=r"(value));
    return value;
}
static void demand_signal_handler(int signal,siginfo_t *information,void *context) {
    (void)context;
    const uint32_t phase=__atomic_load_n(&demand_signal_state->phase,__ATOMIC_ACQUIRE);
    const uint32_t progress=__atomic_load_n(&demand_signal_state->progress,__ATOMIC_ACQUIRE);
    if(signal!=SIGUSR1 || information->si_pid!=demand_expected_sender ||
       phase!=1 || progress<DEMAND_OBSERVER_MINIMUM || progress>=DEMAND_FAULT_PAGES ||
       demand_tls_register()!=demand_expected_tls || demand_tls_cookie!=demand_parent_cookie)
        demand_signal_error=1;
    demand_signal_progress=(sig_atomic_t)progress;
    demand_signal_count++;
}
static void demand_fault_preemption(void) {
    const size_t length=(size_t)DEMAND_FAULT_PAGES*PAGE;
    struct demand_fault_state *state=mmap(0,PAGE,PROT_READ|PROT_WRITE,
                                          MAP_SHARED|MAP_ANONYMOUS,-1,0);
    unsigned char *memory=mmap(0,length,PROT_READ|PROT_WRITE,
                               MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(state!=MAP_FAILED && memory!=MAP_FAILED);
    // Do not touch memory before fork: every first page access in the measured
    // loop must take a real anonymous demand fault, not a populated mapping.
    memset(state,0,sizeof *state);
    demand_signal_state=state;demand_signal_count=0;demand_signal_error=0;demand_signal_progress=0;
    demand_tls_cookie=demand_parent_cookie;demand_expected_tls=demand_tls_register();
    struct sigaction action={0},old_action;
    action.sa_sigaction=demand_signal_handler;action.sa_flags=SA_SIGINFO;
    CHECK(sigemptyset(&action.sa_mask)==0 && sigaction(SIGUSR1,&action,&old_action)==0);
    sigset_t unblocked,old_mask;
    CHECK(sigemptyset(&unblocked)==0 && sigaddset(&unblocked,SIGUSR1)==0);
    CHECK(sigprocmask(SIG_UNBLOCK,&unblocked,&old_mask)==0);
    const pid_t parent=getpid();
    pid_t observer=fork();CHECK(observer>=0);
    if(!observer) {
        demand_tls_cookie=demand_observer_cookie;
        const uintptr_t tls=demand_tls_register();
        __atomic_store_n(&state->observer_ready,1,__ATOMIC_RELEASE);
        uint32_t phase,progress;
        do {
            phase=__atomic_load_n(&state->phase,__ATOMIC_ACQUIRE);
            progress=__atomic_load_n(&state->progress,__ATOMIC_ACQUIRE);
        } while(phase==0 || (phase==1 && progress<DEMAND_OBSERVER_MINIMUM));
        CHECK(phase==1 && progress>=DEMAND_OBSERVER_MINIMUM && progress<DEMAND_FAULT_PAGES);
        CHECK(demand_tls_cookie==demand_observer_cookie && demand_tls_register()==tls);
        __atomic_store_n(&state->observer_progress,progress,__ATOMIC_RELEASE);
        // This is the observer's first syscall after publishing readiness. It
        // must run while the parent is still inside its syscall-free loop.
        CHECK(kill(parent,SIGUSR1)==0);
        CHECK(demand_tls_cookie==demand_observer_cookie && demand_tls_register()==tls);
        _exit(0);
    }
    demand_expected_sender=observer;
    while(!__atomic_load_n(&state->observer_ready,__ATOMIC_ACQUIRE)) {}
    struct rusage before,after;
    CHECK(getrusage(RUSAGE_SELF,&before)==0);
    uint32_t errors=0;
    __atomic_store_n(&state->phase,1,__ATOMIC_RELEASE);
    for(uint32_t page=0;page<DEMAND_FAULT_PAGES;page++) {
        volatile unsigned char *bytes=memory+(size_t)page*PAGE;
        const unsigned char value=(unsigned char)(1+page%127);
        if(bytes[0]!=0 || bytes[PAGE-1]!=0)errors|=1;
        bytes[0]=value;bytes[PAGE-1]=(unsigned char)(value^0x80);
        if(demand_tls_cookie!=demand_parent_cookie || demand_tls_register()!=demand_expected_tls)errors|=2;
        __atomic_store_n(&state->progress,page+1,__ATOMIC_RELEASE);
    }
    __atomic_store_n(&state->phase,2,__ATOMIC_RELEASE);
    CHECK(getrusage(RUSAGE_SELF,&after)==0);
    wait_child(observer,0);
    CHECK(errors==0 && demand_signal_count==1 && demand_signal_error==0);
    CHECK(demand_tls_cookie==demand_parent_cookie && demand_tls_register()==demand_expected_tls);
    const uint32_t observed=__atomic_load_n(&state->observer_progress,__ATOMIC_ACQUIRE);
    CHECK(observed>=DEMAND_OBSERVER_MINIMUM && observed<DEMAND_FAULT_PAGES);
    CHECK(demand_signal_progress>=(sig_atomic_t)observed && demand_signal_progress<DEMAND_FAULT_PAGES);
    CHECK(after.ru_minflt-before.ru_minflt>=DEMAND_FAULT_PAGES);
    CHECK(after.ru_nivcsw>before.ru_nivcsw);
    for(uint32_t page=0;page<DEMAND_FAULT_PAGES;page++) {
        const unsigned char value=(unsigned char)(1+page%127);
        CHECK(memory[(size_t)page*PAGE]==value && memory[(size_t)(page+1)*PAGE-1]==(unsigned char)(value^0x80));
    }
    int status=0;errno=0;CHECK(waitpid(observer,&status,WNOHANG)==-1 && errno==ECHILD);
    CHECK(sigaction(SIGUSR1,&old_action,0)==0 && sigprocmask(SIG_SETMASK,&old_mask,0)==0);
    demand_signal_state=0;
    CHECK(munmap(memory,length)==0 && munmap(state,PAGE)==0);
    printf("MMAP DEMAND_FAULT pages=%u observer_progress=%u signal_progress=%d minor_faults=%ld involuntary_switches=%ld\n",
           (unsigned)DEMAND_FAULT_PAGES,observed,(int)demand_signal_progress,
           after.ru_minflt-before.ru_minflt,after.ru_nivcsw-before.ru_nivcsw);
    puts("PASS MMAP demand faults preserve TLS and data with timer preemption and real signal delivery during a syscall-free loop");
}

static void large_shared_anonymous(void) {
    // This is the actual upstream KSharedDataCache allocation for a 16 MiB
    // payload plus its header/index, not a memfd (whose bound stays 16 MiB).
    const size_t length=16875624, hole=2*PAGE, hole_length=3*PAGE;
    unsigned char zeros[PAGE]={0};
    unsigned char *mapping=mmap(0,length,PROT_READ|PROT_WRITE,MAP_SHARED|MAP_ANONYMOUS,-1,0);
    CHECK(mapping!=MAP_FAILED);
    for(size_t at=0;at<length;at+=PAGE) {
        size_t amount=length-at<PAGE?length-at:PAGE;
        CHECK(memcmp(mapping+at,zeros,amount)==0);
        unsigned char value=large_shared_pattern(at);
        mapping[at]=value;mapping[at+amount-1]=(unsigned char)(value^0x40);
    }
    int to_child[2],to_parent[2];CHECK(pipe(to_child)==0 && pipe(to_parent)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(close(to_child[1])==0 && close(to_parent[0])==0);
        for(size_t at=0;at<length;at+=PAGE) {
            size_t amount=length-at<PAGE?length-at:PAGE;
            unsigned char value=large_shared_pattern(at);
            CHECK(mapping[at]==value && mapping[at+amount-1]==(unsigned char)(value^0x40));
            mapping[at]=(unsigned char)(value^0x80);
        }
        char byte=0;CHECK(write(to_parent[1],"w",1)==1 && read(to_child[0],&byte,1)==1 && byte=='u');
        for(size_t at=0;at<length;at+=PAGE) {
            size_t amount=length-at<PAGE?length-at:PAGE;
            unsigned char value=large_shared_pattern(at);
            CHECK(mapping[at]==(at==0?0x62:(unsigned char)(value^0x80)));
            CHECK(mapping[at+amount-1]==(at+amount==length?0x63:(unsigned char)(value^0x40)));
        }
        // Parent replaced this range after unmapping it. The child still owns
        // the old shared pages, and must not alias the new private mapping.
        mapping[hole]=0x64;
        CHECK(write(to_parent[1],"c",1)==1 && munmap(mapping,length)==0);
        CHECK(close(to_child[0])==0 && close(to_parent[1])==0);_exit(0);
    }
    CHECK(close(to_child[0])==0 && close(to_parent[1])==0);
    char byte=0;CHECK(read(to_parent[0],&byte,1)==1 && byte=='w');
    for(size_t at=0;at<length;at+=PAGE) {
        size_t amount=length-at<PAGE?length-at:PAGE;
        unsigned char value=large_shared_pattern(at);
        CHECK(mapping[at]==(unsigned char)(value^0x80) && mapping[at+amount-1]==(unsigned char)(value^0x40));
    }
    CHECK(munmap(mapping+hole,hole_length)==0);
    CHECK(mmap(mapping+hole,hole_length,PROT_READ|PROT_WRITE,
               MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0)==mapping+hole);
    for(size_t at=hole;at<hole+hole_length;at+=PAGE)CHECK(memcmp(mapping+at,zeros,PAGE)==0);
    mapping[hole]=0x65;mapping[0]=0x62;mapping[length-1]=0x63;
    CHECK(write(to_child[1],"u",1)==1 && read(to_parent[0],&byte,1)==1 && byte=='c');
    CHECK(mapping[hole]==0x65 && mapping[0]==0x62 && mapping[length-1]==0x63);
    wait_child(child,0);
    CHECK(close(to_child[1])==0 && close(to_parent[0])==0 && munmap(mapping,length)==0);
    puts("PASS MMAP 16875624-byte shared anonymous zero pages, fork visibility, partial unmap and replacement lifetime");
}
static void privileged_ram_exclusion(void) {
    // These are the first and last pages of the additional privileged RAM
    // block, not user allocations. System calls and the actual EL0 hardware
    // access must both preserve its kernel-only identity mapping.
    const uintptr_t addresses[]={0x80000000UL,0xbffff000UL};
    for(size_t i=0;i<sizeof addresses/sizeof addresses[0];i++) {
        void *address=(void *)addresses[i];
        errno=0;
        CHECK(mmap(address,PAGE,PROT_READ|PROT_WRITE,
                   MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==MAP_FAILED && errno==EINVAL);
        errno=0;CHECK(mprotect(address,PAGE,PROT_READ)==-1 && errno==EINVAL);
        pid_t child=fork();CHECK(child>=0);
        if(!child) {
            volatile unsigned char value=*(volatile unsigned char *)address;
            (void)value;_exit(99);
        }
        wait_child(child,SIGSEGV);
    }
    puts("PASS MMAP expanded privileged RAM rejects fixed mapping, protection changes and real EL0 reads");
}
static void user_cache_sync(void *address,size_t length,uint64_t ctr) {
    // Execute the same architectural operations used by upstream AArch64
    // __clear_cache. These instructions must really work at EL0; a kernel
    // mprotect cache flush cannot substitute for permitting the instructions.
    const uintptr_t data_line=4UL<<((ctr>>16)&15),instruction_line=4UL<<(ctr&15);
    CHECK(data_line<=PAGE && instruction_line<=PAGE);
    const uintptr_t start=(uintptr_t)address,end=start+length;
    for(uintptr_t at=start&~(data_line-1);at<end;at+=data_line)
        __asm__ volatile("dc cvau,%0"::"r"(at):"memory");
    __asm__ volatile("dsb ish":::"memory");
    for(uintptr_t at=start&~(instruction_line-1);at<end;at+=instruction_line)
        __asm__ volatile("ic ivau,%0"::"r"(at):"memory");
    __asm__ volatile("dsb ish\n\tisb":::"memory");
}
static void user_cache_instructions(void) {
    uint64_t ctr=0;
    __asm__ volatile("mrs %0,ctr_el0":"=r"(ctr));
    volatile uint32_t *code=mmap(0,PAGE,PROT_READ|PROT_WRITE,
                                MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(code!=MAP_FAILED);
    // mov w0,#37; ret, then replace it with mov w0,#73; ret. The mapping
    // alternates RW and RX and is never writable and executable together.
    code[0]=0x528004a0;code[1]=0xd65f03c0;
    user_cache_sync((void *)code,8,ctr);
    CHECK(mprotect((void *)code,PAGE,PROT_READ|PROT_EXEC)==0);
    int (*function)(void)=(int (*)(void))(uintptr_t)code;
    CHECK(function()==37);
    CHECK(mprotect((void *)code,PAGE,PROT_READ|PROT_WRITE)==0);
    code[0]=0x52800920;
    user_cache_sync((void *)code,8,ctr);
    CHECK(mprotect((void *)code,PAGE,PROT_READ|PROT_EXEC)==0);
    CHECK(function()==73 && munmap((void *)code,PAGE)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        uint64_t forbidden=0;
        __asm__ volatile("mrs %0,sctlr_el1":"=r"(forbidden));
        (void)forbidden;_exit(99);
    }
    wait_child(child,SIGILL);
    puts("PASS MMAP EL0 CTR cache synchronization and rewritten RX code; EL1 control stays privileged");
}
static void archive_boundary_exclusion(void) {
    // The complete optional archive window is a privileged, read-only,
    // execute-never identity block. Neither endpoint is an EL0 mapping.
    const uintptr_t addresses[]={0xc0000000UL,0xfffff000UL};
    for(size_t i=0;i<sizeof addresses/sizeof addresses[0];i++) {
        void *address=(void *)addresses[i];
        errno=0;
        CHECK(mmap(address,PAGE,PROT_READ|PROT_WRITE,
                   MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==MAP_FAILED && errno==EINVAL);
        errno=0;CHECK(mprotect(address,PAGE,PROT_READ)==-1 && errno==EINVAL);
        pid_t child=fork();CHECK(child>=0);
        if(!child) {
            printf("MMAP ARCHIVE EXPECT_FAULT pid=%ld address=0x%016lx\n",
                   (long)getpid(),(unsigned long)addresses[i]);
            CHECK(fflush(stdout)==0);
            volatile unsigned char value=*(volatile unsigned char *)address;
            (void)value;_exit(99);
        }
        wait_child(child,SIGSEGV);
    }
    puts("PASS MMAP archive window endpoints reject fixed mapping, protection changes and real EL0 reads");
    puts("MMAP ARCHIVE BOUNDARY TESTS PASSED");
}
int main(int argc,char **argv) {
    if(argc==2 && !strcmp(argv[1],"--archive-boundary")) {
        archive_boundary_exclusion();return 0;
    }
    CHECK(argc==1);
    privileged_ram_exclusion();
    user_cache_instructions();
    demand_fault_preemption();
    struct sigaction action={0};action.sa_sigaction=bus_handler;action.sa_flags=SA_SIGINFO;
    CHECK(sigaction(SIGBUS,&action,0)==0);
    int fd=memfd("coherent",MFD_CLOEXEC|MFD_ALLOW_SEALING);CHECK(fd>=0);
    CHECK(fcntl(fd,F_GETFD)==FD_CLOEXEC && fcntl(fd,F_GET_SEALS)==0 && ftruncate(fd,8192)==0);
    unsigned char *shared=mmap(0,8192,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(shared!=MAP_FAILED);
    shared[0]=0x31;char byte=0;CHECK(pread(fd,&byte,1,0)==1 && byte==0x31);
    CHECK(pwrite(fd,"xy",2,4096)==2 && shared[4096]=='x' && shared[4097]=='y');
    unsigned char *private=mmap(0,8192,PROT_READ|PROT_WRITE,MAP_PRIVATE,fd,0);CHECK(private!=MAP_FAILED);
    unsigned char *alias=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,4096);CHECK(alias!=MAP_FAILED);
    pid_t child=fork();CHECK(child>=0);
    if(!child){shared[0]=0x71;private[0]=0x72;alias[2]=0x73;_exit(0);}
    wait_child(child,0);CHECK(shared[0]==0x71 && private[0]==0x31 && shared[4098]==0x73);
    CHECK(pread(fd,&byte,1,0)==1 && byte==0x71 && close(fd)==0);
    CHECK(shared[0]==0x71 && alias[2]==0x73 && munmap(shared,4096)==0);
    alias[3]=0x74;CHECK(shared[4099]==0x74);
    CHECK(munmap(shared+4096,4096)==0 && munmap(alias,4096)==0 && munmap(private,8192)==0);
    puts("PASS MMAP memfd read/write coherence, private isolation, shared fork, partial unmap and last-close lifetime");
    shared_file_remapping();

    unsigned char *anonymous=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED|MAP_ANONYMOUS,-1,0);CHECK(anonymous!=MAP_FAILED);
    anonymous[0]=1;child=fork();CHECK(child>=0);if(!child){anonymous[0]=9;_exit(0);}wait_child(child,0);
    CHECK(anonymous[0]==9 && munmap(anonymous,4096)==0);
    large_shared_anonymous();
    int pair[2],gate[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM,0,pair)==0 && pipe(gate)==0);
    child=fork();CHECK(child>=0);
    if(!child) {
        close(pair[0]);close(gate[1]);char ready=0;CHECK(read(gate[0],&ready,1)==1);close(gate[0]);
        int incoming=receive_fd(pair[1]);CHECK(incoming>=0 && fcntl(incoming,F_GETFD)==FD_CLOEXEC);
        uint32_t *pixels=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,incoming,0);CHECK(pixels!=MAP_FAILED);
        CHECK(close(incoming)==0 && pixels[0]==0xff336699);pixels[1]=0xff112233;
        CHECK(write(pair[1],"a",1)==1 && munmap(pixels,4096)==0 && close(pair[1])==0);_exit(0);
    }
    close(pair[1]);close(gate[0]);fd=memfd("transferred",MFD_ALLOW_SEALING);CHECK(fd>=0 && ftruncate(fd,4096)==0);
    uint32_t *pixels=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(pixels!=MAP_FAILED);pixels[0]=0xff336699;
    send_fd(pair[0],fd);CHECK(close(fd)==0 && write(gate[1],"r",1)==1 && close(gate[1])==0);
    CHECK(read(pair[0],&byte,1)==1 && byte=='a' && pixels[1]==0xff112233);wait_child(child,0);
    CHECK(close(pair[0])==0 && munmap(pixels,4096)==0);
    puts("PASS MMAP anonymous shared fork and SCM_RIGHTS mapping across independent process address spaces");

    fd=memfd("truncate",MFD_ALLOW_SEALING);CHECK(fd>=0);
    shared=mmap(0,12288,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(shared!=MAP_FAILED);expect_bus(shared);
    unsigned char *none=mmap(0,4096,PROT_NONE,MAP_SHARED,fd,0);
    unsigned char *readonly=mmap(0,4096,PROT_READ,MAP_SHARED,fd,0);
    CHECK(none!=MAP_FAILED && readonly!=MAP_FAILED);
    child=fork();CHECK(child>=0);if(!child){volatile unsigned char value=none[0];(void)value;_exit(2);}wait_child(child,SIGSEGV);
    child=fork();CHECK(child>=0);if(!child){readonly[0]=1;_exit(2);}wait_child(child,SIGSEGV);
    expect_bus(readonly);CHECK(munmap(none,4096)==0 && munmap(readonly,4096)==0);
    CHECK(ftruncate(fd,8193)==0);shared[0]='a';shared[4096]='b';shared[8192]='c';shared[9000]=0xcc;
    alias=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,8192);CHECK(alias!=MAP_FAILED);
    CHECK(ftruncate(fd,4097)==0 && shared[0]=='a' && shared[4096]=='b' && shared[4097]==0);
    expect_bus(shared+8192);expect_bus(alias);
    CHECK(mprotect(alias,4096,PROT_READ)==0);expect_bus(alias);
    CHECK(pipe(gate)==0);child=fork();CHECK(child>=0);
    if(!child){close(gate[1]);CHECK(read(gate[0],&byte,1)==1);expect_bus(shared);close(gate[0]);_exit(0);}
    close(gate[0]);CHECK(ftruncate(fd,0)==0 && write(gate[1],"r",1)==1 && close(gate[1])==0);wait_child(child,0);
    expect_bus(shared);CHECK(ftruncate(fd,12288)==0 && shared[0]==0 && shared[4096]==0 && shared[8192]==0 && alias[0]==0);
    CHECK(pwrite(fd,"restored",8,8192)==8 && shared[8192]=='r' && alias[0]=='r');
    CHECK(close(fd)==0 && munmap(shared,12288)==0 && munmap(alias,4096)==0);
    puts("PASS MMAP SIGBUS siginfo/FAR, truncate revocation in every root, tail zeroing and coherent regrowth");

    fd=memfd("no-sealing",0);CHECK(fd>=0 && fcntl(fd,F_GET_SEALS)==F_SEAL_SEAL);
    errno=0;CHECK(seals(fd,F_SEAL_SHRINK)==-1 && errno==EPERM && close(fd)==0);
    fd=memfd("sealed",MFD_ALLOW_SEALING);CHECK(fd>=0 && ftruncate(fd,8192)==0);
    shared=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(shared!=MAP_FAILED);
    errno=0;CHECK(seals(fd,F_SEAL_WRITE)==-1 && errno==EBUSY);
    CHECK(seals(fd,F_SEAL_FUTURE_WRITE)==0);shared[0]='s';
    errno=0;CHECK(pwrite(fd,"x",1,0)==-1 && errno==EPERM);
    errno=0;CHECK(mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0)==MAP_FAILED && errno==EPERM);
    alias=mmap(0,4096,PROT_READ,MAP_SHARED,fd,0);CHECK(alias!=MAP_FAILED && alias[0]=='s');
    errno=0;CHECK(mprotect(alias,4096,PROT_READ|PROT_WRITE)==-1 && errno==EACCES);
    private=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_PRIVATE,fd,0);CHECK(private!=MAP_FAILED);private[0]='p';CHECK(alias[0]=='s');
    CHECK(munmap(shared,4096)==0 && seals(fd,F_SEAL_WRITE)==0);
    CHECK(seals(fd,F_SEAL_SHRINK|F_SEAL_GROW|F_SEAL_SEAL)==0 && fcntl(fd,F_GET_SEALS)==31);
    errno=0;CHECK(ftruncate(fd,4096)==-1 && errno==EPERM);
    errno=0;CHECK(ftruncate(fd,12288)==-1 && errno==EPERM);
    errno=0;CHECK(seals(fd,0)==-1 && errno==EPERM);
    child=fork();CHECK(child>=0);if(!child){alias[0]='!';_exit(2);}wait_child(child,SIGSEGV);
    CHECK(close(fd)==0 && private[0]=='p' && alias[0]=='s' && munmap(private,4096)==0 && munmap(alias,4096)==0);
    puts("PASS MMAP all five seals, future-write grandfathering, private copies and hardware readonly protection");

    fd=memfd("futex",0);CHECK(fd>=0 && ftruncate(fd,4096)==0);
    int *first=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    int *other=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    CHECK(first!=MAP_FAILED && other!=MAP_FAILED && first!=other && sem_init(&waiter_ready,0,0)==0);
    alias_futex(first,other,0);alias_futex(first,other,1);
    for(int mode=0;mode<2;mode++) {
        CHECK(pipe(gate)==0);child=fork();CHECK(child>=0);
        if(!child) {
            close(gate[0]);CHECK(write(gate[1],"r",1)==1);close(gate[1]);
            struct timespec timeout={0,60000000};errno=0;
            long r=syscall(SYS_futex,first,FUTEX_WAIT|(mode?FUTEX_PRIVATE_FLAG:0),0,&timeout,0,0);
            CHECK(mode?(r==-1 && errno==ETIMEDOUT):r==0);_exit(0);
        }
        close(gate[1]);CHECK(read(gate[0],&byte,1)==1 && close(gate[0])==0 && usleep(10000)==0);
        CHECK(syscall(SYS_futex,other,FUTEX_WAKE|(mode?FUTEX_PRIVATE_FLAG:0),1,0,0,0)==(mode?0:1));
        wait_child(child,0);
    }
    CHECK(sem_destroy(&waiter_ready)==0 && close(fd)==0 && munmap(first,4096)==0 && munmap(other,4096)==0);
    puts("PASS MMAP shared futex aliases and FUTEX_PRIVATE virtual-address/address-space isolation");

    // This probe intentionally exhausts physical memory to inspect transaction
    // rollback. Keep this process alive through ENOMEM using the real per-task
    // policy, then restore the original setting after every allocation is freed.
    int oom=open("/proc/self/oom_score_adj",O_RDWR|O_CLOEXEC);CHECK(oom>=0);
    char saved_adjustment[16],actual_adjustment[16];
    ssize_t saved_length=pread(oom,saved_adjustment,sizeof saved_adjustment,0);
    CHECK(saved_length>0 && saved_length<(ssize_t)sizeof saved_adjustment);
    CHECK(write(oom,"-1000",5)==5);
    CHECK(pread(oom,actual_adjustment,sizeof actual_adjustment,0)==6 && memcmp(actual_adjustment,"-1000\n",6)==0);
    fd=memfd("oom-transaction",MFD_ALLOW_SEALING);CHECK(fd>=0 && ftruncate(fd,4096)==0);
    shared=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(shared!=MAP_FAILED);shared[0]=0x5a;
    // Sixty-four 16 MiB chunks cover the actual 1 GiB physical pool. Keeping
    // these as anonymous maps avoids exhausting descriptors before physical RAM.
    void *regions[64];int allocated=0;
    const int region_limit=(int)(sizeof regions/sizeof regions[0]);
    for(;allocated<region_limit;allocated++){regions[allocated]=mmap(0,LIMIT,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_POPULATE,-1,0);if(regions[allocated]==MAP_FAILED)break;}
    CHECK(allocated>32 && allocated<region_limit && errno==ENOMEM);
    errno=0;CHECK(ftruncate(fd,LIMIT)==-1 && errno==ENOMEM);
    struct stat st;CHECK(fstat(fd,&st)==0 && st.st_size==4096 && shared[0]==0x5a);
    // The first populated anonymous region blocks in-place growth. With
    // less than one 16 MiB chunk left in the frame pool, a moved expansion
    // must roll back every prepared alias, backing page and page table.
    CHECK(regions[0]==(void *)(shared+PAGE));
    struct sysinfo remap_before={0},remap_after={0};
    CHECK(sysinfo(&remap_before)==0);
    errno=0;CHECK(mremap(shared,4096,LIMIT,MREMAP_MAYMOVE)==MAP_FAILED && errno==ENOMEM);
    CHECK(sysinfo(&remap_after)==0);
    CHECK(remap_after.mem_unit==remap_before.mem_unit && remap_after.freeram==remap_before.freeram);
    CHECK(fstat(fd,&st)==0 && st.st_size==4096 && shared[0]==0x5a);
    errno=0;CHECK(fork()==-1 && errno==ENOMEM);
    for(int i=0;i<allocated;i++)CHECK(munmap(regions[i],LIMIT)==0);
    CHECK(ftruncate(fd,LIMIT)==0 && shared[0]==0x5a && ftruncate(fd,4096)==0);
    CHECK(close(fd)==0 && munmap(shared,4096)==0);
    CHECK(write(oom,saved_adjustment,(size_t)saved_length)==saved_length);
    CHECK(pread(oom,actual_adjustment,sizeof actual_adjustment,0)==saved_length && memcmp(actual_adjustment,saved_adjustment,(size_t)saved_length)==0);
    CHECK(close(oom)==0);
    puts("PASS MMAP per-process OOM protection and original adjustment restoration");
    puts("PASS MMAP physical OOM rollback for mmap, memfd growth and fork, followed by successful reuse");
    puts("PASS MMAP mremap physical OOM preserves source bytes, file length and exact free-memory accounting");

    errno=0;CHECK(memfd("flags",0x80000000)==-1 && errno==EINVAL);
    char longname[251];memset(longname,'n',250);longname[250]=0;
    errno=0;CHECK(memfd(longname,0)==-1 && errno==EINVAL);
    fd=memfd("bad",MFD_ALLOW_SEALING);CHECK(fd>=0);
    errno=0;CHECK(ftruncate(fd,LIMIT+1)==-1 && errno==EFBIG);
    errno=0;CHECK(seals(fd,32)==-1 && errno==EINVAL);
    errno=0;CHECK(mmap(0,4096,PROT_READ,MAP_SHARED,fd,1)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mmap(0,4096,PROT_READ|PROT_WRITE|PROT_EXEC,MAP_SHARED,fd,0)==MAP_FAILED && errno==EACCES);
    errno=0;CHECK(mmap(0,4096,PROT_READ,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mmap(0,4096,PROT_READ,MAP_PRIVATE|MAP_ANONYMOUS|MAP_HUGETLB,-1,0)==MAP_FAILED && errno==EOPNOTSUPP);
    CHECK(close(fd)==0);fd=open("/dev/null",O_RDONLY);CHECK(fd>=0);
    errno=0;CHECK(mmap(0,4096,PROT_READ,MAP_SHARED,fd,0)==MAP_FAILED && errno==ENODEV && close(fd)==0);
    puts("PASS MMAP unsupported flags, size/offset validation and regular-file rejection");
    puts("MMAP TESTS PASSED");return 0;
}
