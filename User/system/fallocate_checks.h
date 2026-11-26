#ifndef KAMOME_FALLOCATE_CHECKS_H
#define KAMOME_FALLOCATE_CHECKS_H

#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/mount.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/statfs.h>
#include <sys/utsname.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef FALLOC_FL_KEEP_SIZE
#define FALLOC_FL_KEEP_SIZE 1
#endif

#define FC_CHECK(condition) do { if (!(condition)) { \
    fprintf(stderr, "FILESYSTEM FAIL fallocate line=%d errno=%d condition=%s\n", \
            __LINE__, errno, #condition); exit(1); \
} } while (0)

enum { FC_PAGE = 4096 };

struct fc_state {
    off_t size;
    off_t position;
    blkcnt_t blocks;
    mode_t mode;
    uint64_t hash;
};

static void fc_path(char *output, size_t capacity, const char *directory, const char *name) {
    int count = snprintf(output, capacity, "%s/%s", directory, name);
    FC_CHECK(count > 0 && (size_t)count < capacity);
}

static struct fc_state fc_snapshot(int fd) {
    struct stat st;
    FC_CHECK(fstat(fd, &st) == 0);
    struct fc_state result = { st.st_size, lseek(fd, 0, SEEK_CUR), st.st_blocks,
                              st.st_mode, UINT64_C(14695981039346656037) };
    FC_CHECK(result.position >= 0);
    unsigned char bytes[256];
    for (off_t offset = 0; offset < result.size;) {
        size_t count = result.size - offset < (off_t)sizeof(bytes)
                     ? (size_t)(result.size - offset) : sizeof(bytes);
        FC_CHECK(pread(fd, bytes, count, offset) == (ssize_t)count);
        for (size_t i = 0; i < count; i++) {
            result.hash ^= bytes[i];
            result.hash *= UINT64_C(1099511628211);
        }
        offset += (off_t)count;
    }
    return result;
}

static void fc_unchanged(int fd, struct fc_state before) {
    struct fc_state after = fc_snapshot(fd);
    FC_CHECK(after.size == before.size && after.position == before.position
             && after.blocks == before.blocks && after.mode == before.mode
             && after.hash == before.hash);
}

static void fc_error(int fd, int mode, off_t offset, off_t length, int expected, int watched) {
    struct fc_state before = fc_snapshot(watched);
    errno = 0;
    int result = fallocate(fd, mode, offset, length);
    int saved_errno = errno;
    if (result != -1 || saved_errno != expected) {
        fprintf(stderr, "FILESYSTEM FAIL fallocate errno fd=%d mode=%#x offset=%lld length=%lld got=%d/%d expected=%d\n",
                fd, mode, (long long)offset, (long long)length, result, saved_errno, expected);
        exit(1);
    }
    fc_unchanged(watched, before);
}

static void fc_zeroes(int fd, off_t begin, off_t end) {
    unsigned char bytes[256];
    for (off_t offset = begin; offset < end;) {
        size_t count = end - offset < (off_t)sizeof(bytes)
                     ? (size_t)(end - offset) : sizeof(bytes);
        memset(bytes, 0xa5, sizeof(bytes));
        FC_CHECK(pread(fd, bytes, count, offset) == (ssize_t)count);
        for (size_t i = 0; i < count; i++) FC_CHECK(bytes[i] == 0);
        offset += (off_t)count;
    }
}

static void fc_data_and_aliases(const char *path) {
    int fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    FC_CHECK(fd >= 0 && write(fd, "original", 8) == 8 && lseek(fd, 77, SEEK_SET) == 77);
    FC_CHECK(fallocate(fd, 0, 0, 2 * FC_PAGE) == 0);
    struct stat st;
    FC_CHECK(fstat(fd, &st) == 0 && st.st_size == 2 * FC_PAGE && lseek(fd, 0, SEEK_CUR) == 77);
    fc_zeroes(fd, 8, st.st_size);
    FC_CHECK(posix_fallocate(fd, 0, FC_PAGE) == 0 && lseek(fd, 0, SEEK_CUR) == 77);

    int alias = open(path, O_RDWR | O_CLOEXEC);
    FC_CHECK(alias >= 0 && lseek(alias, 53, SEEK_SET) == 53);
    unsigned char *first = mmap(NULL, 4 * FC_PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    unsigned char *second = mmap(NULL, 4 * FC_PAGE, PROT_READ | PROT_WRITE, MAP_SHARED, alias, 0);
    FC_CHECK(first != MAP_FAILED && second != MAP_FAILED);
    FC_CHECK(memcmp(first, "original", 8) == 0 && memcmp(second, "original", 8) == 0);

    const off_t reserved_end = 6 * FC_PAGE + 36;
    FC_CHECK(fallocate(fd, FALLOC_FL_KEEP_SIZE, 5 * FC_PAGE + 17, FC_PAGE + 19) == 0);
    FC_CHECK(fstat(fd, &st) == 0 && st.st_size == 2 * FC_PAGE && lseek(fd, 0, SEEK_CUR) == 77);
    unsigned char byte = 0xa5;
    FC_CHECK(pread(fd, &byte, 1, st.st_size) == 0 && byte == 0xa5);

    const off_t grown = 3 * FC_PAGE + 48;
    FC_CHECK(fallocate(fd, 0, 3 * FC_PAGE + 11, 37) == 0);
    FC_CHECK(fstat(fd, &st) == 0 && st.st_size == grown && lseek(fd, 0, SEEK_CUR) == 77);
    for (off_t at = 2 * FC_PAGE; at < grown; at++) FC_CHECK(first[at] == 0 && second[at] == 0);
    first[2 * FC_PAGE + 7] = 'G';
    FC_CHECK(second[2 * FC_PAGE + 7] == 'G' && pread(fd, &byte, 1, 2 * FC_PAGE + 7) == 1 && byte == 'G');

    pid_t child = fork();
    FC_CHECK(child >= 0);
    if (child == 0) {
        FC_CHECK(fallocate(fd, 0, 4 * FC_PAGE + 3, FC_PAGE + 13) == 0);
        FC_CHECK(fstat(fd, &st) == 0 && st.st_size == 5 * FC_PAGE + 16);
        fc_zeroes(fd, grown, st.st_size);
        first[3 * FC_PAGE + 12] = 'F';
        FC_CHECK(second[3 * FC_PAGE + 12] == 'F' && lseek(fd, 0, SEEK_CUR) == 77);
        _exit(0);
    }
    int status = -1;
    FC_CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    FC_CHECK(first[3 * FC_PAGE + 12] == 'F' && second[3 * FC_PAGE + 12] == 'F');
    FC_CHECK(pread(alias, &byte, 1, 3 * FC_PAGE + 12) == 1 && byte == 'F');
    FC_CHECK(fstat(fd, &st) == 0 && st.st_size == 5 * FC_PAGE + 16);
    off_t before_growth = st.st_size;
    FC_CHECK(ftruncate(fd, reserved_end) == 0);
    fc_zeroes(fd, before_growth, reserved_end);
    FC_CHECK(memcmp(first, "original", 8) == 0 && lseek(fd, 0, SEEK_CUR) == 77 && lseek(alias, 0, SEEK_CUR) == 53);
    FC_CHECK(munmap(first, 4 * FC_PAGE) == 0 && munmap(second, 4 * FC_PAGE) == 0 && close(alias) == 0);

    int writer = open(path, O_WRONLY | O_CLOEXEC);
    FC_CHECK(writer >= 0 && lseek(writer, 91, SEEK_SET) == 91);
    struct fc_state before = fc_snapshot(fd);
    FC_CHECK(fallocate(writer, FALLOC_FL_KEEP_SIZE, 0, FC_PAGE) == 0 && lseek(writer, 0, SEEK_CUR) == 91);
    fc_unchanged(fd, before);
    FC_CHECK(close(writer) == 0 && close(fd) == 0);
    puts("PASS FILESYSTEM fallocate mode0 and KEEP_SIZE preserve bytes, offsets, shared aliases and fork visibility");
}

static void fc_errors(const char *path) {
    int fd = open(path, O_RDWR | O_CLOEXEC), ro = open(path, O_RDONLY | O_CLOEXEC);
    int opath = open(path, O_PATH | O_CLOEXEC);
    FC_CHECK(fd >= 0 && ro >= 0 && opath >= 0 && lseek(fd, 19, SEEK_SET) == 19);
    fc_error(-1, 0, 0, 1, EBADF, fd);
    fc_error(ro, 0, 0, 1, EBADF, fd);
    fc_error(opath, 0, 0, 1, EBADF, fd);
    FC_CHECK(posix_fallocate(ro, 0, 1) == EBADF);
    fc_error(fd, 0, -1, 1, EINVAL, fd);
    fc_error(fd, 0, 0, 0, EINVAL, fd);
    fc_error(fd, 0, 0, -1, EINVAL, fd);
    fc_error(fd, (int)UINT32_C(0x80000000), 0, 1, EOPNOTSUPP, fd);
    fc_error(fd, 2, 0, 1, EOPNOTSUPP, fd); // PUNCH_HOLE requires KEEP_SIZE even on Linux.
    fc_error(fd, 0, INT64_MAX, 1, EFBIG, fd);
    fc_error(fd, FALLOC_FL_KEEP_SIZE, INT64_MAX - 4095, 8192, EFBIG, fd);
    int pipes[2], sockets[2];
    FC_CHECK(pipe(pipes) == 0 && socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) == 0);
    fc_error(pipes[1], 0, 0, 1, ESPIPE, fd);
    fc_error(sockets[0], 0, 0, 1, ENODEV, fd);
    int device = open("/dev/null", O_WRONLY | O_CLOEXEC);
    FC_CHECK(device >= 0);
    fc_error(device, 0, 0, 1, ENODEV, fd);
    FC_CHECK(close(device) == 0 && close(pipes[0]) == 0 && close(pipes[1]) == 0
             && close(sockets[0]) == 0 && close(sockets[1]) == 0);
    FC_CHECK(close(opath) == 0 && close(ro) == 0 && close(fd) == 0);
    puts("PASS FILESYSTEM fallocate Linux errors leave size, blocks, data, mode and offset unchanged");
}

static void fc_truncation(const char *directory) {
    const off_t target[] = { 6, 8192, 0 };
    const blkcnt_t blocks[] = { 8, 24, 0 };
    char path[192];
    fc_path(path, sizeof(path), directory, "truncate");
    for (unsigned i = 0; i < sizeof(target) / sizeof(target[0]); i++) {
        int fd = open(path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
        FC_CHECK(fd >= 0 && write(fd, "keepme", 6) == 6 && lseek(fd, 17, SEEK_SET) == 17);
        FC_CHECK(fallocate(fd, FALLOC_FL_KEEP_SIZE, 0, 12288) == 0);
        struct stat st;
        FC_CHECK(fstat(fd, &st) == 0 && st.st_size == 6 && st.st_blocks == 24);
        FC_CHECK(ftruncate(fd, target[i]) == 0 && fstat(fd, &st) == 0);
        FC_CHECK(st.st_size == target[i] && st.st_blocks == blocks[i] && lseek(fd, 0, SEEK_CUR) == 17);
        if (target[i] != 0) {
            char bytes[6];
            FC_CHECK(pread(fd, bytes, sizeof(bytes), 0) == (ssize_t)sizeof(bytes) && memcmp(bytes, "keepme", 6) == 0);
            fc_zeroes(fd, 6, target[i]);
        }
        FC_CHECK(close(fd) == 0 && unlink(path) == 0);
    }
    puts("PASS FILESYSTEM fallocate reservations survive growth and release on same-EOF or shrinking truncate");
}

static void fc_kernel_profile(const char *directory, const char *data_path) {
    struct utsname identity;
    FC_CHECK(uname(&identity) == 0);
    if (strcmp(identity.sysname, "Kamome") != 0) {
        puts("HOST FALLOCATE: Kamome-only mount, quota, memfd and bounded-file cases are not claimed by this Linux differential");
        return;
    }

    int fd = open(data_path, O_RDWR | O_CLOEXEC);
    FC_CHECK(fd >= 0);
    fc_error(fd, 0, 128 * 1024 * 1024, 1, EFBIG, fd);
    fc_error(fd, FALLOC_FL_KEEP_SIZE, 128 * 1024 * 1024, 1, EFBIG, fd);
    fc_error(fd, 0x10, 0, 4096, EOPNOTSUPP, fd); // ZERO_RANGE is explicitly unsupported.
    FC_CHECK(close(fd) == 0);
    int memory = memfd_create("fallocate-profile", MFD_CLOEXEC);
    FC_CHECK(memory >= 0 && write(memory, "mem", 3) == 3);
    fc_error(memory, 0, 0, 4096, EOPNOTSUPP, memory);
    FC_CHECK(close(memory) == 0);

    char source[192], bound[192], original[224], alias[224], quota[192], quota_file[224];
    fc_path(source, sizeof(source), directory, "source");
    fc_path(bound, sizeof(bound), directory, "bound");
    fc_path(original, sizeof(original), source, "file");
    fc_path(alias, sizeof(alias), bound, "file");
    FC_CHECK(mkdir(source, 0700) == 0 && mkdir(bound, 0700) == 0);
    int original_fd = open(original, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    FC_CHECK(original_fd >= 0 && write(original_fd, "source", 6) == 6);
    FC_CHECK(mount(source, bound, NULL, MS_BIND, NULL) == 0);
    int alias_fd = open(alias, O_RDWR | O_CLOEXEC);
    FC_CHECK(alias_fd >= 0 && mount(NULL, bound, NULL, MS_BIND | MS_REMOUNT | MS_RDONLY, NULL) == 0);
    fc_error(alias_fd, 0, 0, 4096, EROFS, original_fd);
    fc_error(alias_fd, FALLOC_FL_KEEP_SIZE, 0, 4096, EROFS, original_fd);
    FC_CHECK(close(alias_fd) == 0 && umount(bound) == 0 && close(original_fd) == 0);
    FC_CHECK(unlink(original) == 0 && rmdir(source) == 0 && rmdir(bound) == 0);

    fc_path(quota, sizeof(quota), directory, "quota");
    fc_path(quota_file, sizeof(quota_file), quota, "file");
    FC_CHECK(mkdir(quota, 0700) == 0 && mount("tmpfs", quota, "tmpfs", 0, "size=16384") == 0);
    struct statfs empty, reserved, released;
    FC_CHECK(statfs(quota, &empty) == 0 && empty.f_bsize == FC_PAGE && empty.f_blocks == 4);
    int quota_fd = open(quota_file, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0600);
    FC_CHECK(quota_fd >= 0 && write(quota_fd, "quota!", 6) == 6);
    FC_CHECK(fallocate(quota_fd, FALLOC_FL_KEEP_SIZE, 0, 12288) == 0);
    FC_CHECK(fstatfs(quota_fd, &reserved) == 0 && reserved.f_bfree + 3 == empty.f_bfree);
    fc_error(quota_fd, FALLOC_FL_KEEP_SIZE, 0, 16385, ENOSPC, quota_fd);
    FC_CHECK(fstatfs(quota_fd, &released) == 0 && released.f_bfree == reserved.f_bfree);
    FC_CHECK(ftruncate(quota_fd, 6) == 0 && fstatfs(quota_fd, &released) == 0 && released.f_bfree + 1 == empty.f_bfree);
    FC_CHECK(close(quota_fd) == 0 && unlink(quota_file) == 0 && statfs(quota, &released) == 0
             && released.f_bfree == empty.f_bfree && umount(quota) == 0 && rmdir(quota) == 0);
    puts("PASS FILESYSTEM fallocate read-only mounts, bounded errors and real tmpfs reservation quota recovery");
}

static void run_fallocate_checks(void) {
    char directory[128], path[192];
    int count = snprintf(directory, sizeof(directory), "/tmp/kamome-fallocate-%ld", (long)getpid());
    FC_CHECK(count > 0 && (size_t)count < sizeof(directory) && mkdir(directory, 0700) == 0);
    fc_path(path, sizeof(path), directory, "data");
    fc_data_and_aliases(path);
    fc_errors(path);
    fc_truncation(directory);
    fc_kernel_profile(directory, path);
    FC_CHECK(unlink(path) == 0 && rmdir(directory) == 0);
}

#undef FC_CHECK
#endif
