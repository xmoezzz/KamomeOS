#ifndef KAMOME_USER_POSIX_H
#define KAMOME_USER_POSIX_H

// A deliberately small libc-style interface over the Linux AArch64 syscall ABI.
// This is not a full libc or a claim of POSIX conformance. See docs/POSIX.md.
#include <stddef.h>
#include <stdint.h>
#include <stdarg.h>

typedef long ssize_t;
typedef long off_t;
typedef int pid_t;
typedef unsigned int mode_t;
typedef unsigned int uid_t;
typedef unsigned int gid_t;
typedef unsigned long nfds_t;
typedef long time_t;

extern int errno;
extern char **environ;

enum {
    EPERM=1, ENOENT=2, ESRCH=3, EINTR=4, EIO=5, ENXIO=6, E2BIG=7,
    ENOEXEC=8, EBADF=9, ECHILD=10, EAGAIN=11, ENOMEM=12, EACCES=13,
    EFAULT=14, EBUSY=16, EEXIST=17, EXDEV=18, ENODEV=19, ENOTDIR=20,
    EISDIR=21, EINVAL=22, ENFILE=23, EMFILE=24, ENOTTY=25, EFBIG=27,
    ENOSPC=28, ESPIPE=29, EROFS=30, EPIPE=32, ERANGE=34,
    EDEADLK=35, ENAMETOOLONG=36, ENOSYS=38, ENOTEMPTY=39, ELOOP=40, EOVERFLOW=75,
    ENOTSUP=95
};

#define O_RDONLY 0
#define O_WRONLY 1
#define O_RDWR 2
#define O_ACCMODE 3
#define O_CREAT 0x40
#define O_EXCL 0x80
#define O_TRUNC 0x200
#define O_APPEND 0x400
#define O_NONBLOCK 0x800
/* Linux AArch64 bits differ from the generic/x86 directory and direct bits. */
#define O_DIRECTORY 0x4000
#define O_NOFOLLOW 0x8000
#define O_DIRECT 0x10000
#define O_LARGEFILE 0x20000
#define O_CLOEXEC 0x80000
#define AT_FDCWD (-100)
#define AT_SYMLINK_NOFOLLOW 0x100
#define AT_REMOVEDIR 0x200
#define AT_EMPTY_PATH 0x1000
#define F_DUPFD 0
#define F_GETFD 1
#define F_SETFD 2
#define F_GETFL 3
#define F_SETFL 4
#define F_GETLK 5
#define F_SETLK 6
#define F_SETLKW 7
#define F_DUPFD_CLOEXEC 1030
#define F_RDLCK 0
#define F_WRLCK 1
#define F_UNLCK 2
#define FD_CLOEXEC 1
#define SEEK_SET 0
#define SEEK_CUR 1
#define SEEK_END 2

struct flock {
    short l_type, l_whence;
    off_t l_start, l_len;
    pid_t l_pid;
};
_Static_assert(sizeof(struct flock)==32 && offsetof(struct flock,l_pid)==24, "AArch64 flock layout");
#define F_OK 0
#define X_OK 1
#define W_OK 2
#define R_OK 4

#define S_IFMT 0170000u
#define S_IFREG 0100000u
#define S_IFDIR 0040000u
#define S_IFCHR 0020000u
#define S_IFIFO 0010000u
#define S_ISREG(m) (((m)&S_IFMT)==S_IFREG)
#define S_ISDIR(m) (((m)&S_IFMT)==S_IFDIR)
#define S_ISFIFO(m) (((m)&S_IFMT)==S_IFIFO)

// Linux asm-generic stat layout used by AArch64: 128 bytes.
struct stat {
    uint64_t st_dev, st_ino;
    uint32_t st_mode, st_nlink, st_uid, st_gid;
    uint64_t st_rdev, __pad1;
    int64_t st_size;
    int32_t st_blksize, __pad2;
    int64_t st_blocks, st_atime;
    uint64_t st_atime_nsec;
    int64_t st_mtime;
    uint64_t st_mtime_nsec;
    int64_t st_ctime;
    uint64_t st_ctime_nsec;
    uint32_t __unused4, __unused5;
};
_Static_assert(sizeof(struct stat)==128, "AArch64 stat size");
_Static_assert(offsetof(struct stat, st_size)==48, "AArch64 stat size offset");
_Static_assert(offsetof(struct stat, st_blocks)==64, "AArch64 stat blocks offset");

struct linux_dirent64 {
    uint64_t d_ino;
    int64_t d_off;
    uint16_t d_reclen;
    uint8_t d_type;
    char d_name[];
};
_Static_assert(offsetof(struct linux_dirent64,d_name)==19, "dirent64 name offset");
#define DT_FIFO 1
#define DT_CHR 2
#define DT_DIR 4
#define DT_REG 8

struct timespec { time_t tv_sec; long tv_nsec; };
struct timeval { time_t tv_sec; long tv_usec; };
struct iovec { void *iov_base; size_t iov_len; };
struct pollfd { int fd; short events, revents; };
struct utsname {
    char sysname[65], nodename[65], release[65], version[65], machine[65], domainname[65];
};
_Static_assert(sizeof(struct timespec)==16, "timespec wire size");
_Static_assert(sizeof(struct timeval)==16, "timeval wire size");
_Static_assert(sizeof(struct iovec)==16, "iovec wire size");
_Static_assert(sizeof(struct pollfd)==8, "pollfd wire size");
_Static_assert(sizeof(struct utsname)==390, "utsname wire size");
#define CLOCK_REALTIME 0
#define CLOCK_MONOTONIC 1
#define CLOCK_BOOTTIME 7
#define TIMER_ABSTIME 1
#define POLLIN 0x001
#define POLLOUT 0x004
#define POLLERR 0x008
#define POLLHUP 0x010
#define POLLNVAL 0x020

#define PROT_NONE 0
#define PROT_READ 1
#define PROT_WRITE 2
#define PROT_EXEC 4
#define MAP_SHARED 1
#define MAP_PRIVATE 2
#define MAP_FIXED 0x10
#define MAP_ANONYMOUS 0x20
#define MAP_FAILED ((void *)-1)
#define WNOHANG 1
#define SIGKILL 9
#define SIGSEGV 11
#define SIGPIPE 13
#define SIGTERM 15
#define SIGCHLD 17
#define WIFEXITED(s) (((s)&0x7f)==0)
#define WEXITSTATUS(s) (((s)>>8)&0xff)
#define WIFSIGNALED(s) (((s)&0x7f)!=0 && ((s)&0x7f)!=0x7f)
#define WTERMSIG(s) ((s)&0x7f)

long raw_syscall(long number, long a0, long a1, long a2, long a3, long a4, long a5);
int open(const char *path, int flags, ...);
int openat(int directory, const char *path, int flags, ...);
int close(int fd);
ssize_t read(int fd, void *buffer, size_t count);
ssize_t write(int fd, const void *buffer, size_t count);
ssize_t readv(int fd, const struct iovec *vectors, int count);
ssize_t writev(int fd, const struct iovec *vectors, int count);
ssize_t pread(int fd, void *buffer, size_t count, off_t offset);
ssize_t pwrite(int fd, const void *buffer, size_t count, off_t offset);
off_t lseek(int fd, off_t offset, int whence);
int dup(int fd);
int dup2(int oldfd, int newfd);
int dup3(int oldfd, int newfd, int flags);
int fcntl(int fd, int command, ...);
int stat(const char *path, struct stat *out);
int fstat(int fd, struct stat *out);
int fstatat(int dirfd, const char *path, struct stat *out, int flags);
int mkdir(const char *path, mode_t mode);
int mkdirat(int dirfd, const char *path, mode_t mode);
int unlink(const char *path);
int unlinkat(int dirfd, const char *path, int flags);
int rmdir(const char *path);
int rename(const char *oldpath, const char *newpath);
int renameat(int olddir, const char *oldpath, int newdir, const char *newpath);
int link(const char *oldpath, const char *newpath);
int linkat(int olddir, const char *oldpath, int newdir, const char *newpath, int flags);
int truncate(const char *path, off_t length);
int ftruncate(int fd, off_t length);
int chmod(const char *path, mode_t mode);
int fchmod(int fd, mode_t mode);
int fchmodat(int fd, const char *path, mode_t mode, int flags);
mode_t umask(mode_t mask);
int access(const char *path, int mode);
int chdir(const char *path);
int fchdir(int fd);
char *getcwd(char *buffer, size_t size);
ssize_t getdents64(int fd, void *buffer, size_t count);
int pipe(int descriptors[2]);
int pipe2(int descriptors[2], int flags);
int poll(struct pollfd *fds, nfds_t count, int timeout_ms);
int fsync(int fd);
int fdatasync(int fd);
int ioctl(int fd, unsigned long request, void *argument);
int isatty(int fd);
pid_t fork(void);
int execve(const char *path, char *const argv[], char *const envp[]);
pid_t waitpid(pid_t pid, int *status, int options);
pid_t getpid(void);
pid_t getppid(void);
pid_t gettid(void);
uid_t getuid(void);
uid_t geteuid(void);
gid_t getgid(void);
gid_t getegid(void);
int kill(pid_t pid, int signal);
int uname(struct utsname *out);
int clock_gettime(int clock, struct timespec *out);
int clock_nanosleep(int clock, int flags, const struct timespec *request, struct timespec *remaining);
int gettimeofday(struct timeval *out, void *timezone);
int nanosleep(const struct timespec *request, struct timespec *remaining);
int sched_yield(void);
void *mmap(void *address, size_t length, int protection, int flags, int fd, off_t offset);
int munmap(void *address, size_t length);
int mprotect(void *address, size_t length, int protection);
int brk(void *address);
void *sbrk(long increment);
void _exit(int code) __attribute__((noreturn));

void *memcpy(void *destination, const void *source, size_t count);
void *memmove(void *destination, const void *source, size_t count);
void *memset(void *destination, int value, size_t count);
int memcmp(const void *left, const void *right, size_t count);
size_t strlen(const char *text);
int strcmp(const char *left, const char *right);
int strncmp(const char *left, const char *right, size_t count);
void print(const char *text);
void print_number(long number);
void print_line(const char *text);
void decimal_string(unsigned long value, char buffer[24]);
long parse_decimal(const char *text);

#endif
