# 完整 POSIX、图形桌面与容器的验收边界

本工程持续保留自有 Embedded Swift 内核。QEMU 提供硬件仿真，用户程序在 EL0
通过 SVC 进入 Swift 系统调用实现。没有 Linux 客体内核，也没有将 guest syscall
转发给宿主操作系统的兼容服务器。

0.5 已运行上游 shell、musl pthread、动态 musl/共享库、真实 Qt 键鼠窗口、
D-Bus session bus、Wayland 库测试、实际 Qt Wayland 合成器与客户端、
KWin/Plasma 6.3.6 单输出软件会话，以及限定配置下的真实 Docker 栈。
这些结果分别证明其已测试行为，不能据此推导完整 POSIX 一致性、通用完整桌面或通用
Docker 兼容。具体测试是否通过，以对应内核的结果文件和 UART 记录为准；
已验证发布还必须满足 [TESTING.md](TESTING.md) 和当前发布测试注册表中的全部门槛，
包括正常 PID 1 启动内嵌 Docker 脚本的独立路径。图形专项见 [DESKTOP.md](DESKTOP.md)。

## 用户目标和完成条件

| 目标 | 本版本可验证部分 | 仍未达到的完成条件 |
| --- | --- | --- |
| 已有 Rust shell | 上游 Yash-rs 3.7.0，真实管道、外部程序、trap、作业控制 | fish/Nushell 未移植；Yash 基本交互模式不等于完整现代终端编辑体验 |
| POSIX 运行环境 | 真实 musl、线程和进程、文件、目录、管道、TTY、信号、等待、有限的时钟与 IPC | 大量接口和边界仍缺失，未执行完整标准一致性套件，也未认证 |
| init 与服务管理 | 真实 PID 1、启动依赖、监督重启、孤儿回收、控制 socket、受控关机；独立上游 D-Bus session daemon 已验收 | systemd/s6/dinit 尚未移植，无 systemd unit/API、完整服务 cgroup 管理或设备/登录管理 |
| 图形程序 | 上游 Qt 6.8.3 Widgets 通过真实 framebuffer/evdev 显示、接收键鼠并正常退出 | 尚无 DRM/KMS、GPU 加速、多屏和热插拔；其他应用及完整桌面服务仍需验收，见 DESKTOP.md |
| Wayland 组件 | 上游 libwayland 核心库、Qt 合成器和 KWin 窗口输入专项；另有 Plasma 桌面/面板、鼠标打开、Escape 关闭启动器及完整清理专项 | 已测范围为单输出软件路径；系统设置、图形菜单关机、任意应用启动及通用完整桌面仍需验收 |
| Docker | 官方 Docker 29.10.1、containerd 2.4.2、runc 1.5.3 已在 Swift 内核完成离线导入、隔离容器、退出码和 exec/logs/stop/start/remove 核心生命周期；见 [DOCKER.md](DOCKER.md) | 仅验收 VFS、静态 BusyBox、network none、devices cgroup v1、cap-drop ALL 和 seccomp=unconfined；任意镜像、默认安全/网络配置、持久化和长期可靠性尚未完成 |

## 为什么 POSIX 完成仍不能直接运行 Docker/systemd

POSIX 定义应用程序可观察的接口和行为；选择 Linux AArch64 系统调用编号，
只是选择了一个用户态 ABI，并不会自动获得 Linux 特有的内核对象和文件路径。
OCI Linux 配置明确使用 namespaces、cgroups、capabilities、LSM 和文件系统隔离，
并建议在容器文件系统中提供 `/proc`、`/sys`、`/dev/pts`、`/dev/shm` 等相应视图。[1]

因此不能通过给 `uname` 换成 Linux、让未知调用直接返回 0、伪造 `/proc` 文本或
仅运行 Docker 客户端来宣称容器支持。`docker --version` 也不是 Docker Engine 验收。
本工程未知或不支持的接口继续返回错误。

## 通用用户环境的下一批内核工作

下表列出已有基础之上的缺口，不是可以直接启用的功能开关。

| 领域 | 必须补齐的实际行为 | 应有验收 |
| --- | --- | --- |
| 可执行文件与库 | 已有静态/动态 ELF、真实 musl 解释器、共享库、dlopen、动态 TLS 和按需 BSS；仍需扩展真实目标程序覆盖 | 已通过动态测试和 Qt/D-Bus；后续程序逐个验证所需 ABI，错误 ELF 原子失败 |
| 文件系统 | 已有挂载树、符号链接、FIFO、基本锁和 DAC；仍需持久块设备、磁盘恢复、扩展属性和完整锁语义 | 重启保留数据、路径/重命名/打开文件寿命、磁盘错误及恢复 |
| 进程和权限 | 已有 UID/GID/附加组、capability 和基本用量；仍需完整 user namespace、更多资源控制、robust futex 和调度策略 | 多用户访问隔离、线程异常退出、资源回收、标准测试 |
| 终端和会话 | 已有独立 devpts/PTY 及窗口大小；仍需 PTY 控制终端、前台进程组、完整 termios 和登录管理 | 真实终端模拟器、会话关闭与作业控制回归 |
| 网络 | 已有本地 socket、IPv4 loopback 和有限 route-netlink；仍需外部 NIC、完整 IP/TCP/UDP、IPv6、路由和名称解析 | 真实外部客户端/服务端、丢包/断连、并发 socket 与长期运行 |
| 设备与图形 | 已有 virtio-gpu 2D scanout、fbdev、evdev、Qt 软件绘制及 KWin/Plasma 单输出会话；仍需 DRM/KMS/GPU 加速及设备管理 | 已测真实窗口输入、桌面/面板、启动器开关与清理；后续验证更多应用、多窗口、焦点和显示恢复 |
| 系统文件接口 | 已有真实进程/线程 procfs、namespace fd、设备视图和节点；仍需 inotify/signalfd/pidfd 及更多系统状态接口 | 上游程序查询真实状态并订阅实际状态变化 |
| 平台 | SMP、真实硬件适配、I/O 错误、长期压力及隔离审计 | 多核竞争、连续重启、内存耗尽、坏输入与故障隔离 |

完整 POSIX 的确认需要逐项记录标准要求、可选功能、实现范围和一致性测试结果；
不能用实现了多少 syscall 或通过多少自编测试替代这一过程。
本版本尚未完成这个标准级验收。

## Wayland 的验收应分三层

1. **协议与共享缓冲区。** 用真实上游 libwayland 在两个 guest 进程间交互，
   包括 Unix stream、SCM_RIGHTS 文件描述符传递、共享映射、事件等待和缓冲区寿命。
   Wayland 官方协议把 fd 参数放在 Unix socket 的 ancillary data 中，并规定传递顺序。[2]
2. **真实合成器。** 编译并运行上游 Weston 或其他合成器。首先可以选择 headless +
   Pixman，验证 surface、xdg-shell、输出、回调和进程清理；仍需补齐它的具体依赖。
   Weston 官方提供 headless 后端和软件 Pixman 渲染器，因此这一阶段可先于 GPU 驱动进行。[3]
3. **可使用的桌面。** 接通输出与键鼠，运行终端和应用，完成多窗口、焦点、剪贴板、
   输入法和应用启动等体验，再测试崩溃恢复、权限和资源消耗。

当前固定 framebuffer 与键鼠已经由实际 Qt Widgets 程序验证；实际 Qt Wayland
合成器和客户端也已通过显示、输入、完整进程回收与关机专项。KWin 窗口输入和
Plasma 桌面/面板、启动器开关另有独立会话门槛，具体范围与证据见
[DESKTOP.md](DESKTOP.md)。窄字段 `kwin_plasma` 表示这条单输出软件路线，
通用完整桌面字段 `wayland_desktop` 仍为 false；没有外推未测桌面服务。

本版本的 Wayland 测试程序是协议验收服务端，不是成熟桌面合成器；即使其共享像素测试
通过，也不能称作 Weston、wlroots 或完整桌面已经可用。

## systemd 与替代 init

当前 PID 1 有独立进程和实际监督行为，足以启动本版本的用户环境。上游 D-Bus
session daemon 已实际运行并验证认证和方法调用；它不提供 systemd 的服务接口。
PID 1 没有实现 systemd 单元文件、服务管理 D-Bus API、cgroup 服务隔离、
journald、udev、logind 等组件。
把 `/sbin/init` 改名为 systemd 不会产生这些行为。

上游 systemd 的当前 README 要求具体 Linux 内核能力，列举 cgroup、namespace、
pidfd、mount、procfs 等接口；其 musl 构建还要求 musl 至少 1.2.6，而本工程当前为 1.2.5。[4]
这些是额外移植与兼容性要求。它们不会因为运行了 POSIX shell 就自动满足。

s6 和 Dinit 是其他已有服务管理器的候选。s6 要求 POSIX 系统和 skalibs；Dinit 面向
多个 Unix 平台。[5][6] 它们仍需要实际移植、构建、启动和行为测试；本版本没有声称已完成。

## Docker 的必要里程碑

下面是更广的通用使用目标。当前通过记录覆盖离线 VFS 配置的核心生命周期；
网络、持久化、全部控制器、user namespace 和默认 seccomp 尚未由该测试覆盖。

| 阶段 | 真正需要发生的事情 | 验收例子 |
| --- | --- | --- |
| Linux 用户 ABI | Go/Rust/C 运行时在本内核正确启动、并发、执行程序、观察进程与文件状态 | 原始上游程序真实执行，而不是仅能链接 |
| 隔离和权限 | mount/PID/network/IPC/UTS/user namespace、能力检查、根目录隔离和适用的 seccomp/其他隔离机制 | 容器内外 PID、文件、网络和身份确实分离；越权操作失败 |
| 资源与系统视图 | cgroup 控制及统计、procfs/sysfs/devpts、所需控制文件与 fd 接口 | 限制确实生效；容器退出后相关对象被清理 |
| 镜像与网络 | 可持久存储、镜像解包、可用的存储驱动、网络、DNS、转发和端口映射 | 镜像下载/导入、重启后保留、容器访问网络和映射端口 |
| Engine 栈 | dockerd + containerd + OCI runtime 在 Kamome 内核上实际工作 | `docker run --rm hello-world`，随后网络、volume、资源限制、exec/stop/restart 等测试 |

Docker 官方安装文档的最终检查是运行真实镜像；Linux Engine 的发行和前置条件都以
Linux 内核能力为基础。[7] 默认 bridge 网络还依赖相应防火墙/转发行为，当前官方文档
描述 iptables 和 nftables 后端。[8] 简单禁用隔离或网络相关步骤不能替代完整支持。

当前实际记录已通过上游二进制启动、Engine API、离线镜像导入、PID 1/根目录/UTS
隔离、退出码 37、后台服务以及两次 exec、日志、停止/启动和强制删除，共 11 个阶段。
执行环境是 Swift 内核上的 AArch64 EL0；对应报告和精确镜像身份见
[DOCKER.md](DOCKER.md)。早期只完成这些功能阶段的运行仍有 runc 辅助进程故障，
不满足加强后的完整 UART 无意外故障/OOM 门槛。修复 `AT_RANDOM` 短熵读取后的
新内核已经通过全部 11 个阶段和完整 UART 检查；旧失败记录仍单独保存。
这个限定结果不代表上表的网络、持久化、完整安全模型和长期
可靠性已经完成，也不代替与交付映像匹配的全部发布验收。

## 来源

读取日期：2026-11-25；上游 main 分支和在线文档会继续变化。

1. [OCI Runtime Specification — Linux configuration](https://github.com/opencontainers/runtime-spec/blob/main/config-linux.md)
2. [Wayland protocol and wire format](https://wayland.pages.freedesktop.org/wayland.freedesktop.org/docs/book/Protocol.html)
3. [Weston — Running Weston](https://wayland.pages.freedesktop.org/weston/toc/running-weston.html)
4. [systemd — README requirements](https://github.com/systemd/systemd/blob/main/README)
5. [s6](https://www.skarnet.org/software/s6/)
6. [Dinit build/platform requirements](https://github.com/davmac314/dinit/blob/master/BUILD)
7. [Docker Engine installation from binaries](https://docs.docker.com/engine/install/binaries/)
8. [Docker packet filtering and firewalls](https://docs.docker.com/engine/network/packet-filtering-firewalls/)
9. [POSIX.1-2024 / Issue 8](https://pubs.opengroup.org/onlinepubs/9799919799/)
