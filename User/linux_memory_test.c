#define _GNU_SOURCE 1
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/prctl.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>
#ifndef MAP_FIXED_NOREPLACE
#define MAP_FIXED_NOREPLACE 0x100000
#endif
#define PAGE 4096UL
#define HUGE (2UL*1024*1024*1024)
#define CHECK(x) do { if(!(x)){dprintf(2,"LINUX VM FAIL line=%d errno=%d: %s\n",__LINE__,errno,#x);_exit(1);} }while(0)
struct capability_header { uint32_t version; int32_t pid; };
struct capability_data { uint32_t effective, permitted, inheritable; };
static void get_caps(struct capability_data data[2]) {
    struct capability_header header={0x20080522,0};
    CHECK(syscall(SYS_capget,&header,data)==0);
}
static int set_caps(uint32_t effective,uint32_t permitted,uint32_t inheritable) {
    struct capability_header header={0x20080522,0};
    struct capability_data data[2]={{effective,permitted,inheritable},{0,0,0}};
    return (int)syscall(SYS_capset,&header,data);
}
static int credential_exec(const char *mode) {
    struct capability_data data[2]={{0}};get_caps(data);
    if(!strcmp(mode,"credential-exec")) {
        CHECK(getuid()==1000 && geteuid()==1000 && getgid()==2000 && getegid()==2000);
        CHECK(data[0].effective==0 && data[0].permitted==0 && data[1].effective==0 && data[1].permitted==0);
        CHECK(getauxval(AT_UID)==1000 && getauxval(AT_EUID)==1000 && getauxval(AT_GID)==2000 && getauxval(AT_EGID)==2000);
    } else if(!strcmp(mode,"credential-suid")) {
        CHECK(getuid()==1000 && geteuid()==0 && (data[0].effective&(1U<<7))!=0);
        CHECK(getauxval(AT_UID)==1000 && getauxval(AT_EUID)==0 && getauxval(AT_SECURE)==1);
        int death=99;CHECK(prctl(PR_GET_PDEATHSIG,&death)==0 && death==0);
    } else if(!strcmp(mode,"credential-nnp")) {
        CHECK(getuid()==1000 && geteuid()==1000 && data[0].permitted==0 && data[1].permitted==0);
        CHECK(prctl(PR_GET_NO_NEW_PRIVS,0,0,0,0)==1 && getauxval(AT_EUID)==1000);
    } else if(!strcmp(mode,"credential-bounding")) {
        CHECK(getuid()==0 && geteuid()==0 && !(data[0].permitted&1) && !(data[0].effective&1));
        CHECK(prctl(PR_CAPBSET_READ,0)==0);
        errno=0;CHECK(chown("/tmp/credential-secret",123,123)==-1 && errno==EPERM);
    } else if(!strcmp(mode,"credential-ambient")) {
        CHECK(getuid()==1000 && geteuid()==1000 && data[0].permitted==1 && data[0].effective==1);
        CHECK(prctl(PR_CAP_AMBIENT,PR_CAP_AMBIENT_IS_SET,0,0,0)==1);
        CHECK(chown("/tmp/credential-secret",1001,2000)==0);
        CHECK(set_caps(0,1,1)==0);
        errno=0;CHECK(chown("/tmp/credential-secret",1002,2000)==-1 && errno==EPERM);
        CHECK(set_caps(1,1,1)==0 && chown("/tmp/credential-secret",1002,2000)==0);
    } else { return 1; }
    return 0;
}
static void wait_child(pid_t child,int signal) {
    int status=0;CHECK(waitpid(child,&status,0)==child);
    if(signal)CHECK(WIFSIGNALED(status) && WTERMSIG(status)==signal);
    else CHECK(WIFEXITED(status) && WEXITSTATUS(status)==0);
}
static void faulting(volatile unsigned char *address, int expected) {
    pid_t child=fork();CHECK(child>=0);
    if(!child){*address=1;_exit(77);}wait_child(child,expected);
}
static void forbidden(volatile unsigned char *address) { faulting(address,SIGSEGV); }
static void regular_mappings(void) {
    const char *name="/tmp/linux-regular-mapping";
    int fd=open(name,O_CREAT|O_EXCL|O_RDWR,0600);CHECK(fd>=0);
    CHECK(ftruncate(fd,PAGE*2)==0 && pwrite(fd,"A",1,0)==1 && pwrite(fd,"B",1,PAGE)==1);
    unsigned char *shared=mmap(NULL,PAGE*3,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    unsigned char *alias=mmap(NULL,PAGE*2,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);
    unsigned char *private=mmap(NULL,PAGE*2,PROT_READ|PROT_WRITE,MAP_PRIVATE,fd,0);
    CHECK(shared!=MAP_FAILED && alias!=MAP_FAILED && private!=MAP_FAILED);
    CHECK(shared[0]=='A' && alias[PAGE]=='B' && private[0]=='A');
    shared[0]='M';unsigned char byte=0;
    CHECK(pread(fd,&byte,1,0)==1 && byte=='M' && alias[0]=='M');
    CHECK(pwrite(fd,"XYZ",3,PAGE-1)==3 && alias[PAGE-1]=='X' && alias[PAGE]=='Y' && alias[PAGE+1]=='Z');
    private[0]='P';CHECK(shared[0]=='M' && pread(fd,&byte,1,0)==1 && byte=='M');
    CHECK(msync(shared,1,MS_SYNC)==0 && fsync(fd)==0);
    errno=0;CHECK(msync(shared,PAGE,MS_SYNC|MS_ASYNC)==-1 && errno==EINVAL);
    int readonly=open(name,O_RDONLY);CHECK(readonly>=0);
    errno=0;CHECK(mmap(NULL,PAGE,PROT_READ|PROT_WRITE,MAP_SHARED,readonly,0)==MAP_FAILED && errno==EACCES);
    unsigned char *ro=mmap(NULL,PAGE,PROT_READ,MAP_SHARED,readonly,0);CHECK(ro!=MAP_FAILED);
    errno=0;CHECK(mprotect(ro,PAGE,PROT_READ|PROT_WRITE)==-1 && errno==EACCES);
    CHECK(close(readonly)==0 && munmap(ro,PAGE)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child){CHECK(shared[0]=='M' && private[0]=='P');shared[0]='F';private[0]='C';_exit(0);}
    wait_child(child,0);CHECK(shared[0]=='F' && alias[0]=='F' && private[0]=='P');
    faulting(shared+PAGE*2,SIGBUS);
    CHECK(ftruncate(fd,PAGE+1)==0 && shared[PAGE]=='Y' && shared[PAGE+1]==0);
    CHECK(ftruncate(fd,PAGE)==0);faulting(alias+PAGE,SIGBUS);faulting(private+PAGE,SIGBUS);
    CHECK(ftruncate(fd,PAGE*2)==0 && shared[PAGE]==0 && alias[PAGE]==0);
    shared[0]='Q';CHECK(pwrite(fd,"G",1,PAGE*2+8)==1);
    CHECK(shared[0]=='Q' && shared[PAGE*2]==0 && shared[PAGE*2+8]=='G');
    CHECK(unlink(name)==0 && close(fd)==0 && alias[0]=='Q');
    CHECK(munmap(alias,PAGE*2)==0 && munmap(private,PAGE*2)==0 && munmap(shared,PAGE*3)==0);
    fd=open(name,O_CREAT|O_EXCL|O_RDWR,0600);CHECK(fd>=0 && ftruncate(fd,PAGE)==0);
    shared=mmap(NULL,PAGE,PROT_READ|PROT_WRITE,MAP_SHARED,fd,0);CHECK(shared!=MAP_FAILED);
    shared[0]='L';CHECK(munmap(shared,PAGE)==0 && pread(fd,&byte,1,0)==1 && byte=='L');
    CHECK(close(fd)==0 && unlink(name)==0);
    puts("PASS LINUX VM ordinary file shared/private mmap, pwrite/read/msync coherence, truncate SIGBUS and inode lifetime");
}
static void credential_checks(void) {
    int fd=open("/tmp/credential-owned",O_CREAT|O_EXCL|O_RDWR,0600);CHECK(fd>=0);
    CHECK(fchmod(fd,06755)==0 && fchown(fd,1000,2000)==0);
    struct stat status;CHECK(fstat(fd,&status)==0 && status.st_uid==1000 && status.st_gid==2000 && !(status.st_mode&06000));
    int secret=open("/tmp/credential-secret",O_CREAT|O_EXCL|O_RDWR,0600);CHECK(secret>=0 && close(secret)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child) {
        gid_t groups[2]={2000,3000},returned[4]={0};CHECK(setgroups(2,groups)==0);
        CHECK(prctl(PR_SET_PDEATHSIG,SIGUSR2)==0 && setgid(2000)==0);
        int death=99;CHECK(prctl(PR_GET_PDEATHSIG,&death)==0 && death==0);
        CHECK(prctl(PR_SET_PDEATHSIG,SIGUSR2)==0 && setuid(1000)==0);
        CHECK(prctl(PR_GET_PDEATHSIG,&death)==0 && death==0);
        CHECK(getuid()==1000 && geteuid()==1000 && getgid()==2000 && getegid()==2000);
        CHECK(getgroups(0,NULL)==2 && getgroups(4,returned)==2 && returned[0]==2000 && returned[1]==3000);
        uid_t real=0,effective=0,saved=0;CHECK(getresuid(&real,&effective,&saved)==0 && real==1000 && effective==1000 && saved==1000);
        struct capability_data data[2]={{0}};get_caps(data);CHECK(data[0].effective==0 && data[0].permitted==0);
        errno=0;CHECK(setuid(0)==-1 && errno==EPERM);
        errno=0;CHECK(setgroups(0,NULL)==-1 && errno==EPERM);
        errno=0;CHECK(set_caps(1,1,0)==-1 && errno==EPERM);
        errno=0;CHECK(open("/tmp/credential-secret",O_RDONLY)==-1 && errno==EACCES);
        errno=0;CHECK(kill(getppid(),0)==-1 && errno==EPERM);
        CHECK(fchmod(fd,0640)==0 && fchown(fd,(uid_t)-1,3000)==0);
        errno=0;CHECK(fchown(fd,1001,(gid_t)-1)==-1 && errno==EPERM);
        errno=0;CHECK(fchown(fd,(uid_t)-1,4000)==-1 && errno==EPERM);
        int pair[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM,0,pair)==0);
        struct ucred peer={0};socklen_t size=sizeof(peer);
        CHECK(getsockopt(pair[0],SOL_SOCKET,SO_PEERCRED,&peer,&size)==0 && peer.uid==1000 && peer.gid==2000);
        CHECK(close(pair[0])==0 && close(pair[1])==0);
        execl("/bin/linux-memory-test","linux-memory-test","credential-exec",(char *)0);CHECK(0);
    }
    wait_child(child,0);
    CHECK(fstat(fd,&status)==0 && status.st_uid==1000 && status.st_gid==3000 && close(fd)==0);
    int input=open("/bin/linux-memory-test",O_RDONLY),output=open("/tmp/credential-suid",O_CREAT|O_EXCL|O_WRONLY,0700);
    CHECK(input>=0 && output>=0);unsigned char bytes[4096];ssize_t amount;
    while((amount=read(input,bytes,sizeof(bytes)))>0)CHECK(write(output,bytes,(size_t)amount)==amount);
    CHECK(amount==0 && fchmod(output,04755)==0 && close(input)==0 && close(output)==0);
    child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(setgid(2000)==0 && setuid(1000)==0 && prctl(PR_SET_PDEATHSIG,SIGUSR2)==0);
        execl("/tmp/credential-suid","credential-suid","credential-suid",(char *)0);CHECK(0);
    }
    wait_child(child,0);
    child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(prctl(PR_SET_NO_NEW_PRIVS,1,0,0,0)==0 && setgid(2000)==0 && setuid(1000)==0);
        execl("/tmp/credential-suid","credential-suid","credential-nnp",(char *)0);CHECK(0);
    }
    wait_child(child,0);
    child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(prctl(PR_CAPBSET_DROP,0)==0);
        execl("/bin/linux-memory-test","linux-memory-test","credential-bounding",(char *)0);CHECK(0);
    }
    wait_child(child,0);
    child=fork();CHECK(child>=0);
    if(!child) {
        CHECK(prctl(PR_SET_KEEPCAPS,1)==0 && setgid(2000)==0 && setuid(1000)==0);
        CHECK(set_caps(1,1,1)==0 && prctl(PR_CAP_AMBIENT,PR_CAP_AMBIENT_RAISE,0,0,0)==0);
        execl("/bin/linux-memory-test","linux-memory-test","credential-ambient",(char *)0);CHECK(0);
    }
    wait_child(child,0);
    CHECK(unlink("/tmp/credential-suid")==0 && unlink("/tmp/credential-secret")==0 && unlink("/tmp/credential-owned")==0);
    puts("PASS LINUX VM real UID/GID/groups, capability enforcement, exec auxv, setuid, no_new_privs and ambient/bounding sets");
}
int main(int argc,char **argv) {
    if(argc==2)return credential_exec(argv[1]);
    unsigned char *low=mmap((void *)0x200000,PAGE*3,PROT_READ|PROT_WRITE,
        MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0);
    CHECK(low==(void *)0x200000);low[0]=0x11;low[PAGE*2]=0x22;
    CHECK(mprotect(low+PAGE,PAGE,PROT_NONE)==0);forbidden(low+PAGE);
    unsigned char present[4]={0};
    CHECK(mincore(low,PAGE*3,present)==0 && present[0]==1 && present[1]==0 && present[2]==1);
    errno=0;CHECK(mmap(low,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0)==MAP_FAILED && errno==EEXIST);
    CHECK(low[0]==0x11);
    CHECK(mmap(low,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==low);
    CHECK(low[0]==0 && low[PAGE*2]==0x22);
    low[0]=0x33;CHECK(madvise(low,PAGE,MADV_DONTNEED)==0);
    CHECK(mincore(low,PAGE,present)==0 && present[0]==0 && low[0]==0);
    CHECK(mprotect(low+PAGE,PAGE,PROT_READ|PROT_WRITE)==0);low[PAGE]=0x44;
    pid_t child=fork();CHECK(child>=0);
    if(!child){CHECK(low[PAGE]==0x44);low[PAGE]=0x55;_exit(0);}wait_child(child,0);CHECK(low[PAGE]==0x44);
    CHECK(munmap(low,PAGE*3)==0);
    puts("PASS LINUX VM low ELF range, demand faults, mincore, protection, fixed replacement and fork isolation");

    unsigned char *reserve=mmap((void *)0x4000000000,HUGE,PROT_NONE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(reserve==(void *)0x4000000000);forbidden(reserve);
    unsigned char *middle=reserve+HUGE/2;
    CHECK(mmap(middle,PAGE*2,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==middle);
    middle[0]=0x66;middle[PAGE*2-1]=0x77;
    CHECK(mincore(middle-PAGE,PAGE*4,present)==0 && present[0]==0 && present[1]==1 && present[2]==1 && present[3]==0);
    CHECK(mprotect(reserve,HUGE,PROT_READ|PROT_WRITE)==0);
    reserve[0]=0x88;reserve[HUGE-1]=0x99;
    child=fork();CHECK(child>=0);
    if(!child){CHECK(reserve[0]==0x88 && reserve[HUGE-1]==0x99 && middle[0]==0x66);middle[0]=0xaa;_exit(0);}
    wait_child(child,0);CHECK(middle[0]==0x66);
    CHECK(madvise(reserve,HUGE,MADV_DONTNEED)==0);
    CHECK(reserve[0]==0 && reserve[HUGE-1]==0 && middle[0]==0);
    CHECK(munmap(reserve+PAGE,HUGE-PAGE*2)==0);
    CHECK(mmap(middle,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED_NOREPLACE,-1,0)==middle);
    CHECK(middle[0]==0);middle[0]=0xbb;
    CHECK(munmap(reserve,HUGE)==0);
    puts("PASS LINUX VM two GiB sparse reservation, partial commit/protect/unmap, discard and sparse fork");

    unsigned char *copy=mmap(NULL,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);CHECK(copy!=MAP_FAILED);
    int fds[2];CHECK(pipe(fds)==0 && write(fds[1],"prefault",8)==8);
    CHECK(read(fds[0],copy,8)==8 && copy[0]=='p' && copy[7]=='t');
    CHECK(close(fds[0])==0 && close(fds[1])==0 && munmap(copy,PAGE)==0);
    void *hint=mmap((void *)0x700000000000,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);
    CHECK(hint!=MAP_FAILED && hint!=(void *)0x700000000000 && munmap(hint,PAGE)==0);
    errno=0;CHECK(mmap((void *)0x09000000,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==MAP_FAILED && errno==EINVAL);
    errno=0;CHECK(mmap((void *)0x40200000,PAGE,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS|MAP_FIXED,-1,0)==MAP_FAILED && errno==EINVAL);
    puts("PASS LINUX VM syscall-copy prefault, invalid hint fallback and privileged mapping exclusion");
    regular_mappings();
    credential_checks();
    puts("LINUX VM TESTS PASSED");return 0;
}
