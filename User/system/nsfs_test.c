#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <sched.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/types.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"NSFS FAIL line=%d pid=%d errno=%d\n",__LINE__,(int)getpid(),errno); exit(1); } } while(0)

static ino_t identity(int fd, dev_t *device) {
    struct stat value;CHECK(fstat(fd,&value)==0&&S_ISREG(value.st_mode));
    if(device)*device=value.st_dev;
    struct statfs fs;CHECK(fstatfs(fd,&fs)==0&&(unsigned long)fs.f_type==0x6e736673UL);
    return value.st_ino;
}
static void check_link_kind(const char *path,ino_t inode,const char *kind) {
    char value[128],expected[128];ssize_t size=readlink(path,value,sizeof(value)-1);CHECK(size>0);value[size]=0;
    snprintf(expected,sizeof(expected),"%s:[%llu]",kind,(unsigned long long)inode);CHECK(strcmp(value,expected)==0);
}
static void check_link(const char *path,ino_t inode) { check_link_kind(path,inode,"net"); }
static void send_fd(int socket,int fd) {
    char byte='N';struct iovec vector={&byte,1};
    union { struct cmsghdr alignment; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } control;
    memset(&control,0,sizeof(control));struct msghdr message={0};
    message.msg_iov=&vector;message.msg_iovlen=1;message.msg_control=control.bytes;message.msg_controllen=sizeof(control.bytes);
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);header->cmsg_level=SOL_SOCKET;header->cmsg_type=SCM_RIGHTS;header->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header),&fd,sizeof(fd));CHECK(sendmsg(socket,&message,0)==1);
}
static int receive_fd(int socket) {
    char byte=0;struct iovec vector={&byte,1};
    union { struct cmsghdr alignment; unsigned char bytes[CMSG_SPACE(sizeof(int))]; } control;
    memset(&control,0,sizeof(control));struct msghdr message={0};
    message.msg_iov=&vector;message.msg_iovlen=1;message.msg_control=control.bytes;message.msg_controllen=sizeof(control.bytes);
    CHECK(recvmsg(socket,&message,MSG_CMSG_CLOEXEC)==1&&byte=='N'&&!(message.msg_flags&MSG_CTRUNC));
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);CHECK(header&&header->cmsg_level==SOL_SOCKET&&header->cmsg_type==SCM_RIGHTS);
    int fd;memcpy(&fd,CMSG_DATA(header),sizeof(fd));return fd;
}

static int mount_original, mount_selected, mount_data, mount_stage;
static ino_t mount_original_inode;
static void mount_advance(int stage) { __atomic_store_n(&mount_stage,stage,__ATOMIC_RELEASE); }
static void mount_await(int stage) {
    for(int i=0;i<10000 && __atomic_load_n(&mount_stage,__ATOMIC_ACQUIRE)<stage;i++)usleep(1000);
    CHECK(__atomic_load_n(&mount_stage,__ATOMIC_ACQUIRE)>=stage);
}
static void *mount_worker(void *unused) {
    (void)unused;
    errno=0;CHECK(setns(mount_selected,CLONE_NEWNS)==-1&&errno==EINVAL);
    CHECK(unshare(CLONE_FS)==0&&chdir("/tmp")==0);umask(077);
    CHECK(setns(mount_selected,CLONE_NEWNS)==0);
    char cwd[128];CHECK(getcwd(cwd,sizeof(cwd))&&strcmp(cwd,"/")==0&&umask(077)==077);
    int own=open("/proc/thread-self/ns/mnt",O_RDONLY|O_CLOEXEC);
    CHECK(own>=0&&identity(own,0)==identity(mount_selected,0)&&close(own)==0);
    mount_data=open("/tmp/nsfs-mount-view/private",O_RDONLY|O_CLOEXEC);CHECK(mount_data>=0);
    errno=0;CHECK(mount("/proc/thread-self/ns/mnt","/tmp/nsfs-mount-held",0,MS_BIND,0)==-1&&errno==EINVAL);
    mount_advance(1);mount_await(2);
    errno=0;CHECK(fcntl(mount_data,F_GETFD)==-1&&errno==EBADF);
    CHECK(setns(mount_original,0)==0);
    CHECK(getcwd(cwd,sizeof(cwd))&&strcmp(cwd,"/")==0);
    own=open("/proc/thread-self/ns/mnt",O_RDONLY|O_CLOEXEC);
    CHECK(own>=0&&identity(own,0)==mount_original_inode&&close(own)==0);
    return 0;
}
static void mount_namespace_checks(void) {
    CHECK(chdir("/")==0);umask(022);
    mount_original=open("/proc/self/ns/mnt",O_RDONLY|O_CLOEXEC);CHECK(mount_original>=0);
    mount_original_inode=identity(mount_original,0);
    CHECK(mkdir("/tmp/nsfs-mount-view",0755)==0);
    int holder=open("/tmp/nsfs-mount-held",O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);
    CHECK(holder>=0&&close(holder)==0);
    int channels[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,channels)==0);
    pid_t creator=fork();CHECK(creator>=0);
    if(creator==0) {
        CHECK(close(channels[0])==0&&unshare(CLONE_NEWNS)==0);
        CHECK(mount("tmpfs","/tmp/nsfs-mount-view","tmpfs",MS_NOSUID|MS_NODEV,0)==0);
        int data=open("/tmp/nsfs-mount-view/private",O_CREAT|O_EXCL|O_WRONLY,0600);
        CHECK(data>=0&&write(data,"private-mount",13)==13&&close(data)==0);
        int own=open("/proc/self/ns/mnt",O_RDONLY|O_CLOEXEC);CHECK(own>=0&&identity(own,0)!=mount_original_inode);
        send_fd(channels[1],own);CHECK(close(own)==0&&close(channels[1])==0);_exit(0);
    }
    CHECK(close(channels[1])==0);mount_selected=receive_fd(channels[0]);CHECK(mount_selected>=0&&close(channels[0])==0);
    int status;CHECK(waitpid(creator,&status,0)==creator&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    pthread_t worker;CHECK(pthread_create(&worker,0,mount_worker,0)==0);mount_await(1);
    char cwd[128],value[32]={0};CHECK(getcwd(cwd,sizeof(cwd))&&strcmp(cwd,"/")==0&&umask(022)==022);
    errno=0;CHECK(open("/tmp/nsfs-mount-view/private",O_RDONLY)==-1&&errno==ENOENT);
    CHECK(read(mount_data,value,sizeof(value))==13&&memcmp(value,"private-mount",13)==0&&close(mount_data)==0);
    mount_advance(2);CHECK(pthread_join(worker,0)==0);
    puts("PASS NSFS mount setns resets private thread root and cwd while sharing descriptors");
    char source[64];snprintf(source,sizeof(source),"/proc/self/fd/%d",mount_selected);
    CHECK(mount(source,"/tmp/nsfs-mount-held",0,MS_BIND,0)==0&&close(mount_selected)==0);
    holder=open("/tmp/nsfs-mount-held",O_RDONLY|O_CLOEXEC);CHECK(holder>=0);
    pid_t visitor=fork();CHECK(visitor>=0);
    if(visitor==0) {
        CHECK(setns(holder,CLONE_NEWNS)==0);
        int data=open("/tmp/nsfs-mount-view/private",O_RDONLY);char bytes[32]={0};
        CHECK(data>=0&&read(data,bytes,sizeof(bytes))==13&&memcmp(bytes,"private-mount",13)==0&&close(data)==0);
        _exit(0);
    }
    CHECK(waitpid(visitor,&status,0)==visitor&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    CHECK(close(holder)==0&&umount("/tmp/nsfs-mount-held")==0&&unlink("/tmp/nsfs-mount-held")==0);
    CHECK(close(mount_original)==0&&rmdir("/tmp/nsfs-mount-view")==0);
    puts("PASS NSFS mount namespace SCM_RIGHTS and bind handles survive creator exit without cycles");
}

static void uts_namespace_checks(void) {
    struct utsname original_name, selected_name;CHECK(uname(&original_name)==0);
    int original=open("/proc/self/ns/uts",O_RDONLY|O_CLOEXEC);CHECK(original>=0);
    ino_t original_inode=identity(original,0);check_link_kind("/proc/thread-self/ns/uts",original_inode,"uts");
    int channel[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,channel)==0);
    pid_t creator=fork();CHECK(creator>=0);
    if(creator==0) {
        CHECK(close(channel[0])==0&&unshare(CLONE_NEWUTS)==0);
        CHECK(sethostname("nsfs-host",9)==0&&setdomainname("nsfs-domain",11)==0);
        int own=open("/proc/self/ns/uts",O_RDONLY|O_CLOEXEC);CHECK(own>=0&&identity(own,0)!=original_inode);
        send_fd(channel[1],own);CHECK(close(own)==0&&close(channel[1])==0);_exit(0);
    }
    CHECK(close(channel[1])==0);int selected=receive_fd(channel[0]);CHECK(selected>=0&&close(channel[0])==0);
    int status;CHECK(waitpid(creator,&status,0)==creator&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    ino_t selected_inode=identity(selected,0);CHECK(selected_inode!=original_inode);
    CHECK(setns(selected,CLONE_NEWUTS)==0&&uname(&selected_name)==0);
    CHECK(strcmp(selected_name.nodename,"nsfs-host")==0&&strcmp(selected_name.domainname,"nsfs-domain")==0);
    check_link_kind("/proc/self/ns/uts",selected_inode,"uts");
    pid_t inherited=fork();CHECK(inherited>=0);
    if(inherited==0) {
        CHECK(uname(&selected_name)==0&&strcmp(selected_name.nodename,"nsfs-host")==0);
        check_link_kind("/proc/self/ns/uts",selected_inode,"uts");_exit(0);
    }
    CHECK(waitpid(inherited,&status,0)==inherited&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    int holder=open("/tmp/nsfs-uts-held",O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);CHECK(holder>=0&&close(holder)==0);
    char source[64];snprintf(source,sizeof(source),"/proc/self/fd/%d",selected);
    CHECK(mount(source,"/tmp/nsfs-uts-held",0,MS_BIND,0)==0&&close(selected)==0&&setns(original,0)==0);
    CHECK(uname(&selected_name)==0&&strcmp(selected_name.nodename,original_name.nodename)==0
          &&strcmp(selected_name.domainname,original_name.domainname)==0);
    holder=open("/tmp/nsfs-uts-held",O_RDONLY|O_CLOEXEC);CHECK(holder>=0&&identity(holder,0)==selected_inode);
    CHECK(setns(holder,0)==0&&uname(&selected_name)==0&&strcmp(selected_name.nodename,"nsfs-host")==0);
    CHECK(setns(original,CLONE_NEWUTS)==0&&close(holder)==0&&close(original)==0);
    CHECK(umount("/tmp/nsfs-uts-held")==0&&unlink("/tmp/nsfs-uts-held")==0);
    puts("PASS NSFS UTS handles retain actual hostname and domain after creator exit and bind lifetime");
}

static void pid_namespace_checks(void) {
    pid_t caller=getpid();int original=open("/proc/self/ns/pid",O_RDONLY|O_CLOEXEC);CHECK(original>=0);
    ino_t original_inode=identity(original,0);check_link_kind("/proc/thread-self/ns/pid",original_inode,"pid");
    int channel[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,channel)==0);
    pid_t creator=fork();CHECK(creator>=0);
    if(creator==0) {
        CHECK(close(channel[0])==0&&unshare(CLONE_NEWPID)==0);
        pid_t init=fork();CHECK(init>=0);
        if(init==0) {
            CHECK(getpid()==1);
            int own=open("/proc/self/ns/pid",O_RDONLY|O_CLOEXEC);CHECK(own>=0&&identity(own,0)!=original_inode);
            send_fd(channel[1],own);CHECK(close(own)==0);
            char finish;CHECK(read(channel[1],&finish,1)==1&&finish=='Q');
            CHECK(close(channel[1])==0);_exit(0);
        }
        CHECK(close(channel[1])==0);
        int status;CHECK(waitpid(init,&status,0)==init&&WIFEXITED(status)&&WEXITSTATUS(status)==0);_exit(0);
    }
    CHECK(close(channel[1])==0);int selected=receive_fd(channel[0]);CHECK(selected>=0);
    ino_t selected_inode=identity(selected,0);CHECK(selected_inode!=original_inode);
    CHECK(setns(selected,CLONE_NEWPID)==0&&getpid()==caller);
    check_link_kind("/proc/self/ns/pid",original_inode,"pid");
    pid_t visitor=fork();CHECK(visitor>=0);
    if(visitor==0) {
        CHECK(getpid()==2&&getppid()==0);
        check_link_kind("/proc/self/ns/pid",selected_inode,"pid");
        errno=0;CHECK(setns(original,CLONE_NEWPID)==-1&&errno==EINVAL);
        CHECK(setns(selected,0)==0&&getpid()==2);_exit(0);
    }
    CHECK(setns(original,CLONE_NEWPID)==0&&getpid()==caller);
    int status;CHECK(waitpid(visitor,&status,0)==visitor&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    puts("PASS NSFS PID setns changes future children only and prevents ancestor escape");
    CHECK(write(channel[0],"Q",1)==1&&close(channel[0])==0);
    CHECK(waitpid(creator,&status,0)==creator&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    CHECK(identity(selected,0)==selected_inode&&setns(selected,CLONE_NEWPID)==0&&getpid()==caller);
    errno=0;CHECK(fork()==-1&&errno==ENOMEM);
    CHECK(setns(original,0)==0&&close(selected)==0&&close(original)==0);
    puts("PASS NSFS held PID namespace survives init exit and rejects later fork with ENOMEM");
}

int main(void) {
    alarm(30);CHECK(unshare(CLONE_NEWNS)==0);
    int original=open("/proc/self/ns/net",O_RDONLY|O_CLOEXEC);CHECK(original>=0);
    dev_t original_device;ino_t original_inode=identity(original,&original_device);check_link("/proc/self/ns/net",original_inode);
    int link=open("/proc/thread-self/ns/net",O_PATH|O_NOFOLLOW|O_CLOEXEC);CHECK(link>=0);
    struct stat symlink;CHECK(fstat(link,&symlink)==0&&S_ISLNK(symlink.st_mode));
    struct statfs symlink_fs;CHECK(fstatfs(link,&symlink_fs)==0&&(unsigned long)symlink_fs.f_type==0x9fa0UL);
    struct statfs followed_fs;CHECK(statfs("/proc/thread-self/ns/net",&followed_fs)==0&&(unsigned long)followed_fs.f_type==0x6e736673UL);
    char link_text[128];CHECK(readlinkat(link,"",link_text,sizeof(link_text))>0&&close(link)==0);
    errno=0;CHECK(setns(original,CLONE_NEWUTS)==-1&&errno==EINVAL);
    CHECK(setns(original,0)==0);
    puts("PASS NSFS namespace inode, statfs, symlink and type validation");

    int channel[2];CHECK(socketpair(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0,channel)==0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(channel[0])==0&&unshare(CLONE_NEWNET)==0);
        int own=open("/proc/self/ns/net",O_RDONLY|O_CLOEXEC);CHECK(own>=0&&identity(own,0)!=original_inode);
        send_fd(channel[1],own);CHECK(close(own)==0&&close(channel[1])==0);_exit(0);
    }
    CHECK(close(channel[1])==0);int received=receive_fd(channel[0]);CHECK(received>=0&&close(channel[0])==0);
    int status;CHECK(waitpid(child,&status,0)==child&&WIFEXITED(status)&&WEXITSTATUS(status)==0);
    dev_t received_device;ino_t received_inode=identity(received,&received_device);
    CHECK(received_inode!=original_inode&&received_device==original_device);
    char source[64];snprintf(source,sizeof(source),"/proc/self/fd/%d",received);check_link(source,received_inode);
    CHECK(setns(received,CLONE_NEWNET)==0);check_link("/proc/self/ns/net",received_inode);
    puts("PASS NSFS SCM_RIGHTS handle keeps network namespace after creator exit");

    int mountpoint=open("/tmp/nsfs-test",O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);CHECK(mountpoint>=0&&close(mountpoint)==0);
    CHECK(mount(source,"/tmp/nsfs-test",0,MS_BIND,0)==0&&close(received)==0);
    int held=open("/tmp/nsfs-test",O_RDONLY|O_CLOEXEC);CHECK(held>=0&&identity(held,0)==received_inode);
    CHECK(setns(original,CLONE_NEWNET)==0);check_link("/proc/self/ns/net",original_inode);
    CHECK(setns(held,CLONE_NEWNET)==0);check_link("/proc/thread-self/ns/net",received_inode);
    CHECK(setns(original,CLONE_NEWNET)==0&&close(held)==0&&umount("/tmp/nsfs-test")==0&&unlink("/tmp/nsfs-test")==0);
    CHECK(close(original)==0);
    puts("PASS NSFS bind mount preserves identity and setns restores original domain");
    mount_namespace_checks();uts_namespace_checks();pid_namespace_checks();alarm(0);
    puts("NSFS TESTS PASSED");return 0;
}
