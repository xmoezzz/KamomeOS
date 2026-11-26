#define _GNU_SOURCE
#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>
int main(int argc,char **argv) {
    if(argc<2 || argc>3) { fputs("usage: initctl status|reload|poweroff|reboot|start NAME|stop NAME|restart NAME\n",stderr);return 2; }
    char line[256];int length=snprintf(line,sizeof line,"%s%s%s\n",argv[1],argc==3?" ":"",argc==3?argv[2]:"");
    if(length<0 || length>=(int)sizeof line)return 2;
    int fd=socket(AF_UNIX,SOCK_STREAM|SOCK_CLOEXEC,0);
    struct sockaddr_un address={.sun_family=AF_UNIX};strcpy(address.sun_path,"/run/init.sock");
    if(fd<0 || connect(fd,(struct sockaddr *)&address,sizeof address)<0) { perror("initctl connect");return 1; }
    if(write(fd,line,(size_t)length)!=length) { perror("initctl write");close(fd);return 1; }
    int status=0;bool first=true;
    for(;;) { char buffer[1024];ssize_t n=read(fd,buffer,sizeof buffer);if(n==0)break;if(n<0){if(errno==EINTR)continue;perror("initctl read");status=1;break;}if(first && n>=3 && !memcmp(buffer,"ERR",3))status=1;first=false;if(write(1,buffer,(size_t)n)!=n){status=1;break;} }
    close(fd);return status;
}
