# Kamome 0.5：用户 pthread 与内核线程

本版同时有两类线程：**EL0 的真实 musl pthread**，以及 **EL1 的 Swift `Thread` API**。
两者使用同一个抢占调度器，但栈、地址空间、生命周期和调用接口不同。
内核不依赖 Foundation、Swift `async/await` 或宿主并发运行时。

## 用户程序可以使用的 pthread

```sh
/bin/pthread-test
```

此程序使用未修改的 musl 1.2.5，不通过宿主执行线程。
每个用户线程有独立内核 task、TID、用户栈、TLS、errno、信号 mask、备用信号栈和
定向 pending 信号。线程组共享进程 PID、地址空间、fd 表、cwd、umask 和 signal actions。
`getpid()` 返回线程组 PID，`gettid()` 返回当前任务 TID。

musl 自己实现 pthread 的用户态管理、同步对象和清理流程；内核提供其依赖的
`clone`、调度、TLS 寄存器、futex、信号、内存映射及退出唤醒。
本系统没有另写一个只在单线程里顺序调用函数的 pthread 替代层。

| 已验证接口/语义 | 实际覆盖 |
| --- | --- |
| `pthread_create/join/detach` | 40 个同时工作的 worker、结果返回、96 次 detached 创建及回收 |
| TLS / errno | 每个线程独立初值与写入；父线程不受影响；TPIDR_EL0 随调度保存 |
| 动态模块 TLS | 上游 musl 解释器装载 DT_NEEDED 与 dlopen 模块；已存在和新建的 pthread 均取得独立 TLS 初值与零填充 |
| pthread keys / once | 线程私有值、退出析构和单次初始化 |
| mutex | 竞争阻塞、数据一致性、trylock、recursive 和 error-checking 类型 |
| condvar | signal、broadcast、等待时解锁及返回前加锁、futex requeue、超时等待 |
| rwlock / barrier | 多线程读写锁与屏障同步 |
| 未命名 semaphore | sem_init/post/wait，以及 sem_timedwait 的超时 |
| 取消清理 | 默认 deferred cancellation 在阻塞 sem_wait 取消点触发，执行 cleanup 和 key destructor |
| 共享进程状态 | worker 修改 cwd/umask/fd 后其他线程可见；fd close 影响共同的 fd 表 |
| 线程信号 | 共享 sigaction、独立 mask、进程 pending 由解除屏蔽的 worker 接收、tgkill 定向 |
| 生命周期 | worker fork/exec、主线程先退出、exit_group、worker 致命故障结束整组 |
| 子进程等待 | waitid 的 WNOWAIT、退出/停止/继续事件、创建线程筛选、命名空间 PID、EINTR 与 SA_RESTART |

### 一个普通 musl 程序

```c
#define _GNU_SOURCE
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>

static _Thread_local int local_value = 7;

static void *worker(void *argument) {
    (void)argument;
    local_value = 42;
    printf("worker pid=%ld tid=%ld tls=%d\n",
           (long)getpid(), (long)gettid(), local_value);
    return (void *)(intptr_t)local_value;
}

int main(void) {
    pthread_t thread;
    void *result;
    int error = pthread_create(&thread, NULL, worker, NULL);
    if (error != 0) return 1;
    if (pthread_join(thread, &result) != 0) return 2;
    printf("main tls=%d, worker result=%ld\n",
           local_value, (long)(intptr_t)result);
    return local_value == 7 && (intptr_t)result == 42 ? 0 : 3;
}
```

程序按 `User/upstream/clang-musl.sh` 的静态 AArch64 布局编译，使用 `-pthread`；
实际交付的完整例子是 [pthread_test.c](../User/upstream/pthread_test.c)。
该测试已经嵌入 `/bin/pthread-test`，无需在客体中安装编译器。

## 线程组、clone 和退出

pthread 路径要求共享 VM、FS 状态、fd 表、signal actions 和线程组的 clone 组合，
并实现 musl 所用的 `CLONE_SETTLS`、TID 写入和 `CLONE_CHILD_CLEARTID`。
内核校验用户栈对齐和可写范围，不能把无效的用户地址直接当内核指针使用。
新线程继承创建者的 mask，不继承 pending 信号或备用信号栈。

线程退出时内核清零 clear-child-TID 地址，并唤醒相应 futex 等待者，使 musl join
可以完成；detached 线程的用户栈由 musl 生命周期管理，内核调度栈在安全位置回收。
原线程组 leader 退出不会提前释放仍被 worker 使用的地址空间或 fd 表；最后一个
线程结束才形成父进程可以 wait 的进程退出状态。

`exit` 系统调用结束当前 task，`exit_group` 结束整个线程组。
进程的默认 fatal signal 同样结束整组；停止/继续效果也作用于所有成员。
这些是内核 syscall 语义；例如 musl `_exit()` 会使用 `exit_group`，而
`pthread_exit()` 走线程退出路径。

任一 worker 调用 fork，只在子进程复制调用线程的用户现场/TLS，子进程拥有新的 PID
和唯一初始 TID。任一 worker 成功 exec，会结束同组其他线程，替换整个进程映像，
并使存活 TID 恢复为进程 PID。新映像构造失败不会先破坏原来的线程组。

`wait4` 与 `waitid` 共享同一份真实子进程事件和回收状态。`waitid` 的 `WNOWAIT`
只观察，不消费停止/继续事件、不释放 zombie，也不提前把资源使用量计入父进程。
默认可等待同一线程组中其他线程创建的子进程；`__WNOTHREAD` 限制为当前创建线程。
`P_PID/P_PGID` 和返回的子 PID 使用调用者的 PID namespace。当前进程型 clone
只接受 SIGCHLD 退出通知，因此 `__WCLONE` 单独不匹配这些子进程，`__WALL` 可包含它们。
`P_PIDFD` 尚未实现，返回 `EINVAL`。ABI 与事件细节见 [SIGNALS.md](SIGNALS.md)。

mount、PID、UTS、IPC 和 network namespace 已有有界实现、nsfs 句柄及实际测试；
线程与进程可使用的 clone/unshare/setns 组合仍由内核逐项校验，不能任意组合所有
Linux 标志。容器运行范围见 [DOCKER.md](DOCKER.md)，用户映像和动态链接见
[POSIX.md](POSIX.md)。

## futex 与明确的边界

内核支持 `FUTEX_WAIT/WAKE`、`WAIT_BITSET/WAKE_BITSET`、`REQUEUE/CMP_REQUEUE`
和 `FUTEX_WAKE_OP`，
包括参数/地址校验、超时和退出时唤醒。musl 条件变量 broadcast 使用的 requeue 路径
已经由真实多线程测试覆盖。普通用户内存的检查与 wait 登记在单核 IRQ 临界区完成，
等待中的线程交给调度器阻塞，不在内核中持续忙等。

共享 futex 按后备物理位置匹配，使共享 memfd 的不同虚拟地址可相互唤醒；
`FUTEX_PRIVATE` 按地址空间和虚拟地址匹配，不能错误唤醒其他地址空间或另一别名。
这些区别由 mmap 和 process-control 专项检查，最终结果统一记录在发布验收中。

`FUTEX_WAKE_OP` 对第二个 32 位字执行 SET、ADD、OR、ANDN 或 XOR，再根据旧值的
有符号比较决定是否唤醒第二个队列；第一个队列按调用参数独立唤醒。读改写与两个
队列的选择位于同一个单核 IRQ 临界区中。第二个地址始终要求可写，包括 `OR 0`；
不能通过内核物理别名修改用户只读、RX 或 PROT_NONE 页。第一地址在 PRIVATE 模式
仅作为地址空间与虚拟地址组成的键，共享模式则要求可读并解析实际后备物理位置。
同键调用不会重复统计已经唤醒的 waiter。

编码遵循 Linux 的旧式 ABI：操作数/比较数按 12 位有符号值解释，ADD 按 32 位回绕，
移位计数与 31 相与；零或负的唤醒上限仍会尝试唤醒一个等待者。未知算术操作返回
`ENOSYS` 且不写入；未知比较在合法算术写入后返回 `ENOSYS`，不唤醒队列。
实现与真实 syscall 回归分别见 [Futexes.swift](../Sources/Futexes.swift) 和
[futex_wake_op_checks.h](../User/system/futex_wake_op_checks.h)。这些规则用于兼容
上游 Qt 的实际双队列等待路径，不能外推为 PI futex 或 SMP 原子性支持。

已识别的 PI futex 命令明确返回 `EOPNOTSUPP`（95），不修改锁字或建立等待者。
未修改的 musl 因而在 `pthread_mutexattr_setprotocol(PTHREAD_PRIO_INHERIT)`
返回 `ENOTSUP`，保持原来的属性；上游调用者仍可建立实际普通或递归互斥锁。
回归要求两次能力探测、原始 PI 命令拒绝、锁字保持，以及真实线程之间的竞争、
超时和递归释放。这个可选能力约定不等同于 Linux 无 PI 配置下的原始 errno；
详细范围见 [POSIX.md](POSIX.md)。

以下范围没有由现有测试或实现完成：

- PI futex、优先级继承协议、完整实时调度策略。
- `set_robust_list/get_robust_list` 和持锁线程死亡后的 robust mutex 内核恢复。
- 任意 clone 共享标志组合、user namespace 及完整 Linux namespace/controller 家族。
- 异步取消任意执行点的完整行为；已测的是默认 deferred cancellation 取消点路径。
- 所有 pthread 属性、process-shared 同步模式及完整 POSIX pthread conformance。
- 同一用户地址空间内 pthread 的跨 CPU 同时执行、无 big-kernel-lock 的细粒度内核并发，以及完整 SMP CPU/rusage 记账；当前不同进程和内核线程已可在最多 4 个 CPU 上并行，pthread 可以迁移但同一地址空间同一时刻只在一个 CPU 上执行。

资源上限为全局 **64 个用户 task 记录、32 个进程（线程组）和 128 个调度记录**；其中前 4 个调度槽保留给每 CPU idle 线程。
线程和 zombie 消耗记录，内核线程也消耗调度槽；初始服务占用资源，所以这些数值
不是任意单个应用可同时创建的 worker 数。pthread 用户栈由 musl 分配，所有用户页
和页表共享 **1024 MiB 物理页池**；内核堆为 **256 MiB**。默认 QEMU 配置使用
**2048 MiB RAM**，桌面配置使用 **3072 MiB RAM**，增加的 RAM 用于外置只读运行时
归档，内核堆和页池的容量不变。图形配置与运行方式见 [DESKTOP.md](DESKTOP.md)。

## 已执行的用户线程验收

```sh
python3 Tests/test_pthreads.py --cycles 3 --log build/pthread-uart.log
```

既有静态 pthread 发布验收记录连续运行 3 个完整周期，包括每周期 40 个并发 worker 和 96 次 detached
循环。测试同时检查同步/TLS、线程信号、上述进程生命周期和精确资源回收。
新增的双 pselect waiter 回归要求一个进程信号只中断一个等待线程，另一个正常超时，
两个线程都恢复原 mask，并能再次使用带 mask 的等待。
最终通过状态、镜像哈希及实际创建总数，以 `build/release-results.json`、
`build/pthread-results.txt` 和 UART 日志为准；验收说明见 [TESTING.md](TESTING.md)。

动态 TLS 与新增同步/子进程等待分别由以下专项验证：

```sh
python3 Tests/test_dynamic.py --cycles 2 --log build/dynamic-uart.log
python3 Tests/test_process_control.py --cycles 2 --log build/process-control-uart.log
```

动态专项要求已构建的 `build/desktop/runtime.kar`，使用真实 musl 解释器与共享库，
覆盖 dlopen 前已存在的线程、新线程、TLS 初值/零填充/隔离、fork 和 vfork/exec。
process-control 专项使用真实等待者检查全部 WAKE_OP 算术和比较、Qt 的双队列调用、
共享/私有 futex 别名、权限失败，以及 waitid 的观察、消费、线程筛选和阻塞重启。
2026-11-25 的开发集成记录中，两项各通过两轮，并逐轮恢复物理页、内核堆与进程基线；
对应结果为 `build/immutable-private-dynamic-results.txt` 与 `build/waitid-guest-results.txt`，
后者完整 UART 为 `build/waitid-guest-uart.log`。这些专项记录与前述静态 pthread
发布记录分别保留，完整发布状态仍以对应内核哈希的验收报告为准。

下面继续说明保留的 EL1 Swift 线程接口，其 `Thread.join` 和 `Mutex` 规则与
上面的 POSIX 用户接口分别定义。

## 在救援控制台观察内核线程

先使用 `bash scripts/run.sh --rescue`，再在内核诊断提示符下输入。
这些命令属于诊断控制台，不能直接当作 ash 或 Yash 命令：

```text
burn 2000
burn 2000
ps
uptime
threadtest
```

两条 `burn` 会返回实际线程 ID。它们的计算循环不主动让出 CPU，期间 shell
仍可响应命令。分别执行 `join ID` 等待结束并消费结果。`threadtest` 检查
寄存器保存、抢占、阻塞式 join 和互斥锁。

`spawn MS COUNT` 创建的输出演示线程是 detached 线程，结束后自动回收，
不能 join。`burn MS` 和下面 `Thread.spawn` 创建的线程是 joinable 线程。
它们结束后先释放栈，保留完成记录，直到一次成功的 join 释放线程槽。
因此，反复运行 `burn` 后需要 join，不能只等它输出完成消息。

## EL1 Thread API

这些接口供已经运行的普通内核线程调用，例如 shell 线程或新建工作线程。
不要在 IRQ 回调、idle 线程或外层 IRQ 临界区里调用阻塞接口。

| 接口 | 行为 |
| --- | --- |
| `Thread.spawn(name:entry:argument:) -> Int?` | 创建 joinable 线程，返回线程 ID；没有槽或内存时返回 `nil` |
| `Thread.currentID() -> UInt64` | 获取当前线程 ID |
| `Thread.yield()` | 主动让出 CPU，线程仍保持就绪 |
| `Thread.sleep(milliseconds:)` | 阻塞当前线程，直到期限到达后重新就绪 |
| `Thread.join(_ id: Int) -> Int32?` | 等待指定线程退出，返回退出码并消费完成记录 |
| `Thread.exit(_ code: Int32 = 0) -> Never` | 结束当前线程 |

入口类型是 `@convention(c) (UnsafeMutableRawPointer?) -> Int32`。
入口函数正常返回也会结束线程，返回值就是退出码。没有捕获上下文的闭包存储机制，
需要通过 `argument` 显式传递共享数据。

一次完成记录只允许成功 join 一次。不存在的 ID、自身 ID、detached 线程、
已经被 join 的线程，以及已有另一个 joiner 的目标，会返回 `nil`。
调度器也会拒绝沿 join 依赖链形成的简单环，但不会检测所有 mutex/join 混合死锁。

### 最小完整例子

把下面代码放入新的 `Sources/Example.swift`，从一个已经运行的内核线程调用
`runExample()`。参数由父线程分配，在成功 join 后释放。

```swift
private struct ExampleArgument {
    var result: UInt64
}

@_cdecl("example_worker")
func exampleWorker(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    guard let argument else { return 1 }
    let value = argument.assumingMemoryBound(to: ExampleArgument.self)
    Thread.sleep(milliseconds: 20)
    value.pointee.result = 42
    return 7
}

func runExample() -> Bool {
    guard let memory = Heap.allocate(
        byteCount: MemoryLayout<ExampleArgument>.stride
    ) else { return false }
    let value = memory.bindMemory(to: ExampleArgument.self, capacity: 1)
    value.initialize(to: ExampleArgument(result: 0))

    guard let id = Thread.spawn(
        name: "example", entry: exampleWorker, argument: memory
    ) else {
        value.deinitialize(count: 1)
        Heap.deallocate(memory)
        return false
    }

    // 只有本函数持有该 ID；join 失败是调用约定被破坏，不能直接释放参数。
    guard let code = Thread.join(id) else { panic("example join failed") }
    let okay = code == 7 && value.pointee.result == 42
    value.deinitialize(count: 1)
    Heap.deallocate(memory)
    return okay
}
```

`Thread.spawn` 不复制、不拥有 `argument` 指向的内容。指针必须一直有效，直到
所有使用它的线程都已退出。不要传入一个即将返回的函数的局部变量地址。
这个例子只有子线程写数据，父线程在 join 之后读取，所以不需要额外互斥锁。
多个线程同时访问可变数据时，需要同步。

## Mutex：可阻塞的互斥锁

| 接口 | 行为 |
| --- | --- |
| `Mutex.create() -> Mutex?` | 分配一个稳定地址的锁状态 |
| `lock()` | 获得锁；已有其他所有者时阻塞当前线程 |
| `tryLock() -> Bool` | 尝试获得锁，失败立即返回 |
| `unlock()` | 释放锁；有等待者时先移交所有权，再唤醒一个等待者 |
| `blockedCount() -> UInt64` | 查看因竞争而阻塞的累计次数 |
| `destroy() -> Bool` | 锁无人持有且没有等待者时释放其存储 |

锁竞争时线程进入等待状态，不会在禁用中断的循环中自旋。等待者按登记顺序选择。
持锁线程仍然可以被定时器抢占。每个线程记录自己持有的锁数，持锁退出会触发 panic。
锁不支持递归，重复 `lock` 或由非所有者 `unlock` 也会触发 panic。

`Mutex` 是一个指向共享锁状态的值。**复制这个值仍然指向同一把锁。**
复制不会增加引用计数，也不会自动延长生命周期。所有使用者 join 后，由拥有者调用
一次 `destroy()`，之后不要再访问任何副本。`destroy()` 检查当前持有者和等待者，
无法证明别处是否还存有一个将来会再次使用的副本。

共享计数器的工作线程可以这样写：

```swift
private struct CounterState {
    var mutex: Mutex
    var value: UInt64
}

@_cdecl("counter_worker")
func counterWorker(_ argument: UnsafeMutableRawPointer?) -> Int32 {
    guard let argument else { return 1 }
    let state = argument.assumingMemoryBound(to: CounterState.self)
    let mutex = state.pointee.mutex
    for _ in 0..<1000 {
        mutex.lock()
        state.pointee.value += 1
        mutex.unlock()
    }
    return 0
}
```

调用方先创建 `Mutex` 和一个堆上的 `CounterState`，将同一个参数指针交给两个
`Thread.spawn`，分别 join 两个线程后检查 `value == 2000`，再 destroy 锁、
deinitialize 参数并释放参数内存。如果第二次 spawn 失败，仍要先 join 第一个
成功创建的线程，再清理共享数据。现成的完整创建、竞争、join 和清理流程可参考
`Sources/ThreadChecks.swift`。

锁不会自动解决应用层死锁。多把锁需要固定的获取顺序，也不要持有目标线程退出所需的锁
再 join 该线程。诊断控制台的 `kill` 只允许取消内建的 demo/burn 线程，保护 shell 和普通自定义线程，
并拒绝取消持有 mutex 的目标；它没有通用的强制取消和资源清理协议。

## 调度与保存的上下文

- 定时器配置为 **200 Hz**，名义时间片 **5 ms**，使用轮转选择就绪线程。
- 共 **96 个调度记录**，idle、诊断控制台、其他内核线程和用户 task 共用；不能把它理解成每个进程的 pthread 数量。
- 每个调度上下文有独立 **32 KiB 内核栈**，栈底 canary 用于检测部分损坏；EL0 用户栈另行映射。
- IRQ/SVC 在专用 **64 KiB 异常栈**上执行调度，允许安全回收已退出线程的栈。
- 每次保存的异常上下文为 **800 字节**：`x0...x30`、ELR、SPSR、FPCR、FPSR、
  全部 `q0...q31` SIMD 寄存器及对齐填充。
- 主动 yield、sleep、join 和 mutex 阻塞通过 SVC 进入同一个调度器。
- 没有可运行工作线程时，idle 执行 WFI，由定时器中断唤醒。

`ps` 的 `PREEMPTIONS` 统计该线程被定时器中断的次数。中断之后可能仍选择同一个
线程，所以该值不等于“切换到另一个线程”的次数。`SWITCHES` 是完整调度选择该线程
恢复的次数；成功匿名缺页后的直接返回不增加它。

匿名按需缺页修复成功后，若当前运行任务、地址空间和异常帧仍匹配，没有待续系统调用、
信号等待或可投递信号，且返回的 EL0 状态允许 IRQ，可直接恢复原用户帧。
该路径仍记录 minor fault 与 CPU 用量，保存 TLS 并更新用户运行的计数器基准，不推进
轮转游标或重装定时器；硬件 tick 仍能抢占持续缺页的用户循环。其他情况继续走完整
调度和信号处理。[mmap 夹具](../User/mmap_test.c) 用 16,384 页首次访问、观察进程和真实信号
检查循环中的抢占、TLS 与数据保持；实现边界见 [MMU.md](MMU.md)。

5 ms 是定时器的名义周期，不是硬截止期限或最大响应延迟。堆、文件系统和串口临界区
会暂时屏蔽 IRQ，输出大量内容也会延迟下一次调度，QEMU 和宿主调度还会影响观察到的时间。
sleep 表示至少等到截止时间后才变为就绪，不保证在某一精确时刻立即开始运行；
以上机制不提供严格实时保证。

## 当前适用范围

这套实现只支持一个 CPU。保存/恢复 IRQ 屏蔽位可以防止单核上的抢占重入，不能替代
多核原子操作或跨核锁。本文的 EL1 `Thread` 线程共享可写内核地址空间，
不拥有各自的用户进程隔离，也没有每个内核栈的保护页。EL0 pthread 在其所属进程的
用户地址空间执行，进程之间由 MMU 隔离。不要把这里的 IRQ 临界区或 `Mutex`
直接当作 SMP 实现使用。
