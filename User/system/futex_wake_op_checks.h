/* Real syscall regressions for Linux FUTEX_WAKE_OP. Included by the existing
 * process-control guest fixture; also runnable unchanged on a Linux host. */
#include <limits.h>
#include <linux/futex.h>
#include <sched.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <time.h>

static uint32_t fw_encode(unsigned op, int operand, unsigned cmp, int argument) {
    return ((uint32_t)op << 28) | ((uint32_t)cmp << 24)
        | (((uint32_t)operand & 4095) << 12) | ((uint32_t)argument & 4095);
}
static long fw_op(int *first, int *second, int flags, uint32_t count1, uint32_t count2, uint32_t encoded) {
    return syscall(SYS_futex, first, FUTEX_WAKE_OP | flags, count1, (unsigned long)count2, second, encoded);
}
static long fw_wake(int *word, int flags) {
    return syscall(SYS_futex, word, FUTEX_WAKE | flags, INT_MAX, 0, 0, 0);
}
struct fw_waiter { int stage, flags; uint32_t expected; int *target; pthread_t thread; long result; };
static void *fw_worker(void *argument) {
    struct fw_waiter *waiter=argument;
    struct timespec timeout={5,0};
    waiter->result=syscall(SYS_futex,waiter->target,FUTEX_WAIT|waiter->flags,waiter->expected,&timeout,0,0);
    CHECK(waiter->result==0);
    return 0;
}
static void fw_queue(struct fw_waiter *waiter, int *target, int flags, int pending) {
    memset(waiter,0,sizeof(*waiter));waiter->flags=flags;waiter->result=LONG_MIN;
    waiter->target=target;waiter->expected=(uint32_t)*target;
    CHECK(pthread_create(&waiter->thread,0,fw_worker,waiter)==0);
    struct timespec before,now;CHECK(clock_gettime(CLOCK_MONOTONIC,&before)==0);
    for (;;) {
        /* Count the entire group only after all threads really entered WAIT,
         * then return it to the original address. A Linux spurious wake retries
         * that original address, so no waiter can escape to a staging key. */
        long result=syscall(SYS_futex,target,FUTEX_CMP_REQUEUE|flags,0,INT_MAX,&waiter->stage,waiter->expected);
        CHECK(result>=0&&result<=pending);
        long returned=syscall(SYS_futex,&waiter->stage,FUTEX_CMP_REQUEUE|flags,0,INT_MAX,target,0);
        CHECK(returned>=0&&returned<=result);
        if(result==pending)return;
        CHECK(clock_gettime(CLOCK_MONOTONIC,&now)==0&&now.tv_sec-before.tv_sec<3);
        CHECK(sched_yield()==0);
    }
}
static void fw_join(struct fw_waiter *waiter) {
    CHECK(pthread_join(waiter->thread,0)==0&&waiter->result==0);
}
static void fw_expect_error(int expected, int *first, int *second, int flags, uint32_t operation) {
    errno=0;CHECK(fw_op(first,second,flags,1,1,operation)==-1&&errno==expected);
}
static void fw_arithmetic(void) {
    int first=0,word=0;
    struct {unsigned op;uint32_t old;int operand;uint32_t expected;} cases[]={
        {FUTEX_OP_SET,123,-1,0xffffffffu},{FUTEX_OP_SET,123,-2048,0xfffff800u},
        {FUTEX_OP_SET,123,2047,2047},{FUTEX_OP_ADD,1,-2,0xffffffffu},
        {FUTEX_OP_ADD,0x7fffffffu,1,0x80000000u},{FUTEX_OP_ADD,0xffffffffu,1,0},
        {FUTEX_OP_OR,1,-2048,0xfffff801u},{FUTEX_OP_ANDN,0x12345678u,-1,0},
        {FUTEX_OP_XOR,0x12345678u,-1,0xedcba987u},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,0,1},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,31,0x80000000u},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,32,1},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,-1,0x80000000u},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,-2048,1},
        {FUTEX_OP_SET|FUTEX_OP_OPARG_SHIFT,0,2047,0x80000000u},
    };
    for(size_t i=0;i<sizeof(cases)/sizeof(cases[0]);++i){
        word=(int)cases[i].old;
        CHECK(fw_op(&first,&word,FUTEX_PRIVATE_FLAG,0,0,
            fw_encode(cases[i].op,cases[i].operand,FUTEX_OP_CMP_EQ,0))==0);
        CHECK((uint32_t)word==cases[i].expected);
    }
    for(unsigned op=5;op<8;++op){
        word=11;fw_expect_error(ENOSYS,&first,&word,FUTEX_PRIVATE_FLAG,fw_encode(op,1,FUTEX_OP_CMP_EQ,11));CHECK(word==11);
    }
    for(unsigned cmp=6;cmp<16;++cmp){
        word=11;fw_expect_error(ENOSYS,&first,&word,FUTEX_PRIVATE_FLAG,fw_encode(FUTEX_OP_ADD,1,cmp,11));CHECK(word==12);
    }
    word=0;
    CHECK(syscall(SYS_futex,&first,0x100000085UL,1,1,&word,
        0x100000000ULL|fw_encode(FUTEX_OP_SET,7,FUTEX_OP_CMP_EQ,0))==0&&word==7);
    puts("PASS FUTEX WAKE_OP all arithmetic, signed operands, wraparound, shifted operands and invalid-op semantics");
}
static void fw_comparisons(void) {
    int first=0,word=0;
    struct {unsigned cmp;uint32_t old;int argument,expected;} cases[]={
        {FUTEX_OP_CMP_EQ,0xffffffffu,-1,1},{FUTEX_OP_CMP_EQ,0xffffffffu,0,0},
        {FUTEX_OP_CMP_NE,0xffffffffu,-1,0},{FUTEX_OP_CMP_NE,0xffffffffu,0,1},
        {FUTEX_OP_CMP_LT,0x80000000u,-2048,1},{FUTEX_OP_CMP_LT,0x7fffffffu,2047,0},
        {FUTEX_OP_CMP_LE,0xfffff800u,-2048,1},{FUTEX_OP_CMP_LE,1,0,0},
        {FUTEX_OP_CMP_GT,0x7fffffffu,-1,1},{FUTEX_OP_CMP_GT,0,0,0},
        {FUTEX_OP_CMP_GE,0xfffff800u,-2048,1},{FUTEX_OP_CMP_GE,0x80000000u,-2048,0},
    };
    for(size_t i=0;i<sizeof(cases)/sizeof(cases[0]);++i){
        struct fw_waiter waiter;word=(int)cases[i].old;fw_queue(&waiter,&word,FUTEX_PRIVATE_FLAG,1);
        CHECK(fw_op(&first,&word,FUTEX_PRIVATE_FLAG,1,1,
            fw_encode(FUTEX_OP_OR,0,cases[i].cmp,cases[i].argument))==cases[i].expected);
        CHECK((uint32_t)word==cases[i].old);
        long remaining=fw_wake(&word,FUTEX_PRIVATE_FLAG);
        if(remaining!=1-cases[i].expected)fprintf(stderr,"WAKE_OP comparison=%u old=%x cmp=%d remaining=%ld expected=%d\n",
            cases[i].cmp,cases[i].old,cases[i].argument,remaining,1-cases[i].expected);
        CHECK(remaining==1-cases[i].expected);fw_join(&waiter);
    }
    puts("PASS FUTEX WAKE_OP all six signed old-value comparisons and real conditional waiters");
}
static void fw_queues(void) {
    int words[2]={0,1};struct fw_waiter waiters[4];
    for(int i=0;i<4;++i)fw_queue(&waiters[i],&words[i/2],FUTEX_PRIVATE_FLAG,i%2+1);
    CHECK(fw_op(&words[0],&words[1],FUTEX_PRIVATE_FLAG,1,INT_MAX,0x21000000)==3&&words[1]==1);
    CHECK(fw_wake(&words[0],FUTEX_PRIVATE_FLAG)==1&&fw_wake(&words[1],FUTEX_PRIVATE_FLAG)==0);
    for(int i=0;i<4;++i)fw_join(&waiters[i]);
    words[1]=0;
    for(int i=0;i<4;++i)fw_queue(&waiters[i],&words[i/2],FUTEX_PRIVATE_FLAG,i%2+1);
    CHECK(fw_op(&words[0],&words[1],FUTEX_PRIVATE_FLAG,1,INT_MAX,0x21000000)==1&&words[1]==0);
    CHECK(fw_wake(&words[0],FUTEX_PRIVATE_FLAG)==1&&fw_wake(&words[1],FUTEX_PRIVATE_FLAG)==2);
    for(int i=0;i<4;++i)fw_join(&waiters[i]);
    words[0]=0;
    for(int i=0;i<3;++i)fw_queue(&waiters[i],&words[0],FUTEX_PRIVATE_FLAG,i+1);
    long same_key=fw_op(&words[0],&words[0],FUTEX_PRIVATE_FLAG,1,2,
        fw_encode(FUTEX_OP_ADD,1,FUTEX_OP_CMP_EQ,0));
    if(same_key!=3||words[0]!=1)fprintf(stderr,"WAKE_OP same-key result=%ld word=%d errno=%d\n",same_key,words[0],errno);
    CHECK(same_key==3&&words[0]==1);
    CHECK(fw_wake(&words[0],FUTEX_PRIVATE_FLAG)==0);
    for(int i=0;i<3;++i)fw_join(&waiters[i]);
    words[1]=1;
    for(int i=0;i<4;++i)fw_queue(&waiters[i],&words[i/2],FUTEX_PRIVATE_FLAG,i%2+1);
    long zero_result=fw_op(&words[0],&words[1],FUTEX_PRIVATE_FLAG,0,UINT32_MAX,0x21000000);
    long zero_left0=fw_wake(&words[0],FUTEX_PRIVATE_FLAG),zero_left1=fw_wake(&words[1],FUTEX_PRIVATE_FLAG);
    if(zero_result!=2||zero_left0!=1||zero_left1!=1)fprintf(stderr,"WAKE_OP zero/negative result=%ld remaining=%ld,%ld\n",zero_result,zero_left0,zero_left1);
    CHECK(zero_result==2&&zero_left0==1&&zero_left1==1);
    for(int i=0;i<4;++i)fw_join(&waiters[i]);
    for(int i=0;i<2;++i)fw_queue(&waiters[i],&words[i],FUTEX_PRIVATE_FLAG,1);
    fw_expect_error(ENOSYS,&words[0],&words[1],FUTEX_PRIVATE_FLAG,fw_encode(FUTEX_OP_OR,0,15,1));
    long left0=fw_wake(&words[0],FUTEX_PRIVATE_FLAG),left1=fw_wake(&words[1],FUTEX_PRIVATE_FLAG);
    if(words[1]!=1||left0!=1||left1!=1)fprintf(stderr,"WAKE_OP invalid-cmp word=%d first=%ld second=%ld\n",words[1],left0,left1);
    CHECK(words[1]==1&&left0==1&&left1==1);
    for(int i=0;i<2;++i)fw_join(&waiters[i]);
    puts("PASS FUTEX WAKE_OP exact Qt dual-queue profile, bounded counts, same-key deduplication and error no-wake");
}
static void fw_permissions(void) {
    int first=0;const uint32_t encoded=0x21000000;
    int *area=mmap(0,8192,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);CHECK(area!=MAP_FAILED);
    int *word=area+1024;*word=9;
    CHECK(mprotect(area,4096,PROT_NONE)==0);
    CHECK(fw_op(area,word,FUTEX_PRIVATE_FLAG,1,1,encoded)==0&&*word==9);
    CHECK(munmap(area,4096)==0);
    CHECK(fw_op(area,word,FUTEX_PRIVATE_FLAG,1,1,encoded)==0&&*word==9);
    fw_expect_error(EFAULT,area,word,0,encoded);
    fw_expect_error(EINVAL,(int *)((char *)&first+1),word,FUTEX_PRIVATE_FLAG,encoded);
    fw_expect_error(EINVAL,&first,(int *)((char *)word+1),FUTEX_PRIVATE_FLAG,encoded);
    fw_expect_error(EFAULT,&first,area,FUTEX_PRIVATE_FLAG,encoded);
    fw_expect_error(EFAULT,&first,(int *)(UINTPTR_MAX&~(uintptr_t)3),FUTEX_PRIVATE_FLAG,encoded);
    fw_expect_error(ENOSYS,(int *)1,(int *)1,FUTEX_PRIVATE_FLAG|FUTEX_CLOCK_REALTIME,encoded);
    int protections[]={PROT_READ,PROT_READ|PROT_EXEC,PROT_NONE};
    for(size_t i=0;i<sizeof(protections)/sizeof(protections[0]);++i){
        struct fw_waiter waiter;fw_queue(&waiter,&first,FUTEX_PRIVATE_FLAG,1);
        CHECK(mprotect(word,4096,protections[i])==0);
        fw_expect_error(EFAULT,&first,word,FUTEX_PRIVATE_FLAG,encoded);
        CHECK(fw_wake(&first,FUTEX_PRIVATE_FLAG)==1);fw_join(&waiter);
        CHECK(mprotect(word,4096,PROT_READ|PROT_WRITE)==0&&*word==9);
    }
    int *last=word+1023;*last=0;
    CHECK(fw_op(&first,last,FUTEX_PRIVATE_FLAG,1,1,fw_encode(FUTEX_OP_SET,23,FUTEX_OP_CMP_EQ,0))==0&&*last==23);
    CHECK(munmap(word,4096)==0);
    puts("PASS FUTEX WAKE_OP private key-only first address, writable target enforcement and fault atomicity");
}
static void fw_aliases(void) {
    int fd=(int)syscall(SYS_memfd_create,"futex-wake-op",1);CHECK(fd>=0&&ftruncate(fd,4096)==0);
    int *first=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    int *alias=mmap(0,4096,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    CHECK(first!=MAP_FAILED&&alias!=MAP_FAILED&&first!=alias);first[0]=0;first[1]=0;
    const uint32_t false_condition=fw_encode(FUTEX_OP_OR,0,FUTEX_OP_CMP_EQ,1);
    for(int flags=0;flags<=FUTEX_PRIVATE_FLAG;flags+=FUTEX_PRIVATE_FLAG){
        struct fw_waiter waiter;fw_queue(&waiter,first,flags,1);
        CHECK(fw_op(alias,alias+1,flags,1,1,false_condition)==(flags?0:1));
        CHECK(fw_wake(first,flags)==(flags?1:0));fw_join(&waiter);
    }
    CHECK(mprotect(first,4096,PROT_READ)==0
        &&fw_op(first,alias+1,0,1,1,false_condition)==0&&first[0]==0);
    CHECK(mprotect(first,4096,PROT_READ|PROT_WRITE)==0);
    for(int flags=0;flags<=FUTEX_PRIVATE_FLAG;flags+=FUTEX_PRIVATE_FLAG){
        int ready[2],release[2];CHECK(pipe(ready)==0&&pipe(release)==0);
        pid_t child=fork();CHECK(child>=0);
        if(!child){
            CHECK(close(ready[0])==0&&close(release[1])==0);
            struct fw_waiter waiter;fw_queue(&waiter,first,flags,1);
            CHECK(write(ready[1],"q",1)==1);char byte=0;CHECK(read(release[0],&byte,1)==1&&byte=='w');
            CHECK(fw_wake(first,flags)==(flags?1:0));fw_join(&waiter);_exit(0);
        }
        CHECK(close(ready[1])==0&&close(release[0])==0);
        char byte=0;CHECK(read(ready[0],&byte,1)==1&&byte=='q');
        CHECK(fw_op(flags?first:alias,alias+1,flags,1,1,false_condition)==(flags?0:1));
        CHECK(write(release[1],"w",1)==1);int status;
        CHECK(waitpid(child,&status,0)==child&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
        CHECK(close(ready[0])==0&&close(release[1])==0);
    }
    CHECK(munmap(first,4096)==0&&munmap(alias,4096)==0&&close(fd)==0);
    puts("PASS FUTEX WAKE_OP shared physical aliases, private virtual keys and fork address-space isolation");
}
static void run_futex_wake_op_checks(void) {
    fw_arithmetic();fw_comparisons();fw_queues();fw_permissions();fw_aliases();
}
