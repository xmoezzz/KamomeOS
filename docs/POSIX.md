# Kamome 0.5：用户态 ABI 与 POSIX 支持范围

## POSIX development build

The SMP development build adds process-owned `fcntl` byte-range locks on
regular files and memfds, `SCHED_OTHER` scheduling controls, and process and
thread CPU clocks. It also supports relative and absolute POSIX timers on
`CLOCK_REALTIME`, `CLOCK_MONOTONIC`, and `CLOCK_BOOTTIME`, with `SIGEV_NONE`,
`SIGEV_SIGNAL`, and the Linux `SIGEV_THREAD_ID` notification path. The guest
test checks delivered signal information and timer overruns as well as record
lock ownership, blocking, deadlock detection, and release on close and exit.

Start the supplied kernel with `bash scripts/run.sh` and use `initctl poweroff`
from the guest. Run `make posix-test` to exercise the EL0 regression suite.
To relink using the bundled userland payloads, select Swift 6.2.1 and run
`KAMOME_REUSE_USERLAND=1 make build`. After editing the freestanding test
programs, rebuild them first with `bash User/build.sh`, setting `CLANG` and
`LD_LLD` to the cross-capable tool executables.

The compatibility tables below describe the 0.5 baseline.

Kamome 0.5 提供 **BusyBox 1.38.0 ash、Rust Yash-rs 3.7.0 和静态 musl 1.2.5**。
这些上游程序实际在 AArch64 EL0 执行，通过 `SVC #0` 进入 Embedded Swift
内核。地址空间、进程、文件系统、信号、终端和调度由本工程实现。
正常启动先运行 EL0 的 PID 1 `/sbin/init`，再由其管理 `/bin/sh -i`。
用户线程和 UNIX IPC 已有实际测试；原内核命令行保留为 rescue 模式。
构建、源码来源和 applet 名单见 [USERLAND.md](USERLAND.md)。

**这是有明确范围和资源上限的 POSIX/Linux ABI 实现，尚不是完整 POSIX 系统，
也没有通过 POSIX 一致性认证。** 链接了真实 musl，不等于 musl 所依赖的每项
内核功能均已提供；采用 Linux AArch64 的调用编号和结构布局，也不表示任意
Linux 二进制程序都能直接运行。

本文说明当前代码的能力。实际构建的 ELF 哈希、运行结果和 UART 日志统一见
[TESTING.md](TESTING.md)，不在这里重复旧版本的通过次数或二进制标识。

## 使用当前用户环境

在正常启动后的 ash 提示符下，可直接运行：

```sh
busybox --help
yash3 --version
initctl status
/bin/pthread-test
/bin/ipc-test
/bin/libc-test
/bin/posix-test
/bin/signal-test
/bin/mmap-test
/bin/wayland-test
/bin/process-control-test

printf 'pear\napple\npear\n' | sort | head -n 1
printf 'hello\n' >/tmp/message
cat /tmp/message

sleep 60
# 按 Ctrl-Z 后，依次输入 jobs、bg、fg；回到前台后按 Ctrl-C。
```

`/bin/libc-test` 使用真实 musl，检查 TLS、分配器、格式化 I/O、FILE 流、目录流、
fork 和信号。`/bin/posix-test`、`/bin/exec-child`、`/bin/fault-test` 和
`/bin/signal-test` 使用项目保留的小型 ABI 测试运行库，便于精确构造边界输入；
它们不是正常 shell 所使用的 libc。

内核调试命令 `vmtest`、`threads`、`mem`、`run`、`posixtest` 等，需要以
QEMU 参数 `-append kamome.rescue=1` 启动救援控制台后使用。
它们不是 ash 语言的扩展。正常关机使用 `initctl poweroff`；`poweroff -f` 直接调用机器控制接口。

## ELF、MMU 与进程映像

内核为用户进程建立独立的 AArch64 stage-1 页表，页大小为 4 KiB。
内核 RAM、页表和 MMIO 不允许 EL0 访问；内核代码只读可执行，其他内核 RAM
不可执行。用户 ELF 装载段按其 R/W/X 权限映射，用户栈不可执行，同时可写和
可执行的映射被拒绝。系统调用经检查后复制用户内存，不直接解引用用户指针。
映射、权限、范围、溢出或跨页检查失败时返回 `EFAULT`。
实现和权限模型见 [MMU.md](MMU.md)。

支持 little-endian AArch64 `ET_EXEC`、静态 PIE `ET_DYN` 和带 `PT_INTERP` 的动态映像。
静态 PIE 的 CRT 负责自身重定位；动态映像则由内核装入当前文件系统中的真实解释器，
先进入解释器入口，再由上游 musl 完成共享对象装载、重定位和程序启动。`AT_ENTRY`
与程序头描述主映像，`AT_BASE` 描述解释器 load bias。解释器路径、权限、段边界和
重复 PT_INTERP 均经过检查，装载失败保留旧映像。实际动态运行时还验证 DT_NEEDED、
dlopen/dlsym、构造函数和模块 TLS；实现与夹具见 [Process.swift](../Sources/Process.swift)
和 [User/dynamic/main.c](../User/dynamic/main.c)。
项目静态链接脚本使用 `0x100000000`，也接受经过范围检查的低地址 Linux ELF；
用户栈顶为 `0x108000000`，栈容量为 1 MiB。程序头表必须能被用户态读取；
若独立 ABI 测试 ELF 没有把它包含在 `PT_LOAD` 中，装载器提供只读副本。
最多接受 64 个程序头，段范围和文件边界均在分配及复制前校验。

ELF 文件内容及其最后一个不完整页立即装载；后续完整 BSS 页保留为按需清零的私有
匿名区，首次合法访问才分配物理页。fork 保持未触碰的 BSS 预留稀疏，复制已驻留私有页。
实际 exec 专项使用 32 MiB BSS 验证初始零驻留、分散访问、子进程独立写入和资源恢复。

musl 的启动代码或动态解释器通过 `AT_PHDR` 等信息建立初始线程控制块、
初始化 TLS 并设置 `TPIDR_EL0`；动态模块的 TLS 分配与查找由真实 musl 实现。
内核在上下文切换时保存和恢复该寄存器，
`fork` 继承当前值，成功 `execve` 重置为 0，随后由新映像的 musl 启动代码初始化。
同进程的 pthread 各有独立 TLS/errno 与 `TPIDR_EL0`，共享同一地址空间。
真实 musl 的创建、join、detach、同步和取消点路径见 [THREADS.md](THREADS.md)。

`fork` 立即复制普通私有用户页，子进程的私有栈、全局变量和私有匿名映射随后独立变化。
只读启动归档的私有 R/RX 文件映射可共享不可变缓存页，fork 也可保留这些只读别名；
`mprotect` 增加写权限时先准备全部私有副本，再提交权限与映射变化，分配失败不改变
原映射。初始可写私有映射直接从归档复制，已经私有化后再降为只读的页仍按私有页
处理。真实 EL0 测试验证别名修改不会影响其他进程、文件或已装入的 DSO。
当前没有通用的写故障触发 COW。多线程进程 fork 时仅调用线程进入子进程，子进程有新的 PID/TID。
`vfork` 共享地址空间，并使父调用线程等待子进程成功 exec 或退出。pthread 使用明确
支持的 `CLONE_VM | CLONE_FS | CLONE_FILES | CLONE_SIGHAND | CLONE_THREAD` 组合，
内核校验栈、TLS/TID 参数。另有用于 runc 的非零栈、CLONE_PARENT 和 namespace
创建路径；这不意味着支持任意 clone 标志组合。fd 表与 cwd/root/umask 的所有权分离，
线程可以 unshare 文件系统上下文而继续共享 fd 表。fork 后 fd 表独立，但其 OFD
与父进程共享；namespace 和文件系统专项测试检查对应隔离语义。

`execve` 先完整构造新地址空间及初始用户栈，成功后才替换当前映像，保留 PID、
工作目录和非 CLOEXEC 描述符。任一 worker 成功 exec 都会结束同组其他线程，
保留进程 PID，并使存活线程的 TID 等于该 PID。失败装载保留原映像、其他线程和描述符。
内核也解析 `#!`，使用脚本指定的解释器，并传递一个可选解释器参数、脚本路径
和原有参数。解释器递归最多四层，不能用统一转交 ash 替代解释器选择。
实现见 [Process.swift](../Sources/Process.swift)。

## Linux AArch64 调用约定

| 项目 | 当前 ABI |
| --- | --- |
| 调用入口 | `svc #0`；`x8` 为调用号，`x0`–`x5` 为参数，`x0` 为返回值 |
| 调用编号 | Linux AArch64 的编号；不使用宿主 x86-64 的编号 |
| 错误返回 | 内核返回负 `errno`；musl 按相应 C 接口转换返回值并设置 TLS 中的 `errno` |
| 初始栈 | `argc`、`argv[]`、NULL、`envp[]`、NULL、辅助向量；SP 保持 16 字节对齐 |
| 辅助向量 | PHDR、PHENT、PHNUM、PAGESZ、BASE、FLAGS、ENTRY、UID/EUID/GID/EGID、HWCAP、CLKTCK、SECURE、RANDOM、EXECFN、NULL |
| 随机辅助数据 | 每次 ELF 装载提供真实 virtio-rng 的完整 16 字节 `AT_RANDOM`；短读取/暂未就绪时保留旧映像并继续等待，不省略条目，不使用伪随机替代；exec 专项验证碎片化熵后的 vfork/exec |
| 基本类型 | 指针、`long`、`size_t`、`off_t`、`time_t` 为 64 位；`pid_t` 为 32 位 |
| `struct stat` | AArch64 的 128 字节布局；`st_mode` 偏移 16，`st_size` 偏移 48，`st_blocks` 偏移 64 |
| `linux_dirent64` | inode/下一位置/记录长度/类型/名称偏移分别为 0/8/16/18/19，记录按 8 字节对齐 |
| 时间与 I/O 结构 | `timespec`、`timeval`、`iovec` 均为 16 字节；`pollfd` 为 8 字节 |
| 内核 termios | TCGETS/TCSETS 使用 36 字节 Linux 内核结构；musl 的公共 termios 结构由其包装转换 |
| 内核信号集合 | `rt_*` 调用的 `sigsetsize=8`，覆盖信号 1–64；不以 libc 公共 `sigset_t` 的大小代替 |
| waitid 输出 | 128 字节 siginfo；signo/errno/code 位于 0/4/8，子 PID/UID/status 位于 16/20/24；原始 syscall 第 5 参数可接收 144 字节内核 rusage |

C 函数不一定与一个同名系统调用对应。例如 musl 的 `open` 使用 `openat(56)`，
`stat` 使用 `newfstatat(79)`，`poll` 使用 `ppoll(73)`，`waitpid` 使用 `wait4(260)`，
`fork` 使用 `clone(220, SIGCHLD, 0, ...)`。`clock_nanosleep` 的 C 接口返回正错误号，
其行为不能按普通返回 `-1` 的包装推断。

### AArch64 文件标志

AArch64 覆盖了部分 asm-generic 的文件打开标志。下面的数值是目标 ABI 的值，
不能从运行测试器的宿主头文件推导。实际实现和测试头文件分别见
[POSIXVFS.swift](../Sources/POSIXVFS.swift) 与
[User/include/posix.h](../User/include/posix.h)。

| 标志 | AArch64 数值 | 当前行为 |
| --- | --- | --- |
| `O_CREAT` / `O_EXCL` | `0x40` / `0x80` | 创建、独占创建 |
| `O_NOCTTY` | `0x100` | 接受；打开设备不会自动取得控制终端 |
| `O_TRUNC` / `O_APPEND` | `0x200` / `0x400` | 截断；普通 write 在实际文件末尾写入 |
| `O_NONBLOCK` | `0x800` | 管道和终端不就绪时返回 `EAGAIN` |
| `O_DSYNC` / `O_SYNC` | `0x1000` / `0x101000` | RAM 写入同步完成；不提供关机后的持久性 |
| `O_ASYNC` | `0x2000` | 不支持，返回 `EOPNOTSUPP` |
| `O_DIRECTORY` | `0x4000` | 目标必须是目录 |
| `O_NOFOLLOW` | `0x8000` | 不跟随最后的符号链接；配合 O_PATH 可保留链接本身 |
| `O_DIRECT` | `0x10000` | 不支持，返回 `EOPNOTSUPP`；不是目录标志 |
| `O_LARGEFILE` | `0x20000` | 接受为无额外动作的状态位；偏移本身为 64 位 |
| `O_CLOEXEC` | `0x80000` | 设置该 fd 的 `FD_CLOEXEC` |
| `O_PATH` | `0x200000` | 保留路径/inode/mount 身份，不取得普通读写权限；支持相关 *at 操作 |
| `O_TMPFILE` | `0x404000` | 有效但尚不支持的匿名临时文件请求返回 `EOPNOTSUPP`，上游 tempfile 可使用创建后 unlink 的后备路径 |

`fcntl(F_SETFL)` 只改变追加和非阻塞状态，保留访问模式及其他已有状态位；
请求 `O_DIRECT` 或 `O_ASYNC` 会明确失败。musl 的 `opendir` 所用
`O_DIRECTORY | O_LARGEFILE | O_CLOEXEC` 已有针对目标 ABI 的回归检查。

## 已实现的接口范围

下表列出实际内核路径及其边界，不用系统调用分支数量衡量 POSIX 完整程度。
分发器的权威实现是 [Syscalls.swift](../Sources/Syscalls.swift)。

| 功能组 | C 接口或内核入口 | 当前语义与限制 |
| --- | --- | --- |
| 普通 I/O | `open/openat`、`close`、`read`、`write` | RAM 普通文件、目录、管道及所列字符设备；支持短读写和阻塞继续执行 |
| 向量及定位 I/O | `readv/writev`、`lseek`、`pread/pwrite` | 最多 16 个 iovec；向量先聚合再进行一次 VFS 操作；定位 I/O 不改变共享偏移；管道定位返回 `ESPIPE` |
| 描述符操作 | `dup/dup2/dup3`、`fcntl` | 共享 OFD、独立 fd 标志；支持 DUPFD、DUPFD_CLOEXEC、GETFD/SETFD、GETFL/SETFL；没有记录锁 |
| 文件元数据 | `stat/fstat/fstatat`、`utimensat/futimens` | 类型、inode、链接数、大小、权限和时间；fstatat 支持 `AT_EMPTY_PATH`；时间修改支持 `UTIME_NOW/UTIME_OMIT` |
| 路径和目录 | `getcwd`、`mkdir/mkdirat`、`chdir/fchdir`、`getdents64` | 层级路径、绝对/相对路径、`.`/`..`、目录 fd；musl 提供实际 `DIR*` 和 `readdir` |
| 名字修改 | `unlink/rmdir/unlinkat`、`link/linkat`、`rename/renameat/renameat2` | 非目录硬链接、打开后 unlink 的生命周期、目录检查、原子替换；renameat2 仅支持 0 和 RENAME_NOREPLACE |
| 文件大小与权限 | `truncate/ftruncate`、`access/faccessat`、`chmod/fchmod/fchmodat`、`umask` | 增长补零，实际 DAC、UID/GID 和补充组检查，创建掩码与执行权限；完整账户服务仍未提供 |
| 文件预分配 | `fallocate(47)`、musl `posix_fallocate` | 普通可修改 RAM 文件支持 mode 0 与 FALLOC_FL_KEEP_SIZE，真实分配连续存储、记录 EOF 外承诺及 tmpfs 配额；memfd 和其他分配模式返回 EOPNOTSUPP |
| 同步 | `fsync/fdatasync` | 有效 RAM 文件完成内存写入；字符设备和管道不伪装成可同步持久设备 |
| 管道 | `pipe/pipe2` | 端点引用、fork 后通信、阻塞/非阻塞、不超过 4096 字节的原子写入、真正 EOF 和 SIGPIPE |
| 轮询 | `poll/ppoll`、`select/pselect` | fd 就绪、超时、无效 fd、关闭状态；临时信号 mask 与 pending 信号处理，包括零超时情况 |
| 本地 socket | `socket/socketpair`、`bind/listen/connect/accept/accept4`、`sendmsg/recvmsg`、`shutdown` 等 | AF_UNIX STREAM/SEQPACKET；pathname/abstract 地址、真实记录边界、阻塞继续执行和 SCM_RIGHTS |
| 网络与 netlink | AF_INET SOCK_STREAM、AF_NETLINK NETLINK_ROUTE | 实际 IPv4 loopback 端点和有限路由/接口请求；没有外部网卡、路由转发及完整 Internet 协议栈 |
| 事件对象 | `eventfd2`、`epoll_create1/ctl/pwait/pwait2`、`timerfd_create/settime/gettime` | eventfd 计数器/信号量，epoll LT/ET/ONESHOT、OFD 生命周期和临时 mask；timerfd 支持相对/绝对期限、周期到期累计、阻塞读；没有嵌套 epoll |
| 终端 | `ioctl`、`isatty`、termios、`tcgetpgrp/tcsetpgrp` | UART 行规程/作业控制；独立 devpts/PTY I/O 与设置，PTY 控制终端路径未实现；具体边界见下一节 |
| 进程创建与装载 | `fork/vfork` 经 `clone`、`execve/execveat`、`exit/exit_group` | worker fork/exec、线程退出与整组退出分开；静态 ELF/PIE、PT_INTERP 动态解释器、shebang、可执行 inode、sealed memfd、CLOEXEC 和失败回滚 |
| 等待与资源统计 | `wait/waitpid` 经 `wait4`、`waitid`、`getrusage` | PID/进程组和 waitid 创建线程筛选；退出/停止/继续、WNOHANG、WNOWAIT、namespace 可见 PID/真实 UID、实际 CPU 时间/驻留峰值；不支持 P_PIDFD |
| 进程组与会话 | `setpgid/getpgid/getsid/setsid` | 父子关系、exec 后变组限制、会话内组成员及终端前台组检查 |
| 信号 | `kill/tkill/tgkill`、`sigaction`、`sigprocmask`、`sigpending`、`sigsuspend`、`sigaltstack`、`sigqueue`、`rt_sigreturn` | EL0 处理器、信号帧、屏蔽/排队、备用栈、停止/继续及限定的系统调用重启；详细说明见 [SIGNALS.md](SIGNALS.md) |
| 身份与权限 | PID/TID、UID/GID/groups、capget/capset 和相关 prctl | namespace 可见身份；真实/有效/保存/文件系统 UID/GID、补充组、capability bounding/ambient、set-ID、no_new_privs |
| 时间和系统信息 | `uname`、`gettimeofday`、`clock_gettime/getres`、`nanosleep/clock_nanosleep`、`sched_yield` | 实时/单调时钟、毫秒分辨率、相对/绝对休眠和调度；未提供完整 POSIX 定时器及 CPU 时钟族 |
| 内存 | `brk`、`mmap/munmap/mprotect/mremap`、`msync/mincore/madvise`、`memfd_create` 和 seals | 普通文件/memfd/匿名映射、稀疏保留/缺页、事务式文件 MAP_FIXED、共享别名、只读归档私有别名及写权限分离、限定完整共享文件映射的 mremap、部分 munmap、截断 SIGBUS 和 seals；拒绝 W+X，不提供 swap 或通用写故障 COW |
| POSIX 消息队列 | mq_open/unlink/getattr/setattr/timedsend/timedreceive/notify | 优先级、有界容量、阻塞与期限、SI_MESGQ 一次性通知、IPC namespace 和实际 mqueue 挂载；SIGEV_THREAD 不支持 |
| 挂载与 namespace | mount/umount2/chroot/pivot_root、clone/unshare/setns | 有界 mount/PID/UTS/IPC/network namespace 和 nsfs 句柄；设备控制使用真实 cgroup v1 devices，完整 Linux namespace/controller 家族未完成 |
| 用户线程与同步 | pthread 所用 `clone`、`set_tid_address`、`futex` | 静态/动态 TLS 所需寄存器与 TID 设置、退出清零唤醒；WAIT/WAKE、BITSET、REQUEUE/CMP_REQUEUE、WAKE_OP 的原子写入与双队列唤醒；PI/robust owner-death 不支持 |
| 图形与输入设备 | `/dev/fb0`、evdev、mmap/ioctl/read/poll/epoll | 实际 virtio-gpu 2D scanout、共享 framebuffer 页、virtio 键鼠事件、设备能力/状态及抓取生命周期；当前图形路径为软件绘制，未实现 DRM/KMS 或 GPU 硬件加速 |
| 资源查询 | `getrlimit/setrlimit/prlimit64` | 报告已支持资源的固定上限；修改为不同上限失败；不实现完整资源记账 |
| 随机字节 | `getrandom` | 从实际 virtio-rng 提供字节，校验 flags/用户缓冲；没有可用设备时返回真实错误 |
| 机器控制与 init | `reboot`，用户态 `/sbin/init` / `initctl` | PSCI 关机/重启；真实 PID 1 的服务管理和孤儿回收；不提供 systemd API 兼容 |

优先级继承仍是未实现的可选能力。内核识别 PI futex 命令
`LOCK_PI`、`UNLOCK_PI`、`TRYLOCK_PI`、`WAIT_REQUEUE_PI`、`CMP_REQUEUE_PI`
和 `LOCK_PI2`，返回 `EOPNOTSUPP`（95），不会更改 futex 字、获取锁或排入等待队列。
未修改的 musl 会把这个错误作为 `pthread_mutexattr_setprotocol` 的 `ENOTSUP`
返回，上游程序可以选择实际普通互斥锁。未知 futex 命令仍返回 `ENOSYS`。
这是 Kamome 报告可选能力的约定，不表示与关闭 `CONFIG_FUTEX_PI` 的 Linux 内核
具有相同的错误返回，也不意味着已经提供优先级继承或 robust owner-death 恢复。

### 文件、设备和 I/O 的具体语义

fd 表、open file description、inode 与目录名字分别管理。dup 和 fork 共享偏移及
文件状态标志，各 fd 的 CLOEXEC 状态独立。删除最后一个名字后，已经打开的文件
仍可读取，其 `st_nlink` 为 0；直到最后一个引用关闭才释放内容。
rename 替换目标名字时，目标的旧打开描述符仍指向原 inode。

普通 write 的 `O_APPEND` 取实际文件末尾；按本实现采用的 POSIX 语义，pwrite
使用显式偏移，即使 OFD 带追加标志也不改变写入位置或共享偏移。
截断后重新增长以及越过文件末尾写入产生的间隙都补零。
可修改的文件内容保存在 RAM 中，`fsync` 成功表示内存操作完成，不表示数据会跨关机保存。
桌面模式另外导入外置只读运行时归档；文件直接引用受保护的归档字节，拒绝写入和
可写共享映射，允许具有独立副本语义的私有可写映射。普通可修改文件的上限不因
只读归档中的大型共享库而扩大。

普通 RAM 文件的 `fallocate(47)` 接受 mode 0 与 `FALLOC_FL_KEEP_SIZE`。它从内核堆
实际准备到请求结束位置的连续存储，保留已有字节与共享 OFD 偏移；mode 0 在需要时
增长 EOF，并把新增可见字节清零。KEEP_SIZE 只增加按 4 KiB 页对齐的存储承诺，
不改变 EOF。成功后，在该已保留范围内写入或增长文件不需要再次分配文件内容缓冲区；
这不承诺未来 mmap 所需的页表和文件缓存页也已分配。

tmpfs 配额及可用空间统计包括 EOF 外的预分配承诺，`st_blocks` 以 512 字节单位
报告文件内容或预分配承诺所占的较大范围。增长 EOF 保留尚未用到的承诺；保持同一
EOF 或缩短文件的 truncate 会释放新 EOF 所在页之后的承诺与配额。例如，6 字节
文件预留 12,288 字节后为 24 blocks，增长到 8,192 字节仍为 24 blocks，重新截断到
原有 6 字节则为 8 blocks，截断到 0 则为 0。内部缓冲区的备用容量不计作预分配
承诺；缩短文件可以保留这部分已分配堆容量，直到 inode 的最后一个引用释放。
unlink 后尚有 fd 或映射的 inode 继续占用配额，最后引用释放才回收其存储。

分配和配额检查成功后才发布 EOF、承诺和元数据；失败保留原有字节、映射、偏移和
可见属性。共享文件映射中的修改会先同步，增长后的别名看到新增零字节，私有副本
保持独立。KEEP_SIZE 不使完全位于 EOF 之后的映射页变为可访问，访问仍产生 SIGBUS。
无效、O_PATH 或只读 fd 返回 EBADF；inode 自身只读、只读归档和只读挂载返回 EROFS，
执行中的普通文件返回 ETXTBSY；超过
128 MiB 普通文件上限返回 EFBIG，堆或 tmpfs 配额不足返回 ENOSPC。
memfd 的 fallocate、PUNCH_HOLE、ZERO_RANGE、COLLAPSE_RANGE、INSERT_RANGE 及其他
未实现的模式明确返回 EOPNOTSUPP；memfd 的现有 ftruncate 和 seals 语义不变。
实现见 [POSIXVFS.swift](../Sources/POSIXVFS.swift) 和 [Mounts.swift](../Sources/Mounts.swift)。

`/dev/tty` 和 `/dev/console` 使用同一个 UART 终端设备；`/dev/null` 丢弃写入，
读取返回 EOF；`/dev/zero` 丢弃写入，并按实际读取长度填入值为 0 的字节。
这些是固定设备，不是完整的设备文件系统。

管道空但仍有 writer 时，读取必须等待或返回 `EAGAIN`；只有缓冲为空且最后一个
writer 已关闭才返回 EOF。没有 reader 的写入产生 `EPIPE` 和 SIGPIPE，信号可按
disposition 捕获、忽略或默认终止。4096 字节以内的写入保持原子性；较大的写入
可以部分完成。向量写的原子性以合计长度计算。

普通 I/O 每次最多搬运 16 KiB；调用者必须处理短读写。时间戳精度为毫秒，
utimens 接受非负 Unix 时间并截断更细的小数部分，1970 年以前的显式时间尚不支持。
时钟接口精度为毫秒，调度定时器周期为 5 ms；非零相对等待向后取整，避免起点
截断导致提前返回，实际调度可能产生额外延迟。

## UNIX IPC、事件与服务控制

AF_UNIX STREAM/SEQPACKET socket 使用普通描述符，接入 `read/write/readv/writev`、dup、fork、
CLOEXEC、poll 和 pselect。`SCM_RIGHTS` 传递对真实 OFD 的引用，接收方安装自己的 fd，
共享文件偏移及状态标志；发送方关闭描述符后，已经排队的引用仍然有效。
支持 `MSG_PEEK`、`MSG_DONTWAIT`、`MSG_NOSIGNAL`、`MSG_CMSG_CLOEXEC` 的对应路径，
control 缓冲不足时按实际安装情况设置 `MSG_CTRUNC`，并释放未交付引用。

eventfd 提供 64 位计数器及 semaphore 模式；epoll 按 OFD 和分配代数识别兴趣项，
不会因整数 fd 被重新使用而指向另一个对象。支持 level、edge 和 one-shot 就绪；
有限队列、OFD/fd 上限、接收参数校验与资源回收见 [IPC.md](IPC.md)。
SEQPACKET 保留真实记录边界，包括空记录、MSG_PEEK/MSG_TRUNC 和有界发送背压。
另有软件 loopback 的 AF_INET SOCK_STREAM 与有限 route-netlink；不提供外部网络、
AF_INET6、通用 UDP、AF_UNIX SOCK_DGRAM、SCM_CREDENTIALS 或嵌套 epoll。
这些实现的存在不代表完整网络协议栈。

PID 1 的 `initctl` 使用这些实际 socket 接口查询/控制服务。服务依赖、重启、
配置加载和关机流程在 [INIT.md](INIT.md) 中说明。

## 信号与终端作业控制

信号由内核保存和投递，处理器在用户地址空间执行。`rt_sigreturn` 验证并恢复
通用寄存器、FP/SIMD、PC、SP、屏蔽集及备用栈配置；不能把用户伪造的特权
PSTATE 带回内核模式。支持 musl 提供的 restorer，也支持用户 RX 信号 trampoline。
信号帧布局、标志、验证规则和专项测试见 [SIGNALS.md](SIGNALS.md)。

普通信号 1–31 在各 pending 集中合并重复；实时信号 32–64 在每线程定向队列及
进程共享队列中各有最多 32 项。进程共享 disposition，线程有独立 mask、备用栈和
定向 pending；`kill` 的进程信号可由一个未屏蔽该信号的成员处理，`tgkill` 检查并
命中指定的 TGID/TID。默认终止、停止和继续作用于整个线程组。
SIGKILL 和 SIGSTOP 不能捕获、忽略或屏蔽。SIGCHLD 报告退出、停止和继续状态，
支持 `SA_NOCLDSTOP`、`SA_NOCLDWAIT` 及显式忽略后的子进程回收。
fork 继承 disposition、屏蔽集和备用栈配置，不继承 pending 队列；exec 重置被捕获
信号并关闭备用栈，保留被忽略的 disposition、屏蔽集和 pending 状态。

可捕获信号会中断已阻塞操作。已支持重启的 read/write、readv/writev 和 wait 根据
SA_RESTART 重执行调用；其他情况返回 EINTR。nanosleep 不因 SA_RESTART 自动重启，
按需要提供剩余时间；绝对 clock_nanosleep 忽略 remaining 参数。
ppoll、pselect 和 epoll 等待可使用临时屏蔽集；即使零超时，也要处理临时解除
屏蔽后可递送的 pending 信号。由信号中断时，处理器和信号返回路径恢复原屏蔽集。
默认停止保留待完成的 syscall，包括后台终端 ioctl；SIGCONT 后继续检查其完成条件。

正常交互 shell 拥有控制终端和前台进程组。内核检查 `setpgid` 的父子/会话条件，
检查 tcsetpgrp 的同会话组成员条件，并处理后台读的 SIGTTIN、启用 TOSTOP 后后台
写的 SIGTTOU，以及改变终端设置时的后台检查。SIGCONT 的恢复效果在信号生成时
发生，即使该信号被屏蔽。非会话首进程的 TIOCNOTTY 只解除调用进程自己的关联，
不会把父 shell 的控制终端一并解除。

单个 UART 的行规程提供规范输入、回显、退格、清行、单词删除、literal-next、
换行转换和 Ctrl-D 的行结束/EOF 语义。启用 ISIG 时，Ctrl-C、Ctrl-反斜杠、Ctrl-Z
分别向前台组产生 SIGINT、SIGQUIT、SIGTSTP。ash 的交互编辑器使用其自身编辑逻辑，
通过真实 termios 切换为非规范输入，再使用 poll/read 获取字节。

| 终端能力 | 范围 |
| --- | --- |
| termios | TCGETS、TCSETS、TCSETSW、TCSETSF；固定 N_TTY 风格行规程 |
| 非规范读取 | VMIN 为 0 或 1，VTIME 必须为 0；其他组合返回 EOPNOTSUPP |
| 串口配置 | 固定 115200、8N1；不支持的波特率/帧格式返回 EOPNOTSUPP |
| 窗口 | 查询/设置行列及像素字段；默认 24×80，变化产生 SIGWINCH |
| 流控与队列 | IXON/XOFF/XON、IXANY、TCXONC、TCFLSH、FIONREAD、TIOCOUTQ |
| 前台与控制终端 | TIOCGPGRP/TIOCSPGRP、TIOCGSID、TIOCSCTTY/TIOCNOTTY 的已支持路径 |
| 非阻塞及 fd 标志 | FIONBIO、FIOCLEX、FIONCLEX |
| PTY / devpts | 独立 devpts 实例、master/slave 双向 I/O、规范/原始输入、termios、窗口状态和 poll/epoll；详见 [DEVPTS.md](DEVPTS.md) |
| 尚无的终端设施 | PTY 控制终端获取与前台进程组作业控制、完整 modem/硬件控制和所有 termios 扩展 |

终端信号先排队，待调度器保存出站用户现场后再处理。输入与输出都有固定队列，
不能假定无限粘贴或永久停止输出时仍可无限写入。TCSETSW/F 不会在仍有软件输出
等待发送时报告已排空。救援模式不启用用户终端输入消费，保留内核控制台的 UART
读取；该开关不禁止用户程序向终端输出。

## 资源边界

| 资源 | 当前上限或配置 |
| --- | --- |
| 全局用户 task / 进程（线程组） | 64 / 32；同组 pthread、正常服务、停止的作业及 zombie 均消耗对应记录 |
| 调度记录 | 96；内核线程与用户 task 共用，不能理解为每进程 96 个线程 |
| 每张 fd 表 / 全局 OFD | 普通配置 64 / 256，桌面配置 256 / 1024；CLONE_FILES 共享实际 fd 表 |
| inode / 目录名字槽 | 默认各 512；`kamome.desktop=1` 启动时配置为各 8192；预装文件、目录、IPC 对象和 applet 硬链接均占用名额 |
| 单个可修改普通文件 / memfd / 只读归档文件 | 128 MiB / 16 MiB / 256 MiB；归档上限不改变普通文件的写入或截断上限 |
| 用户路径 / 单个组件 | 路径缓冲 256 字节，含 NUL，即最多 255 字节文本；组件最多 127 字节 |
| exec 参数和环境 | argv 与 envp 各最多 64 项；每项最多 1023 字节文本加 NUL |
| 用户栈 | 初始进程映像 1 MiB；pthread 的用户栈/TLS 由 musl 分配，不自动增长 |
| 管道 / PIPE_BUF | 4096 字节 |
| 向量 / 单次 I/O | 16 个 iovec / 最多 16 KiB 数据块 |
| 轮询 fd | 普通配置 poll 最多 64 项、select fd 0–63；桌面配置对应 256 项、fd 0–255；超出当前表的置位 fd 返回 EBADF |
| epoll 兴趣项 | 普通配置每实例最多 64 项，桌面配置最多 256 项；按 fd/OFD/代数区分，超限返回 ENOSPC |
| 终端输入 / 输出队列 | 各 4096 字节 |
| 规范输入编辑行 | 1024 字节，含行结束符 |
| 实时信号排队 | 每线程定向队列和进程共享队列各 32 项；普通信号用 pending 位合并 |
| 内核堆 | 256 MiB；文件内容、内核对象和线程栈等共享该堆 |
| 虚拟内存物理页池 | 1024 MiB，262,144 个 4 KiB 页；用户内容和页表均从这里分配 |
| 私有匿名 mmap | 可惰性保留稀疏虚拟区间，缺页分配；受地址范围、区间记录和实际页池约束 |
| 共享匿名 mmap | 立即分配真实共享页，不再限制单次 16 MiB；受合法地址范围和实际页池预算约束，分配失败回滚；固定地址请求仍返回 EOPNOTSUPP；memfd 文件上限仍为 16 MiB |
| mount namespace / 挂载 / 文件系统实例 | 16 个 namespace，每个最多 32 条挂载，全局最多 64 个文件系统实例 |
| POSIX 消息队列 | 全局 64 个，每队列最多 64 条，每条最多 8192 字节 |
| PTY | 全局 32 对；每实例可通过 max 进一步限制；独立输入/输出队列各 4096 字节 |
| 目标机 | QEMU virt、Cortex-A53、单核、GICv2、virtio-rng；默认 2048 MiB RAM，桌面配置 3072 MiB 并添加 virtio-gpu/键盘/鼠标 |
| 桌面只读归档窗口 | 物理地址 `0xc0000000..<0x100000000`，限桌面启动配置；作为内核只读/NX 区映射，EL0 不能直接访问；内核堆与页池分别为 256/1024 MiB |

限制由 [POSIXVFS.swift](../Sources/POSIXVFS.swift)、
[Process.swift](../Sources/Process.swift)、[Signals.swift](../Sources/Signals.swift)、
[TTY.swift](../Sources/TTY.swift)、[Syscalls.swift](../Sources/Syscalls.swift)、
[VirtualMemory.swift](../Sources/VirtualMemory.swift)、[Mounts.swift](../Sources/Mounts.swift)、
[MessageQueues.swift](../Sources/MessageQueues.swift)、[DevPTS.swift](../Sources/DevPTS.swift)、
[BootArchive.swift](../Sources/BootArchive.swift)、[GraphicsDevices.swift](../Sources/GraphicsDevices.swift) 和
[链接脚本](../Arch/aarch64/linker.ld) 定义。固定上限不是可以同时全部用满的保证：
文件内容、进程页表及实际可用堆/页池仍可能先耗尽。资源不足必须以错误返回，
不能通过越界分配突破上限。

## 距离完整 POSIX 与完整 Linux 用户环境还有什么

| 范围 | 当前缺失或限制 |
| --- | --- |
| 用户线程 | 已有真实 pthread 和所列同步/生命周期测试；PI futex、set/get_robust_list 与 owner-death 恢复、所有调度策略及完整 pthread 一致性仍未提供 |
| 网络 | 已有 AF_UNIX STREAM/SEQPACKET、IPv4 loopback 和有限 route-netlink；没有外部网络设备/路由栈、完整 IPv6、DNS 或经过验收的远程服务 |
| 持久化 | 已有 RAM 文件系统、tmpfs/proc/sysfs/devpts/mqueue 和 bind 挂载；没有块设备持久化、磁盘恢复及关机后保存 |
| 文件系统扩展 | 已有符号链接、O_PATH、设备/FIFO、flock、普通 RAM 文件的 fallocate mode 0/KEEP_SIZE 和部分 *at 扩展；其他 fallocate 模式、memfd 预分配、ACL、扩展属性、完整文件锁和完整设备管理仍未完成 |
| 用户和权限 | 已有 UID/GID、补充组、capability、DAC、set-ID 和 no_new_privs；尚无完整 user namespace、账户服务及全部 Linux 安全模型 |
| 装载与映射 | 已有低地址 ELF、静态 PIE、PT_INTERP、真实 musl 共享对象/dlopen/动态 TLS、文件 MAP_FIXED、惰性匿名页和不可变归档页共享；通用写故障 COW、交换及 ASLR 仍未提供 |
| 信号和定时 | 已有线程/进程定向投递和基本 CPU 时间记账；完整 POSIX timer 信号、core dump、ptrace、SVE/SME 和 SS_AUTODISARM 仍不支持 |
| 作业控制扩展 | UART 有已测试作业控制；PTY 已有真实端点但不支持控制终端获取与前台进程组，完整会话退出和 hangup 策略仍有限制 |
| IPC | 已有 memfd/匿名共享映射及 POSIX 消息队列；mq_notify 支持 SIGNAL/NONE，THREAD 不支持；SysV IPC、命名信号量和完整异步 I/O 仍未实现 |
| libc 运行范围 | 真实 musl 的字符串、格式化、分配器、FILE/DIR、pthread、动态解释器和模块 TLS 已有实际测试；依赖缺失内核接口的库函数仍会失败 |
| 系统工具 | 已有 40 个 BusyBox applet、Rust Yash 和真实 init；没有编译器自举、包管理、完整发行版服务或全部 GNU 工具选项 |
| 图形与桌面 | 已有真实 virtio-gpu/fbdev、virtio-input/evdev、动态 Qt LinuxFB 与 QtWayland 合成器的图像/键鼠/退出验收；嵌套 KWin 的实际 Breeze 窗口、键盘/点击与会话回收已有开发门禁通过记录；完整 Plasma 会话、DRM/KMS 与 GPU 硬件加速未完成，见 [DESKTOP.md](DESKTOP.md) |
| 容器与系统服务 | 真实 Docker 已通过限定配置的 11 阶段核心生命周期及完整 UART 无意外故障检查，证据与限制见 [DOCKER.md](DOCKER.md)；完整 systemd 环境、默认 seccomp profile 及任意容器工作负载未完成 |
| 平台与验证 | 单核 QEMU 目标；未完成 SMP、真实硬件适配、完整 POSIX 测试套件、认证或全面长期可靠性审计 |

未接入的系统调用返回 `-ENOSYS`；已经实现的接口遇到不支持
的参数或功能，按对应路径返回 `EINVAL`、`EOPNOTSUPP`、`ENOSYS` 或资源错误。
不能把“任何未知参数都返回 ENOSYS”当作统一约定。
`getrusage`、`wait4` 和原始 `waitid` 非空 rusage 当前已有实现；旧版的 ENOSYS 观察不能代替当前
接口状态或完整资源统计验收。具体测试覆盖与本次结果以 [TESTING.md](TESTING.md)
和对应源码、日志为准。
真实 musl 的可运行接口、pthread、init 与 shell 验收，均不能替代完整 POSIX 测试套件。

## 可复现验证

从构建完成的项目根目录运行：

```sh
python3 Tests/test_rust_shell.py --log build/rust-shell-uart.log
python3 Tests/test_pthreads.py --log build/pthread-uart.log
python3 Tests/test_ipc.py --log build/ipc-uart.log
python3 Tests/test_init.py --log build/init-uart.log
python3 Tests/test_filesystem.py --cycles 2 --log build/filesystem-uart.log
python3 Tests/test_mmap.py --log build/mmap-uart.log
python3 Tests/test_wayland.py --log build/wayland-uart.log
python3 Tests/test_shell.py --log build/shell-uart.log
python3 Tests/test_shell.py --stress --log build/shell-stress-uart.log
python3 Tests/test_signals.py --log build/signal-uart.log
python3 Tests/test_process_control.py --cycles 2 --log build/process-control-uart.log
python3 Tests/test_posix.py --log build/posix-uart.log
python3 Tests/test_posix.py --stress --log build/posix-stress-uart.log
python3 Tests/test_qemu.py --log build/test-uart.log

SWIFTC=/path/to/swiftc Tests/host_vfs/run.sh
SWIFTC=/path/to/swiftc Tests/host_heap/run.sh
```

动态与桌面专项另需已构建的 `build/desktop/runtime.kar`。测试器自动选择对应的
3072 MiB 配置与归档载入地址；运行时构建说明见 [DESKTOP.md](DESKTOP.md)。

```sh
python3 Tests/test_dynamic.py --cycles 2 --log build/dynamic-uart.log
python3 Tests/test_graphics.py --cycles 2 --log build/graphics-uart.log
python3 Tests/test_dbus.py --log build/dbus-uart.log
python3 Tests/test_desktop.py --session qt --log build/desktop-uart.log
python3 Tests/test_desktop.py --session wayland --log build/compositor-uart.log
python3 Tests/test_desktop.py --session kwin --log build/kwin-uart.log
python3 Tests/test_cache.py --cycles 2 --log build/cache-uart.log
```

当前 graphics 测试器也从归档载入 `/bin/graphics-test`；各项均需与内核匹配的运行时
文件。2026-11-25 的开发记录已经通过动态 musl、实际 framebuffer/evdev、D-Bus、
Qt LinuxFB 及 QtWayland 合成器对应门禁。`--session wayland` 同时检查客体实际绘制、
键盘文本与鼠标点击、真实会话进程回收、返回正常 PID 1 shell，以及完整 UART 的
意外故障；该通过结果不等于完整 Plasma 桌面验收。
嵌套 KWin 的对应开发结果见 [kwin-results.txt](../build/kwin-results.txt)，其中使用真实
Qt 客户端、普通鼠标按下/释放及会话进程回收检查；完整 Plasma 会话另有独立门禁。

完整系统测试使用真实 QEMU UART，把命令发给 EL0 ash 或救援控制台。
正常 shell 测试覆盖上游 libc、shell 语法、管道、重定向、文件 applet、shebang、
trap 和 Ctrl-Z/jobs/bg/fg/Ctrl-C；信号测试覆盖寄存器恢复、信号栈、队列、掩码、
故障隔离及重启；POSIX/MMU 测试覆盖文件寿命、fork/exec/wait、管道、权限、
用户指针和页池耗尽回滚；内核回归保留线程、抢占、Mutex 和 RAMFS 检查。

用户线程专项检查真实 musl 的 40 个同时工作的 pthread、TLS/errno、同步、取消点、
线程信号及 worker fork/exec/整组退出；IPC 专项检查真实 fd 传递、阻塞连接和事件通知，
并要求资源恢复到基线。init 专项检查服务、孤儿回收与临时 mask 等待。
mmap 专项检查共享别名、seals、截断故障和 OOM 回滚；Wayland 专项使用实际上游
client/server 库检查 SCM_RIGHTS、共享像素、frame/release 事件及 timerfd 回调。
新的 [共享匿名映射夹具](../User/mmap_test.c) 实际申请 16,875,624 字节，逐页检查清零、
fork 双向可见、部分 munmap 和重映射寿命；这不会扩大 memfd 的文件上限。
[文件系统夹具](../User/system/fallocate_checks.h) 检查 fallocate 的数据与偏移、共享/私有
别名、fork、错误原子性、预分配与截断的 blocks、只读挂载和真实 tmpfs 配额回收。
[native 夹具](../Tests/host_vfs/FallocateTests.swift) 另用确定性分配失败验证提交边界。
实际 KF6 [缓存专项](../Tests/test_cache.py) 分别运行上游 KSharedDataCache 的文件存储与
匿名后备路径，检查 insert/find、共享或独立内容及完整回收。对应开发快照的内核身份、
两轮实际结果和限制见 [MMU.md 的验收记录](MMU.md#本次文件预分配与共享匿名映射开发记录)；
这些专项通过不等于全部 POSIX 功能或完整 Plasma 桌面已完成。
动态专项还检查只读归档的私有别名共享、增加写权限后的隔离、fork 后的硬件权限和
原 DSO 继续运行。process-control 专项验证真实 FUTEX_WAKE_OP 等待队列及 waitid 的
WNOWAIT/消费、资源统计、namespace 身份、EINTR/SA_RESTART；两轮实际记录为
`build/waitid-guest-results.txt` 与 `build/waitid-guest-uart.log`，每轮精确恢复页池、堆和进程基线。

host_vfs 直接编译生产 VFS/TTY/IPC，实现 UART/时钟/分配器 shim，并检查结构布局、
目录生命周期、共享 OFD、管道、行规程、socket 引用环和 epoll 生命周期。host_heap 编译生产 Heap.swift，以真实
碎片布局验证 first-fit、邻接数据和合并；它不替代 IRQ/MMU 的系统集成验证。
各测试目的和本次最终结果见 [TESTING.md](TESTING.md)，详细宿主说明见
[host_vfs/README.md](../Tests/host_vfs/README.md) 与
[host_heap/README.md](../Tests/host_heap/README.md)。

## 规范与上游 ABI 来源

- [The Open Group Base Specifications, Issue 8 / POSIX.1-2024](https://pubs.opengroup.org/onlinepubs/9799919799/)
- [Linux AArch64 系统调用声明](https://github.com/torvalds/linux/blob/master/arch/arm64/include/uapi/asm/unistd.h)
- [Linux asm-generic 系统调用号](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/unistd.h)
- [Linux AArch64 文件打开标志覆盖](https://github.com/torvalds/linux/blob/master/arch/arm64/include/uapi/asm/fcntl.h)
- [musl 1.2.5 的 AArch64 fcntl 定义](https://git.musl-libc.org/cgit/musl/tree/arch/aarch64/bits/fcntl.h?h=v1.2.5)
- [Linux asm-generic stat 布局](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/stat.h)
- [Linux termios 位和控制字符](https://github.com/torvalds/linux/blob/master/include/uapi/asm-generic/termbits.h)
- [Linux AArch64 信号上下文](https://github.com/torvalds/linux/blob/master/arch/arm64/include/uapi/asm/sigcontext.h)
- [Linux waitid 事件与回收实现](https://github.com/torvalds/linux/blob/v6.12/kernel/exit.c)
- [Linux wait 选项与选择类型](https://github.com/torvalds/linux/blob/v6.12/include/uapi/linux/wait.h)
- [Linux siginfo 布局](https://github.com/torvalds/linux/blob/v6.12/include/uapi/asm-generic/siginfo.h)
- [工程固定的上游版本、来源和校验值](../ThirdParty/SOURCES.json)

POSIX 规定应用可见的语义，Linux UAPI 规定本工程选择采用的二进制接口。
实现其中一部分 ABI、移植真实 libc 和运行真实 shell，都需要与完整标准符合性分别说明。
