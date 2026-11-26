#include "posix.h"

/* Explicit Linux AArch64 ABI declarations, including its 16-byte epoll_event.
 * This program executes real EL0 syscalls; it does not link a host socket shim. */
enum { AF_UNIX=1, SOCK_STREAM=1, SOCK_NONBLOCK=0x800, SOCK_CLOEXEC=0x80000,
       SOL_SOCKET=1, SCM_RIGHTS=1, SO_TYPE=3, SO_PEERCRED=17,
       MSG_PEEK=2, MSG_CTRUNC=8, MSG_DONTWAIT=0x40, MSG_NOSIGNAL=0x4000,
       MSG_CMSG_CLOEXEC=0x40000000, EADDRINUSE=98, ECONNREFUSED=111,
       ENOTSOCK=88, EPOLL_CTL_ADD=1, EPOLL_CTL_DEL=2, EPOLL_CTL_MOD=3,
       EFD_SEMAPHORE=1 };
#define EPOLLET 0x80000000u
#define EPOLLONESHOT 0x40000000u
struct unix_address { uint16_t family; unsigned char path[108]; };
struct message {
    void *name;
    uint32_t name_length, padding0;
    struct iovec *iov;
    size_t iov_count;
    void *control;
    size_t control_length;
    uint32_t flags, padding1;
};
/* One extra descriptor is deliberate: exercise the Linux SCM_MAX_FD boundary. */
struct control { size_t length; int level, type; int fds[254]; };
struct split_control { size_t length; int level, type; int fds[14]; };
struct epoll_event { uint32_t events, padding; uint64_t data; };
struct credentials { int pid; unsigned int uid, gid; };
_Static_assert(sizeof(struct unix_address)==110, "sockaddr_un ABI");
_Static_assert(sizeof(struct message)==56, "msghdr ABI");
_Static_assert(offsetof(struct message,control)==32, "msg_control ABI");
_Static_assert(offsetof(struct control,fds)==16, "cmsghdr ABI");
_Static_assert(sizeof(struct split_control)==72, "two aligned SCM_RIGHTS headers");
_Static_assert(sizeof(struct epoll_event)==16 && offsetof(struct epoll_event,data)==8, "AArch64 epoll ABI");

static void fail(const char *expression,int line) {
    int saved=errno;
    print("FAIL IPC line=");print_number(line);print(" errno=");print_number(saved);
    print(" check=");print_line(expression);_exit(1);
}
#define CHECK(x) do { if(!(x))fail(#x,__LINE__); } while(0)
static long result(long value) { if(value<0 && value>=-4095){errno=(int)-value;return -1;}return value; }
static int socket_create(int flags) { return (int)result(raw_syscall(198,AF_UNIX,SOCK_STREAM|flags,0,0,0,0)); }
static int socket_pair(int pair[2],int flags) { return (int)result(raw_syscall(199,AF_UNIX,SOCK_STREAM|flags,0,(long)pair,0,0)); }
static unsigned int address(struct unix_address *out,const char *name,int abstract) {
    memset(out,0,sizeof(*out));out->family=AF_UNIX;
    size_t n=strlen(name);CHECK(n<106);
    memcpy(out->path+(abstract?1:0),name,n);
    return (unsigned int)(2+n+(abstract?1:1));
}
static int bind_socket(int fd,const struct unix_address *a,unsigned int n) { return (int)result(raw_syscall(200,fd,(long)a,n,0,0,0)); }
static int listen_socket(int fd,int backlog) { return (int)result(raw_syscall(201,fd,backlog,0,0,0,0)); }
static int connect_socket(int fd,const struct unix_address *a,unsigned int n) { return (int)result(raw_syscall(203,fd,(long)a,n,0,0,0)); }
static int accept_socket(int fd,struct unix_address *a,unsigned int *n,int flags) { return (int)result(raw_syscall(242,fd,(long)a,(long)n,flags,0,0)); }
static int shutdown_socket(int fd,int how) { return (int)result(raw_syscall(210,fd,how,0,0,0,0)); }
static ssize_t send_message(int fd,struct message *message,int flags) { return (ssize_t)result(raw_syscall(211,fd,(long)message,flags,0,0,0)); }
static ssize_t receive_message(int fd,struct message *message,int flags) { return (ssize_t)result(raw_syscall(212,fd,(long)message,flags,0,0,0)); }
static int event_fd(unsigned int initial,int flags) { return (int)result(raw_syscall(19,initial,flags,0,0,0,0)); }
static int epoll_create(void) { return (int)result(raw_syscall(20,SOCK_CLOEXEC,0,0,0,0,0)); }
static int epoll_ctl(int ep,int op,int fd,uint32_t flags,uint64_t data) {
    struct epoll_event event={flags,0,data};
    return (int)result(raw_syscall(21,ep,op,fd,op==EPOLL_CTL_DEL?0:(long)&event,0,0));
}
static int epoll_wait(int ep,struct epoll_event *events,int maximum,int timeout) {
    return (int)result(raw_syscall(22,ep,(long)events,maximum,timeout,0,8));
}
static ssize_t send_fds(int fd,const void *bytes,size_t n,const int *fds,size_t count) {
    struct iovec iov={(void *)bytes,n};
    struct control control={16+4*count,SOL_SOCKET,SCM_RIGHTS,{0}};
    CHECK(count<=254);
    for(size_t i=0;i<count;i++)control.fds[i]=fds[i];
    struct message message={.iov=&iov,.iov_count=1,.control=count?&control:NULL,.control_length=count?((control.length+7)&~7UL):0};
    return send_message(fd,&message,MSG_NOSIGNAL);
}
static ssize_t receive_fds(int fd,void *bytes,size_t n,int *fds,size_t capacity,size_t *count,uint32_t *flags,int options) {
    CHECK(capacity<=254);
    struct iovec iov={bytes,n};
    struct control control={0};
    struct message message={.iov=&iov,.iov_count=1,.control=capacity?&control:NULL,.control_length=capacity?16+4*capacity:0};
    ssize_t result=receive_message(fd,&message,options);
    *count=0;*flags=message.flags;
    if(result>=0 && message.control_length>=20) {
        CHECK(control.level==SOL_SOCKET && control.type==SCM_RIGHTS && control.length>=20);
        *count=(control.length-16)/4;CHECK(*count<=capacity);
        for(size_t i=0;i<*count;i++)fds[i]=control.fds[i];
    }
    return result;
}
static void expect_exit(pid_t child) {
    int status=-1;CHECK(child>0 && waitpid(child,&status,0)==child);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status)==0);
}
static void delay(void) { struct timespec value={0,30000000};CHECK(nanosleep(&value,NULL)==0); }
static unsigned char large[16384];

static void stream_and_pressure(void) {
    int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK|SOCK_CLOEXEC)==0);
    CHECK((fcntl(pair[0],F_GETFL)&O_NONBLOCK) && fcntl(pair[1],F_GETFD)==FD_CLOEXEC);
    unsigned char bytes[32];CHECK(read(pair[0],bytes,1)==-1 && errno==EAGAIN);
    struct pollfd ready={pair[1],POLLIN|POLLOUT,0};CHECK(poll(&ready,1,0)==1 && ready.revents==POLLOUT);
    struct iovec sent[2]={{"abc",3},{"DEF",3}};struct message message={.iov=sent,.iov_count=2};
    CHECK(send_message(pair[0],&message,MSG_NOSIGNAL)==6);
    unsigned char first[2],second[4];struct iovec received[2]={{first,2},{second,4}};
    message=(struct message){.iov=received,.iov_count=2};
    CHECK(receive_message(pair[1],&message,MSG_PEEK)==6 && !memcmp(first,"ab",2) && !memcmp(second,"cDEF",4));
    CHECK(read(pair[1],bytes,2)==2 && !memcmp(bytes,"ab",2));
    CHECK(read(pair[1],bytes,8)==4 && !memcmp(bytes,"cDEF",4));
    for(size_t i=0;i<sizeof(large);i++)large[i]=(unsigned char)(i%251);
    CHECK(write(pair[0],large,sizeof(large))==(ssize_t)sizeof(large));
    CHECK(write(pair[0],"x",1)==-1 && errno==EAGAIN);
    ready=(struct pollfd){pair[0],POLLOUT,0};CHECK(poll(&ready,1,0)==0);
    CHECK(read(pair[1],large,sizeof(large))==(ssize_t)sizeof(large));
    for(size_t i=0;i<sizeof(large);i++)CHECK(large[i]==(unsigned char)(i%251));
    CHECK(shutdown_socket(pair[0],1)==0 && read(pair[1],bytes,1)==0);
    CHECK(send_fds(pair[0],"x",1,NULL,0)==-1 && errno==EPIPE);
    CHECK(write(pair[1],"y",1)==1 && read(pair[0],bytes,1)==1 && bytes[0]=='y');
    CHECK(close(pair[0])==0 && close(pair[1])==0);
    print_line("PASS IPC UNIX stream, flags, pressure, shutdown");
}

static void endpoints(void) {
    struct unix_address name,returned;unsigned int length=address(&name,"/tmp/ipc-test.sock",0);
    int listener=socket_create(SOCK_NONBLOCK),client=socket_create(0),second=socket_create(0);
    CHECK(listener>=0 && client>=0 && second>=0);
    CHECK(bind_socket(listener,&name,length)==0 && bind_socket(second,&name,length)==-1 && errno==EADDRINUSE);
    struct stat st;CHECK(stat((char *)name.path,&st)==0 && (st.st_mode&S_IFMT)==0140000);
    CHECK(listen_socket(listener,2)==0 && connect_socket(client,&name,length)==0);
    unsigned int returned_length=sizeof(returned);
    int accepted=accept_socket(listener,&returned,&returned_length,SOCK_NONBLOCK|SOCK_CLOEXEC);
    CHECK(accepted>=0 && returned_length==2 && returned.family==AF_UNIX);
    CHECK((fcntl(accepted,F_GETFL)&O_NONBLOCK) && fcntl(accepted,F_GETFD)==FD_CLOEXEC);
    CHECK(accept_socket(listener,NULL,NULL,0)==-1 && errno==EAGAIN);
    struct credentials peer={0};unsigned int peer_size=sizeof(peer);
    CHECK(result(raw_syscall(209,client,SOL_SOCKET,SO_PEERCRED,(long)&peer,(long)&peer_size,0))==0);
    CHECK(peer_size==sizeof(peer) && peer.pid==getpid() && peer.uid==0 && peer.gid==0);
    returned_length=2;
    CHECK(result(raw_syscall(205,client,(long)&returned,(long)&returned_length,0,0,0))==0 && returned_length==length);
    CHECK(close(listener)==0 && connect_socket(second,&name,length)==-1 && errno==ECONNREFUSED);
    CHECK(unlink((char *)name.path)==0 && close(client)==0 && close(accepted)==0 && close(second)==0);
    listener=socket_create(0);client=socket_create(0);length=address(&name,"ipc-abstract",1);
    name.path[5]=0; /* Abstract names are byte strings, not NUL-terminated paths. */
    CHECK(bind_socket(listener,&name,length)==0 && listen_socket(listener,1)==0 && connect_socket(client,&name,length)==0);
    accepted=accept_socket(listener,NULL,NULL,0);CHECK(accepted>=0);
    CHECK(write(client,"abstract",8)==8);char text[8];CHECK(read(accepted,text,8)==8 && !memcmp(text,"abstract",8));
    CHECK(close(listener)==0 && close(client)==0 && close(accepted)==0);
    print_line("PASS IPC pathname, abstract, accept4, peer credentials");
}

static void rights_lifetime(void) {
    int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK)==0);
    int original=open("/tmp/ipc-fd",O_CREAT|O_TRUNC|O_RDWR,0600u);
    CHECK(original>=0 && write(original,"shared-offset",13)==13 && lseek(original,0,SEEK_SET)==0 && unlink("/tmp/ipc-fd")==0);
    int invalid[2]={original,-1};CHECK(send_fds(pair[0],"bad",3,invalid,2)==-1 && errno==EBADF);
    char bytes[32];CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);
    CHECK(send_fds(pair[0],"payload",7,&original,1)==7 && close(original)==0);
    int peek[2],received[2];size_t count=0;uint32_t flags=0;
    CHECK(receive_fds(pair[1],bytes,3,peek,2,&count,&flags,MSG_PEEK|MSG_CMSG_CLOEXEC)==3 && count==1 && !memcmp(bytes,"pay",3));
    CHECK(receive_fds(pair[1],bytes,2,received,2,&count,&flags,MSG_CMSG_CLOEXEC)==2 && count==1 && !memcmp(bytes,"pa",2));
    CHECK(fcntl(received[0],F_GETFD)==FD_CLOEXEC && fcntl(peek[0],F_GETFD)==FD_CLOEXEC);
    CHECK(read(peek[0],bytes,6)==6 && !memcmp(bytes,"shared",6));
    CHECK(read(received[0],bytes,7)==7 && !memcmp(bytes,"-offset",7));
    CHECK(close(peek[0])==0 && close(received[0])==0);
    CHECK(receive_fds(pair[1],bytes,sizeof(bytes),received,2,&count,&flags,0)==5 && count==0 && !memcmp(bytes,"yload",5));
    int events[2]={event_fd(7,0),event_fd(9,0)};CHECK(events[0]>=0 && events[1]>=0);
    CHECK(send_fds(pair[0],"t",1,events,2)==1 && close(events[0])==0 && close(events[1])==0);
    CHECK(receive_fds(pair[1],bytes,1,received,1,&count,&flags,0)==1 && count==1 && (flags&MSG_CTRUNC));
    uint64_t value=0;CHECK(read(received[0],&value,8)==8 && value==7 && close(received[0])==0);
    int dropped=event_fd(0,0);CHECK(dropped>=0 && send_fds(pair[0],"d",1,&dropped,1)==1 && close(dropped)==0);
    CHECK(read(pair[1],bytes,1)==1 && bytes[0]=='d');
    CHECK(close(pair[0])==0 && close(pair[1])==0);
    print_line("PASS IPC SCM_RIGHTS ownership, ordering, CLOEXEC, truncation");
}

static void batched_rights(void) {
    /* Two 17-fd forms straddle the old 16-fd limit and its alignment padding.
     * The 28-fd case uses two cmsgs and two iovecs, as independent ABI inputs. */
    for(int variant=0;variant<3;variant++) {
        size_t n=variant==2?28:17;
        int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK)==0);
        int original=open("/tmp/ipc-batch",O_CREAT|O_TRUNC|O_RDWR,0600u);
        unsigned char contents[64];for(size_t i=0;i<sizeof(contents);i++)contents[i]=(unsigned char)i;
        CHECK(original>=0 && write(original,contents,sizeof(contents))==(ssize_t)sizeof(contents));
        CHECK(lseek(original,0,SEEK_SET)==0 && unlink("/tmp/ipc-batch")==0);
        struct iovec iov[2]={{"a",1},{"b",1}};
        struct control control={16+4*n,SOL_SOCKET,SCM_RIGHTS,{0}};
        for(size_t i=0;i<n;i++)control.fds[i]=original;
        struct split_control split[2]={{72,SOL_SOCKET,SCM_RIGHTS,{0}},{72,SOL_SOCKET,SCM_RIGHTS,{0}}};
        for(size_t i=0;i<14;i++)split[0].fds[i]=split[1].fds[i]=original;
        struct message message={.iov=iov,.iov_count=2,
            .control=variant==2?(void *)split:(void *)&control,
            .control_length=variant==2?sizeof(split):variant==0?control.length:(control.length+7)&~7UL};
        CHECK(send_message(pair[0],&message,MSG_NOSIGNAL)==2 && close(original)==0);
        int peek[28],received[28];size_t count=0;uint32_t flags=0;char bytes[2];
        CHECK(receive_fds(pair[1],bytes,2,peek,n,&count,&flags,MSG_PEEK|MSG_CMSG_CLOEXEC)==2);
        CHECK(count==n && !(flags&MSG_CTRUNC) && !memcmp(bytes,"ab",2));
        CHECK(receive_fds(pair[1],bytes,2,received,n,&count,&flags,MSG_CMSG_CLOEXEC)==2);
        CHECK(count==n && !(flags&MSG_CTRUNC) && !memcmp(bytes,"ab",2));
        for(size_t i=0;i<n;i++) {
            unsigned char byte=255;
            CHECK(fcntl(peek[i],F_GETFD)==FD_CLOEXEC && fcntl(received[i],F_GETFD)==FD_CLOEXEC);
            CHECK(read(peek[i],&byte,1)==1 && byte==(unsigned char)(i*2));
            CHECK(read(received[i],&byte,1)==1 && byte==(unsigned char)(i*2+1));
            CHECK(close(peek[i])==0 && close(received[i])==0);
        }
        CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);
        CHECK(close(pair[0])==0 && close(pair[1])==0);
    }
    print_line("PASS IPC batched 17 and 28 rights, aligned cmsgs, PEEK and shared offsets");

    int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK)==0);
    int original=event_fd(7,0);CHECK(original>=0);
    int sent[254],received[254];for(size_t i=0;i<254;i++)sent[i]=original;
    CHECK(send_fds(pair[0],"limit",5,sent,254)==-1 && errno==EINVAL);
    char bytes[8];CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);
    sent[252]=-1;
    CHECK(send_fds(pair[0],"invalid",7,sent,253)==-1 && errno==EBADF);
    CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);sent[252]=original;
    memset(large,'q',sizeof(large));CHECK(write(pair[0],large,sizeof(large))==(ssize_t)sizeof(large));
    CHECK(send_fds(pair[0],"full",4,sent,253)==-1 && errno==EAGAIN);
    CHECK(read(pair[1],large,sizeof(large))==(ssize_t)sizeof(large));
    CHECK(send_fds(pair[0],"max",3,sent,253)==3 && close(original)==0);
    size_t count=0;uint32_t flags=0;
    CHECK(receive_fds(pair[1],bytes,3,received,253,&count,&flags,MSG_PEEK|MSG_CMSG_CLOEXEC)==3);
    CHECK(count>28 && count<253 && (flags&MSG_CTRUNC) && !memcmp(bytes,"max",3));
    for(size_t i=0;i<count;i++)CHECK(fcntl(received[i],F_GETFD)==FD_CLOEXEC && close(received[i])==0);
    CHECK(receive_fds(pair[1],bytes,3,received,16,&count,&flags,MSG_CMSG_CLOEXEC)==3);
    CHECK(count==16 && (flags&MSG_CTRUNC) && !memcmp(bytes,"max",3));
    uint64_t value=0;CHECK(read(received[0],&value,8)==8 && value==7);
    for(size_t i=0;i<count;i++)CHECK(fcntl(received[i],F_GETFD)==FD_CLOEXEC && close(received[i])==0);
    CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);
    CHECK(close(pair[0])==0 && close(pair[1])==0);
    print_line("PASS IPC SCM_MAX_FD 253, 254 rejection, atomic failure and receiver truncation");
}

static void blocking_processes(void) {
    struct unix_address name;unsigned int length=address(&name,"/tmp/ipc-blocking.sock",0);
    int listener=socket_create(0);CHECK(listener>=0 && bind_socket(listener,&name,length)==0 && listen_socket(listener,2)==0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(listener)==0);delay();
        int connection=socket_create(0);CHECK(connection>=0 && connect_socket(connection,&name,length)==0);
        delay();int file=open("/tmp/ipc-cross",O_CREAT|O_TRUNC|O_RDWR,0600u);
        CHECK(file>=0 && write(file,"cross-process",13)==13 && lseek(file,0,SEEK_SET)==0 && unlink("/tmp/ipc-cross")==0);
        CHECK(send_fds(connection,"fd",2,&file,1)==2 && close(file)==0);
        char reply[2];int fds[1];size_t count;uint32_t flags;
        CHECK(receive_fds(connection,reply,2,fds,1,&count,&flags,0)==2 && !memcmp(reply,"OK",2) && count==0);
        CHECK(close(connection)==0);_exit(0);
    }
    int connection=accept_socket(listener,NULL,NULL,SOCK_CLOEXEC);CHECK(connection>=0);
    char bytes[32];int fds[2];size_t count;uint32_t flags;
    CHECK(receive_fds(connection,bytes,sizeof(bytes),fds,2,&count,&flags,MSG_CMSG_CLOEXEC)==2 && count==1);
    CHECK(read(fds[0],bytes,13)==13 && !memcmp(bytes,"cross-process",13));
    CHECK(close(fds[0])==0 && send_fds(connection,"OK",2,NULL,0)==2);
    CHECK(close(connection)==0 && close(listener)==0 && unlink((char *)name.path)==0);expect_exit(child);
    int pair[2];CHECK(socket_pair(pair,0)==0);
    memset(large,'x',sizeof(large));CHECK(write(pair[0],large,sizeof(large))==(ssize_t)sizeof(large));
    child=fork();CHECK(child>=0);
    if(child==0) {
        CHECK(close(pair[0])==0);delay();
        CHECK(read(pair[1],large,sizeof(large))==(ssize_t)sizeof(large));
        CHECK(read(pair[1],bytes,1)==1 && bytes[0]=='!');CHECK(close(pair[1])==0);_exit(0);
    }
    CHECK(close(pair[1])==0 && send_fds(pair[0],"!",1,NULL,0)==1 && close(pair[0])==0);expect_exit(child);
    print_line("PASS IPC blocking accept, recvmsg, cross-process fd passing");
}

static void events(void) {
    int event=event_fd(2,EFD_SEMAPHORE|SOCK_NONBLOCK|SOCK_CLOEXEC);CHECK(event>=0);
    uint64_t value=0;CHECK(read(event,&value,8)==8 && value==1 && read(event,&value,8)==8 && value==1);
    CHECK(read(event,&value,8)==-1 && errno==EAGAIN && read(event,&value,7)==-1 && errno==EINVAL);
    value=~0UL;CHECK(write(event,&value,8)==-1 && errno==EINVAL);CHECK(close(event)==0);
    event=event_fd(0,SOCK_NONBLOCK);int epoll=epoll_create();CHECK(event>=0 && epoll>=0);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_ADD,event,POLLIN,0x1122334455667788UL)==0);
    struct epoll_event ready[4];CHECK(epoll_wait(epoll,ready,4,0)==0);
    value=3;CHECK(write(event,&value,8)==8 && epoll_wait(epoll,ready,4,0)==1);
    CHECK(ready[0].events==POLLIN && ready[0].data==0x1122334455667788UL);
    CHECK(epoll_wait(epoll,ready,4,0)==1);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_MOD,event,POLLIN|EPOLLET,123)==0);
    CHECK(epoll_wait(epoll,ready,4,0)==1 && ready[0].data==123 && epoll_wait(epoll,ready,4,0)==0);
    CHECK(read(event,&value,8)==8 && value==3);value=1;
    CHECK(write(event,&value,8)==8 && epoll_wait(epoll,ready,4,0)==1);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_MOD,event,POLLIN|EPOLLONESHOT,456)==0);
    CHECK(epoll_wait(epoll,ready,4,0)==1 && epoll_wait(epoll,ready,4,0)==0);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_MOD,event,POLLIN,789)==0);
    int duplicate=dup(event);CHECK(duplicate>=0 && close(event)==0);
    int replacement=event_fd(0,0);CHECK(replacement==event && epoll_wait(epoll,ready,4,0)==1 && ready[0].data==789);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_DEL,replacement,0,0)==-1 && errno==ENOENT);
    CHECK(close(duplicate)==0 && epoll_wait(epoll,ready,4,0)==0);
    CHECK(epoll_ctl(epoll,EPOLL_CTL_ADD,replacement,POLLIN,999)==0);
    pid_t child=fork();CHECK(child>=0);
    if(child==0) { delay();value=1;CHECK(write(replacement,&value,8)==8);_exit(0); }
    CHECK(epoll_wait(epoll,ready,4,1000)==1 && ready[0].data==999);expect_exit(child);
    CHECK(read(replacement,&value,8)==8 && epoll_wait(epoll,ready,4,10)==0);
    CHECK(close(replacement)==0 && close(epoll)==0);
    print_line("PASS IPC eventfd and epoll, ET, ONESHOT, fd reuse");
}

static void argument_faults(void) {
    int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK)==0);
    CHECK(raw_syscall(199,AF_UNIX,SOCK_STREAM,0,1,0,0)==-EFAULT);
    CHECK(raw_syscall(211,pair[0],1,0,0,0,0)==-EFAULT);
    char bytes[8];struct iovec iov={bytes,sizeof(bytes)};
    struct control control={15,SOL_SOCKET,SCM_RIGHTS,{pair[0]}};
    struct message message={.iov=&iov,.iov_count=1,.control=&control,.control_length=24};
    CHECK(send_message(pair[0],&message,MSG_NOSIGNAL)==-1 && errno==EINVAL);
    control.length=20;control.type=99;
    CHECK(send_message(pair[0],&message,MSG_NOSIGNAL)==-1 && errno==EINVAL);
    CHECK(read(pair[1],bytes,1)==-1 && errno==EAGAIN);
    CHECK(send_fds(pair[0],"safe",4,&pair[0],1)==4);
    iov=(struct iovec){(void *)1,4};
    message=(struct message){.iov=&iov,.iov_count=1,.control=&control,.control_length=sizeof(control)};
    CHECK(receive_message(pair[1],&message,MSG_CMSG_CLOEXEC)==-1 && errno==EFAULT);
    int received[2];size_t count;uint32_t flags;
    CHECK(receive_fds(pair[1],bytes,4,received,2,&count,&flags,MSG_CMSG_CLOEXEC)==4 && !memcmp(bytes,"safe",4) && count==1);
    CHECK(close(received[0])==0 && close(pair[0])==0 && close(pair[1])==0);
    print_line("PASS IPC syscall pointer and ancillary validation");
}

static void cyclic_rights(void) {
    for(int iteration=0;iteration<12;iteration++) {
        int pair[2];CHECK(socket_pair(pair,SOCK_NONBLOCK)==0);
        int aliases[253];for(size_t i=0;i<253;i++)aliases[i]=pair[1];
        CHECK(send_fds(pair[0],"self",4,aliases,253)==4);
        if(iteration&1) {
            for(size_t i=0;i<253;i++)aliases[i]=pair[0];
            CHECK(send_fds(pair[1],"peer",4,aliases,253)==4);
        }
        CHECK(close(pair[0])==0 && close(pair[1])==0);
    }
    print_line("PASS IPC cyclic descriptor recovery");
}

int main(void) {
    stream_and_pressure();endpoints();rights_lifetime();batched_rights();blocking_processes();events();argument_faults();cyclic_rights();
    print_line("IPCTEST PASS");return 0;
}
