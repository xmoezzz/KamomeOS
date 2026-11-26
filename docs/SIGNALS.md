# Kamome 0.5 信号机制与回归测试

信号由 Swift 内核保存、排队和投递，处理器在 EL0 执行。处理器返回时使用 Linux AArch64 的 `rt_sigreturn` ABI，恢复被中断的用户现场。上游 musl 可以提供自己的 restorer；没有 `SA_RESTORER` 的程序使用内核安装在用户地址空间中的 RX trampoline。

实现位于 [Signals.swift](../Sources/Signals.swift)，进程与调度器的接入位于 [Process.swift](../Sources/Process.swift)、[Scheduler.swift](../Sources/Scheduler.swift) 和 [Syscalls.swift](../Sources/Syscalls.swift)。本版支持真实用户线程的进程/线程信号区分。已有实现仍不代表全部 Linux 信号接口或完整 POSIX 一致性认证。

## 接口与语义

| 系统调用 | AArch64 编号 | 当前行为 |
| --- | --- | --- |
| `pselect6` / `ppoll` | 72 / 73 | 等待期间原子替换当前线程 mask；就绪、超时、参数错误和信号中断按对应路径恢复 |
| `epoll_pwait` / `epoll_pwait2` | 22 / 441 | 事件等待采用相同的临时 mask 生命周期；零超时也处理新近解除屏蔽的 pending 信号 |
| `waitid` / `wait4` | 95 / 260 | 等待真实子进程退出、停止或继续；waitid 支持 siginfo 输出与 WNOWAIT 非消费观察 |
| `kill` / `tkill` / `tgkill` | 129 / 130 / 131 | kill 产生进程/进程组信号；tkill 指定 TID；tgkill 同时校验 TGID/TID 并定向到目标线程 |
| `sigaltstack` | 132 | 注册、查询、关闭备用栈，支持普通栈和 `SS_DISABLE` |
| `rt_sigsuspend` | 133 | 原子替换屏蔽集并等待信号，处理器返回后恢复旧屏蔽集 |
| `rt_sigaction` | 134 | 查询/设置线程组共享的 disposition、action mask、restorer 和已支持标志 |
| `rt_sigprocmask` | 135 | 修改当前线程的 BLOCK、UNBLOCK、SETMASK；始终移除 SIGKILL/SIGSTOP 位 |
| `rt_sigpending` | 136 | 返回当前线程屏蔽状态下的定向 pending 与进程共享 pending 的并集 |
| `rt_sigqueueinfo` | 138 | 投递带用户值的排队信号，由 syscall 层校验身份与 code |
| `rt_sigreturn` | 139 | 验证用户信号帧，恢复寄存器、mask 和备用栈信息 |

这些 `rt_*` 接口的内核 `sigsetsize` 是 8 字节，涵盖信号 1–64。libc 自身可以有更大的 `sigset_t`，但系统调用仍使用内核要求的大小。

支持的 action 标志包括 `SA_SIGINFO`、`SA_RESTORER`、`SA_ONSTACK`、`SA_RESTART`、`SA_NODEFER`、`SA_RESETHAND`、`SA_NOCLDSTOP` 和 `SA_NOCLDWAIT`。SIGKILL 和 SIGSTOP 不能被捕获、忽略或屏蔽。普通信号 1–31 在各 pending 集中合并重复；实时信号 32–64 在每线程定向队列和进程共享队列中各有最多 32 项，同一队列中同一信号保持发送次序，队列满返回 `EAGAIN`。

SIGCHLD、SIGURG、SIGWINCH 和 SIGCONT 的默认 disposition 不终止进程。SIGSTOP、SIGTSTP、SIGTTIN、SIGTTOU 默认停止进程。其他终止类默认 disposition 结束目标进程。SIGCONT 的恢复效果在生成时发生，即使它被屏蔽；还会取消仍待投递的停止信号。停止信号也会取消仍待投递的 SIGCONT。

SIGCHLD 的 siginfo 包含子 PID、事件 code 和 exit/stop status。`SA_NOCLDSTOP` 抑制停止/继续通知；显式忽略 SIGCHLD 或使用 `SA_NOCLDWAIT` 使子进程自动回收。默认 SIGCHLD disposition 仍保留可供 wait 回收的 zombie，这和显式 `SIG_IGN` 有区别。

### waitid 与子进程事件

`waitid(95)` 使用进程管理器已有的退出、停止和继续事件，与 `wait4` 共用消费及
资源归并逻辑。`P_ALL` 选择所有子进程，`P_PID` 选择一个子进程，`P_PGID` 选择
进程组，组 ID 为 0 时选择调用者当前组。选择参数和返回的 PID 均按调用者的 PID
namespace 解释，UID 为子进程的真实 UID；当前不实现 user namespace 的 UID 映射。

| 参数或结果 | 当前行为 |
| --- | --- |
| `WEXITED` / `WSTOPPED` / `WCONTINUED` | 至少指定一种事件；正常退出为 CLD_EXITED，信号终止为 CLD_KILLED，停止为 CLD_STOPPED，继续为 CLD_CONTINUED |
| `WNOWAIT` | 可重复观察同一事件；不清除事件、不回收 zombie，也不提前累计父进程的子进程资源统计 |
| `WNOHANG` | 有可等待子进程但暂无所选事件时返回 0 并清零 siginfo；没有可匹配的子进程返回 ECHILD |
| `__WNOTHREAD` | 仅匹配当前线程创建、仍归该线程所有的子进程；默认允许同线程组其他线程创建的子进程 |
| `__WCLONE` / `__WALL` | 当前支持的进程型 clone 使用 SIGCHLD；仅 __WCLONE 不匹配它们，__WALL 将其纳入选择 |
| `P_PIDFD` | 未实现，返回 EINVAL；不能用 EBADF 令上游误判为已支持 pidfd |
| 原始 syscall 的 `infop=NULL` | 允许等待并消费事件，省略 siginfo 输出 |
| 原始 syscall 的第 5 个 rusage 参数 | 有事件时写入现有实际资源统计；无事件时保留用户缓冲区；WNOWAIT 查询也可读取统计 |

`siginfo_t` 使用 128 字节 AArch64 布局：signo、errno、code 位于 0、4、8 字节，
子 PID、UID、status 位于 16、20、24 字节。正常退出的 status 是退出码，信号终止
和停止是对应信号号，继续事件为 SIGCONT。内核 rusage 使用 144 字节布局，不用
musl 公共结构中的保留尾部推导 syscall 大小。实现见 [Process.swift](../Sources/Process.swift)，
ABI 对照为 [Linux wait.h](https://github.com/torvalds/linux/blob/v6.12/include/uapi/linux/wait.h)、
[siginfo.h](https://github.com/torvalds/linux/blob/v6.12/include/uapi/asm-generic/siginfo.h) 和
[kernel/exit.c](https://github.com/torvalds/linux/blob/v6.12/kernel/exit.c)。

上游 [Qt 6.8.3 forkfd 回退路径](https://github.com/qt/qtbase/blob/v6.8.3/src/3rdparty/forkfd/forkfd.c)
先用 `waitid(P_ALL, WEXITED|WNOHANG|WNOWAIT)` 找到
退出的子进程，再通过 wait4 回收并通知 QProcess。这个流程依赖真正的非消费观察；
成功返回空状态不能替代子进程事件实现。

## 进程与线程的信号状态

同一线程组共享 signal action 表。某个 worker 安装的 handler 或修改的 disposition，
对该进程的其他线程可见。每个线程独立保存 blocked mask、定向 pending 队列、
备用栈、临时 wait mask 和建帧缓冲；进程另有一份共享 pending 队列。

`kill(pid, signal)` 将进程信号放入共享队列，由一个未屏蔽该信号的成员处理。
如果所有线程都屏蔽，信号仍留在进程 pending 中，后来解除屏蔽的 worker 可以接收。
`tkill` / `tgkill` 将信号放入目标线程的定向队列，不由其他线程替它处理。
处理器始终使用实际接收线程的栈/TLS。

默认 fatal signal 结束整个线程组，默认停止也停止全部成员。SIGCONT 在生成时
恢复组内停止线程，取消相反的 pending 状态；被屏蔽时仍具有继续执行的效果。
这与单个线程的可捕获 handler 选择是两层不同的行为。

新 pthread 继承创建线程的 blocked mask，但不继承 pending 信号或备用栈。
多线程 fork 的子进程只保留调用线程，复制 disposition、mask 和备用栈，不继承
pending 队列。worker 成功 exec 后只保留它的执行流并更新 TID/PID 关系；失败
exec 不拆散现有线程组。线程生命周期详见 [THREADS.md](THREADS.md)。

## AArch64 用户信号帧

Linux 的权威 ABI 定义见 [arm64 sigcontext.h](https://github.com/torvalds/linux/blob/master/arch/arm64/include/uapi/asm/sigcontext.h)；建帧、返回和扩展记录规则可参见 [Linux arm64 signal.c](https://code.googlesource.com/linux/torvalds/linux/+/77dc55a978e69625f9718460012e5ef0172dc4de/arch/arm64/kernel/signal.c)。Kamome 根据这些公开结构布局独立实现。

一次投递在用户栈或已注册的备用栈中分配 4688 字节的 rt_sigframe，另加 16 字节 FP/LR frame record，保持 16 字节对齐。

| 相对 signal SP 的偏移 | 内容 |
| --- | --- |
| `0..<128` | siginfo_t |
| `128` | ucontext.uc_flags |
| `136` | ucontext.uc_link |
| `144..<168` | ucontext.uc_stack，24 字节 |
| `168` | 保存的 64 位信号屏蔽集 |
| `176..<304` | sigset 扩展空间及对齐填充 |
| `304` | uc_mcontext.fault_address |
| `312..<560` | x0...x30 |
| `560` / `568` / `576` | 原用户 SP / PC / PSTATE |
| `592..<4688` | 4096 字节扩展记录区 |
| `4688` / `4696` | 原 x29 / x30，供 frame record 使用 |

扩展区中包含一个 `FPSIMD_MAGIC=0x46508001`、大小为 528 字节的记录，保存 FPSR、FPCR 和完整的 q0–q31。其后为零 magic、零 size 的终止记录。未使用的帧空间全部清零，避免向用户程序暴露内核临时数据。

处理器入口设置 `x0=signum`。指定 `SA_SIGINFO` 时，x1 指向 siginfo，x2 指向 ucontext。SP 指向信号帧，x29 指向上方的 FP/LR record，x30 指向 restorer。处理器可以修改用户 ucontext 的 PC、通用寄存器或信号屏蔽集，返回时内核重新验证这些数据。

内核自己的 800 字节异常帧保持原布局；信号帧与它是不同的结构。TPIDR_EL0 仍按线程保存，信号返回不额外回滚 TLS。

### 安全返回

rt_sigreturn 先把整个用户帧复制到当前线程的内核缓冲区，然后检查全部内容，最后才改变可被 ERET 恢复的内核帧。检查包含用户范围、页权限、SP 对齐、可执行 PC、备用栈、扩展记录大小和边界、唯一 FPSIMD 记录以及终止记录。

用户提交的模式必须是 AArch64 EL0。恢复 PSTATE 时只保留 NZCV 条件标志，其余特权相关状态由内核固定为 `0x340`，使返回保持 EL0t 并允许定时器 IRQ。伪造 EL1h、错误扩展记录或不可读信号帧会导致该进程收到终止性的 SIGSEGV，不会把用户数值直接写成特权返回状态。

同步用户异常只有在信号未屏蔽、且已安装自定义处理器时才能转入处理器。被屏蔽或忽略的同步 SIGSEGV 不会反复返回同一条故障指令，而会终止进程。合法的 SIGSEGV 处理器可以读取 si_addr 并修改 ucontext PC 继续执行。

## 阻塞、重启与生命周期

在用户线程被选中返回 EL0 之前，调度器调用 Signals.prepareReturn。默认终止/停止由进程管理器执行；自定义处理器通过修改该线程的异常帧进入。所有建帧、mask 更新和队列操作都在单核 IRQ 临界区中进行，不在共用异常栈上嵌套阻塞。

一个待处理的可捕获信号能唤醒阻塞 syscall。对已阻塞的 read、write、readv、writev、wait4 和 waitid，以及已接入的 flock、阻塞 open 和消息队列发送/接收，SA_RESTART 在保存到用户信号帧之前恢复 syscall 的执行位置，保留原参数，使 rt_sigreturn 后重新执行 SVC。没有该标志时返回 EINTR。nanosleep 不因 SA_RESTART 重启，并按需要写入剩余时间。sigsuspend 返回 EINTR，其信号帧保存的是等待之前的 mask。

`ppoll`、`pselect` 和 `epoll_pwait/pwait2` 支持非空的 8 字节内核信号集，与进入等待一起完成当前线程临时 mask 的安装。就绪、超时和检查失败会在返回 EL0 前恢复旧 mask；被自定义处理器中断时，即使设置 `SA_RESTART`，也返回 `EINTR`。处理器在临时 mask 加上 action.mask 和当前信号位的环境下运行，但 ucontext 中保存等待之前的 mask，供 rt_sigreturn 恢复。这个恢复时机与 [Linux fs/select.c](https://github.com/torvalds/linux/blob/master/fs/select.c) 的临时信号集处理一致。若临时 mask 仍屏蔽某个信号，就绪的 fd 可正常返回，该信号继续 pending；若临时 mask 解除了对已 pending 信号的屏蔽，即使 timeout 为零，也先进入正常信号中断路径，不能先恢复旧 mask 而丢失递送机会。若信号仅被临时 mask 屏蔽，正常结束等待并恢复旧 mask 后就可以进入处理器。

默认停止保留仍待完成的阻塞操作。SIGCONT 若在停止真正投递之前取消它，poll 会重新确认该线程仍阻塞，防止把原 syscall 参数误当成返回值。真正停止后，继续执行也根据 pending 状态恢复等待。

线程信号状态、实时队列和建帧缓冲来自各自可回收的分配；action 表按引用计数在线程组内共享，进程 pending 单独保存。fork 复制 disposition、mask 和备用栈配置，但不继承 pending。exec 把已捕获 disposition 重置为默认、保留被忽略 disposition，保留存活线程 mask 和相应 pending 状态，并关闭备用栈。线程退出释放自己的状态，最后的进程引用释放共同状态；wait 信息由进程 zombie 元数据保存。

## 随项目交付的真实 QEMU 测试

[User/signal_test.c](../User/signal_test.c) 被构建为 `/bin/signal-test`。它通过项目实际的 syscall、进程、fork/exec、调度器和页表执行，不替换内核回调。汇编辅助程序 [signal_probe.S](../User/signal_probe.S) 有意破坏全部通用寄存器和 SIMD 状态，验证信号返回可以恢复它们。

构建后运行：

```sh
python3 Tests/test_signals.py --log build/signal-uart.log
```

也可以指定 QEMU、ELF 和重复次数：

```sh
QEMU=/path/to/qemu-system-aarch64 python3 Tests/test_signals.py --cycles 5
python3 Tests/test_signals.py /path/to/kernel.elf --timeout 30
```

测试器通过 `-append kamome.rescue=1` 启动内核救援控制台，在真实 UART 上执行 `run /bin/signal-test`。它检查逐项结果、退出状态、进程回收，以及 heap free bytes 和物理 used pages 是否精确恢复到运行前基线。默认连续运行两次，最后要求 QEMU 正常关机。

覆盖项包括：

- SA_SIGINFO 和两种 restorer 路径；屏蔽、pending、不可捕获信号和参数错误。
- sigsuspend 的原子等待与 mask 恢复；SA_NODEFER 嵌套、备用栈、SA_RESETHAND。
- 实时信号 FIFO 和 sigqueue 用户值。
- x0–x30、q0–q31 的完整 128 位、FPCR/FPSR 的恢复。
- 同步 SIGSEGV 的地址和可修改 ucontext，以及安全 PSTATE。
- 子进程伪造特权 PSTATE、损坏 FPSIMD 记录、屏蔽同步异常时的故障隔离。
- 阻塞 read 的 EINTR/SA_RESTART，nanosleep 剩余时间。
- ppoll 的非空临时 mask、已就绪描述符、超时、已 pending 与延迟到达信号、EINTR、参数错误后的恢复，以及处理器内 mask 和 ucontext 原 mask 的区别。
- SIGCHLD、停止/继续、wait 事件、自动回收和 fork/exec 信号状态继承。

0.5 还通过真实 musl 的 pthread 测试检查共享 actions、独立线程 mask、pending 进程信号由 worker 解除屏蔽后接收，以及 tgkill 定向；默认延期取消使用 musl 的内部信号和实际取消点。Rust Yash 的 USR1 trap 暴露并验证了零超时 pselect 的 mask 恢复问题，init 测试对 pselect/ppoll/epoll 的相同条件另有回归。

多线程等待另有接收者认领回归：两个线程使用 pselect 临时解除屏蔽时，一次进程定向
信号只能由一个线程接收并返回 EINTR；另一个等待应正常超时。两个线程返回后都必须
恢复自己的原 mask，下一次带 mask 的 pselect 不能因遗留等待状态而返回 EBUSY。
最终验证结果与其余发布测试一起记录在 `build/release-results.json`。

```sh
python3 Tests/test_pthreads.py --cycles 3 --log build/pthread-uart.log
python3 Tests/test_rust_shell.py --log build/rust-shell-uart.log
python3 Tests/test_init.py --log build/init-uart.log
python3 Tests/test_process_control.py --cycles 2 --log build/process-control-uart.log
```

process-control 的 [waitid_checks.h](../User/system/waitid_checks.h) 另外验证真实子进程的
重复 WNOWAIT 查询、查询期间父进程资源统计不变、随后 wait4 回收及 rusage 一致性、
停止/继续消费、UID 变化、信号终止、进程组/创建线程筛选和嵌套 PID namespace。
信号回归先由子进程观察 `/proc/<parent>/stat` 确认父进程已经阻塞，再发送 SIGUSR2，
分别验证 EINTR 与 SA_RESTART；不会把信号早于 wait 到达当作阻塞重启成功。
2026-11-25 的两轮实际 QEMU 记录见 `build/waitid-guest-results.txt` 和
`build/waitid-guest-uart.log`：全部五项 WAITID 标记通过，每轮 used_pages 恢复为 514、
heap free 恢复为 62,182,832 字节，没有残留进程或意外故障。这是该构建的基线，
其他镜像仍需比较自己的运行前后资源，不把这些绝对值作为通用常量。

最终测试结果以本次构建的 build/signal-uart.log 和 [TESTING.md](TESTING.md) 为准。这个可重复的集成测试取代了开发阶段仅用于验证 ABI 的临时独立内核证明程序。

## 目前的边界

SS_AUTODISARM、SVE/SME 扩展信号现场、ptrace、core dump 和 POSIX timer 信号仍未实现。当前目标是 Cortex-A53 的 FP/SIMD 现场与已说明的多线程组语义；不能据此宣称全部信号规范已完成。rt_sigtimedwait 等未接入的接口继续返回明确的未实现错误。异步取消、所有孤儿进程组/hangup 情形及完整信号 conformance 也不属于现有验收结论。
