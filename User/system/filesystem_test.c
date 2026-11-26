#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/epoll.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FILESYSTEM FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
#include "fallocate_checks.h"
static const char *base = "/tmp/filesystem-test";
static int stage, private_fd, parent_fd;
static void await_stage(int value) {
    for (int i=0;i<10000 && __atomic_load_n(&stage,__ATOMIC_ACQUIRE)<value;i++) usleep(1000);
    CHECK(__atomic_load_n(&stage,__ATOMIC_ACQUIRE)>=value);
}
static void advance(int value) { __atomic_store_n(&stage,value,__ATOMIC_RELEASE); }
static void *inherited_filesystem(void *unused) {
    (void)unused; char cwd[128];
    CHECK(getcwd(cwd,sizeof(cwd)) && strcmp(cwd,"/tmp/filesystem-test/cwd")==0);
    int fd=open("/tmp/filesystem-test/mounted/private",O_RDONLY);CHECK(fd>=0);
    char bytes[4]={0};CHECK(read(fd,bytes,3)==3 && memcmp(bytes,"new",3)==0 && close(fd)==0);
    return 0;
}
static void *private_filesystem(void *unused) {
    (void)unused;
    CHECK(unshare(CLONE_FS|CLONE_NEWNS)==0);
    CHECK(chdir("/tmp/filesystem-test/cwd")==0);
    CHECK(umask(077)==022);
    CHECK(mount("tmpfs","/tmp/filesystem-test/mounted","tmpfs",MS_NOSUID|MS_NODEV,0)==0);
    private_fd=open("/tmp/filesystem-test/mounted/private",O_CREAT|O_EXCL|O_RDWR,0666);CHECK(private_fd>=0);
    CHECK(write(private_fd,"new",3)==3 && lseek(private_fd,0,SEEK_SET)==0);
    pthread_t child;CHECK(pthread_create(&child,0,inherited_filesystem,0)==0 && pthread_join(child,0)==0);
    advance(1);await_stage(2);
    char bytes[4]={0};CHECK(read(parent_fd,bytes,3)==3 && memcmp(bytes,"old",3)==0);
    CHECK(close(parent_fd)==0);
    advance(3);return 0;
}
static void sharing(void) {
    CHECK(mkdir(base,0755)==0 && mkdir("/tmp/filesystem-test/cwd",0755)==0 && mkdir("/tmp/filesystem-test/mounted",0755)==0);
    CHECK(chdir("/")==0);umask(022);
    int fd=open("/tmp/filesystem-test/mounted/host",O_CREAT|O_EXCL|O_RDWR,0666);CHECK(fd>=0 && write(fd,"old",3)==3 && close(fd)==0);
    pthread_t worker;CHECK(pthread_create(&worker,0,private_filesystem,0)==0);await_stage(1);
    char cwd[128];CHECK(getcwd(cwd,sizeof(cwd)) && strcmp(cwd,"/")==0 && umask(022)==022);
    errno=0;CHECK(open("/tmp/filesystem-test/mounted/private",O_RDONLY)==-1 && errno==ENOENT);
    struct stat metadata;CHECK(fstat(private_fd,&metadata)==0 && (metadata.st_mode&0777)==0600);
    char bytes[4]={0};CHECK(read(private_fd,bytes,3)==3 && memcmp(bytes,"new",3)==0);
    parent_fd=open("/tmp/filesystem-test/mounted/host",O_RDONLY);CHECK(parent_fd>=0);
    advance(2);await_stage(3);CHECK(pthread_join(worker,0)==0);
    errno=0;CHECK(fcntl(parent_fd,F_GETFD)==-1 && errno==EBADF);
    CHECK(lseek(private_fd,0,SEEK_SET)==0 && read(private_fd,bytes,3)==3 && close(private_fd)==0);
    CHECK(unlink("/tmp/filesystem-test/mounted/host")==0 && rmdir("/tmp/filesystem-test/mounted")==0 && rmdir("/tmp/filesystem-test/cwd")==0);
    puts("PASS FILESYSTEM thread-local cwd, umask and mounts with shared descriptors");
}
static void bind_attributes(void) {
    const char *source="/tmp/filesystem-test/source", *bound="/tmp/filesystem-test/bound";
    const char *source_file="/tmp/filesystem-test/source/data", *bound_file="/tmp/filesystem-test/bound/data";
    const unsigned long attributes=MS_RDONLY|MS_NOSUID|MS_NODEV|MS_NOEXEC;
    CHECK(unshare(CLONE_NEWNS)==0&&mkdir(source,0755)==0&&mkdir(bound,0755)==0);
    int original=open(source_file,O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);CHECK(original>=0&&write(original,"first",5)==5);
    struct statfs original_fs, alias_fs;CHECK(statfs(source,&original_fs)==0);
    CHECK(mount(source,bound,0,MS_BIND|MS_REC|attributes,0)==0&&statfs(bound,&alias_fs)==0);
    CHECK(((unsigned long)alias_fs.f_flags&attributes)==((unsigned long)original_fs.f_flags&attributes));
    int alias=open(bound_file,O_RDWR|O_CLOEXEC);CHECK(alias>=0&&pwrite(alias,"bound",5,0)==5);
    char bytes[8]={0};CHECK(pread(original,bytes,5,0)==5&&memcmp(bytes,"bound",5)==0);
    CHECK(mount(0,bound,0,MS_BIND|MS_REMOUNT|MS_REC|attributes,0)==0&&statfs(bound,&alias_fs)==0);
    CHECK(((unsigned long)alias_fs.f_flags&attributes)==attributes);
    struct statfs unchanged;CHECK(statfs(source,&unchanged)==0
        &&((unsigned long)unchanged.f_flags&attributes)==((unsigned long)original_fs.f_flags&attributes));
    errno=0;CHECK(open(bound_file,O_WRONLY)==-1&&errno==EROFS);
    errno=0;CHECK(pwrite(alias,"x",1,0)==-1&&errno==EROFS);
    CHECK(pwrite(original,"source",6,0)==6&&pread(alias,bytes,6,0)==6&&memcmp(bytes,"source",6)==0);
    CHECK(close(alias)==0&&close(original)==0&&umount(bound)==0);
    CHECK(unlink(source_file)==0&&rmdir(source)==0&&rmdir(bound)==0);
    puts("PASS FILESYSTEM initial bind inherits source flags and remount changes only alias attributes");
}
static void symlinks(void) {
    CHECK(chdir(base)==0);
    int fd=open("file",O_CREAT|O_EXCL|O_RDWR,0600);CHECK(fd>=0 && write(fd,"abc",3)==3 && close(fd)==0);
    CHECK(symlink("file","alias")==0);
    char bytes[64]={0};CHECK(readlink("alias",bytes,sizeof(bytes))==4 && memcmp(bytes,"file",4)==0);
    struct stat metadata;CHECK(lstat("alias",&metadata)==0 && S_ISLNK(metadata.st_mode) && metadata.st_size==4);
    CHECK(stat("alias",&metadata)==0 && S_ISREG(metadata.st_mode));
    fd=open("alias",O_RDONLY);CHECK(fd>=0 && read(fd,bytes,3)==3 && memcmp(bytes,"abc",3)==0 && close(fd)==0);
    errno=0;CHECK(open("alias",O_RDONLY|O_NOFOLLOW)==-1 && errno==ELOOP);
    fd=open("alias",O_PATH|O_NOFOLLOW);CHECK(fd>=0 && fstat(fd,&metadata)==0 && S_ISLNK(metadata.st_mode));
    CHECK(readlinkat(fd,"",bytes,sizeof(bytes))==4 && memcmp(bytes,"file",4)==0 && close(fd)==0);
    CHECK(link("alias","hard-alias")==0 && lstat("hard-alias",&metadata)==0 && S_ISLNK(metadata.st_mode));
    CHECK(symlink("created","dangling")==0);fd=open("dangling",O_CREAT|O_RDWR,0600);CHECK(fd>=0 && close(fd)==0);
    CHECK(lstat("dangling",&metadata)==0 && S_ISLNK(metadata.st_mode) && stat("created",&metadata)==0);
    CHECK(symlink("loop-b","loop-a")==0 && symlink("loop-a","loop-b")==0);
    errno=0;CHECK(open("loop-a",O_RDONLY)==-1 && errno==ELOOP);
    CHECK(unlink("loop-a")==0 && unlink("loop-b")==0 && unlink("alias")==0 && unlink("hard-alias")==0);
    CHECK(unlink("dangling")==0 && unlink("created")==0 && unlink("file")==0);
    CHECK(chdir("/")==0 && rmdir(base)==0);
    puts("PASS FILESYSTEM symlinks, O_PATH, nofollow, hard links and bounded loops");
}
static void *delayed_write(void *opaque) {
    int fd=*(int *)opaque; usleep(20000); CHECK(write(fd,"w",1)==1); return NULL;
}
static void descriptor_capacity(void) {
    struct rlimit limit; CHECK(getrlimit(RLIMIT_NOFILE,&limit)==0 && limit.rlim_cur==limit.rlim_max
        && (limit.rlim_cur==64 || limit.rlim_cur==256));
    int capacity=(int)limit.rlim_cur;
    int pipefd[2]; CHECK(pipe2(pipefd,O_CLOEXEC|O_NONBLOCK)==0);
    int ep=epoll_create1(EPOLL_CLOEXEC); CHECK(ep>=0);
    int high=fcntl(pipefd[0],F_DUPFD_CLOEXEC,capacity-1); CHECK(high==capacity-1 && (fcntl(high,F_GETFD)&FD_CLOEXEC));
    struct epoll_event event={.events=EPOLLIN|EPOLLET,.data.u64=(uint64_t)high}, result;
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,high,&event)==0);
    fd_set readers; FD_ZERO(&readers); FD_SET(high,&readers);
    struct timespec zero={0}; CHECK(pselect(capacity,&readers,NULL,NULL,&zero,NULL)==0 && !FD_ISSET(high,&readers));
    CHECK(write(pipefd[1],"r",1)==1);
    struct pollfd descriptors[257];
    for(int i=0;i<=capacity;i++) descriptors[i]=(struct pollfd){.fd=-1,.events=POLLIN};
    descriptors[high].fd=high;
    CHECK(poll(descriptors,capacity,0)==1 && (descriptors[high].revents&POLLIN));
    errno=0; CHECK(poll(descriptors,capacity+1,0)==-1 && errno==EINVAL);
    FD_ZERO(&readers); FD_SET(high,&readers);
    CHECK(pselect(1024,&readers,NULL,NULL,&zero,NULL)==1 && FD_ISSET(high,&readers));
    FD_ZERO(&readers); FD_SET(capacity,&readers);
    errno=0; CHECK(pselect(capacity+1,&readers,NULL,NULL,&zero,NULL)==-1 && errno==EBADF);
    CHECK(epoll_wait(ep,&result,1,0)==1 && result.data.u64==(uint64_t)high && (result.events&EPOLLIN)
        && epoll_wait(ep,&result,1,0)==0);
    char byte; CHECK(read(high,&byte,1)==1 && byte=='r');
    FD_ZERO(&readers); FD_SET(high,&readers);
    int aliases[3]={-1,-1,-1};
    if(capacity==256) {
        for(int i=0;i<3;i++) {
            aliases[i]=fcntl(pipefd[0],F_DUPFD_CLOEXEC,63+i*64);
            CHECK(aliases[i]==63+i*64);FD_SET(aliases[i],&readers);
        }
        pid_t child=fork();CHECK(child>=0);
        if(child==0) {
            CHECK(fcntl(high,F_GETFD)==FD_CLOEXEC && close(high)==0);
            _exit(0);
        }
        int status;CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
        CHECK(fcntl(high,F_GETFD)==FD_CLOEXEC);
    }
    pthread_t writer; CHECK(pthread_create(&writer,NULL,delayed_write,&pipefd[1])==0);
    struct timespec timeout={.tv_sec=2};
    CHECK(pselect(1024,&readers,NULL,NULL,&timeout,NULL)==(capacity==256?4:1) && FD_ISSET(high,&readers)
        && pthread_join(writer,NULL)==0 && read(high,&byte,1)==1 && byte=='w');
    if(capacity==256) {
        for(int i=0;i<3;i++)CHECK(FD_ISSET(aliases[i],&readers) && close(aliases[i])==0);
        puts("PASS FILESYSTEM four select words survive a blocked wake and fork retains high descriptors");
    }
    int copies[256], count=0;
    for (;;) {
        int fd=dup(pipefd[0]);
        if(fd<0) { CHECK(errno==EMFILE); break; }
        CHECK(count<capacity); copies[count++]=fd;
    }
    CHECK(count>32);
    errno=0; CHECK(open("/tmp/fd-limit-should-not-exist",O_CREAT|O_EXCL|O_RDWR,0600)==-1 && errno==EMFILE);
    for(int i=0;i<count;i++) CHECK(close(copies[i])==0);
    struct stat st; errno=0; CHECK(stat("/tmp/fd-limit-should-not-exist",&st)==-1 && errno==ENOENT);
    CHECK(write(pipefd[1],"f",1)==1 && read(high,&byte,1)==1 && byte=='f');
    CHECK(close(ep)==0 && close(high)==0 && close(pipefd[0])==0 && close(pipefd[1])==0);
    puts(capacity==256
        ? "PASS FILESYSTEM descriptor 255, full-width poll/select/epoll and atomic EMFILE recovery"
        : "PASS FILESYSTEM descriptor 63, full-width poll/select/epoll and atomic EMFILE recovery");
}
int main(void) { alarm(30);sharing();bind_attributes();symlinks();descriptor_capacity();run_fallocate_checks();alarm(0);puts("FILESYSTEM TESTS PASSED");return 0; }
