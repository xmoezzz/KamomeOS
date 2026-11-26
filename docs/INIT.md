# PID 1 与服务启动

普通启动由 Swift 内核在 EL0 装载 `/sbin/init`，它的 PID 为 1。
init 是本工程使用真实 musl 编译的独立用户程序；服务启动、回收和管理协议都在用户态。
内核负责提供 fork/exec、等待、信号、会话、终端以及 Unix socket 等机制。
源码为 `User/system/init.c`、`initctl.c`，配置为 `User/system/init.conf`。

## 默认启动关系

1. 内核完成自检，启动 PID 1；PID 1 不占用控制终端。
2. `startup` 单次运行 `/bin/sh /etc/rc`。
3. startup 成功退出，`console` 创建新会话、取得 `/dev/console` 为控制终端，运行上游 BusyBox ash。
4. shell 正常退出或异常终止后，init 回收该子进程并重新启动 console。
5. 非 init 进程退出时，它留下的子进程被内核收养给 PID 1，后者使用 waitpid 回收。

`kamome.rescue=1` 仍然启动内核诊断控制台。rescue 中第一个测试进程即使取得 PID 1，
也不会被误认为系统 init；收养者是内核明确记录的普通启动 init。

## 使用管理命令

```sh
initctl status
initctl reload
initctl start probe
initctl stop probe
initctl restart probe
initctl poweroff
initctl reboot
```

命令通过 `/run/init.sock` 的 AF_UNIX stream 控制连接到 PID 1。
`status` 输出 init 的 PID、已回收子进程和收养进程数量，以及各服务 PID、启动次数、退出状态。
状态包含 `running`、`done`、`stopped`、`failed`、`waiting`、`backoff`、`stopping`、`restarting`。
`status` 中的退出状态是 waitpid 编码；例如被 SIGTERM 终止显示 15。

普通 `exit` 结束本次交互会话，随后 init 重启 console。使用 `initctl poweroff` 进行受控关机。
BusyBox 的 `poweroff -f` 仍直接进入内核关机调用，主要供低层验收和紧急操作使用。

## 配置格式

每行格式是：

```text
名称 模式 依赖 命令及参数
```

示例：

```text
startup    once       -          /bin/sh /etc/rc
console    console    startup    /bin/sh -i
prepare    once       startup    /bin/init-test --once
probe      respawn    prepare    /bin/init-test --service
```

三种模式：

| 模式 | 行为 |
| --- | --- |
| `once` | 启动一次，只有正常以 0 退出才视为完成；失败阻止依赖它的服务启动 |
| `respawn` | 子进程退出后重新启动；快速反复退出采用最高 3.2 秒退避 |
| `console` | 创建会话和控制终端，结束后重启；配置必须恰有一个 console |

依赖字段为 `-` 或一个服务名。`once` 依赖需要成功完成，其他依赖需要当前已运行。
这是启动顺序与启动条件，不提供 systemd `Requires=` 的全部持续生命周期语义，
也没有服务健康检查或 READY 通知。运行中的服务是否停止由显式命令或系统关机决定。

命令由真实 `/bin/sh -c 'exec ...'` 解释，因此参数引号由上游 shell 处理。
服务程序需要保持前台运行；主动双重 fork 会令监督对象和实际工作进程分离。
孤儿仍会被回收，但不会自动识别为原服务的工作进程。

要将控制台改为 Rust shell，先在单次会话运行 `yash3` 即可体验。
持久默认值可在构建前将配置的 console 命令改为 `/bin/yash3 -i`；系统脚本仍用 `/bin/sh`。
当前根文件系统位于 RAM，运行中修改不会跨重启保存。

## 重载和退出

配置先完整解析并检查重复名称、未知依赖和依赖环，成功后才替换服务表。
失败重载保留原服务表与所有存活 PID。
对于仍存活且命令、模式或依赖被修改/删除的服务，重载返回错误；需先停止该服务再重载。
重载保留未变更服务的 PID、启停意图和计数。

显式停止或重启先向原服务进程组发送 SIGTERM，2 秒后向仍存活的组成员发送 SIGKILL。
即使服务主进程先退出，也会继续等待、终止和回收该组留下的子进程；旧组消失后才启动替代服务。
正在运行的 `once` 服务也可以显式重启，主动终止不会被误判成最终失败。
此范围是原进程组；自行创建新会话逃离该组的守护进程需要其他隔离与追踪机制。

关机首先给服务进程组及其他用户进程发送 SIGTERM，等待 2 秒，再发送 SIGKILL，
回收退出子进程并调用真实 reboot/PSCI 关机或重启路径。当前 RAM 文件系统没有磁盘刷写需求。
init 自身不允许自然返回；异常退出会使内核报告 panic，而不是悄悄丢失收养者。

## 当前边界

最多 12 个服务，单服务一个直接依赖，命令最多 383 字节，控制客户端最多 8 个。
所有进程目前使用 root 身份，控制 socket 不是完整多用户授权机制。
尚无 systemd 单元兼容、D-Bus、日志持久化、socket activation、cgroup 资源隔离、
服务用户切换、日志轮转、设备管理和完整依赖图停止/重启传播。

因此，这是已经可运行的基本 init/服务监督器，不是 systemd 的可直接替换实现。
未来移植已有管理器时，可以继续保留当前 PID 1 作为恢复路径。

## 验收

```sh
make init-test
```

`Tests/test_init.py` 在普通 QEMU 启动中验证 PID 1 控制 socket、启动依赖、孤儿收养与回收、
崩溃重启、显式停止/启动、运行中 once 服务重启、忽略 TERM 的 console 重启、
主进程退出后残留子进程的升级终止、循环配置原子拒绝、shell 注销后的终端释放与重启、受控关机。
同一套测试还运行真实 musl 的 getrandom、pselect/ppoll/epoll 临时屏蔽信号测试和 timerfd 程序。
以最终发布包的 `build/init-results.txt` 与 `build/init-uart.log` 为实际运行证据。
