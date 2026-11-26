# Kamome 0.5：MMU、共享页与用户上下文

目标为 QEMU virt / Cortex-A53、单核；普通配置为 2048 MiB RAM，带图形运行时归档的
可选配置为 3072 MiB。两者使用相同的 256 MiB 内核堆和 1024 MiB 页池。内核在 EL1 执行，用户程序在 EL0
执行，每个进程有独立的地址空间；一个进程内的 pthread 共享该地址空间。
定时器能够在任意用户指令处抢占，系统调用通过 `svc #0` 进入 Swift 内核。

实现位于 `Arch/aarch64/boot.S`、`Sources/VirtualMemory.swift`、`MemoryFiles.swift`、
`Process.swift`、`Scheduler.swift`、`BootArchive.swift`、`VirtioGPU.swift` 和 `GraphicsDevices.swift`。
功能范围需与 [DESKTOP.md](DESKTOP.md)、`POSIX.md` 和最终 QEMU 测试记录一起阅读。

## 启动与地址布局

```text
-machine virt,secure=off,virtualization=off,gic-version=2
-cpu cortex-a53 -m 2048M -smp 1
-display none -monitor none -serial stdio -nic none
-global virtio-mmio.force-legacy=false -device virtio-rng-device
-kernel build/kernel.elf
```

`boot.S` 检查启动异常级别，设置栈和异常向量，建立启动映射并进入 Swift。
Swift 创建正式的 4 KiB 页表并切换 TTBR0。使用 39 位虚拟地址、三级转换。

| 虚拟/物理地址区间 | 映射和用途 |
| --- | --- |
| `0x08000000..<0x0a200000` | 用户根保留的 MMIO 区；恒等映射、Device-nGnRnE、仅 EL1 可访问、不可执行 |
| `0x40000000..<0xc0000000` | 2 GiB RAM 恒等映射，仅 EL1 可访问；全范围使用 4 KiB 叶项，按内核代码/只读数据/可写数据设置权限 |
| `0xc0000000..<0x100000000` | 仅图形归档配置保留：额外 1 GiB RAM 的 EL1 只读/NX 映射；不属于页池，禁止 EL0 访问或覆盖 |
| `0x40000000..<0x40200000` | 保留给 QEMU DTB 和启动信息；允许读取 `/chosen/bootargs` |
| `0x40200000` | 内核链接入口 |
| `0x10000..<0x8000000000` | 用户地址范围，排除上述 MMIO、内核 RAM 和已启用的归档区；对应 39 位地址空间 |
| `0x100000000` | 项目静态程序默认链接基址及主 PIE 的固定 load bias；也接受范围合法的低地址 ET_EXEC |
| `0x106000000..<0x106001000` | 必要时保存只读 ELF program headers |
| `0x107f00000..<0x108000000` | 初始用户线程的 1 MiB 栈 |
| `0x10fff0000..<0x10fff1000` | RX 信号返回 trampoline |
| `0x110000000` | 默认 mmap 搜索起点；搜索可扩展至用户地址上界，并跳过占用或保留区 |
| `0x120000000` | 动态解释器的空闲区搜索提示；实际 load bias 按段对齐并避开主映像 |

正式内核映射使用一个 L1、两个 RAM L2 和 1024 个 L3，共 1027 页。
每个进程有独立根及低地址 L2，保留所需 MMIO 映射，共享内核 RAM 的 L1 第 1、2 项；
启用图形归档时再保留只读/NX 的第 3 项。
其他用户 L2/L3 由进程独立拥有。映射 API 不允许用户覆盖内核或设备区。
装载器支持静态 AArch64 ET_EXEC/PIE，以及具有真实 PT_INTERP 的动态 ELF。
静态 PIE 由自身 CRT 重定位，动态程序交给实际用户态解释器；已验证的是上游 musl
和具体 Qt/D-Bus 程序，并不覆盖任意 Linux 发行版二进制。
地址和页表常量见 [VirtualMemory.swift](../Sources/VirtualMemory.swift)，物理布局见
[链接脚本](../Arch/aarch64/linker.ld)。

## 内存所有权

| 分配区 | 容量 | 所有者和用途 |
| --- | --- | --- |
| 内核堆 | 256 MiB | Swift/VFS 元数据、普通 RAM 文件、进程/信号对象、32 KiB 任务内核栈 |
| IRQ/SVC 共用栈 | 64 KiB | IRQ、调度及系统调用回调 |
| 启动栈 | 64 KiB | 调度器启动前使用 |
| 物理页池 | 1024 MiB，262,144 个 4 KiB 页 | 页表、用户映射和 memfd 后备页 |

页池地址来自链接符号，不使用内核大小的猜测值。页首次分配时清零。
BSS 中保留每页一字节的分配表；堆中的 PhysicalPage 表保存引用计数及可选的 memfd
inode/页索引。另有 64 个用户根记录，覆盖存活进程与 fork/exec 事务中的新根。
页池与堆分别记账；`vm` 和 `mem` 的数值表示不同资源。

图形配置中的启动归档另占指定的物理 RAM 窗口。VFS 借用其中的永久只读字节，
不把整个共享库复制进内核堆；用户文件映射仍会分配页池中的缓存或私有页，不能把
归档借用理解为用户文件页完全零拷贝或已经实现文件按需分页。

已驻留的普通私有映射在 fork 时逐页复制，包括匿名 PROT_NONE 和可变文件映射。
只读启动归档的私有 R/RX/PROT_NONE 映射可复用不可变缓存页，fork 也保留这些只读别名。
它们仍报告为 MAP_PRIVATE；mprotect 提升写权限前，先完整准备独立页，失败则保留
原映射和权限。开始就请求写权限的归档私有映射直接复制原始字节，不额外复制缓存页。
这不是适用于任意匿名或可变文件页面的通用写故障 COW。
未触碰的私有匿名预留保持稀疏，子进程首次访问时独立分配零页。
匿名 MAP_SHARED、共享 memfd 及 framebuffer 映射在 fork 中保留相同物理页并增加引用。
线程 clone 则直接共享进程根，而不是复制一次地址空间。
最后一个引用解除后才能回收页，避免父进程退出后仍在使用的共享页被重新分配。

## 动态 ELF 与文件固定映射

内核解析主映像的 PT_INTERP，通过真实 VFS 打开该解释器，在同一个新地址空间中
装载两者，并从解释器入口进入 EL0。`AT_BASE` 是解释器基址，`AT_ENTRY`、
`AT_PHDR` 等描述主映像；解释器缺失或无效时，原 exec 映像保持可用。
共享库解析、符号重定位、构造函数、`dlopen` 和 TLS 模块管理由上游 musl 完成。

普通文件的 `MAP_FIXED` 先准备新页和映射引用，再替换指定区间；失败时保留旧内容
和周围映射。`MAP_FIXED_NOREPLACE` 对已有映射返回 EEXIST。私有文件映射可以
写入重定位结果而不改源文件；`mprotect` 继续执行 W^X 和映射的 may-write/may-execute 检查。

[动态 EL0 专项](../User/dynamic/main.c) 实际检查解释器和 auxv、DT_NEEDED 库、
`dlopen` 构造函数、已有/新建线程中的动态 TLS、固定映射、fork 隔离、vfork/exec，
以及缺失解释器时的原子失败。[验收入口](../Tests/test_dynamic.py) 要求两轮后
页、堆和任务回到精确基线。

## EL0 缓存同步指令

启动代码设置 `SCTLR_EL1.UCT` 和 `UCI`，允许用户程序读取只读的 `CTR_EL0`，
并执行 AArch64 的按虚拟地址缓存维护指令。这是 Qt QML 中真实缓存同步代码需要的
处理器接口：它读取缓存行尺寸，再执行 `DC CVAU`、`DSB`、`IC IVAU` 和 `ISB`。
位定义见 [Arm Cortex-A53 TRM DDI0500J，表 4-72](https://documentation-service.arm.com/static/6040c321ee937942ba301626)。

此设置没有改变页表的 EL0 权限或 W^X 规则，也没有开放 `SCTLR_EL1`、TTBR 或
TLB 维护等特权接口。[mmap 夹具](../User/mmap_test.c) 实际执行这些用户指令，
将匿名页从 RW 改为 RX，执行返回 37 的机器码，再重新写入并执行返回 73 的机器码；
直接读取 `SCTLR_EL1` 的子进程仍必须以 SIGILL 结束。新增内核 RAM 和归档区的
直接读取隔离另有真实 SIGSEGV 检查。

这些是在 QEMU Cortex-A53 上进行的接口和执行验收；它们不证明实体处理器上的
缓存一致性或性能。未知的用户指令异常仍进入正常故障与信号处理，没有跳过故障指令。

## 只读启动归档和 framebuffer 映射

`kamome.desktop=1` 启用归档模式。QEMU generic loader 把运行时装入物理
`0xc0000000`；[BootArchive.swift](../Sources/BootArchive.swift) 先核对 FDT 中
实际 RAM 范围，再检查归档头、记录边界、路径和数据长度。整个归档窗口在所有
地址空间中仅供 EL1 读取，不可执行，不受普通用户 mmap 或内存回收操作管理。

归档中的普通文件最多 256 MiB，使用独立的 borrowedData 所有权标志；普通可写
RAM 文件上限仍为 128 MiB。归档文件拒绝共享可写映射及 mprotect 写权限升级，
允许实际私有重定位副本。最后一个 inode/挂载/映射引用释放时只回收内核拥有的
对象，不能对归档本体调用 Heap.deallocate。对应 native 检查见
[BorrowedFileTests.swift](../Tests/host_vfs/BorrowedFileTests.swift)。

virtio-gpu framebuffer 使用页池中的 768 个真实共享页，共 3 MiB。
驱动保存所有者引用，每个 EL0 映射另外持有页、inode 和挂载引用；fork 共享像素，
关闭 fd 不使映射失效，拆分/部分 munmap 和退出按实际引用回收。
设备映射只接受共享 R/RW，禁止执行；只读 fd 不能借 mprotect 升为可写。
framebuffer 的固定地址映射当前返回 EOPNOTSUPP，普通文件的 MAP_FIXED 仍可用。
实现见 [GraphicsDevices.swift](../Sources/GraphicsDevices.swift)，
实际 mmap/截图/键鼠验证见 [test_graphics.py](../Tests/test_graphics.py)。

## ELF BSS 与按需清零

[ELFLoader](../Sources/Process.swift) 对每个 PT_LOAD 分开处理文件内容和零初始化区。
含文件字节的页立即分配并复制，最后一个不完整页的剩余部分保持为零。
随后完整的 BSS 页登记为具有段权限的私有匿名预留，首次合法读取、写入或执行时才
分配清零的物理页。`p_filesz=0` 的整个段也走预留路径；错误权限仍产生真实故障。

这样保留了 ELF 的零初始化语义，同时避免在装载和每次 fork 时为未使用的巨大静态数组
分配、复制全部物理页。这里的已驻留匿名私有页仍逐页复制，文件内容并未改为延迟读取。
内核装载、用户指针检查和硬件缺页都使用同一套匿名区权限与寿命规则。

[exec 专项](../User/system/exec_test.c) 使用真实 ELF 中的 32 MiB BSS，要求 mincore
最初报告零驻留页；三个分散地址首次访问后恰有三页驻留。fork 子进程继承这些内容，
再触碰一页并修改私有数据，父进程的页数和内容保持不变。该程序也从 sealed memfd
执行；[测试入口](../Tests/test_exec.py) 重复两轮并核对页、堆和任务基线恢复。

## 权限和用户指针

| 请求 | EL0 实际访问 |
| --- | --- |
| PROT_NONE | 无读写执行；保留虚拟区，已经存在的物理页不会仅因改权限而释放 |
| R | 只读、不可执行 |
| W/RW | 可读写、不可执行；AArch64 权限使 W 规范化为 RW |
| X/RX | 可读可执行、不可写；X 规范化为 RX |
| 同时 W 和 X | 拒绝 |

用户映射设置 PXN，EL1 不通过这些用户虚拟地址执行。
内核代码为 EL1 RX，普通数据为 EL1 RW/NX；任何内核映射均不允许 EL0 访问。
用户权限从 AP/UXN 硬件位恢复；软件位保存文件/共享属性和 may-write 状态，
另一个软件位临时辅助 break-before-make。软件位不是权限检查的替代品。

W^X 描述单个映射的权限。内核保留物理页的 EL1 RW/NX 别名用于装载和复制；
不同 memfd 别名也不构成经过审计的全局禁止写入可执行物理页策略。
不能把这一规则解释为完整代码签名或生产级攻击防护。

copyIn/copyOut 先验证完整区间的边界、整数溢出、有效页和读写权限，再通过特权物理别名复制。
跨页的后半部分无效时，先返回 EFAULT，不先修改前半部分。
零长度复制不解引用地址。ELF 入口用 validateExecutable 检查；可信 load API 可以填充 RX 页，
但普通 syscall 输出只能使用 copyOut，不能绕过用户权限。
写入可执行页或将页改为可执行时执行指令缓存同步，当前针对 Cortex-A53 的 64 字节 cache line。

## memfd、共享缓冲区和截断

`memfd_create` 创建无目录链接的 RAM 文件，拥有页池中的后备页。文件描述符、
通过 SCM_RIGHTS 排队的 OFD、以及每个 mmap 叶项分别保存所需引用。
因此发送方关闭 fd、接收方在 mmap 后关闭收到的 fd，都不应破坏仍存活的映射。

共享 mmap、read/write/pread/pwrite 访问同一后备数据；私有 mmap 使用独立的立即复制页。
memfd 文件最多 16 MiB。普通 RAM 文件也支持共享/私有映射，具有 read/write/msync
一致性、截断故障、文件 MAP_FIXED 及真实 inode/挂载引用寿命。

匿名 MAP_SHARED/PRIVATE 均提供，使用不同的分配策略。私有匿名映射支持按需分页、
MAP_FIXED 替换、MAP_FIXED_NOREPLACE、mincore 和已实现的 madvise 丢弃路径。
共享匿名映射在 mmap 时立即准备全部真实零页，fork 保留相同后备页，部分 munmap
只释放对应引用。共享匿名请求已去掉原来的单次 16 MiB 限制；合法地址范围、页表与
实际页池预算决定能否成功，分配失败回滚本次全部页面。共享匿名 MAP_FIXED 和
MAP_FIXED_NOREPLACE 尚无完整替换事务，仍返回 EOPNOTSUPP。以上变化不修改
memfd 的 16 MiB 文件上限；当前仍不提供换页。

`mremap` 目前仅支持完整、连续且权限一致的单个共享 memfd 或普通文件映射。
flags 为 0 时原址增长或缩小，`MREMAP_MAYMOVE` 允许在相邻地址被占用时移动；
字节长度按页向上取整，保留原文件偏移、访问权限、共享页以及 inode/挂载引用。
关闭 fd 或 unlink 不会使仍存活的映射失效。分配失败或拒绝请求保留原映射和内容。
私有、匿名、设备、部分或混合映射，以及 `MREMAP_FIXED`、`MREMAP_DONTUNMAP`
和零旧长度复制语义尚未实现，返回明确错误；这不是完整 Linux mremap 支持。
实际用户态回归在 [mmap_test.c](../User/mmap_test.c)，覆盖地址阻挡后的真实移动、
关闭 fd、共享别名和 fork、缩小后原址增长、旧地址复用以及失败后原内容保持完整；
该 gate 每轮还检查页、堆和进程资源精确恢复。

memfd 变大时先完整准备增长所需页，成功后再改变可见长度。OOM 保留原文件长度和内容，
撤销本次部分分配。文件缩小时清除尾部数据，并撤销超出 EOF 的有效翻译。
`resizeFileMappings` 按各用户根保留的映射区间筛选目标 inode，只访问它的映射叶项，
覆盖 fork、拆分后的区间、私有副本和 EOF 后的预留；没有匹配映射时不扫描无关页表或
发起本次 TLB 刷新。虚拟地址预留及必要引用继续保留，再次增长后恢复对应别名；
不会暴露截断前的旧数据。区间与相邻 inode 隔离的回归见
[ResizeMappingTests.swift](../Tests/host_vfs/ResizeMappingTests.swift)。

访问完全位于 EOF 后的文件映射页触发 SIGBUS/BUS_ADRERR，si_addr 为实际 FAR；
内核地址访问、普通未映射地址或权限冲突仍走 SIGSEGV。系统调用 copyIn/copyOut 遇到
这种无效映射返回 EFAULT，不直接触碰无效用户地址。

实现 F_SEAL_SEAL/SHRINK/GROW/WRITE/FUTURE_WRITE。
F_SEAL_WRITE 在存在可写权限潜力的共享映射时返回 EBUSY；F_SEAL_FUTURE_WRITE
保留既有映射的写权限，同时禁止新的共享写映射和 write/pwrite。
新建只读共享映射不能借 mprotect 绕过已经生效的封印。

`/proc/<pid>/maps` 使用 `visitMappings` 按地址顺序合并驻留叶项与匿名预留区间。
匿名区间游标随叶项前进，避免为每个驻留页重新从头查找；同一区间中的驻留页不会
重复计入逻辑映射。权限、文件偏移、EOF 预留及回调提前停止的行为保持一致，
[VisitMappingsTests.swift](../Tests/host_vfs/VisitMappingsTests.swift) 检查精确记录和完整 proc 文本。

## 普通 RAM 文件预分配与映射寿命

Linux AArch64 syscall 47 的 fallocate 对普通可修改 RAM 文件实现 mode 0 和
FALLOC_FL_KEEP_SIZE。它在内核堆中实际准备到请求结束位置的连续存储；大于 1 MiB
的增长按页取整，因此 KF6 的 16,875,624 字节请求需要 16,879,616 字节内容容量，
不会按二次幂扩大到 32 MiB。它与页池中的共享匿名或 memfd 后备页是不同的分配路径。
普通文件仍最多 128 MiB，其他分配模式以及 memfd 的 fallocate 返回 EOPNOTSUPP；
现有 memfd 截断、封印和映射规则不变。实现见
[POSIXVFS.swift](../Sources/POSIXVFS.swift) 和 [Mounts.swift](../Sources/Mounts.swift)。

mode 0 必要时增长 EOF 并清零新增字节；KEEP_SIZE 保持 EOF，另记按页对齐的存储
承诺。两个模式都保留已有数据和 OFD 偏移。预分配文件内容不预先承诺所有未来 mmap
缓存页或页表；KEEP_SIZE 也不改变完全位于 EOF 之后的映射页的 SIGBUS 行为。
增长前先同步共享映射中已修改的文件字节，成功后更新可见别名，私有页不受影响。

tmpfs 的配额与可用空间统计按 EOF 和预分配承诺中较大的范围按页计费；st_blocks
以 512 字节单位反映内容或承诺。增长 EOF 保留已有承诺，保持同一 EOF 或缩短文件的
truncate 释放新 EOF 所在页之后的承诺。内部备用堆容量与配额承诺分开，truncate
可以保留已分配的缓冲区；最终 inode 引用释放时才实际归还该缓冲区。unlink、fd 关闭、
映射拆分及 lazy detach 均保留仍在使用的 inode/挂载寿命，不能提前释放内容或配额。
堆与配额检查失败不改变 EOF、承诺、字节、偏移或已有映射；只读文件/挂载不允许
预分配。这些语义没有引入稀疏磁盘文件、持久化或完整 Linux fallocate 模式。

## 保存现场与线程 TLS

每次异常保存 800 字节上下文：

| 字节偏移 | 内容 |
| --- | --- |
| 0–240 | x0…x30 |
| 248 | ELR_EL1 |
| 256 | SPSR_EL1 |
| 264、272 | FPCR、FPSR |
| 280 | SP_EL0 |
| 288–799 | q0…q31，各 128 bit |

初始 EL1 线程 SPSR=0x345，EL0 线程 SPSR=0x340。帧与栈保持 16 字节对齐。
TPIDR_EL0 放在独立的 ThreadRecord.userTLS 字段；切换线程保存/恢复真实硬件寄存器。
fork 继承当前 TLS，pthread clone 设置指定 TLS，exec 清零记录及硬件值让 libc 重新初始化。

现场先保存在被中断任务自己的内核栈上，再切换到共享 IRQ 栈调用 Swift。
回调返回下一任务的帧地址，汇编恢复全部寄存器并 ERET。
用户栈和内核栈互相独立，清理已退出任务的栈不会释放当前 IRQ 回调使用的栈。

## 阻塞、TLB 和释放顺序

IRQ/SVC 回调保持 IRQ 关闭，不能在共享异常栈上递归调度或睡眠。
阻塞 I/O、futex、wait、poll/select/epoll 保存继续执行状态，调度其他任务；
每次调度先服务 TTY/事件，再轮询可完成操作和信号，最后恢复选定的用户上下文。

成功修复 EL0 匿名按需缺页后，若仍是同一运行任务、地址空间和异常帧，没有待续
系统调用、信号等待或可投递信号，且保存的 EL0 状态允许 IRQ，内核可直接恢复原帧。
该路径仍记录 minor fault 和内核 CPU 用量，保存 TLS 并更新用户运行的计数器基准；
不推进轮转游标、不增加切换计数，也不重装定时器。待处理的定时器 IRQ 仍可在 ERET
后触发抢占。检查不满足或缺页修复失败时保留完整调度路径，详见
[Scheduler.swift](../Sources/Scheduler.swift) 和 [THREADS.md](THREADS.md)。

当前使用 ASID 0，换根时执行完整 EL1 stage-1 TLB 失效。叶项更新使用写屏障、
TLBI 和完成屏障；mprotect 执行 break-before-make。unmap 在重用页前清除旧翻译。
销毁当前用户根时先切回内核根；共享的内核页表不随用户进程释放。

exec 在独立新根中装载并验证，失败只释放新根。成功才清理线程组其他任务、
切换映像、关闭 CLOEXEC fd、重置信号处置/TLS，再释放旧根。
一个 pthread 退出仅释放自己的任务资源；最后一个任务退出才释放共享进程地址空间。

## 验收与边界

```sh
make posix-test
make mmap-test
make filesystem-test
make linux-memory-test
make exec-test
make pthread-test
make signal-test
make wayland-test
python3 Tests/test_dynamic.py   # 需要图形运行时归档
python3 Tests/test_graphics.py  # 实际 virtio GPU/键鼠与 QMP 截图
python3 Tests/test_cache.py --cycles 2  # 真实 KF6 文件缓存与匿名后备路径
```

posix-test 会重复申请 16 MiB 匿名映射，直至真实页池耗尽，检查 ENOMEM、旧映射内容、
部分分配回滚和清零后的页重用；测试不再假定第二个 16 MiB 请求必然失败。
共享映射测试覆盖 fd 传递后映射、close/munmap 次序、fork 共享与私有数据、封印、
截断 SIGBUS、再增长清零及失败回滚。Wayland 测试使用上游库消费相同接口。
linux-memory 检查稀疏预留、真实按需缺页和普通文件映射；exec 检查上述 BSS 装载、
稀疏 fork 和 sealed-memfd 执行。Docker 的限定配置生命周期已有实际完成记录，
其内存诊断、历史失败和复测边界见 [DOCKER.md](DOCKER.md)。
`mmap` 夹具还在不调用系统调用或主动 yield 的循环中首次访问 16,384 页，要求观察
进程在循环完成前取得 CPU 并发送真实信号，同时核对 TLS、数据、minor fault 和
非自愿切换计数，结束后恢复精确资源基线。它验证定时器抢占与信号交付，不提供
固定响应时限或完整 POSIX/实时调度保证。
具体已通过次数与构建 SHA-256 记录于 TESTING.md 和发布验收结果。

### 文件预分配与内存回归证据

早期 512 MiB 页池开发内核的身份为
`71141fbf87b22254e38f5b055253a64ec02ce974b85041cd933da0b572998c7d`，
其专项通过记录不能作为后来 1 GiB 布局的发布证据。当前交付的构建身份见
[`build-receipt.json`](../build/build-receipt.json)，全部验收结果和证据哈希见
[`release-results.json`](../build/release-results.json)。下表列出交付包中的规范证据。

| 验证 | 必须实际覆盖的行为 | 证据 |
| --- | --- | --- |
| native VFS/VM，两种启动配置 | 普通/桌面布局中的实际页表、根所有权、fork/销毁、FDT 边界、fallocate 分配失败、映射与 tmpfs 配额寿命 | [夹具](../Tests/host_vfs/FallocateTests.swift)、[结果](../build/vfs-host-results.txt) |
| EL0 文件系统，两轮 | mode 0/KEEP_SIZE、偏移与别名/fork、错误不修改状态、truncate 的 blocks、只读挂载和配额回滚；每轮页、堆和任务精确恢复 | [夹具](../User/system/fallocate_checks.h)、[结果](../build/filesystem-results.txt)、[UART](../build/filesystem-uart.log) |
| EL0 mmap，两轮 | 实际 16,875,624 字节共享匿名请求、清零与 fork 可见、部分 unmap/重映射、seals、SIGBUS、真实 OOM 回滚、EL0 缓存指令、内核 RAM 与归档端点隔离 | [夹具](../User/mmap_test.c)、[结果](../build/mmap-results.txt)、[UART](../build/mmap-uart.log) |
| 上游 KF6 缓存，两个模式各两轮 | 真实 KSharedDataCache 文件存储与匿名后备路径的 insert/find、重新打开及独立数据；每次精确恢复页、堆和进程，完整 UART 无意外故障/OOM | [夹具](../User/desktop/cache_probe.cpp)、[结果](../build/cache-results.txt)、[UART](../build/cache-uart.log) |

新布局的永久内核页表占 1027 页；每个专项从本次启动测得基线，再要求精确恢复。
桌面配置另外导入运行时归档与元数据，因此堆基线与普通配置不同。缓存测试依赖匹配
的桌面归档，不能只凭内核 SHA 重建整个用户态环境。以上内存专项也不能替代完整
POSIX 一致性、长期压力或独立的 Plasma 桌面验收。

当前安全前提仍是单核、IRQ 串行化和可信内核实现。尚无 SMP、跨核 TLB 协议、
通用写故障 COW、swap、任意发行版动态 ABI 兼容或完整 VM 标准一致性验证。
