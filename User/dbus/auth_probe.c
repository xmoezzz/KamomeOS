#define _GNU_SOURCE
/* Client-side probes against the real upstream daemon, never a replacement bus.
 * Protocol: https://dbus.freedesktop.org/doc/dbus-specification.html#auth-protocol
 */
#include <ctype.h>
#include <errno.h>
#include <poll.h>
#include <signal.h>
#include <stddef.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

#define CHECK(value) do { if (!(value)) { \
    fprintf(stderr,"DBUS AUTH FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); \
} } while (0)

static void write_all(int fd, const void *data, size_t count) {
    const unsigned char *bytes=data;
    while (count) {
        ssize_t amount=write(fd,bytes,count);
        if (amount<0 && errno==EINTR) continue;
        CHECK(amount>0); bytes+=amount; count-=(size_t)amount;
    }
}

static void command(int fd, const char *line) { write_all(fd,line,strlen(line)); }

static void read_line(int fd, char *line, size_t capacity) {
    size_t used=0;
    while (used+1<capacity) {
        struct pollfd pending={.fd=fd,.events=POLLIN};
        int ready;
        do { ready=poll(&pending,1,10000); } while (ready<0 && errno==EINTR);
        CHECK(ready==1 && (pending.revents&(POLLIN|POLLHUP)));
        ssize_t amount=read(fd,line+used,capacity-used-1);
        if (amount<0 && errno==EINTR) continue;
        CHECK(amount>0); used+=(size_t)amount; line[used]=0;
        char *end=strstr(line,"\r\n");
        if (end) { CHECK(end==line+used-2); return; }
    }
    CHECK(0);
}

static int connect_bus(const char *path, int show_peer) {
    struct sockaddr_un address={.sun_family=AF_UNIX};
    CHECK(strlen(path)<sizeof(address.sun_path));
    memcpy(address.sun_path,path,strlen(path)+1);
    int fd=socket(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0); CHECK(fd>=0);
    CHECK(connect(fd,(struct sockaddr *)&address,
        (socklen_t)(offsetof(struct sockaddr_un,sun_path)+strlen(path)+1))==0);
    struct ucred peer={0}; socklen_t size=sizeof(peer);
    CHECK(getsockopt(fd,SOL_SOCKET,SO_PEERCRED,&peer,&size)==0);
    CHECK(size==sizeof(peer) && peer.pid>0 && peer.uid==geteuid() && peer.gid==getegid());
    if (show_peer) {
        printf("DBUS_AUTH_SERVER_PID=%ld\n",(long)peer.pid);
        printf("DBUS_AUTH_UID=%lu\n",(unsigned long)geteuid());
    }
    const char nul=0; write_all(fd,&nul,1);
    return fd;
}

static void external_command(char *out, size_t capacity, uid_t uid) {
    char decimal[32],encoded[64];
    int length=snprintf(decimal,sizeof(decimal),"%lu",(unsigned long)uid);
    CHECK(length>0 && (size_t)length<sizeof(decimal));
    const char hex[]="0123456789abcdef";
    for (int i=0;i<length;i++) {
        unsigned char value=(unsigned char)decimal[i];
        encoded[2*i]=hex[value>>4]; encoded[2*i+1]=hex[value&15];
    }
    encoded[2*length]=0;
    int written=snprintf(out,capacity,"AUTH EXTERNAL %s\r\n",encoded);
    CHECK(written>0 && (size_t)written<capacity);
}

static void expect_ok(int fd) {
    char line[256]; read_line(fd,line,sizeof(line));
    CHECK(strlen(line)==37 && strncmp(line,"OK ",3)==0);
    for (int i=3;i<35;i++) CHECK(isxdigit((unsigned char)line[i]));
    command(fd,"BEGIN\r\n");
}

static void expect_rejected(int fd) {
    char line[256]; read_line(fd,line,sizeof(line));
    CHECK(strncmp(line,"REJECTED ",9)==0 && strstr(line,"EXTERNAL")!=NULL);
    CHECK(strstr(line,"ANONYMOUS")==NULL);
}

int main(int argc, char **argv) {
    CHECK(argc==2); CHECK(signal(SIGPIPE,SIG_IGN)!=SIG_ERR);
    char real_auth[96],forged_auth[96];
    external_command(real_auth,sizeof(real_auth),geteuid());
    external_command(forged_auth,sizeof(forged_auth),(uid_t)(geteuid()^1U));
    int fd=connect_bus(argv[1],1);
    command(fd,real_auth); expect_ok(fd); CHECK(close(fd)==0);
    puts("PASS DBUS AUTH real Unix peer credentials and EXTERNAL identity");

    fd=connect_bus(argv[1],0);
    command(fd,forged_auth); expect_rejected(fd);
    command(fd,real_auth); expect_ok(fd); CHECK(close(fd)==0);
    puts("PASS DBUS AUTH forged identity rejected before valid retry");

    fd=connect_bus(argv[1],0);
    command(fd,"AUTH ANONYMOUS 6b616d6f6d65\r\n"); expect_rejected(fd);
    command(fd,real_auth); expect_ok(fd); CHECK(close(fd)==0);
    puts("PASS DBUS AUTH anonymous mechanism rejected before valid retry");
    puts("DBUS AUTH TESTS PASSED");
    return 0;
}
