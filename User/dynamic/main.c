#define _GNU_SOURCE 1
#include <dlfcn.h>
#include <elf.h>
#include <errno.h>
#include <fcntl.h>
#include <link.h>
#include <pthread.h>
#include <semaphore.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"DYNAMIC FAIL line=%d errno=%d: %s\n",__LINE__,errno,#x); _exit(1); } } while (0)
extern int dynamic_value;
extern int dynamic_add(int);
extern int dynamic_tls(void);
extern void dynamic_set_tls(int);
extern int dynamic_zero_tls(void);
static _Thread_local int main_tls = 23;
static sem_t ready, proceed;
static int (*late_tls)(void);
static int (*late_zero)(void);
static void (*late_set)(int);
static void *worker(void *argument) {
    int value=(int)(intptr_t)argument;
    CHECK(main_tls==23 && dynamic_tls()==41 && dynamic_zero_tls());
    main_tls=100+value;dynamic_set_tls(200+value);
    CHECK(sem_post(&ready)==0 && sem_wait(&proceed)==0);
    CHECK(late_tls && late_set && late_zero && late_tls()==73 && late_zero());
    late_set(300+value);
    CHECK(late_tls()==300+value && main_tls==100+value && dynamic_tls()==200+value);
    return (void *)(intptr_t)value;
}
static int count_images(struct dl_phdr_info *information,size_t size,void *argument) {
    CHECK(size>=sizeof *information && information->dlpi_phdr && information->dlpi_phnum>0);
    ++*(int *)argument;return 0;
}
static void fixed_mappings(void) {
    int fd=open("/lib/dynamic/libdynamic-base.so",O_RDONLY|O_CLOEXEC);CHECK(fd>=0);
    unsigned char *span=mmap(NULL,12288,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANONYMOUS,-1,0);CHECK(span!=MAP_FAILED);
    span[0]=0x39;span[8192]=0x71;
    CHECK(mmap(span+4096,4096,PROT_READ,MAP_PRIVATE|MAP_FIXED,fd,0)==span+4096);
    CHECK(span[0]==0x39 && span[8192]==0x71 && memcmp(span+4096,"\177ELF",4)==0);
    errno=0;CHECK(mmap(span+4096,4096,PROT_READ,MAP_PRIVATE|MAP_FIXED_NOREPLACE,fd,0)==MAP_FAILED && errno==EEXIST);
    errno=0;CHECK(mmap(span+4096,4096,PROT_READ|PROT_WRITE|PROT_EXEC,MAP_PRIVATE|MAP_FIXED,fd,0)==MAP_FAILED && errno==EACCES);
    CHECK(memcmp(span+4096,"\177ELF",4)==0 && span[0]==0x39 && span[8192]==0x71);
    CHECK(mmap(span+4096,4096,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_FIXED,fd,0)==span+4096);
    span[4096]=0x55;unsigned char byte=0;CHECK(pread(fd,&byte,1,0)==1 && byte==0x7f);
    CHECK(close(fd)==0 && munmap(span,12288)==0);
    puts("PASS DYNAMIC file MAP_FIXED, no-replace, private writes and surrounding mappings");
}
static void immutable_private_aliases(void) {
    const char *library="/lib/dynamic/libdynamic-base.so";
    errno=0;CHECK(open(library,O_RDWR|O_CLOEXEC)==-1 && errno==EROFS);
    int fd=open(library,O_RDONLY|O_CLOEXEC);CHECK(fd>=0);
    unsigned char *private=mmap(NULL,4096,PROT_READ|PROT_EXEC,MAP_PRIVATE,fd,0);
    unsigned char *other=mmap(NULL,4096,PROT_READ,MAP_PRIVATE,fd,0);
    unsigned char *shared=mmap(NULL,4096,PROT_READ,MAP_SHARED,fd,0);
    unsigned char *none=mmap(NULL,4096,PROT_NONE,MAP_PRIVATE,fd,0);
    CHECK(private!=MAP_FAILED && other!=MAP_FAILED && shared!=MAP_FAILED && none!=MAP_FAILED);
    CHECK(memcmp(private,"\177ELF",4)==0 && memcmp(other,"\177ELF",4)==0 && memcmp(shared,"\177ELF",4)==0);

    // Locate the real loaded DSO function in its file image. A RET instruction
    // in this writable private alias must not change the running DSO's text.
    void *symbol=dlsym(RTLD_DEFAULT,"dynamic_add");Dl_info information;
    CHECK(symbol && dladdr(symbol,&information)!=0 && information.dli_fbase);
    const Elf64_Ehdr *header=(const Elf64_Ehdr *)other;
    CHECK(header->e_phentsize==sizeof(Elf64_Phdr) && header->e_phnum>0 && header->e_phnum<64);
    CHECK(header->e_phoff<4096 && header->e_phnum*sizeof(Elf64_Phdr)<=4096-header->e_phoff);
    const Elf64_Phdr *programs=(const Elf64_Phdr *)(other+header->e_phoff);
    uintptr_t relative=(uintptr_t)symbol-(uintptr_t)information.dli_fbase;
    size_t code_offset=SIZE_MAX;
    for(unsigned i=0;i<header->e_phnum;++i){
        const Elf64_Phdr *program=&programs[i];
        if(program->p_type==PT_LOAD && (program->p_flags&PF_X) && relative>=program->p_vaddr
           && relative-program->p_vaddr<program->p_filesz)
            code_offset=(size_t)(program->p_offset+relative-program->p_vaddr);
    }
    CHECK(code_offset<=4096-sizeof(uint32_t));
    uint32_t original_instruction=0;memcpy(&original_instruction,other+code_offset,sizeof original_instruction);
    CHECK(mprotect(private,4096,PROT_READ|PROT_WRITE)==0);
    private[0]=0x55;
    const uint32_t return_instruction=0xd65f03c0;
    memcpy(private+code_offset,&return_instruction,sizeof return_instruction);
    uint32_t observed_instruction=0;memcpy(&observed_instruction,other+code_offset,sizeof observed_instruction);
    CHECK(other[0]==0x7f && shared[0]==0x7f && observed_instruction==original_instruction
          && dynamic_add(3)==20 && dynamic_tls()==41 && dynamic_zero_tls());
    unsigned char file_byte=0;CHECK(pread(fd,&file_byte,1,0)==1 && file_byte==0x7f);
    errno=0;CHECK(mprotect(shared,4096,PROT_READ|PROT_WRITE)==-1 && errno==EACCES);
    errno=0;CHECK(mprotect(private,4096,PROT_READ|PROT_WRITE|PROT_EXEC)==-1 && errno==EACCES);
    CHECK(mprotect(none,4096,PROT_READ|PROT_WRITE)==0);none[0]=0x5a;
    CHECK(other[0]==0x7f && shared[0]==0x7f && dynamic_add(4)==21);

    CHECK(mprotect(private,4096,PROT_READ)==0);
    pid_t child=fork();CHECK(child>=0);
    if(!child){
        CHECK(private[0]==0x55 && other[0]==0x7f && shared[0]==0x7f && none[0]==0x5a);
        CHECK(mprotect(private,4096,PROT_READ|PROT_WRITE)==0);private[0]=0x66;
        CHECK(mprotect(other,4096,PROT_READ|PROT_WRITE)==0);other[0]=0x77;
        none[0]=0x88;
        CHECK(shared[0]==0x7f && dynamic_add(5)==22 && dynamic_tls()==41);
        _exit(0);
    }
    int status=0;CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(private[0]==0x55 && other[0]==0x7f && shared[0]==0x7f && none[0]==0x5a
          && dynamic_add(6)==23 && pread(fd,&file_byte,1,0)==1 && file_byte==0x7f);
    CHECK(munmap(private,4096)==0 && munmap(other,4096)==0 && munmap(shared,4096)==0
          && munmap(none,4096)==0 && close(fd)==0);
    puts("PASS DYNAMIC immutable private aliases, write upgrades and fork hardware isolation");
}
int main(int argc,char **argv,char **environment) {
    unsigned long loader=getauxval(AT_BASE),entry=getauxval(AT_ENTRY),phdr=getauxval(AT_PHDR),random=getauxval(AT_RANDOM);
    CHECK(loader && entry && phdr && random && loader!=entry && memcmp((const void *)loader,"\177ELF",4)==0);
    CHECK(dynamic_add(3)==20 && main_tls==23 && dynamic_tls()==41 && dynamic_zero_tls());
    if(argc==2 && strcmp(argv[1],"--child")==0)return 43;
    puts("PASS DYNAMIC real musl interpreter, main auxv, needed DSO and startup TLS");
    fixed_mappings();
    immutable_private_aliases();
    CHECK(sem_init(&ready,0,0)==0 && sem_init(&proceed,0,0)==0);
    pthread_t old[2],fresh;
    for(int i=0;i<2;++i)CHECK(pthread_create(&old[i],NULL,worker,(void *)(intptr_t)(i+1))==0);
    for(int i=0;i<2;++i)CHECK(sem_wait(&ready)==0);
    void *plugin=dlopen("/lib/dynamic/libdynamic-plugin.so",RTLD_NOW|RTLD_LOCAL);
    if(!plugin)fprintf(stderr,"dlopen: %s\n",dlerror());CHECK(plugin);
    int (*value)(void)=(int (*)(void))dlsym(plugin,"plugin_value");
    late_tls=(int (*)(void))dlsym(plugin,"plugin_tls");
    late_set=(void (*)(int))dlsym(plugin,"plugin_set_tls");
    late_zero=(int (*)(void))dlsym(plugin,"plugin_zero_tls");
    CHECK(value && value()==59 && late_tls && late_tls()==73 && late_set && late_zero && late_zero());
    main_tls=123;dynamic_set_tls(456);late_set(789);
    CHECK(pthread_create(&fresh,NULL,worker,(void *)(intptr_t)3)==0 && sem_wait(&ready)==0);
    for(int i=0;i<3;++i)CHECK(sem_post(&proceed)==0);
    for(int i=0;i<2;++i){void *result=NULL;CHECK(pthread_join(old[i],&result)==0 && (intptr_t)result==i+1);}
    void *result=NULL;CHECK(pthread_join(fresh,&result)==0 && (intptr_t)result==3);
    CHECK(main_tls==123 && dynamic_tls()==456 && late_tls()==789);
    CHECK(sem_destroy(&ready)==0 && sem_destroy(&proceed)==0);
    int images=0;CHECK(dl_iterate_phdr(count_images,&images)==0 && images>=4);
    CHECK(dlclose(plugin)==0);
    plugin=dlopen("/lib/dynamic/libdynamic-plugin.so",RTLD_NOW|RTLD_LOCAL);CHECK(plugin);
    value=(int (*)(void))dlsym(plugin,"plugin_value");CHECK(value && value()==59 && dlclose(plugin)==0);
    puts("PASS DYNAMIC dlopen relocations, constructors and TLS in existing and new threads");
    pid_t child=fork();CHECK(child>=0);
    if(!child){CHECK(main_tls==123 && dynamic_tls()==456);main_tls=5;dynamic_set_tls(6);dynamic_value=7;_exit(dynamic_add(1)==8?0:1);}
    int status=0;CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==0);
    CHECK(main_tls==123 && dynamic_tls()==456 && dynamic_value==17);
    char *arguments[]={"/bin/dynamic-test","--child",NULL};
    child=vfork();CHECK(child>=0);
    if(!child){execve(arguments[0],arguments,environment);_exit(99);}
    CHECK(waitpid(child,&status,0)==child && WIFEXITED(status) && WEXITSTATUS(status)==43);
    errno=0;CHECK(execve("/bin/dynamic-missing",arguments,environment)==-1 && errno==ENOENT);
    CHECK(main_tls==123 && dynamic_tls()==456 && dynamic_value==17);
    puts("PASS DYNAMIC fork isolation, vfork exec and missing-interpreter atomic failure");
    puts("DYNAMIC TESTS PASSED");return 0;
}
