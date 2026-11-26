#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/auxv.h>
#include <sys/mman.h>
#include <sys/random.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr,"EXEC FAIL line=%d errno=%d\n",__LINE__,errno); exit(1); } } while (0)
static char *environment[] = {"KAMOME_EXEC_TOKEN=real-image", "PATH=/bin:/sbin", NULL};

static volatile unsigned char sparse_bss[32UL * 1024 * 1024] __attribute__((aligned(4096)));
static volatile unsigned char initialized_data[5000] = {[0] = 0xa5, [4999] = 0x5a};

static ssize_t available_random(void *buffer, size_t count) {
    for (unsigned attempt = 0; attempt < 1000; ++attempt) {
        ssize_t amount = getrandom(buffer, count, GRND_NONBLOCK);
        if (amount >= 0) return amount;
        CHECK(errno == EAGAIN || errno == EINTR);
        CHECK(usleep(1000) == 0);
    }
    CHECK(0); return -1;
}

static void fragmented_exec_entropy(void) {
    unsigned char bytes[4096];
    CHECK(available_random(bytes, sizeof(bytes)) > 0);
    // The QEMU virtio-rng completion is 4096 bytes. Leave exactly one byte in
    // the freshly refilled buffer before the Go-style vfork/exec launch.
    CHECK(available_random(bytes, sizeof(bytes) - 1) == (ssize_t)(sizeof(bytes) - 1));
    char *args[] = {"exec-test", "entropy-child", NULL};
    pid_t pid = vfork(); CHECK(pid >= 0);
    if (!pid) { execve("/proc/self/exe", args, environment); _exit(110); }
    int status = 0;
    CHECK(waitpid(pid, &status, 0) == pid && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    puts("PASS EXEC complete AT_RANDOM after fragmented entropy and vfork/exec");
}

static unsigned bss_resident_pages(void) {
    unsigned char residency[sizeof(sparse_bss) / 4096];
    CHECK(mincore((void *)sparse_bss, sizeof(sparse_bss), residency) == 0);
    unsigned present = 0;
    for (size_t index = 0; index < sizeof(residency); ++index) present += residency[index] & 1;
    return present;
}

static void demand_zero_bss(int check_fork) {
    CHECK(initialized_data[0] == 0xa5 && initialized_data[4999] == 0x5a);
    CHECK(bss_resident_pages() == 0);
    CHECK(sparse_bss[0] == 0 && sparse_bss[sizeof(sparse_bss) / 2] == 0
        && sparse_bss[sizeof(sparse_bss) - 1] == 0);
    sparse_bss[0] = 0x41; sparse_bss[sizeof(sparse_bss) - 1] = 0x7f;
    CHECK(bss_resident_pages() == 3);
    if (!check_fork) return;
    pid_t child = fork(); CHECK(child >= 0);
    if (!child) {
        CHECK(bss_resident_pages() == 3 && sparse_bss[0] == 0x41);
        CHECK(sparse_bss[4096] == 0 && bss_resident_pages() == 4);
        sparse_bss[0] = 0x5a;
        _exit(0);
    }
    int status = 0;
    CHECK(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0);
    CHECK(bss_resident_pages() == 3 && sparse_bss[0] == 0x41);
    puts("PASS EXEC demand-zero ELF BSS, sparse first touch and private fork inheritance");
}

static void copy_image(int output) {
    int input = open("/proc/self/exe", O_RDONLY | O_CLOEXEC); CHECK(input >= 0);
    char bytes[4096];
    for (;;) {
        ssize_t amount = read(input, bytes, sizeof(bytes));
        if (amount < 0 && errno == EINTR) continue;
        CHECK(amount >= 0); if (!amount) break;
        ssize_t done = 0;
        while (done < amount) {
            ssize_t written = write(output, bytes + done, (size_t)(amount - done));
            if (written < 0 && errno == EINTR) continue;
            CHECK(written > 0); done += written;
        }
    }
    CHECK(close(input) == 0);
}

static int child(int argc, char **argv) {
    CHECK(argc == 5 && getenv("KAMOME_EXEC_TOKEN")
        && strcmp(getenv("KAMOME_EXEC_TOKEN"), "real-image") == 0);
    int closed = atoi(argv[3]);
    if (closed >= 0) { errno = 0; CHECK(fcntl(closed, F_GETFD) == -1 && errno == EBADF); }
    if (strcmp(argv[2], "bare") == 0) return 73;
    struct stat identity;
    int executable = open("/proc/self/exe", O_RDONLY | O_CLOEXEC); CHECK(executable >= 0);
    CHECK(fstat(executable, &identity) == 0 && (uint64_t)identity.st_ino == strtoull(argv[4], NULL, 10));
    unsigned char magic[4]; CHECK(read(executable, magic, sizeof(magic)) == 4
        && memcmp(magic, "\177ELF", 4) == 0 && close(executable) == 0);
    if (strcmp(argv[2], "chroot") == 0) {
        int proc = open("/proc/self", O_PATH | O_DIRECTORY | O_CLOEXEC); CHECK(proc >= 0);
        CHECK(chroot("/tmp/exec-test/root") == 0 && chdir("/") == 0);
        int fd = openat(proc, "exe", O_PATH | O_CLOEXEC); CHECK(fd >= 0);
        CHECK(fstat(fd, &identity) == 0 && (uint64_t)identity.st_ino == strtoull(argv[4], NULL, 10));
        char number[24]; CHECK(snprintf(number, sizeof(number), "%d", fd) > 0);
        char *args[] = {"exec-test", "child", "bare", number, argv[4], NULL};
        syscall(SYS_execveat, fd, "", args, environment, AT_EMPTY_PATH);
        CHECK(0);
    }
    return 73;
}

static void launch(int fd, const char *path, int flags, const char *label,
                   uint64_t inode, int closed) {
    pid_t pid = fork(); CHECK(pid >= 0);
    if (!pid) {
        char number[24], identity[32];
        CHECK(snprintf(number, sizeof(number), "%d", closed) > 0
            && snprintf(identity, sizeof(identity), "%llu", (unsigned long long)inode) > 0);
        char *args[] = {"exec-test", "child", (char *)label, number, identity, NULL};
        syscall(SYS_execveat, fd, path, args, environment, flags);
        CHECK(0);
    }
    int status = 0; CHECK(waitpid(pid, &status, 0) == pid
        && WIFEXITED(status) && WEXITSTATUS(status) == 73);
}

int main(int argc, char **argv) {
    unsigned long random_address = getauxval(AT_RANDOM);
    CHECK(random_address != 0 && (random_address & 15) == 0);
    volatile unsigned char random_tail = ((const unsigned char *)random_address)[15];
    (void)random_tail;
    demand_zero_bss(argc == 1);
    if (argc == 2 && strcmp(argv[1], "entropy-child") == 0) return 0;
    if (argc > 1 && strcmp(argv[1], "child") == 0) return child(argc, argv);
    fragmented_exec_entropy();
    CHECK(mkdir("/tmp/exec-test", 0755) == 0 && mkdir("/tmp/exec-test/root", 0755) == 0);
    int output = open("/tmp/exec-test/image", O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, 0755);
    CHECK(output >= 0); copy_image(output);
    char *invalid[] = {"exec-test", NULL};
    errno = 0; CHECK(syscall(SYS_execveat, output, "", invalid, environment, AT_EMPTY_PATH) == -1 && errno == ETXTBSY);
    CHECK(close(output) == 0);
    struct stat identity; CHECK(stat("/tmp/exec-test/image", &identity) == 0);
    int directory = open("/tmp/exec-test", O_PATH | O_DIRECTORY | O_CLOEXEC); CHECK(directory >= 0);
    launch(directory, "image", 0, "relative", (uint64_t)identity.st_ino, directory);
    launch(-99, "/tmp/exec-test/image", 0, "absolute", (uint64_t)identity.st_ino, -1);
    CHECK(symlink("image", "/tmp/exec-test/link") == 0);
    errno = 0; CHECK(syscall(SYS_execveat, directory, "link", invalid, environment, AT_SYMLINK_NOFOLLOW) == -1 && errno == ELOOP);
    errno = 0; CHECK(syscall(SYS_execveat, directory, "image", invalid, environment, 2) == -1 && errno == EINVAL);
    int pinned = open("/tmp/exec-test/image", O_PATH | O_CLOEXEC); CHECK(pinned >= 0);
    CHECK(unlink("/tmp/exec-test/image") == 0);
    launch(pinned, "", AT_EMPTY_PATH, "unlinked", (uint64_t)identity.st_ino, pinned);
    launch(pinned, "", AT_EMPTY_PATH, "chroot", (uint64_t)identity.st_ino, pinned);
    CHECK(close(pinned) == 0 && close(directory) == 0 && unlink("/tmp/exec-test/link") == 0);
    puts("PASS EXEC dirfd, O_PATH, nofollow, CLOEXEC, unlinked inode and proc-exe after chroot");
    int memory = memfd_create("exec-test", MFD_CLOEXEC | MFD_ALLOW_SEALING); CHECK(memory >= 0);
    copy_image(memory); CHECK(fstat(memory, &identity) == 0);
    CHECK(fcntl(memory, F_ADD_SEALS, F_SEAL_SEAL | F_SEAL_GROW | F_SEAL_SHRINK | F_SEAL_WRITE) == 0);
    launch(memory, "", AT_EMPTY_PATH, "memfd", (uint64_t)identity.st_ino, memory);
    CHECK(close(memory) == 0);
    puts("PASS EXEC sealed page-backed memfd executes real ELF with arguments and environment");
    CHECK(rmdir("/tmp/exec-test/root") == 0 && rmdir("/tmp/exec-test") == 0);
    puts("EXEC TESTS PASSED"); return 0;
}
