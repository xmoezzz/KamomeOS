#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/uio.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"SEQPACKET FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
static unsigned char large[16385];

static void send_fd(int socket, int fd, const char *data, size_t length) {
    unsigned char control[CMSG_SPACE(sizeof(int))]; memset(control,0,sizeof(control));
    struct iovec vector = {(void *)data,length};
    struct msghdr message = {.msg_iov=&vector,.msg_iovlen=1,.msg_control=control,.msg_controllen=sizeof(control)};
    struct cmsghdr *header=CMSG_FIRSTHDR(&message);header->cmsg_level=SOL_SOCKET;
    header->cmsg_type=SCM_RIGHTS;header->cmsg_len=CMSG_LEN(sizeof(int));
    memcpy(CMSG_DATA(header),&fd,sizeof(fd)); CHECK(sendmsg(socket,&message,0)==(ssize_t)length);
}
static int receive_fd(int socket, char *data, size_t size, int flags, ssize_t expected, int truncated) {
    unsigned char control[CMSG_SPACE(sizeof(int))]; memset(control,0,sizeof(control));
    struct iovec vector={data,size};
    struct msghdr message={.msg_iov=&vector,.msg_iovlen=1,.msg_control=control,.msg_controllen=sizeof(control)};
    CHECK(recvmsg(socket,&message,flags|MSG_CMSG_CLOEXEC)==expected);
    CHECK(!!(message.msg_flags&MSG_TRUNC)==truncated && !(message.msg_flags&MSG_CTRUNC));
    struct cmsghdr *header=CMSG_FIRSTHDR(&message); CHECK(header && header->cmsg_level==SOL_SOCKET
        && header->cmsg_type==SCM_RIGHTS && header->cmsg_len==CMSG_LEN(sizeof(int)));
    int fd=-1;memcpy(&fd,CMSG_DATA(header),sizeof(fd));CHECK(fd>=0 && (fcntl(fd,F_GETFD)&FD_CLOEXEC));return fd;
}
static void records(void) {
    int pair[2];CHECK(socketpair(AF_UNIX,SOCK_SEQPACKET|SOCK_CLOEXEC|SOCK_NONBLOCK,0,pair)==0);
    int type=0;socklen_t size=sizeof(type);CHECK(getsockopt(pair[0],SOL_SOCKET,SO_TYPE,&type,&size)==0 && type==SOCK_SEQPACKET);
    CHECK((fcntl(pair[0],F_GETFD)&FD_CLOEXEC) && (fcntl(pair[0],F_GETFL)&O_NONBLOCK));
    struct pollfd empty_check={.fd=pair[1],.events=POLLIN};
    struct iovec empty_vectors[2]={{NULL,0},{NULL,0}};
    CHECK(writev(pair[0],NULL,0)==0 && writev(pair[0],empty_vectors,2)==0
        && poll(&empty_check,1,0)==0);
    CHECK(write(pair[0],"",0)==0 && poll(&empty_check,1,0)==1
        && recv(pair[1],large,1,0)==0 && poll(&empty_check,1,0)==0);
    struct iovec outgoing[2]={{"ab",2},{"cdef",4}};
    struct msghdr message={.msg_iov=outgoing,.msg_iovlen=2};CHECK(sendmsg(pair[0],&message,0)==6);
    CHECK(recv(pair[1],NULL,0,MSG_PEEK|MSG_TRUNC)==6 && poll(&empty_check,1,0)==1);
    struct { unsigned char left; char bytes[2]; unsigned char right; } bounded={0xa7,{0,0},0xc3};
    struct iovec incoming[2]={{bounded.bytes,1},{bounded.bytes+1,1}};
    message=(struct msghdr){.msg_iov=incoming,.msg_iovlen=2};
    CHECK(recvmsg(pair[1],&message,MSG_PEEK|MSG_TRUNC)==6 && memcmp(bounded.bytes,"ab",2)==0
        && (message.msg_flags&MSG_TRUNC) && bounded.left==0xa7 && bounded.right==0xc3);
    memset(bounded.bytes,0,2);
    CHECK(recv(pair[1],bounded.bytes,2,MSG_TRUNC)==6 && memcmp(bounded.bytes,"ab",2)==0
        && bounded.left==0xa7 && bounded.right==0xc3);
    errno=0;CHECK(recv(pair[1],large,sizeof(large),0)==-1 && errno==EAGAIN);
    CHECK(send(pair[0],"first",5,0)==5 && send(pair[0],"second",6,0)==6);
    CHECK(read(pair[1],large,2)==2 && memcmp(large,"fi",2)==0
        && read(pair[1],large,16)==6 && memcmp(large,"second",6)==0);
    CHECK(send(pair[0],"",0,0)==0);
    struct pollfd poller={.fd=pair[1],.events=POLLIN};CHECK(poll(&poller,1,0)==1);
    CHECK(read(pair[1],large,0)==0 && poll(&poller,1,0)==1 && recv(pair[1],large,1,0)==0
        && poll(&poller,1,0)==0);
    CHECK(send(pair[0],"zero",4,0)==4 && recv(pair[1],NULL,0,MSG_TRUNC)==4);
    for(size_t i=0;i<sizeof(large);i++)large[i]=(unsigned char)(i%251);
    errno=0;CHECK(send(pair[0],large,sizeof(large),0)==-1 && errno==EMSGSIZE);
    errno=0;CHECK(write(pair[0],large,sizeof(large))==-1 && errno==EMSGSIZE);
    struct iovec huge[2]={{large,8192},{large+8192,8193}};
    errno=0;CHECK(writev(pair[0],huge,2)==-1 && errno==EMSGSIZE);
    CHECK(send(pair[0],large,16000,0)==16000);
    errno=0;CHECK(send(pair[0],large,400,0)==-1 && errno==EAGAIN);
    CHECK(recv(pair[1],large,sizeof(large),0)==16000);
    errno=0;CHECK(recv(pair[1],large,sizeof(large),0)==-1 && errno==EAGAIN);
    CHECK(send(pair[0],large,400,0)==400 && recv(pair[1],large,sizeof(large),0)==400);
    CHECK(send(pair[0],"last",4,0)==4 && shutdown(pair[0],SHUT_WR)==0
        && recv(pair[1],large,sizeof(large),0)==4 && memcmp(large,"last",4)==0 && recv(pair[1],large,1,0)==0);
    CHECK(send(pair[1],"reply",5,0)==5 && recv(pair[0],large,sizeof(large),0)==5 && memcmp(large,"reply",5)==0);
    errno=0;CHECK(send(pair[0],"x",1,MSG_NOSIGNAL)==-1 && errno==EPIPE);
    CHECK(close(pair[0])==0 && close(pair[1])==0);
    puts("PASS SEQPACKET atomic records, scatter/gather, bounded TRUNC, PEEK, empty messages and half-close");
}
static void rights(void) {
    int pair[2];CHECK(socketpair(AF_UNIX,SOCK_SEQPACKET|SOCK_CLOEXEC,0,pair)==0);
    int file=open("/tmp/seqpacket-file",O_CREAT|O_EXCL|O_RDWR|O_CLOEXEC,0600);CHECK(file>=0);
    CHECK(write(file,"shared-data",11)==11 && lseek(file,0,SEEK_SET)==0 && unlink("/tmp/seqpacket-file")==0);
    send_fd(pair[0],file,"rights",6);CHECK(close(file)==0);
    char text[16]={0};int peek=receive_fd(pair[1],text,2,MSG_PEEK,2,1);CHECK(memcmp(text,"ri",2)==0);
    int taken=receive_fd(pair[1],text,1,0,1,1);CHECK(text[0]=='r');
    CHECK(read(peek,text,6)==6 && memcmp(text,"shared",6)==0
        && read(taken,text,5)==5 && memcmp(text,"-data",5)==0 && close(peek)==0);
    send_fd(pair[0],taken,"",0);CHECK(close(taken)==0);
    taken=receive_fd(pair[1],NULL,0,0,0,0);
    CHECK(lseek(taken,0,SEEK_SET)==0 && read(taken,text,11)==11 && memcmp(text,"shared-data",11)==0);
    send_fd(pair[0],taken,"",0);CHECK(close(taken)==0);
    struct msghdr message={0};CHECK(recvmsg(pair[1],&message,0)==0 && (message.msg_flags&MSG_CTRUNC));
    pid_t pid=fork();CHECK(pid>=0);
    if(!pid){
        CHECK(close(pair[0])==0);int received=receive_fd(pair[1],text,sizeof(text),0,4,0);
        CHECK(memcmp(text,"fork",4)==0 && write(received,"C",1)==1 && close(received)==0);
        CHECK(send(pair[1],"done",4,0)==4 && close(pair[1])==0);_exit(0);
    }
    CHECK(close(pair[1])==0);
    int pipefd[2];CHECK(pipe(pipefd)==0);send_fd(pair[0],pipefd[1],"fork",4);CHECK(close(pipefd[1])==0);
    CHECK(read(pipefd[0],text,1)==1 && text[0]=='C' && close(pipefd[0])==0
        && recv(pair[0],text,sizeof(text),0)==4 && memcmp(text,"done",4)==0);
    int status=0;CHECK(waitpid(pid,&status,0)==pid && WIFEXITED(status) && WEXITSTATUS(status)==0 && close(pair[0])==0);
    puts("PASS SEQPACKET real SCM_RIGHTS, shared offsets, zero-byte ancillary data and blocking cross-process transfer");
}
static void listener(void) {
    const char *name="/tmp/seqpacket-listener";
    struct sockaddr_un address={.sun_family=AF_UNIX};strcpy(address.sun_path,name);
    int server=socket(AF_UNIX,SOCK_SEQPACKET|SOCK_CLOEXEC,0);CHECK(server>=0
        && bind(server,(struct sockaddr*)&address,sizeof(address))==0 && listen(server,2)==0);
    int wrong=socket(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0);CHECK(wrong>=0);
    errno=0;CHECK(connect(wrong,(struct sockaddr*)&address,sizeof(address))==-1 && errno==EPROTOTYPE && close(wrong)==0);
    pid_t pid=fork();CHECK(pid>=0);
    if(!pid){
        CHECK(close(server)==0);int client=socket(AF_UNIX,SOCK_SEQPACKET|SOCK_CLOEXEC,0);
        CHECK(client>=0 && connect(client,(struct sockaddr*)&address,sizeof(address))==0
            && send(client,"packet",6,0)==6 && send(client,"next",4,0)==4 && close(client)==0);_exit(0);
    }
    int accepted=accept4(server,NULL,NULL,SOCK_CLOEXEC);CHECK(accepted>=0);
    int type=0;socklen_t length=sizeof(type);CHECK(getsockopt(accepted,SOL_SOCKET,SO_TYPE,&type,&length)==0 && type==SOCK_SEQPACKET);
    char data[16];CHECK(recv(accepted,data,2,0)==2 && memcmp(data,"pa",2)==0
        && recv(accepted,data,sizeof(data),0)==4 && memcmp(data,"next",4)==0 && recv(accepted,data,1,0)==0);
    int status=0;CHECK(waitpid(pid,&status,0)==pid && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(close(accepted)==0 && close(server)==0 && unlink(name)==0);
    puts("PASS SEQPACKET pathname listen/connect/accept preserve packet type and reject stream mismatch");
}
int main(void) {
    records();rights();listener();puts("SEQPACKET TESTS PASSED");return 0;
}
