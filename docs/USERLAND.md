# Kamome 0.5 的用户环境：BusyBox ash、Rust Yash 与 musl

默认命令行来自 **BusyBox 1.38.0 的 ash**，用户程序链接 **musl 1.2.5**。
shell 的词法分析、语法解析、展开、管道和命令执行使用上游源码，实际在
AArch64 EL0 运行。它通过系统调用访问 Swift 内核的进程、文件、终端和内存。
原先的内核命令行保留为 rescue 模式。正常启动由 PID 1 `/sbin/init` 管理
`/bin/sh -i`；另提供真正由 Rust 实现的上游 Yash-rs 3.7.0。

这次移植没有引入 Linux 内核；Linux AArch64 ABI 是用户程序和 Swift 内核
之间采用的二进制接口。musl 函数能够编译、链接，并不表示其依赖的所有内核
功能都已实现。完整 POSIX 一致性、完整 Linux 兼容、动态装载和持久化存储
仍不能据此宣称完成。已有线程实现和测试的范围见 `THREADS.md`。

## 上游 Rust shell

`/bin/yash3` 是 **Yash-rs 3.7.0** 的静态 AArch64 可执行程序；`/bin/yash` 是
同一 inode 的硬链接。shell 的解析、展开和执行器使用原始上游 Rust 源码。
它与标准 Rust 库、libunwind 和 musl 链接，在 Kamome 的 EL0 执行；不会把命令
发到宿主系统执行，也没有额外编写一个仿 shell 解析器。

```sh
yash3 --version
yash3 -c 'n=0; for x in 1 2 3 4; do n=$((n+x)); done; echo "$n"'
yash3 -c 'v=$(printf "pear\napple\n" | sort | head -n 1); echo "$v"'
yash3 -i
```

进入交互 Yash 后可以使用 `exit` 返回 ash。`/bin/sh` 继续指向 BusyBox ash，
系统脚本和 init 不依赖切换解释器。Yash 提供 POSIX 方向的 shell 语言和基本
交互模式；本移植没有把 fish 的界面、Nu 的结构化管道或补全系统接入 Yash。
其完整 POSIX 符合程度也受上游实现和本内核实际系统调用语义共同限制。

选择 Yash 的依据是它已有 POSIX 方向的语言、真实的进程/作业实现，以及可用的
静态 musl 构建路径。用户可能记得的其他 Rust shell 包括 Ion、Nushell 和
brush。fish 4 的核心已迁到 Rust，但上游仍保留少量 C 胶接代码，且其语法不以
POSIX shell 兼容为目标；Nushell 也采用不同的命令语言。这些项目并未在本镜像中
安装。相关原始资料列于文末。

这份 Yash ELF 为 2,523,320 字节，入口 `0x100001000`。它有真实 TLS 和只读
unwind 元数据，代码、只读数据、可写数据分开映射；没有动态链接器。
构建使用 `panic=abort`，没有为未实现的系统调用返回伪造成功。
上游源归档及所有 67 个锁定依赖归档保留在 `ThirdParty/distfiles/`，每个归档的
版本、SHA-256 和许可证记录在 `ThirdParty/RUST_SOURCES.json`。

### Rust 运行时需要的内核接口

Yash 的真实系统后端使用 `pselect` 等待文件描述符和信号，musl 将其转为
AArch64 `pselect6`。Rust 标准库为 `HashMap` 初始化随机密钥时会使用
`getrandom(GRND_INSECURE)`；如果此调用返回 `ENOSYS`，它会访问 `/dev/urandom`，
该设备也不存在时会 panic。Kamome 的随机输入来自真实的 virtio-rng 设备，
因此测试 QEMU 启动参数包括：

```sh
-m 2048M -global virtio-mmio.force-legacy=false -device virtio-rng-device
```

普通单核测试通过 QEMU 模拟设备取得随机字节；这里没有使用时钟值或固定种子
冒充密码学随机源。缺少设备时的错误是实际能力缺失，不能把成功链接当作成功运行。

## 可以直接使用的 shell 语言

ash 支持引号、变量、参数展开、命令替换、算术展开、通配符、重定向、管道、
函数、`if`、`case`、`for`、`while`、子 shell、后台命令、`wait` 和 `trap`。
此构建同时启用交互式行编辑、32 条内存历史、补全和作业控制。

例如，在正常启动后的 `/ # ` 提示符下输入：

```sh
greet() { printf 'hello %s\n' "$1"; }
greet Swift

n=0
for x in 1 2 3 4; do n=$((n+x)); done
echo "$n"

printf 'pear\napple\npear\n' | sort | head -n 1
printf 'one\ntwo\n' >/tmp/names
printf 'three\n' >>/tmp/names
last=$(tail -n 1 /tmp/names)
echo "$last"

trap 'echo received-USR1' USR1
kill -USR1 $$
trap - USR1

sleep 10 &
jobs
wait
```

运行 `sleep 60` 后可按 Ctrl-Z 停止前台作业，用 `jobs` 查看、`bg` 后台继续、
`fg` 切回前台，随后 Ctrl-C 中断。shell 的作业控制依赖实际的会话、进程组、
终端前台组、停止/继续信号和 `wait` 状态，没有在内核中重写这些 shell 命令。

`poweroff -f` 使用 BusyBox 的 poweroff applet 直接调用内核 reboot 接口并关机。
`initctl status` 查询本系统 PID 1 的服务状态；`initctl poweroff` 通过服务管理
流程请求关机。此 init 的服务配置和控制协议见工程中的 init 文档与源码，
它没有实现 systemd 的 unit 格式或 D-Bus API。

普通脚本通过 shebang 指定解释器，可以直接执行并传递参数：

```sh
cat >/tmp/hello <<'END'
#!/bin/sh
printf 'script argument: %s\n' "$1"
END
chmod 0755 /tmp/hello
/tmp/hello 'hello world'
```

内核解析 `#!` 并装载指定解释器，传递可选解释器参数、脚本路径和原有参数。
例如 `#!/bin/false` 必须运行 false；不会把所有可执行文本都交给 ash。

## 提供的上游命令

`/bin/busybox` 是单个多调用程序。安装时为每个名字建立指向同一 inode 的硬链接，
不会为每条命令复制一份 250 KiB 左右的镜像。下表是这个构建的 40 个 applet；
shell 自身另有 `cd`、`export`、`read`、`trap`、`jobs`、`bg`、`fg` 等内建命令。

| 类别 | applet |
| --- | --- |
| Shell 与条件 | `sh`、`ash`、`test`、`[`、`[[`、`true`、`false` |
| 输出与文本 | `echo`、`printf`、`cat`、`head`、`tail`、`wc`、`cut`、`tr`、`sort`、`grep`、`egrep`、`fgrep`、`sed` |
| 文件与路径 | `ls`、`pwd`、`mkdir`、`rmdir`、`rm`、`cp`、`chmod`、`mv`、`touch`、`find`、`dirname`、`basename` |
| 环境与进程 | `env`、`uname`、`date`、`sleep`、`kill` |
| 关机 | `halt`、`poweroff`、`reboot` |

这是明确选择的 BusyBox 配置。部分 applet 的可选扩展没有启用，不能将普通
GNU 工具的全部选项当作本构建的能力。`busybox --help` 显示实际版本和 applet
列表；构建生成的 `build/upstream/applets.txt` 与安装 getter 使用同一份名单。

## 真正的 libc 与装载方式

用户程序使用 musl 的启动代码、TLS、errno、malloc、FILE 流、目录流、字符串、
格式化 I/O、信号包装和 fork 包装。旧的 `User/libposix.c` 仍服务于独立的内核
ABI 回归程序；BusyBox 和 `/bin/libc-test` 使用上游 musl。

| 项目 | 实现方式 |
| --- | --- |
| ELF | 静态 AArch64 `ET_EXEC`；无解释器和动态链接器 |
| 地址 | ELF 头位于 `0x100000000`；程序头表位于 `0x100000040`；代码位于下一页之后 |
| 权限 | ELF 头、代码、只读数据、可写数据分别为 R、RX、R、RW；装载段不共享权限冲突的页 |
| 辅助向量 | 提供 PHDR/PHENT/PHNUM、PAGESZ、ENTRY、身份和安全状态等 musl 初始化需要的信息 |
| TLS | musl 自己初始化线程控制块和 TPIDR_EL0；内核在切换时保存、fork 时继承、exec 时重置 |
| 静态 TLS 数据 | `/bin/libc-test` 含实际 `PT_TLS` 和已初始化 `_Thread_local` 对象，验证 musl 从装载映像复制 TLS 初值 |
| fork | musl 使用 Linux AArch64 `clone(SIGCHLD, 0)`，子进程内存独立 |
| vfork | ash 的外部命令路径实际调用 `clone(CLONE_VM|CLONE_VFORK|SIGCHLD, 0)`；父进程等待子进程 exec/退出 |
| 终端 | musl termios 包装访问 UART；编辑器使用非规范输入、VMIN=1、VTIME=0、poll 和单字节 read |

静态 musl 的共用 AArch64 入口代码引用弱 `_DYNAMIC`。在 4 GiB 以上，零地址
超出该处 ADRP 指令的负方向范围，因此链接脚本提供一个空 DT_NULL 表作为
地址锚点。没有修改 musl 启动源码，也没有加入 `PT_DYNAMIC` 或动态加载能力。

## 从固定源码重建

完整的 BusyBox、musl 和 compiler-rt 原始源码压缩包，以及 AArch64 Linux
UAPI 头文件包，都随工程放在 `ThirdParty/distfiles/`。`ThirdParty/SOURCES.json`
记录来源、版本和 SHA-256，许可证保存在 `ThirdParty/licenses/`，上游每个文件
的声明也保留在原压缩包内。源码和许可证不受本工程原有代码许可证的替代。

```sh
python3 User/upstream/bootstrap_rust.py

CLANG=/path/to/clang \
LD_LLD=/path/to/ld.lld \
RUST_PREFIX=/path/to/rust-1.100.0 \
    bash scripts/build_userland.sh
```

该流程离线核验输入，编译 musl 和所需 compiler-rt builtins，依据
`User/upstream/busybox.options` 生成 BusyBox 配置，再交叉编译并打包 ELF。
使用 Cortex-A53 指令集、关闭 outline atomics，并固定 SOURCE_DATE_EPOCH 和
UTC 构建时区，让 BusyBox 的版本横幅不依赖宿主构建时间或时区。
clang 同目录需要 llvm-ar、llvm-ranlib、llvm-objcopy；也可以通过对应环境变量
覆盖路径。`USERLAND_JOBS` 控制并行编译数量，默认 4。

Rust 交叉工具链固定为 **1.100.0**，包含 x86_64 Linux 的 rustc/cargo/标准库
及 AArch64 Linux musl 标准库。`bootstrap_rust.py` 从
`ThirdParty/RUST_TOOLCHAIN.json` 中的官方版本地址下载四个工具链组件，逐一验证
SHA-256，再安装到项目相邻的 `toolchains/rust-1.100.0/`。下载仅发生在显式运行
该引导脚本时；已经有对应编译器时可直接设置 `RUST_PREFIX`，也可分别覆盖
`RUSTC` 和 `CARGO`。编译器自身无需打包进可启动镜像。

正常用户环境构建时不访问网络。`prepare_rust.py` 验证每个 `.crate` 归档和
解出的原始源码，建立 Cargo directory source；Cargo 使用 `--locked --offline`
和上游 `Cargo.lock`。工具链自带的 Rust 标准库及 LLVM libunwind 参与静态链接，
其对应源归档 `rust-src-1.100.0.tar.xz` 也随工程保存；本脚本不重新编译 Rust
编译器或标准库。只有用于 Kamome 用户地址布局的构建/链接文件属于本移植。
Rust 链接器保留 `.eh_frame`、`.eh_frame_hdr` 和 `PT_GNU_EH_FRAME`，BusyBox 的
原有链接布局保持一致。链接脚本或 musl 静态库变化会使最终 Rust 包重新链接。

主要输出：

- `build/upstream/busybox.elf`：真正的上游 BusyBox，多调用入口。
- `build/upstream/libc-test.elf`：使用真实 musl 的功能验收程序。
- `build/upstream/pthread-test.elf`：真实 musl 多线程和线程同步验收程序。
- `build/upstream/yash3.elf`：上游 Yash-rs 3.7.0，静态 Rust/musl shell。
- `build/upstream/manifest.json`：版本、applet 名单、ELF 大小、入口及 SHA-256。
- `build/upstream-images.o`、`build/upstream-blobs.o`：供内核链接和安装使用。
- `User/upstream/images.h`：镜像和 applet 名字 getter。

构建检查 ELF 类型、架构、文件边界、入口可执行性、PHDR 映射、W^X、装载页
不重叠以及无动态解释器。头文件包只提取文本声明，不执行 APK 中的脚本。

## 自动化验收

```sh
python3 Tests/test_shell.py --log build/shell-uart.log
python3 Tests/test_shell.py --stress --log build/shell-stress-uart.log
python3 Tests/test_rust_shell.py --log build/rust-shell-uart.log
```

测试启动完整 AArch64 QEMU，连接真实模拟 UART，并向上游 ash 发送命令。
宿主 Python 不解析 shell 语言，也不模拟这些程序的系统调用。

`/bin/libc-test` 检查辅助向量、初始化 TLS、calloc/realloc/free、errno、浮点
格式化、FILE 和 DIR 流、musl fork 后的 TLS 隔离、sigaction、屏蔽、pending
及解除屏蔽后的递送。终端测试确认子进程调用 TIOCNOTTY 只解除自身的控制终端
关系，父进程仍能访问原控制终端；后台进程修改 termios 时先由 SIGTTOU 停止，
成为前台并继续后才完成修改，最后恢复原前台组和终端设置。

shell 测试检查实际行编辑中的光标移动、删除、历史召回和 Ctrl-C 取消未完成
输入，也检查引号、函数、控制流、展开、外部管道、重定向、文件工具、quoted
here-document、read 内建命令、环境传递、退出状态、trap 和后台等待。后台
等待以 `sleep 1` 正常退出后 `wait` 成功作为条件，测试不会以无条件 echo
掩盖子进程失败。Ctrl-Z/jobs/bg/fg/Ctrl-C 检查完整的前台作业状态变化。
脚本检查还使用 `#!/bin/false` 区分真正的解释器选择和 shell 的 ENOEXEC 回退，
并检查 `#!/bin/sh -e` 的可选参数与包含空格的脚本参数。

默认测试还循环执行 12 次真正的 `sh -c true`；压力模式执行 48 次，检查
fork/vfork/exec/wait 后进程槽是否可重复使用。最后通过真正的
`poweroff -f` 关机。成功标志为 `ALL UPSTREAM SHELL TESTS PASSED`，完整 UART
日志保留所有真实交互和可能的错误，不能用一次成功编译替代这些运行证据。

Rust shell 测试执行真正的 `/bin/yash3`，检查版本、别名、引号、函数、控制流、
管道、命令替换、重定向、通配符、here-document、trap、后台等待与重复子进程
回收，然后进入交互 Yash，通过模拟 UART 的 Ctrl-Z/Ctrl-C 检查前台作业控制，
最后 `exit` 回到原来的 ash。通过标志为 `ALL RUST SHELL TESTS PASSED`。
这些测试覆盖具体功能，不能代替完整 POSIX conformance suite。

本次交付的 0.5 镜像已经通过上述完整 Rust shell 验收，实际 UART 记录保存在
`build/rust-shell-uart.log`，结果为 `ALL RUST SHELL TESTS PASSED`。测试还验证了
两个由真实上游代码暴露的兼容性修正：不支持的有效 `O_TMPFILE` 请求返回
`EOPNOTSUPP` 后，tempfile 库正常使用创建再 unlink 的路径；零超时 `pselect`
临时解除屏蔽时，已 pending 的信号能触发处理器并恢复原来的 mask。

## 当前系统边界

shell 上游能力与内核能力需要分别理解。这个版本仍采用单核、有限进程/文件
描述符/物理页池和易失 RAM 文件系统，没有完整 Linux 用户环境。当前未提供
完整网络协议栈、动态库、持久化磁盘、完整用户/权限模型和所有 POSIX 运行语义。
单个 applet 若触及尚未支持的内核接口，仍会得到实际错误。

例如本版 `getrusage` 尚未实现，Yash 的 `times` 内建命令会报告
`Function not implemented (os error 38)` 并失败。它不会给出伪造的 CPU 时间。

原来的内核调试命令需要以 `-append kamome.rescue=1` 启动 rescue 模式使用；
它们不是 ash 的扩展语法，也不会改变上游 shell 对正常命令的解释。

## 上游来源

- [BusyBox 官方下载](https://www.busybox.net/downloads/)
- [musl 官方发布地址](https://musl.libc.org/releases/)
- [musl 1.2.5 的 Alpine 官方镜像](https://distfiles.alpinelinux.org/distfiles/v3.21/musl-1.2.5.tar.gz)
- [LLVM compiler-rt 18.1.8 官方发布](https://github.com/llvm/llvm-project/releases/tag/llvmorg-18.1.8)
- [Yash-rs 上游源码](https://github.com/magicant/yash-rs)
- [Yash-rs 的 POSIX 范围说明](https://magicant.github.io/yash-rs/posix.html)
- [Yash-cli 3.7.0 的 crates.io 元数据](https://crates.io/api/v1/crates/yash-cli/3.7.0)
- [Rust 1.100.0 官方分发清单](https://static.rust-lang.org/dist/channel-rust-1.100.0.toml)
- [fish 官方发布说明](https://fishshell.com/docs/current/relnotes.html)
- [Nushell 语言与 POSIX shell 的区别](https://www.nushell.sh/book/thinking_in_nu.html)
- [Ion 上游源码](https://github.com/redox-os/ion)
- [brush 上游源码](https://github.com/reubeno/brush)
- [s6 上游依赖与介绍](https://www.skarnet.org/software/s6/)
- [Dinit 上游构建与平台说明](https://github.com/davmac314/dinit/blob/master/BUILD)
- [Alpine AArch64 Linux headers 包](https://dl-cdn.alpinelinux.org/alpine/v3.21/main/aarch64/linux-headers-6.6-r1.apk)
