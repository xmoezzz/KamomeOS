#include "posix.h"

// Kernel ABI structures, deliberately independent of hosted libc headers.
// The actual musl-linked shell is tested separately by the upstream userland gate.
struct kernel_action { uint64_t handler, flags, restorer, mask; };
struct signal_stack { uint64_t sp; uint32_t flags, padding; uint64_t size; };
struct machine_context {
    uint64_t fault, regs[31], sp, pc, pstate;
    unsigned char reserved[4096] __attribute__((aligned(16)));
};
struct user_context {
    uint64_t flags, link;
    struct signal_stack stack;
    uint64_t mask;
    unsigned char unused[120];
    struct machine_context machine;
};
_Static_assert(sizeof(struct kernel_action)==32,"kernel sigaction size");
_Static_assert(sizeof(struct signal_stack)==24,"kernel stack_t size");
_Static_assert(offsetof(struct user_context,machine)==176,"ucontext machine offset");
_Static_assert(offsetof(struct machine_context,reserved)==288,"FPSIMD context offset");
_Static_assert(sizeof(struct user_context)==4560,"AArch64 ucontext size");

#define SIGUSR1 10
#define SIGUSR2 12
#define SIGCONT 18
#define SIGSTOP 19
#define SA_SIGINFO 4UL
#define SA_RESTORER 0x04000000UL
#define SA_ONSTACK 0x08000000UL
#define SA_RESTART 0x10000000UL
#define SA_NODEFER 0x40000000UL
#define SA_RESETHAND 0x80000000UL
#define WUNTRACED 2
#define WCONTINUED 8

static volatile uint64_t handler_count,nesting,alternate,change_mask,check_mask;
static volatile uint64_t fault_count,realtime_count,child_count;
static volatile uint64_t verify_masks,expected_context_mask,expected_handler_mask;
static volatile int child_pid,child_status,child_code;
static unsigned char alternate_stack[16384] __attribute__((aligned(16)));

static void fail(const char *expression,int line) {
    print("FAIL SIGNAL line=");print_number(line);print(" errno=");print_number(errno);
    print(" check=");print_line(expression);_exit(1);
}
#define CHECK(expression) do{if(!(expression))fail(#expression,__LINE__);}while(0)
static long call(long nr,long a,long b,long c,long d) {return raw_syscall(nr,a,b,c,d,0,0);}
static void action(int signal,uint64_t handler,uint64_t flags,uint64_t restorer) {
    struct kernel_action value={handler,flags,restorer,0};
    CHECK(call(134,signal,(long)&value,0,8)==0);
}
static int wait_child(pid_t child) {
    int status=-1;pid_t result;
    do{result=waitpid(child,&status,0);}while(result<0&&errno==EINTR);
    CHECK(result==child);return status;
}
static void delay_ms(long ms) {
    struct timespec request={ms/1000,(ms%1000)*1000000L},remaining;
    while(nanosleep(&request,&remaining)<0){CHECK(errno==EINTR);request=remaining;}
}

static void handler(int signal,void *information,void *context) {
    struct user_context *uc=context;
    CHECK(signal==SIGUSR1);
    CHECK(*(int *)information==signal&&*(int *)((unsigned char *)information+8)==0);
    CHECK(*(int *)((unsigned char *)information+16)>0);
    CHECK(*(uint32_t *)uc->machine.reserved==0x46508001);
    CHECK(*(uint32_t *)(uc->machine.reserved+4)==528);
    if(verify_masks){
        uint64_t mask=0;
        CHECK(uc->mask==expected_context_mask);
        CHECK(call(135,0,0,(long)&mask,8)==0&&mask==expected_handler_mask);
    }
    if(check_mask)CHECK((uc->machine.pstate&0x80)==0);
    handler_count++;
    if(alternate){
        uint64_t local=0;
        CHECK((uint64_t)&local>=(uint64_t)alternate_stack);
        CHECK((uint64_t)&local<(uint64_t)alternate_stack+sizeof(alternate_stack));
    }
    if(nesting&&handler_count==1)CHECK(kill(getpid(),SIGUSR1)==0);
    if(change_mask)uc->machine.pstate|=0x80;
}
static void fault_handler(int signal,void *information,void *context) {
    struct user_context *uc=context;
    CHECK(signal==SIGSEGV);
    CHECK(*(uint64_t *)((unsigned char *)information+16)==0x40080000UL);
    CHECK(uc->machine.fault==0x40080000UL);
    uc->machine.pc+=4;fault_count++;
}
static void forged_handler(int signal,void *information,void *context) {
    (void)signal;(void)information;
    ((struct user_context *)context)->machine.pstate=0x345;
}
static void corrupt_handler(int signal,void *information,void *context) {
    (void)signal;(void)information;
    *(uint32_t *)((struct user_context *)context)->machine.reserved=0x12345678;
}
static void realtime_handler(int signal,void *information,void *context) {
    (void)context;
    CHECK(signal==35&&*(int *)((unsigned char *)information+8)==-1);
    CHECK(*(uint64_t *)((unsigned char *)information+24)==0x12340000UL+realtime_count);
    realtime_count++;
}
static void child_handler(int signal,void *information,void *context) {
    (void)context;CHECK(signal==SIGCHLD);
    child_pid=*(int *)((unsigned char *)information+16);
    child_status=*(int *)((unsigned char *)information+24);
    child_code=*(int *)((unsigned char *)information+8);
    child_count++;
}
extern void signal_smash_handler(void);
extern void signal_test_restorer(void);
extern long signal_register_probe(long pid);

static void masks_and_handlers(void) {
    uint64_t bit=1UL<<(SIGUSR1-1),zero=0,mask=0;
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO,0);
    CHECK(kill(getpid(),SIGUSR1)==0&&handler_count==1);
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_RESTORER,(uint64_t)signal_test_restorer);
    CHECK(kill(getpid(),SIGUSR1)==0&&handler_count==2);
    print_line("PASS SIGNAL handler, SA_SIGINFO, both restorer paths");
    CHECK(call(135,0,(long)&bit,0,8)==0);
    CHECK(kill(getpid(),SIGUSR1)==0&&handler_count==2);
    CHECK(call(136,(long)&mask,8,0,0)==0&&mask==bit);
    CHECK(call(135,1,(long)&bit,0,8)==0&&handler_count==3);
    uint64_t uncatchable=(1UL<<8)|(1UL<<18);
    CHECK(call(135,0,(long)&uncatchable,0,8)==0);
    CHECK(call(135,0,0,(long)&mask,8)==0&&(mask&uncatchable)==0);
    struct kernel_action ignored={1,0,0,0};
    CHECK(call(134,SIGKILL,(long)&ignored,0,8)==-EINVAL);
    CHECK(call(134,SIGSTOP,(long)&ignored,0,8)==-EINVAL);
    CHECK(call(134,0,0,0,8)==-EINVAL);
    CHECK(call(135,0,0,0,128)==-EINVAL);
    print_line("PASS SIGNAL mask, pending, uncatchable signals, argument checks");
    CHECK(call(135,0,(long)&bit,0,8)==0);
    CHECK(kill(getpid(),SIGUSR1)==0);
    CHECK(call(133,(long)&zero,8,0,0)==-EINTR&&handler_count==4);
    CHECK(call(135,0,0,(long)&mask,8)==0&&mask==bit);
    CHECK(call(135,1,(long)&bit,0,8)==0);
    print_line("PASS SIGNAL sigsuspend atomic mask and restoration");
    handler_count=0;nesting=1;
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_NODEFER,0);
    CHECK(kill(getpid(),SIGUSR1)==0&&handler_count==2);
    nesting=0;
    struct signal_stack ss={(uint64_t)alternate_stack,0,0,sizeof(alternate_stack)};
    CHECK(call(132,(long)&ss,0,0,0)==0);
    alternate=1;action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_ONSTACK,0);
    CHECK(kill(getpid(),SIGUSR1)==0);
    alternate=0;ss.flags=2;CHECK(call(132,(long)&ss,0,0,0)==0);
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_RESETHAND,0);
    CHECK(kill(getpid(),SIGUSR1)==0);
    struct kernel_action old={0,0,0,0};
    CHECK(call(134,SIGUSR1,0,(long)&old,8)==0&&old.handler==0);
    print_line("PASS SIGNAL nesting, alternate stack, SA_RESETHAND");
}

static void realtime_fifo(void) {
    uint64_t bit=1UL<<34;
    action(35,(uint64_t)realtime_handler,SA_SIGINFO,0);
    CHECK(call(135,0,(long)&bit,0,8)==0);
    for(uint64_t i=0;i<3;i++){
        unsigned char information[128] __attribute__((aligned(16)))={0};
        *(int *)(information+8)=-1;
        *(uint64_t *)(information+24)=0x12340000UL+i;
        CHECK(call(138,getpid(),35,(long)information,0)==0);
    }
    CHECK(realtime_count==0);
    CHECK(call(135,1,(long)&bit,0,8)==0&&realtime_count==3);
    print_line("PASS SIGNAL real-time FIFO and sigqueue values");
}

static void preserved_context(void) {
    action(SIGUSR1,(uint64_t)signal_smash_handler,0,0);
    CHECK(signal_register_probe(getpid())==0);
    print_line("PASS SIGNAL full GPR and 128-bit SIMD restoration");
    action(SIGSEGV,(uint64_t)fault_handler,SA_SIGINFO,0);
    __asm__ volatile("ldr xzr,[%0]"::"r"(0x40080000UL):"memory");
    CHECK(fault_count==1);
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO,0);change_mask=1;
    CHECK(kill(getpid(),SIGUSR1)==0);
    change_mask=0;check_mask=1;CHECK(kill(getpid(),SIGUSR1)==0);check_mask=0;
    print_line("PASS SIGNAL fault siginfo, ucontext PC, safe PSTATE");
    for(int which=0;which<3;which++){
        pid_t child=fork();CHECK(child>=0);
        if(child==0){
            if(which<2){
                action(SIGUSR1,which==0?(uint64_t)forged_handler:(uint64_t)corrupt_handler,SA_SIGINFO,0);
                CHECK(kill(getpid(),SIGUSR1)==0);
            }else{
                uint64_t blocked=1UL<<(SIGSEGV-1);
                CHECK(call(135,0,(long)&blocked,0,8)==0);
                __asm__ volatile("ldr xzr,[%0]"::"r"(0x40080000UL):"memory");
            }
            _exit(99);
        }
        int status=wait_child(child);
        CHECK(WIFSIGNALED(status)&&WTERMSIG(status)==SIGSEGV);
    }
    CHECK(kill(getpid(),0)==0);
    print_line("PASS SIGNAL forged frames and blocked faults kill only child");
}

static void interrupted_io(void) {
    pid_t parent=getpid();
    for(int restart=0;restart<2;restart++){
        int pipefd[2];CHECK(pipe(pipefd)==0);
        action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|(restart?SA_RESTART:0),0);
        uint64_t before=handler_count;
        pid_t child=fork();CHECK(child>=0);
        if(child==0){
            CHECK(close(pipefd[0])==0);delay_ms(20);
            CHECK(kill(parent,SIGUSR1)==0);
            if(restart){delay_ms(20);CHECK(write(pipefd[1],"R",1)==1);}
            CHECK(close(pipefd[1])==0);_exit(0);
        }
        CHECK(close(pipefd[1])==0);char byte=0;
        ssize_t result=read(pipefd[0],&byte,1);
        if(restart)CHECK(result==1&&byte=='R');
        else CHECK(result==-1&&errno==EINTR);
        CHECK(handler_count==before+1);CHECK(close(pipefd[0])==0);
        int status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    }
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_RESTART,0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0){delay_ms(20);CHECK(kill(parent,SIGUSR1)==0);_exit(0);}
    struct timespec request={1,0},remaining={0,0};
    CHECK(nanosleep(&request,&remaining)==-1&&errno==EINTR);
    CHECK(remaining.tv_sec==0&&remaining.tv_nsec>0&&remaining.tv_nsec<1000000000L);
    int status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    print_line("PASS SIGNAL blocking read EINTR, SA_RESTART, nanosleep remainder");
}

static long ppoll_mask(struct pollfd *fds,unsigned long count,const struct timespec *timeout,const uint64_t *mask,unsigned long size) {
    return raw_syscall(73,(long)fds,(long)count,(long)timeout,(long)mask,(long)size,0);
}
static uint64_t current_mask(void) {
    uint64_t mask=0;CHECK(call(135,0,0,(long)&mask,8)==0);return mask;
}
static void ppoll_masks(void) {
    uint64_t first=1UL<<(SIGUSR1-1),second=1UL<<(SIGUSR2-1),both=first|second,zero=0;
    action(SIGUSR1,(uint64_t)handler,SA_SIGINFO|SA_RESTART,0);
    CHECK(call(135,2,(long)&both,0,8)==0);
    struct timespec immediate={0,0};
    CHECK(ppoll_mask(NULL,0,&immediate,&zero,8)==0&&current_mask()==both);
    CHECK(ppoll_mask(NULL,0,&immediate,(const uint64_t *)1,8)==-EFAULT&&current_mask()==both);
    CHECK(ppoll_mask(NULL,0,&immediate,&zero,4)==-EINVAL&&current_mask()==both);
    CHECK(ppoll_mask((struct pollfd *)1,1,&immediate,&zero,8)==-EFAULT&&current_mask()==both);

    int pipefd[2];CHECK(pipe(pipefd)==0);CHECK(write(pipefd[1],"P",1)==1);
    uint64_t before=handler_count;CHECK(kill(getpid(),SIGUSR1)==0);
    struct pollfd descriptor={pipefd[0],POLLIN,0};
    CHECK(ppoll_mask(&descriptor,1,NULL,&zero,8)==1&&(descriptor.revents&POLLIN));
    CHECK(current_mask()==both&&handler_count==before);
    uint64_t pending=0;CHECK(call(136,(long)&pending,8,0,0)==0&&(pending&first));
    char byte=0;CHECK(read(pipefd[0],&byte,1)==1&&byte=='P');
    CHECK(close(pipefd[0])==0&&close(pipefd[1])==0);

    expected_context_mask=both;expected_handler_mask=first;verify_masks=1;
    CHECK(ppoll_mask(NULL,0,NULL,&zero,8)==-EINTR);
    CHECK(handler_count==before+1&&current_mask()==both);
    pid_t parent=getpid(),child=fork();CHECK(child>=0);
    if(child==0){delay_ms(20);CHECK(kill(parent,SIGUSR1)==0);_exit(0);}
    before=handler_count;struct timespec long_wait={0,500000000};
    CHECK(ppoll_mask(NULL,0,&long_wait,&zero,8)==-EINTR);
    CHECK(handler_count==before+1&&current_mask()==both);
    int status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);

    // A signal blocked only during ppoll stays pending until normal timeout;
    // then restoring the original mask permits its handler before EL0 resumes.
    CHECK(call(135,2,(long)&second,0,8)==0);
    expected_context_mask=second;expected_handler_mask=both;
    child=fork();CHECK(child>=0);
    if(child==0){delay_ms(20);CHECK(kill(parent,SIGUSR1)==0);_exit(0);}
    before=handler_count;
    struct timespec timeout={0,60000000},start,end;
    CHECK(clock_gettime(CLOCK_MONOTONIC,&start)==0);
    CHECK(ppoll_mask(NULL,0,&timeout,&both,8)==0);
    CHECK(clock_gettime(CLOCK_MONOTONIC,&end)==0);
    CHECK((end.tv_sec-start.tv_sec)*1000000000L+end.tv_nsec-start.tv_nsec>=60000000);
    CHECK(handler_count==before+1&&current_mask()==second);
    status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    verify_masks=0;CHECK(call(135,2,(long)&zero,0,8)==0);
    print_line("PASS SIGNAL ppoll temporary mask, readiness, timeout, EINTR, restore");
}

static void child_and_job_events(void) {
    action(SIGCHLD,(uint64_t)child_handler,SA_SIGINFO|SA_RESTART,0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0){delay_ms(20);_exit(42);}
    int status=wait_child(child);
    CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==42);
    CHECK(child_count>0&&child_pid==child&&child_status==42&&child_code==1);
    action(SIGCHLD,0,0,0);
    child=fork();CHECK(child>=0);
    if(child==0){CHECK(kill(getpid(),SIGSTOP)==0);delay_ms(30);_exit(0);}
    CHECK(waitpid(child,&status,WUNTRACED)==child);
    CHECK((status&255)==127&&((status>>8)&255)==SIGSTOP);
    CHECK(kill(child,SIGCONT)==0);
    CHECK(waitpid(child,&status,WCONTINUED)==child&&status==65535);
    status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    // Exercise cancellation of a stop queued while a pipe read is blocked.
    int ready[2],data[2];CHECK(pipe(ready)==0&&pipe(data)==0);
    child=fork();CHECK(child>=0);
    if(child==0){
        CHECK(close(ready[0])==0&&close(data[1])==0);
        CHECK(write(ready[1],"B",1)==1);char byte=0;
        CHECK(read(data[0],&byte,1)==1&&byte=='Z');
        CHECK(close(ready[1])==0&&close(data[0])==0);_exit(0);
    }
    CHECK(close(ready[1])==0&&close(data[0])==0);char byte=0;
    CHECK(read(ready[0],&byte,1)==1&&byte=='B');
    for(int i=0;i<4;i++){CHECK(kill(child,SIGSTOP)==0);CHECK(kill(child,SIGCONT)==0);}
    CHECK(write(data[1],"Z",1)==1);
    CHECK(close(ready[0])==0&&close(data[1])==0);
    status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==0);
    action(SIGCHLD,1,0,0);
    child=fork();CHECK(child>=0);if(child==0)_exit(0);
    delay_ms(30);CHECK(waitpid(child,&status,0)==-1&&errno==ECHILD);
    action(SIGCHLD,0,0,0);
    print_line("PASS SIGNAL SIGCHLD, stop/continue, wait events, auto-reap");
}

static int exec_state(void) {
    struct kernel_action first={0,0,0,0},second={0,0,0,0};
    uint64_t mask=0,pending=0,bit=1UL<<(SIGUSR1-1);
    CHECK(call(134,SIGUSR1,0,(long)&first,8)==0&&first.handler==0);
    CHECK(call(134,SIGUSR2,0,(long)&second,8)==0&&second.handler==1);
    CHECK(call(135,0,0,(long)&mask,8)==0&&(mask&bit));
    CHECK(call(136,(long)&pending,8,0,0)==0&&(pending&bit));
    struct signal_stack stack={0,0,0,0};
    CHECK(call(132,0,(long)&stack,0,0)==0&&(stack.flags&2));
    action(SIGUSR1,1,0,0);CHECK(call(135,1,(long)&bit,0,8)==0);
    return 77;
}
static void exec_inheritance(void) {
    pid_t child=fork();CHECK(child>=0);
    if(child==0){
        action(SIGUSR1,(uint64_t)handler,SA_SIGINFO,0);action(SIGUSR2,1,0,0);
        uint64_t bit=1UL<<(SIGUSR1-1);CHECK(call(135,0,(long)&bit,0,8)==0);
        CHECK(kill(getpid(),SIGUSR1)==0);
        struct signal_stack stack={(uint64_t)alternate_stack,0,0,sizeof(alternate_stack)};
        CHECK(call(132,(long)&stack,0,0,0)==0);
        char *args[]={(char *)"/bin/signal-test",(char *)"--exec-state",NULL};
        char *env[]={NULL};execve(args[0],args,env);_exit(99);
    }
    int status=wait_child(child);CHECK(WIFEXITED(status)&&WEXITSTATUS(status)==77);
    print_line("PASS SIGNAL fork isolation and exec dispositions/mask/pending");
}

int main(int argc,char **argv,char **envp) {
    (void)envp;
    if(argc==2&&!strcmp(argv[1],"--exec-state"))return exec_state();
    masks_and_handlers();realtime_fifo();preserved_context();interrupted_io();ppoll_masks();
    child_and_job_events();exec_inheritance();
    print_line("SIGNALTEST PASS");return 0;
}
