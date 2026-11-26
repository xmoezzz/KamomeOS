#define _GNU_SOURCE
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"PROC TASK FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
struct worker_args { int ready; int gate; };
struct worker_result { pid_t tid; int namespace_fd; };

static void *worker(void *opaque) {
    struct worker_args *args=opaque;
    CHECK(unshare(CLONE_NEWNET)==0);
    struct worker_result result={.tid=(pid_t)syscall(SYS_gettid),
        .namespace_fd=open("/proc/thread-self/ns/net",O_RDONLY|O_CLOEXEC)};
    CHECK(result.namespace_fd>=0 && write(args->ready,&result,sizeof(result))==(ssize_t)sizeof(result));
    char byte; CHECK(read(args->gate,&byte,1)==1);
    return NULL;
}

static int same_object(int first, int second) {
    struct stat a,b; CHECK(fstat(first,&a)==0 && fstat(second,&b)==0);
    return a.st_dev==b.st_dev && a.st_ino==b.st_ino;
}

static int has_task(const char *directory, pid_t tid) {
    DIR *dir=opendir(directory); CHECK(dir!=NULL);
    char expected[32]; snprintf(expected,sizeof(expected),"%d",(int)tid);
    int found=0; errno=0;
    for(struct dirent *entry;(entry=readdir(dir))!=NULL;) {
        if(strcmp(entry->d_name,expected)==0) { CHECK(entry->d_type==DT_DIR); found++; }
    }
    CHECK(errno==0 && closedir(dir)==0 && found<=1);
    return found;
}

static void root_directory(const char *directory, pid_t thread) {
    int fd=open(directory,O_RDONLY|O_DIRECTORY|O_CLOEXEC); CHECK(fd>=0);
    union { uint64_t alignment; unsigned char bytes[512]; } storage;
    errno=0; CHECK(syscall(SYS_getdents64,fd,storage.bytes,23)==-1 && errno==EINVAL);
    CHECK(syscall(SYS_getdents64,fd,storage.bytes,24)==24);
    struct dirent *entry=(struct dirent *)storage.bytes;
    CHECK(entry->d_reclen==24 && entry->d_type==DT_DIR && !strcmp(entry->d_name,"."));
    int alias=dup(fd); CHECK(alias>=0 && syscall(SYS_getdents64,alias,storage.bytes,24)==24);
    CHECK(!strcmp(entry->d_name,"..") && lseek(fd,0,SEEK_CUR)==lseek(alias,0,SEEK_CUR));
    CHECK(lseek(alias,0,SEEK_SET)==0 && syscall(SYS_getdents64,fd,storage.bytes,24)==24);
    CHECK(!strcmp(entry->d_name,".") && lseek(fd,0,SEEK_SET)==0);
    int own=0,thread_seen=0;char expected[32],excluded[32];
    snprintf(expected,sizeof(expected),"%d",(int)getpid());
    snprintf(excluded,sizeof(excluded),"%d",(int)thread);
    for(;;) {
        long bytes=syscall(SYS_getdents64,fd,storage.bytes,sizeof(storage.bytes)); CHECK(bytes>=0);
        if(!bytes)break;
        size_t offset=0;
        while(offset<(size_t)bytes) {
            entry=(struct dirent *)(storage.bytes+offset);
            CHECK(entry->d_reclen>=24 && !(entry->d_reclen&7) && entry->d_reclen<=(size_t)bytes-offset);
            CHECK(memchr(entry->d_name,0,entry->d_reclen-19)!=NULL);
            CHECK(strcmp(entry->d_name,".task-template") && strcmp(entry->d_name,".fd-template"));
            if(!strcmp(entry->d_name,expected)) {
                struct stat st; CHECK(fstatat(fd,entry->d_name,&st,0)==0);
                CHECK(entry->d_type==DT_DIR && S_ISDIR(st.st_mode) && entry->d_ino==st.st_ino);own++;
            }
            if(!strcmp(entry->d_name,excluded))thread_seen++;
            offset+=entry->d_reclen;
        }
        CHECK(offset==(size_t)bytes);
    }
    CHECK(own==1 && thread_seen==0 && close(alias)==0 && close(fd)==0);
    puts("PASS PROC ROOT actual TGID enumeration, directory cookies, dup cursor and rewind");
}

static void exercise(const char *proc_root) {
    int ready[2],gate[2]; CHECK(pipe2(ready,O_CLOEXEC)==0 && pipe2(gate,O_CLOEXEC)==0);
    int original=open("/proc/thread-self/ns/net",O_RDONLY|O_CLOEXEC);
    int cwd=open("/",O_RDONLY|O_DIRECTORY|O_CLOEXEC); CHECK(original>=0 && cwd>=0);
    struct worker_args arguments={ready[1],gate[0]}; pthread_t thread;
    CHECK(pthread_create(&thread,NULL,worker,&arguments)==0);
    struct worker_result result;
    CHECK(read(ready[0],&result,sizeof(result))==(ssize_t)sizeof(result) && result.tid!=getpid());
    char task_path[128],member_path[160],ns_path[180],tid[32];
    snprintf(task_path,sizeof(task_path),"%s/%d/task",proc_root,(int)getpid());
    snprintf(tid,sizeof(tid),"%d",(int)result.tid);
    snprintf(member_path,sizeof(member_path),"%s/%s",task_path,tid);
    snprintf(ns_path,sizeof(ns_path),"%s/ns/net",member_path);
    int exact=open(ns_path,O_RDONLY|O_CLOEXEC); CHECK(exact>=0);
    CHECK(same_object(exact,result.namespace_fd) && !same_object(exact,original));
    CHECK(has_task(task_path,getpid()) && has_task(task_path,result.tid));
    CHECK(has_task(proc_root,getpid()) && !has_task(proc_root,result.tid));
    root_directory(proc_root,result.tid);
    int tasks=open(task_path,O_RDONLY|O_DIRECTORY|O_CLOEXEC);
    int member=openat(tasks,tid,O_PATH|O_DIRECTORY|O_CLOEXEC); CHECK(tasks>=0 && member>=0);
    int relative=openat(member,"ns/net",O_RDONLY|O_CLOEXEC);
    CHECK(relative>=0 && same_object(relative,exact) && close(relative)==0);
    CHECK(chdir(member_path)==0);
    relative=open("ns/net",O_RDONLY|O_CLOEXEC);
    CHECK(relative>=0 && same_object(relative,exact) && close(relative)==0);
    char sibling[64]; snprintf(sibling,sizeof(sibling),"../%d/ns/net",(int)getpid());
    relative=open(sibling,O_RDONLY|O_CLOEXEC);
    CHECK(relative>=0 && same_object(relative,original) && close(relative)==0 && fchdir(cwd)==0);
    puts("PASS PROC TASK real thread namespaces through exact paths, relative descriptors and cwd");

    pid_t foreign=fork(); CHECK(foreign>=0);
    if(foreign==0) _exit(0);
    char foreign_path[180]; snprintf(foreign_path,sizeof(foreign_path),"%s/%d/ns/net",task_path,(int)foreign);
    errno=0; CHECK(open(foreign_path,O_RDONLY|O_CLOEXEC)==-1 && errno==ENOENT);
    CHECK(!has_task(task_path,foreign));
    siginfo_t exited={0};
    CHECK(waitid(P_PID,(id_t)foreign,&exited,WEXITED|WNOWAIT)==0);
    CHECK(exited.si_pid==foreign && exited.si_code==CLD_EXITED && exited.si_status==0);
    CHECK(has_task(proc_root,foreign));
    int status; CHECK(waitpid(foreign,&status,0)==foreign && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(!has_task(proc_root,foreign));
    puts("PASS PROC ROOT unreaped zombies remain visible and reaped processes disappear");
    CHECK(write(gate[1],"x",1)==1 && pthread_join(thread,NULL)==0);
    CHECK(!has_task(task_path,result.tid));
    errno=0; CHECK(open(ns_path,O_RDONLY|O_CLOEXEC)==-1 && errno==ENOENT);
    errno=0; CHECK(openat(member,"ns/net",O_RDONLY|O_CLOEXEC)==-1 && errno==ENOENT);
    CHECK(setns(exact,CLONE_NEWNET)==0);
    relative=open("/proc/thread-self/ns/net",O_RDONLY|O_CLOEXEC);
    CHECK(relative>=0 && same_object(relative,exact) && close(relative)==0 && setns(original,CLONE_NEWNET)==0);
    CHECK(close(member)==0 && close(tasks)==0 && close(exact)==0 && close(result.namespace_fd)==0
        && close(original)==0 && close(cwd)==0);
    CHECK(close(ready[0])==0 && close(ready[1])==0 && close(gate[0])==0 && close(gate[1])==0);
    puts("PASS PROC TASK group membership, live enumeration, exited TIDs and retained namespace handles");
}

int main(void) {
    exercise("/proc");
    const char *mountpoint="/tmp/proc-task-private";
    CHECK(mkdir(mountpoint,0755)==0);
    pid_t outer=fork(); CHECK(outer>=0);
    if(outer==0) {
        pid_t outside_pid=getpid();
        CHECK(unshare(CLONE_NEWPID)==0);
        pid_t inner=fork(); CHECK(inner>=0);
        if(inner==0) {
            CHECK(getpid()==1 && unshare(CLONE_NEWNS)==0);
            CHECK(mount("proc",mountpoint,"proc",MS_NOSUID|MS_NODEV|MS_NOEXEC,NULL)==0);
            char hidden[128]; snprintf(hidden,sizeof(hidden),"%s/%d/task",mountpoint,(int)outside_pid);
            errno=0; CHECK(open(hidden,O_RDONLY|O_DIRECTORY)==-1 && errno==ENOENT);
            CHECK(has_task(mountpoint,1) && !has_task(mountpoint,outside_pid));
            exercise(mountpoint);
            CHECK(umount(mountpoint)==0);
            puts("PASS PROC TASK mounted proc translates PID and TID identities without ancestor visibility");
            _exit(0);
        }
        int status; CHECK(waitpid(inner,&status,0)==inner && WIFEXITED(status) && WEXITSTATUS(status)==0);
        _exit(0);
    }
    int status; CHECK(waitpid(outer,&status,0)==outer && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(rmdir(mountpoint)==0);
    puts("PROC TASK TESTS PASSED");
    return 0;
}
