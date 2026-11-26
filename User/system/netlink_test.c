#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <sched.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/epoll.h>
#include <sys/syscall.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"NETLINK FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while(0)
struct nladdr { uint16_t family,pad;uint32_t port,groups; };
struct nlheader { uint32_t length;uint16_t type,flags;uint32_t sequence,port; };
struct request { struct nlheader header;uint8_t family,pad;uint16_t type;int32_t index;uint32_t flags,change; };
static struct nladdr kernel={16,0,0,0};
static uint64_t milliseconds(void){struct timespec t;CHECK(clock_gettime(CLOCK_MONOTONIC,&t)==0);return(uint64_t)t.tv_sec*1000+(uint64_t)t.tv_nsec/1000000;}
static struct request query(uint32_t sequence){struct request r={0};r.header=(struct nlheader){sizeof(r),18,0x301,sequence,0};return r;}
static void submit(int fd,struct request *r){CHECK(sendto(fd,r,sizeof(*r),0,(void*)&kernel,sizeof(kernel))==(ssize_t)sizeof(*r));}
static void check_dump(const unsigned char *bytes,ssize_t length,uint32_t sequence,uint32_t port,int up){
    CHECK(length>20);size_t cursor=0;int links=0,done=0;
    while(cursor<(size_t)length){
        struct nlheader h;CHECK((size_t)length-cursor>=sizeof(h));memcpy(&h,bytes+cursor,sizeof(h));
        CHECK(h.length>=16&&h.length<=(size_t)length-cursor&&h.sequence==sequence&&h.port==port);
        if(h.type==16){
            CHECK(h.length>=32&&(h.flags&2));struct request link;memcpy(&link,bytes+cursor,sizeof(link));
            CHECK(link.index==1&&link.type==772&&(link.flags&8)&&((link.flags&1)!=0)==up);
            size_t attribute=32;int named=0;
            while(attribute<h.length){
                uint16_t size,type;CHECK(h.length-attribute>=4);memcpy(&size,bytes+cursor+attribute,2);memcpy(&type,bytes+cursor+attribute+2,2);
                CHECK(size>=4&&size<=h.length-attribute);
                if(type==3){CHECK(size==7&&memcmp(bytes+cursor+attribute+4,"lo",3)==0);named=1;}
                attribute+=(size+3)&~3u;
            }
            CHECK(named);links++;
        }else{int32_t error;CHECK(h.type==3&&h.length==20&&(h.flags&2));memcpy(&error,bytes+cursor+16,4);CHECK(error==0);done++;}
        cursor+=(h.length+3)&~3u;
    }
    CHECK(links==1&&done==1&&cursor==(size_t)length);
}
static void complete(int fd,uint32_t sequence,uint32_t port){
    unsigned char bytes[2048];struct nladdr sender={0};socklen_t size=sizeof(sender);
    ssize_t length=recvfrom(fd,bytes,sizeof(bytes),0,(void*)&sender,&size);
    CHECK(size==12&&sender.family==16&&sender.port==0);check_dump(bytes,length,sequence,port,1);
}
struct delayed_query { int fd;uint32_t sequence; };
static void *delayed_submit(void *argument){
    struct delayed_query *task=argument;struct timespec delay={0,15000000};
    while(nanosleep(&delay,&delay)<0)CHECK(errno==EINTR);
    struct request r=query(task->sequence);submit(task->fd,&r);return NULL;
}
static int epoll_route_socket(uint32_t *port){
    int fd=socket(16,SOCK_RAW|SOCK_NONBLOCK|SOCK_CLOEXEC,0);CHECK(fd>=0);
    struct nladdr local={16,0,0,0};CHECK(bind(fd,(void*)&local,sizeof(local))==0);
    socklen_t size=sizeof(local);CHECK(getsockname(fd,(void*)&local,&size)==0&&size==12&&local.port!=0);
    *port=local.port;return fd;
}
static void check_epoll(int fd,uint32_t port){
    int ep=epoll_create1(EPOLL_CLOEXEC);CHECK(ep>=0&&(fcntl(ep,F_GETFD)&FD_CLOEXEC));
    struct epoll_event interest={.events=EPOLLIN|EPOLLET,.data.u64=UINT64_C(0x1122334455667788)},event={0};
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,fd,&interest)==0);
    CHECK(epoll_wait(ep,&event,1,0)==0);
    uint64_t started=milliseconds();CHECK(epoll_wait(ep,&event,1,8)==0);
    CHECK(milliseconds()-started>=8&&milliseconds()-started<1000);
    struct delayed_query task={fd,300};pthread_t worker;
    CHECK(pthread_create(&worker,NULL,delayed_submit,&task)==0);
    CHECK(epoll_wait(ep,&event,1,1000)==1&&event.events==EPOLLIN&&event.data.u64==interest.data.u64);
    CHECK(pthread_join(worker,NULL)==0&&epoll_wait(ep,&event,1,0)==0);
    CHECK(recv(fd,NULL,0,MSG_PEEK|MSG_TRUNC)>20&&epoll_wait(ep,&event,1,0)==0);
    complete(fd,300,port);
    struct request r=query(301);submit(fd,&r);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLIN);
    complete(fd,301,port);CHECK(epoll_wait(ep,&event,1,0)==0);
    puts("PASS NETLINK epoll blocked wake, real timeout and edge rearm after drain");

    interest.events=EPOLLIN|EPOLLONESHOT;interest.data.u64=UINT64_C(0x8877665544332211);
    CHECK(epoll_ctl(ep,EPOLL_CTL_MOD,fd,&interest)==0);
    r=query(310);submit(fd,&r);r=query(311);submit(fd,&r);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLIN&&event.data.u64==interest.data.u64);
    CHECK(epoll_wait(ep,&event,1,0)==0);complete(fd,310,port);
    CHECK(epoll_ctl(ep,EPOLL_CTL_MOD,fd,&interest)==0&&epoll_wait(ep,&event,1,0)==1);
    complete(fd,311,port);CHECK(epoll_wait(ep,&event,1,0)==0);

    interest.events=EPOLLOUT|EPOLLET;
    CHECK(epoll_ctl(ep,EPOLL_CTL_MOD,fd,&interest)==0&&epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLOUT);
    int queued=0;
    for(;queued<64;++queued){
        r=query((uint32_t)(400+queued));
        if(sendto(fd,&r,sizeof(r),0,(void*)&kernel,sizeof(kernel))<0){CHECK(errno==EAGAIN);break;}
    }
    CHECK(queued>0&&queued<64&&epoll_wait(ep,&event,1,0)==0);
    complete(fd,400,port);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLOUT&&epoll_wait(ep,&event,1,0)==0);
    r=query((uint32_t)(400+queued));submit(fd,&r);CHECK(epoll_wait(ep,&event,1,0)==0);
    for(int i=1;i<=queued;++i)complete(fd,(uint32_t)(400+i),port);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLOUT&&epoll_wait(ep,&event,1,0)==0);
    CHECK(epoll_ctl(ep,EPOLL_CTL_DEL,fd,NULL)==0);

    uint32_t old_port,new_port;int watched=epoll_route_socket(&old_port),copy=dup(watched);CHECK(copy>=0);
    interest.events=EPOLLIN;interest.data.u64=700;
    CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,watched,&interest)==0);
    r=query(500);submit(watched,&r);CHECK(close(watched)==0);
    int replacement=epoll_route_socket(&new_port);CHECK(replacement==watched&&new_port!=old_port);
    CHECK(epoll_ctl(ep,EPOLL_CTL_DEL,replacement,NULL)<0&&errno==ENOENT);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.data.u64==700);
    interest.data.u64=701;CHECK(epoll_ctl(ep,EPOLL_CTL_ADD,replacement,&interest)==0);
    CHECK(close(copy)==0&&epoll_wait(ep,&event,1,0)==0);
    r=query(501);submit(replacement,&r);
    CHECK(epoll_wait(ep,&event,1,0)==1&&event.events==EPOLLIN&&event.data.u64==701);
    complete(replacement,501,new_port);
    CHECK(close(replacement)==0&&epoll_wait(ep,&event,1,0)==0&&close(ep)==0);
    puts("PASS NETLINK epoll one-shot, bounded queue writability and reused descriptor lifetime");
}
int main(void){
    int fd=socket(16,SOCK_RAW|SOCK_NONBLOCK|SOCK_CLOEXEC,0);CHECK(fd>=0);
    struct nladdr local={16,0,0,0};CHECK(bind(fd,(void*)&local,sizeof(local))==0);
    socklen_t size=sizeof(local);CHECK(getsockname(fd,(void*)&local,&size)==0&&size==12&&local.port!=0);
    int other=socket(16,SOCK_RAW|SOCK_CLOEXEC,0);CHECK(other>=0);
    CHECK(bind(other,(void*)&local,sizeof(local))<0&&errno==EADDRINUSE);
    struct nladdr second={16,0,0,0};CHECK(bind(other,(void*)&second,sizeof(second))==0);
    size=sizeof(second);CHECK(getsockname(other,(void*)&second,&size)==0&&second.port!=local.port&&second.port!=0);
    struct request r=query(42);submit(fd,&r);
    struct pollfd poller={fd,POLLIN|POLLOUT,0};CHECK(poll(&poller,1,0)==1&&(poller.revents&POLLIN));
    uint32_t first=0;struct nladdr sender={0};size=sizeof(sender);
    ssize_t dump_length=recvfrom(fd,&first,4,MSG_PEEK|MSG_TRUNC,(void*)&sender,&size);CHECK(dump_length>20&&first+20==(size_t)dump_length&&sender.port==0);
    unsigned char split[2048]={0};struct iovec vectors[2]={{split,7},{split+7,sizeof(split)-7}};
    struct msghdr message={0};message.msg_name=&sender;message.msg_namelen=sizeof(sender);message.msg_iov=vectors;message.msg_iovlen=2;
    CHECK(recvmsg(fd,&message,0)==dump_length&&message.msg_flags==0&&message.msg_namelen==12);check_dump(split,dump_length,42,local.port,1);
    struct nlheader header;memcpy(&header,split,sizeof(header));CHECK(header.sequence==42&&header.port==local.port&&header.type==16);
    r=query(43);submit(fd,&r);
    CHECK(syscall(SYS_recvfrom,fd,(void*)(uintptr_t)1,32,0,0,0)<0&&errno==EFAULT);
    complete(fd,43,local.port);
    CHECK(recv(fd,split,sizeof(split),0)<0&&errno==EAGAIN);
    puts("PASS NETLINK bound ports, route dump framing, peek/truncation, scatter receive and atomic EFAULT");
    check_epoll(fd,local.port);
    int enabled=1;CHECK(setsockopt(fd,270,10,&enabled,4)==0&&setsockopt(fd,270,11,&enabled,4)==0);
    r=query(44);r.header.type=17;r.header.flags=5;submit(fd,&r);
    CHECK(recv(fd,split,sizeof(split),0)==36);memcpy(&header,split,sizeof(header));int32_t error;memcpy(&error,split+16,4);
    CHECK(header.type==2&&(header.flags&0x100)&&header.sequence==44&&error==-EOPNOTSUPP);
    r=query(45);r.header.flags=1;r.index=17;submit(fd,&r);
    CHECK(recv(fd,split,sizeof(split),0)==36);memcpy(&error,split+16,4);CHECK(error==-ENODEV);
    r=query(46);r.header.length=15;CHECK(sendto(fd,&r,sizeof(r),0,(void*)&kernel,sizeof(kernel))<0&&errno==EINVAL);
    int queued=0;for(;queued<64;++queued){r=query((uint32_t)(100+queued));if(sendto(fd,&r,sizeof(r),0,(void*)&kernel,sizeof(kernel))<0){CHECK(errno==EAGAIN);break;}}
    CHECK(queued>0&&queued<64);for(int i=0;i<queued;++i)complete(fd,(uint32_t)(100+i),local.port);
    struct timeval timeout={0,5000};CHECK(setsockopt(other,SOL_SOCKET,SO_RCVTIMEO,&timeout,sizeof(timeout))==0);
    uint64_t started=milliseconds();CHECK(recv(other,split,sizeof(split),0)<0&&errno==EAGAIN);CHECK(milliseconds()-started>=5&&milliseconds()-started<1000);
    int original=open("/proc/self/ns/net",O_RDONLY|O_CLOEXEC);CHECK(original>=0);
    CHECK(unshare(CLONE_NEWNET)==0);
    int isolated=socket(16,SOCK_RAW|SOCK_NONBLOCK|SOCK_CLOEXEC,0);CHECK(isolated>=0);
    struct nladdr own={16,0,local.port,0};CHECK(bind(isolated,(void*)&own,sizeof(own))==0);
    r=query(70);submit(isolated,&r);ssize_t n=recv(isolated,split,sizeof(split),0);check_dump(split,n,70,own.port,0);
    r=query(71);r.header.type=16;r.header.flags=5;r.index=1;r.flags=1;r.change=1;submit(isolated,&r);
    CHECK(recv(isolated,split,sizeof(split),0)==52);memcpy(&error,split+16,4);CHECK(error==0);
    r=query(72);submit(isolated,&r);complete(isolated,72,own.port);
    r=query(73);submit(fd,&r);complete(fd,73,local.port);
    CHECK(setns(original,CLONE_NEWNET)==0&&close(original)==0&&close(isolated)==0);
    puts("PASS NETLINK real loopback configuration and network namespace port isolation");
    CHECK(close(other)==0&&close(fd)==0);
    puts("PASS NETLINK truthful errors, capped ACKs, bounded queue pressure and blocking receive timeout");
    puts("NETLINK TESTS PASSED");return 0;
}
