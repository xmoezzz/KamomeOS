#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/reboot.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

/* A small real EL0 PID 1. Configuration is deliberately separate from shell
 * parsing: each service command is executed by the installed POSIX /bin/sh.
 * No systemd unit, D-Bus, cgroup or socket-activation compatibility is claimed. */
#define SERVICES 12
#define CLIENTS 8
#define CONFIG "/etc/init.conf"
#define SOCKET "/run/init.sock"
struct service {
    char name[32], dependency[32], command[384];
    int mode; /* 0=once, 1=respawn, 2=console */
    bool wanted, completed, failed, kill_sent;
    pid_t pid, stop_group;
    unsigned starts, failures;
    unsigned long long since, next, stop_deadline;
    int status;
};
static struct service services[SERVICES];
static int count, listener=-1;
static unsigned reaped, adopted;
static bool stopping, rebooting;
static unsigned long long stop_deadline;
static volatile sig_atomic_t want_reload, want_shutdown, want_reboot;
struct client { int fd; size_t count; char line[256]; };
static struct client clients[CLIENTS];

static unsigned long long now(void) {
    struct timespec ts;
    if(clock_gettime(CLOCK_MONOTONIC,&ts)<0) return 0;
    return (unsigned long long)ts.tv_sec*1000+(unsigned long long)ts.tv_nsec/1000000;
}
static void caught(int signal) {
    if(signal==SIGHUP || signal==SIGUSR1) want_reload=1;
    if(signal==SIGTERM || signal==SIGUSR2) want_shutdown=1;
    if(signal==SIGINT) want_reboot=1;
}
static int find(struct service *table,int n,const char *name) {
    for(int i=0;i<n;i++) if(!strcmp(table[i].name,name)) return i;
    return -1;
}
static char *word(char **cursor) {
    char *p=*cursor; while(*p==' ' || *p=='\t') p++;
    if(!*p) { *cursor=p;return NULL; }
    char *start=p;while(*p && *p!=' ' && *p!='\t')p++;
    if(*p)*p++=0;
    *cursor=p;return start;
}
static int load(char *error,size_t capacity) {
    struct service fresh[SERVICES]={0};int n=0;
    FILE *file=fopen(CONFIG,"r");
    if(!file) { snprintf(error,capacity,"cannot read %s: %s",CONFIG,strerror(errno));return -1; }
    char line[512];unsigned line_number=0;
    while(fgets(line,sizeof line,file)) {
        line_number++;
        size_t length=strlen(line);
        if(length && line[length-1]=='\n')line[--length]=0;
        else if(!feof(file))goto invalid;
        char *cursor=line,*name=word(&cursor);
        if(!name || name[0]=='#')continue;
        char *mode=word(&cursor),*dependency=word(&cursor);
        while(*cursor==' ' || *cursor=='\t')cursor++;
        if(n==SERVICES || !mode || !dependency || !*cursor || strlen(name)>=32 || strlen(dependency)>=32 || strlen(cursor)>=384 || find(fresh,n,name)>=0)goto invalid;
        for(char *p=name;*p;p++)if(!((*p>='a'&&*p<='z') || (*p>='A'&&*p<='Z') || (*p>='0'&&*p<='9') || *p=='-' || *p=='_'))goto invalid;
        struct service *s=&fresh[n++];
        strcpy(s->name,name);strcpy(s->dependency,dependency);strcpy(s->command,cursor);
        s->mode=!strcmp(mode,"once")?0:!strcmp(mode,"respawn")?1:!strcmp(mode,"console")?2:-1;
        if(s->mode<0)goto invalid;
        s->wanted=true;
    }
    fclose(file);file=NULL;
    unsigned resolved=0;int consoles=0;
    for(int pass=0;pass<n;pass++)for(int i=0;i<n;i++) {
        if(resolved&(1u<<i))continue;
        int d=!strcmp(fresh[i].dependency,"-")?-1:find(fresh,n,fresh[i].dependency);
        if(d<0 && strcmp(fresh[i].dependency,"-"))goto invalid;
        if(d<0 || (resolved&(1u<<d)))resolved|=1u<<i;
    }
    if(resolved!=((1u<<n)-1))goto invalid;
    for(int i=0;i<n;i++)if(fresh[i].mode==2)consoles++;
    if(consoles!=1)goto invalid;
    /* Reject incompatible changes to live services atomically. Stop those
       services first, then reload. No live PID is silently lost or adopted. */
    for(int i=0;i<count;i++)if(services[i].pid || services[i].stop_group) {
        int j=find(fresh,n,services[i].name);
        if(j<0 || services[i].mode!=fresh[j].mode || strcmp(services[i].dependency,fresh[j].dependency) || strcmp(services[i].command,fresh[j].command)) {
            snprintf(error,capacity,"stop live service %s before changing/removing it",services[i].name);return -1;
        }
    }
    for(int i=0;i<n;i++) {
        int j=find(services,count,fresh[i].name);
        if(j>=0 && services[j].mode==fresh[i].mode && !strcmp(services[j].command,fresh[i].command) && !strcmp(services[j].dependency,fresh[i].dependency))fresh[i]=services[j];
    }
    memcpy(services,fresh,sizeof fresh);count=n;
    return 0;
invalid:
    if(file)fclose(file);
    snprintf(error,capacity,"invalid configuration/dependency cycle near line %u",line_number);return -1;
}
static bool dependency_ready(struct service *s) {
    if(!strcmp(s->dependency,"-"))return true;
    int i=find(services,count,s->dependency);
    return i>=0 && services[i].wanted && !services[i].failed && !services[i].stop_group && (services[i].mode==0?services[i].completed:services[i].pid>0);
}
static void spawn(struct service *s) {
    pid_t pid=fork();
    if(pid<0) { s->next=now()+1000;return; }
    if(!pid) {
        sigset_t empty;sigemptyset(&empty);sigprocmask(SIG_SETMASK,&empty,NULL);
        const int reset[]={SIGHUP,SIGINT,SIGQUIT,SIGTERM,SIGUSR1,SIGUSR2,SIGCHLD,SIGPIPE,SIGTTIN,SIGTTOU,SIGTSTP};
        for(size_t i=0;i<sizeof reset/sizeof *reset;i++)signal(reset[i],SIG_DFL);
        if(setsid()<0)_exit(120);
        if(s->mode==2) {
            int fd=open("/dev/console",O_RDWR|O_NOCTTY);
            if(fd<0 || ioctl(fd,TIOCSCTTY,0)<0)_exit(121);
            if(tcsetpgrp(fd,getpgrp())<0)_exit(122);
            for(int n=0;n<3;n++)if(dup2(fd,n)<0)_exit(123);
            if(fd>2)close(fd);
        } else {
            int fd=open("/dev/null",O_RDONLY);if(fd>=0) { dup2(fd,0);if(fd>2)close(fd); }
        }
        char command[400];snprintf(command,sizeof command,"exec %s",s->command);
        execl("/bin/sh","sh","-c",command,(char *)NULL);
        dprintf(2,"init: exec %s: %s\n",s->name,strerror(errno));_exit(127);
    }
    s->pid=pid;s->since=now();s->starts++;s->failed=false;
    printf("init: started %s pid=%d\n",s->name,pid);
}
static void reap(void) {
    int status;pid_t pid;
    while((pid=waitpid(-1,&status,WNOHANG))>0) {
        reaped++;bool known=false;
        for(int i=0;i<count;i++)if(services[i].pid==pid) {
            struct service *s=&services[i];known=true;s->pid=0;s->status=status;
            bool okay=WIFEXITED(status)&&WEXITSTATUS(status)==0;
            if(s->stop_group) {
                /* An explicit restart must survive reaping a once service.
                   Keep the old process group until all its children are gone. */
                s->completed=false;s->failed=false;s->failures=0;s->next=now();
            } else {
                s->completed=s->mode==0 && okay;s->failed=s->mode==0 && !okay;
                if(now()-s->since<2000)s->failures++;else s->failures=0;
                unsigned delay=100u<<(s->failures>5?5:s->failures);
                s->next=now()+delay;
            }
            if(s->mode!=0 || !okay)printf("init: reaped %s pid=%d status=%d\n",s->name,pid,status);
            break;
        }
        if(!known)adopted++;
    }
}
static void stop_service(int i,bool restart) {
    struct service *s=&services[i];s->wanted=restart;s->completed=false;s->failed=false;
    if(s->pid || s->stop_group) {
        if(!s->stop_group) {
            s->stop_group=s->pid;s->stop_deadline=now()+2000;s->kill_sent=false;
            if(kill(-s->stop_group,SIGTERM)<0 && errno==ESRCH)kill(s->pid,SIGTERM);
        }
    } else s->next=now();
}
static void advance_stops(void) {
    for(int i=0;i<count;i++) {
        struct service *s=&services[i];if(!s->stop_group)continue;
        if(!s->pid && kill(-s->stop_group,0)<0 && errno==ESRCH) {
            s->stop_group=0;s->kill_sent=false;s->next=now();continue;
        }
        if(!s->kill_sent && now()>=s->stop_deadline) {
            if(kill(-s->stop_group,SIGKILL)<0 && errno==ESRCH && s->pid)kill(s->pid,SIGKILL);
            s->kill_sent=true;
        }
    }
}
static void shutdown_begin(bool restart) {
    if(stopping)return;
    stopping=true;rebooting=restart;stop_deadline=now()+2000;
    printf("init: %s requested\n",restart?"reboot":"shutdown");
    for(int i=0;i<count;i++)stop_service(i,false);
    /* Includes adopted daemons that are outside the original service groups;
       kill(-1) excludes PID 1 and the caller in this kernel. */
    kill(-1,SIGTERM);
}
static void answer(int fd,char *request) {
    char *cursor=request,*command=word(&cursor),*name=word(&cursor);
    char reply[2048];size_t used=0;
    if(!command)snprintf(reply,sizeof reply,"ERR empty command\n");
    else if(!strcmp(command,"status")) {
        used=(size_t)snprintf(reply,sizeof reply,"INIT pid=%d reaped=%u adopted=%u state=%s\n",getpid(),reaped,adopted,stopping?"stopping":"running");
        for(int i=0;i<count && used<sizeof reply;i++) {
            struct service *s=&services[i];
            const char *state=s->stop_group?(s->wanted?"restarting":"stopping"):s->pid?"running":!s->wanted?"stopped":s->completed?"done":s->failed?"failed":dependency_ready(s)?"backoff":"waiting";
            int n=snprintf(reply+used,sizeof reply-used,"%s %s pid=%d starts=%u status=%d\n",s->name,state,s->pid,s->starts,s->status);
            if(n<0 || (size_t)n>=sizeof reply-used)break;
            used+=(size_t)n;
        }
    } else if(!strcmp(command,"reload")) {
        char error[256];if(load(error,sizeof error)<0)snprintf(reply,sizeof reply,"ERR %s\n",error);
        else snprintf(reply,sizeof reply,"OK reloaded %d services\n",count);
    } else if(!strcmp(command,"poweroff") || !strcmp(command,"reboot")) {
        snprintf(reply,sizeof reply,"OK %s\n",command);
        if(!strcmp(command,"reboot"))want_reboot=1;else want_shutdown=1;
    } else if(name && (!strcmp(command,"start") || !strcmp(command,"stop") || !strcmp(command,"restart"))) {
        int i=find(services,count,name);
        if(i<0)snprintf(reply,sizeof reply,"ERR unknown service %s\n",name);
        else if(stopping)snprintf(reply,sizeof reply,"ERR system is stopping\n");
        else {
            if(!strcmp(command,"start")) { services[i].wanted=true;services[i].failed=false;services[i].completed=false;services[i].next=now(); }
            else stop_service(i,!strcmp(command,"restart"));
            snprintf(reply,sizeof reply,"OK %s %s\n",command,name);
        }
    } else snprintf(reply,sizeof reply,"ERR use status, reload, start/stop/restart NAME, poweroff, reboot\n");
    /* Replies are bounded below the socket receive-ring size. */
    size_t length=strlen(reply),position=0;
    while(position<length) { ssize_t n=send(fd,reply+position,length-position,MSG_NOSIGNAL);if(n<=0)break;position+=(size_t)n; }
}
static void controls(void) {
    struct pollfd fds[CLIENTS+1];fds[0]=(struct pollfd){listener,POLLIN,0};
    for(int i=0;i<CLIENTS;i++)fds[i+1]=(struct pollfd){clients[i].fd,POLLIN,0};
    if(poll(fds,CLIENTS+1,50)<0)return;
    if(fds[0].revents&POLLIN) {
        int fd=accept4(listener,NULL,NULL,SOCK_NONBLOCK|SOCK_CLOEXEC);
        if(fd>=0) {
            int i;for(i=0;i<CLIENTS;i++)if(clients[i].fd<0){clients[i].fd=fd;clients[i].count=0;break;}
            if(i==CLIENTS)close(fd);
        }
    }
    for(int i=0;i<CLIENTS;i++)if(clients[i].fd>=0 && fds[i+1].revents) {
        struct client *c=&clients[i];
        ssize_t n=read(c->fd,c->line+c->count,sizeof c->line-1-c->count);
        if(n>0) {
            c->count+=(size_t)n;c->line[c->count]=0;
            char *end=strchr(c->line,'\n');
            if(end) { *end=0;answer(c->fd,c->line);close(c->fd);c->fd=-1; }
            else if(c->count==sizeof c->line-1) { close(c->fd);c->fd=-1; }
        } else if(n==0 || errno!=EAGAIN) { close(c->fd);c->fd=-1; }
    }
}
int main(void) {
    if(getpid()!=1) { fputs("init must run as PID 1\n",stderr);return 1; }
    setvbuf(stdout,NULL,_IONBF,0);setvbuf(stderr,NULL,_IONBF,0);
    struct sigaction action={.sa_handler=caught};sigemptyset(&action.sa_mask);
    const int handled[]={SIGCHLD,SIGHUP,SIGUSR1,SIGUSR2,SIGTERM,SIGINT};
    for(size_t i=0;i<sizeof handled/sizeof *handled;i++)sigaction(handled[i],&action,NULL);
    signal(SIGPIPE,SIG_IGN);
    for(int i=0;i<CLIENTS;i++)clients[i].fd=-1;
    char error[256];
    if(load(error,sizeof error)<0) { printf("init: %s; starting recovery console\n",error);
        strcpy(services[0].name,"console");strcpy(services[0].dependency,"-");strcpy(services[0].command,"/bin/sh -i");services[0].mode=2;services[0].wanted=true;count=1;
    }
    listener=socket(AF_UNIX,SOCK_STREAM|SOCK_NONBLOCK|SOCK_CLOEXEC,0);
    struct sockaddr_un address={.sun_family=AF_UNIX};strcpy(address.sun_path,SOCKET);
    unlink(SOCKET);
    if(listener<0 || bind(listener,(struct sockaddr *)&address,sizeof address)<0 || listen(listener,8)<0) {
        printf("init: control socket unavailable: %s\n",strerror(errno));if(listener>=0)close(listener);listener=-1;
    }
    puts("Kamome init: PID 1, dependency startup, child reaping, service supervision");
    for(;;) {
        reap();
        advance_stops();
        if(want_reload) { want_reload=0;if(load(error,sizeof error)<0)printf("init: reload rejected: %s\n",error); }
        if(want_shutdown || want_reboot)shutdown_begin(want_reboot!=0);
        if(!stopping)for(int i=0;i<count;i++) {
            struct service *s=&services[i];
            if(s->wanted && !s->pid && !s->stop_group && !s->completed && !s->failed && now()>=s->next && dependency_ready(s))spawn(s);
        }
        if(stopping && now()>=stop_deadline) {
            kill(-1,SIGKILL);reap();sync();reboot(rebooting?RB_AUTOBOOT:RB_POWER_OFF);
            puts("init: reboot syscall failed");stop_deadline=now()+5000;
        }
        controls();
    }
}
