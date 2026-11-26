# Kamome 图形运行时：已验证范围与运行方式

Kamome 已在自己的 Swift 内核上运行真实的 **Qt 6.8.3 Widgets 图形程序**。
程序由正常 PID 1 管理的 ash 启动，使用上游动态 musl 和 Qt 共享库，通过
virtio-gpu 显示窗口，通过 virtio-input/evdev 接收键盘文本与鼠标点击，最后返回
状态 0 并由 PID 1 完成关机。原生 **Qt Wayland 合成器＋真实客户端** 也已通过
显示、键鼠、子进程回收及关机验收。**KWin 6.3.6 的 Breeze 装饰窗口、真实键鼠、
会话退出和完整进程回收也已通过独立验收。Plasma 6.3.6 的单输出软件会话已通过
真实桌面/面板、启动器开关、会话清理与 PID 1 关机专项。**

## 已经实际验证的组成部分

| 组成部分 | 实际行为与验收入口 |
| --- | --- |
| 动态用户态 | 主 ELF 的 PT_INTERP、真实 musl 解释器、DT_NEEDED、dlopen/dlsym、构造函数、已有/新线程动态 TLS、fork/vfork/exec；[test_dynamic.py](../Tests/test_dynamic.py) |
| framebuffer | virtio-gpu 2D、1024×768 XRGB8888、共享像素 mmap、关闭 fd 后的寿命、fork 共享与权限检查；[graphics_test.c](../User/system/graphics_test.c) |
| 实际屏幕 | QMP 从 GPU scanout 截图；[test_graphics.py](../Tests/test_graphics.py) 逐一核对全部 786,432 个像素与 EL0 写入的颜色 |
| 键盘和鼠标 | 实际 virtio 事件、evdev 能力/状态 ioctl、poll/epoll、独立 open 的事件分发、dup 共享游标、独占抓取及最后关闭时释放 |
| Qt | 上游 Qt 6.8.3 LinuxFB 软件绘制、字体、输入框、按钮；实际键入 kamome 并点击按钮，再验证程序退出与 PID 1 关机；[test_desktop.py](../Tests/test_desktop.py) |
| Qt Wayland | 实际 Qt Wayland Compositor、wl_shm、xdg-shell 和输入 seat；同一真实 Qt 应用经 Wayland 显示并接收键鼠，退出后核对各 PID 消失；`test_desktop.py --session wayland` |
| KWin | 真实 KWin 6.3.6 嵌套 Wayland、Breeze 装饰、QPainter；正常按下/松开完成 Qt 按钮点击，Qt、KWin、合成器及 D-Bus 退出状态均为 0，实际 PID 均被回收；`test_desktop.py --session kwin` |
| Plasma | 上游 plasmashell 6.3.6、真实桌面/面板对象、实际 GPU 画面与鼠标打开、Escape 关闭启动器；停止会话后完整 PID 集合恢复，已启动的 ActivityManager/KDED 正常退出；[test_plasma.py](../Tests/test_plasma.py) |
| D-Bus | 上游 1.16.2 session daemon 与 dbus-send、EXTERNAL 认证、拒绝伪造/匿名身份、真实 Unix UID/PID、方法返回与错误、两次启动/停止及新 bus ID；[test_dbus.py](../Tests/test_dbus.py) |

动态与基础图形专项分别通过两轮，并核对每轮后页池、内核堆、进程恢复到精确基线。
Qt 和 D-Bus 专项从正常 PID 1 启动，检查真实程序结果、等待退出、正常关机及完整
UART 中的意外 USER FAULT/OOM/PANIC。它们不声称已经验收完整桌面服务或长期运行。

运行关系是：Qt/动态 musl 在 AArch64 EL0 发起系统调用，Swift 内核维护映射、文件、
进程、输入队列和 virtio DMA。QEMU 只模拟机器。测试中的 QMP 截图读取实际 scanout，
QMP 输入进入真实模拟键鼠；没有宿主 Qt 或 Linux 客体代执行应用。

## KDE 集成结构与独立验收

内核提供 framebuffer、evdev、Unix socket、文件描述符传递、映射、线程和进程。
[native_compositor.cpp](../User/desktop/native_compositor.cpp) 与
[NativeCompositor.qml](../User/desktop/NativeCompositor.qml) 使用真实 Qt Wayland
Compositor，把客户端缓冲区以软件方式呈现到 LinuxFB。KWin 作为外层合成器的
Wayland 客户端运行，并向内层应用提供自己的窗口管理和 Wayland socket；
Plasma 连接 KWin，提供实际面板、启动器和壁纸。

这条路径采用固定 1024×768 输出、Qt 软件场景图和 KWin QPainter。KWin 和 Plasma
是锁定的上游 6.3.6 程序；Breeze 装饰、Xcursor 和当前分辨率的明暗壁纸来自同版本
原始资源。Qt 库为 6.8.3。这不是 DRM/KMS 或 GPU 加速路径，也没有 Xwayland、
SDDM、logind 或完整 systemd 会话。

运行时保留 ICU 76.1 的完整时区资源，以及由原版 shared-mime-info 2.4
生成的完整 MIME 缓存和逐类型 XML。Qt 的原始 XML 回退与 KService 的服务索引
读取不同文件；生成工具、输入和输出身份见 [ThirdParty/mime](../ThirdParty/mime/README.md)。
KDE 归档用 `/etc/localtime -> /usr/share/zoneinfo/Etc/UTC` 配置默认 UTC，
目标是锁定 tzdata 包中的原始文件。启动脚本不设置或覆盖 `TZ`；用户显式设置的
时区环境仍由上游库处理。Qt 6.8.3 的 Unix 时区实现先读取 `TZ`，未指定时再解析
`/etc/localtime`，见[固定版本源码](https://raw.githubusercontent.com/qt/qtbase/v6.8.3/src/corelib/time/qtimezoneprivate_tz.cpp)。
既有 timezone 专项要求在 `TZ` 未设置时，真实系统时区 ID 和对象均为有效的
`Etc/UTC`，当前本地时间、系统时区转换及 epoch 转换有效且 UTC 偏移为零；
原来的 ICU `Asia/Tokyo` 英文名称查询继续独立检查。
实际 libpulse 客户端另有未连接服务的创建、内存回退、事件分发和释放回归，
这些检查不表示提供了声音设备或音频服务器。

KWayland 的输入兼容修复单独保留源码和补丁。Qt 外层 seat 使用旧的 v4 协议，
不发送 v5 才引入的 pointer frame；内层 Qt 客户端会等待其较新协议的 frame。
修复使 KWayland 在接收真实旧协议输入后发出内部事件边界，由 KWin 向支持它的
内层客户端发送合法 frame。新版协议仍使用原有分组。诊断中的“额外移动鼠标后
才触发点击”不是验收办法；正式测试要求普通按下、松开即完成点击。

三个集成入口由 [start-kde.sh](../User/desktop/start-kde.sh) 管理：

| 入口 | 实际进程与测试 |
| --- | --- |
| `--compositor-test` | Qt 原生合成器与真实 Qt 客户端；已通过完整专项 |
| `--kwin-test` | 原生合成器、私有 D-Bus、KWin 和真实 Qt 客户端；已通过真实键鼠、各进程退出状态、回收与关机专项 |
| `--plasma` | 原生合成器、私有 D-Bus、KWin 与 plasmashell；已通过真实桌面/面板、鼠标打开、Escape 关闭启动器、完整进程清理与关机专项 |

会话保留 `/tmp/kamome-kde-<wrapper-pid>` 下的实际 PID、日志、bus 地址和退出状态。
KWin 测试从实际 GPU 图像定位控件，避免把 Wayland 客户端坐标误当成含服务端标题栏
的全局屏幕坐标。Plasma 验收通过真实 D-Bus 所有者、`/proc/<pid>/exe`、版本、
桌面对象和 KWin 窗口几何核对运行身份；启动器必须由真实鼠标点击打开，并用 Escape 关闭，
GPU 截图先确认桌面区域已完成绘制，再检查局部启动器变化，关闭后必须恢复。
最终完整 UART 也会拒绝实际桌面 KIO worker 创建失败。180 秒 readiness deadline
保持有界，任何阶段的意外 USER FAULT/OOM/PANIC 都使整轮失败。

完整 KDE 归档的构建和专项入口是：

```sh
CLANG=/absolute/path/to/clang make kde-build
make compositor-test
make kwin-test
make plasma-test
```

只有对应测试通过并关联当前内核与运行时哈希，才能把该会话记为已验收。
KWayland 使用原始发布源码加可审查补丁重新构建；所需编译工具和输入按构建清单校验。

## 使用已有内核和运行时归档

需要 `build/kernel.elf` 和 `build/desktop/runtime.kar`，以及带 virtio GPU 和所选
显示后端的 `qemu-system-aarch64`。在宿主工程目录运行：

```sh
QEMU=/path/to/qemu-system-aarch64 bash scripts/run_desktop.sh
```

[run_desktop.sh](../scripts/run_desktop.sh) 默认使用 3072 MiB RAM、**4 个 vCPU**、GICv2、
virtio-rng、virtio-gpu、virtio 键盘和相对鼠标。Apple Silicon macOS 上 `auto` 会优先使用
HVF + Cocoa；其他环境默认使用多线程 TCG。`KAMOME_CPUS=1..4`、
`KAMOME_ACCEL=auto|hvf|tcg`、`KAMOME_DISPLAY=...` 可覆盖这些选择。
With the KDE archive, the launcher asks PID 1 to start Plasma when the startup
service completes. Use `initctl status` to inspect the `desktop` service and
`initctl poweroff` to shut down. The session log is
`/tmp/kamome-plasma-session.log`. `make plasma-autostart-test` checks the actual
launcher, PID 1 ownership and rendered desktop under QEMU.

### Shut down from Plasma

Open the application launcher at the bottom left, select **Shut Down**, then
select **Shut Down Now** in the native KDE confirmation screen. The guest
power service forwards the request to Kamome PID 1. KDE also powers off when
its default 30-second countdown finishes. Click **Cancel** or press Escape to
return to the desktop. QEMU exits after the guest powers off. Files stored
only in guest RAM are discarded.

![KDE Plasma shutdown confirmation on KamomeOS in QEMU](images/kamomeos-shutdown.png)

Run `make desktop-power` to install the integration into an existing KDE
archive. `make desktop-power-test` verifies cancellation and confirmed
shutdown through the actual GUI under QEMU.

### Fast desktop resume

Run `bash scripts/run_desktop.sh --prepare-resume` to boot a fresh KDE guest,
save its QEMU state once Plasma is drawn, and verify that the guest resumes.
The local checkpoint under `build/desktop/resume/` uses about 1.7 GiB on the
verified Apple Silicon configuration. The regular desktop launcher selects a
matching checkpoint by QEMU, kernel, archive, accelerator and vCPU profile.
After one of those inputs changes, the launcher starts a fresh guest and a new
checkpoint can be prepared. Use `--cold` to explicitly start a fresh guest, or
`--resume` to require a matching checkpoint. Press Enter in the serial console
after restoring to redraw its prompt. A checkpoint always restores the clean
desktop that was prepared, and shutdown does not save the later session.

### Desktop tools

Open the Plasma launcher and search for **Kamome Files**, **Kamome Editor**,
or **Kamome Player**.

- **Files** browses guest directories and opens selected files in the editor
  or player. Enter a guest path in the address field to go directly to a folder.
- **Editor** opens and saves UTF-8 plain text. Use Ctrl+O to open a file and
  Ctrl+S to save it. Files in writable guest directories are stored in RAM.
- **Player** decodes local video in software using FFmpeg. Select **Play
  Sample** to play the included H.264 MP4 clip at
  `/share/kamome/media/sample.mp4`, or **Open Video** to choose a guest file.
  Audio output requires a guest audio driver.

Run `make desktop-tools` to cross-build and install the tools into an
existing KDE runtime archive. The build uses ELF-capable Clang and LLD plus
host FFmpeg with the x264 encoder for the sample. Set `CLANG` or `FFMPEG` to
override those binaries. After updating the kernel or the archive, run
`bash scripts/run_desktop.sh --prepare-resume` to refresh the fast startup
checkpoint.

Run `make desktop-tools-test` to verify the Plasma menu launch, changing
video frames, pause and resume, and the editor's saved bytes under QEMU.

For a shell-managed session, add `--manual` to the host launcher and run
the following from the guest console:

```sh
/share/kamome/start-kde.sh --plasma >/tmp/kamome-plasma.log 2>&1 &
desktop_pid=$!
```

由同一个 shell 请求结束整个会话，等待真实退出，再关机：

```sh
kill -TERM "$desktop_pid"; wait "$desktop_pid"
initctl poweroff
```

交互式 ash 会在显示下一次提示符时回收已完成的作业记录，因此将 TERM 和 `wait`
放在同一行执行，以保留真实退出状态。

wrapper 先停止 Plasma/KWin，再通过私有总线上的真实 unique owner、PID 和
`/proc/<pid>/exe` 识别 ActivityManager，调用其上游 `Application.quit`，并等待该
进程及总线名称消失，最后停止外层合成器和 D-Bus。请求失败或进程未消失都会
保留为失败状态；不会把非子进程假记为已经 `wait` 回收。验收还会通过 ash 自身的
目录遍历比较启动前、停止后的完整进程集合，覆盖总线按需启动的后台进程。

单独验证 Qt Widgets 时使用：

```sh
/share/kamome/start-qt.sh
```

在图形窗口输入 `kamome`，点击 **Verify input**。按 Escape 退出后，回到串口执行：

```sh
initctl poweroff
```

`KAMOME_DISPLAY` 可选择已安装的 QEMU 显示后端；`--headless` 使用 `-display none`，
此时通过下面的自动化 QMP 截图测试验收画面。普通串口配置继续使用
`bash scripts/run.sh`，不读取图形归档，也不要求存在 GPU 或输入设备。

### SMP 与性能配置

Kamome 当前最多启动 4 个 CPU。不同进程和内核线程可以并行执行；同一用户地址空间中的
pthread 暂不同时跨核执行，以保护进程退出和地址空间销毁路径。内核 Swift 临界区使用递归
big-kernel-lock，因此这是一版以稳定性为优先的进程级 SMP。`threadtest` 的 SMP 探针会记录
worker 实际运行过的 CPU mask；多核验收要求至少观察到两个 CPU。

Plasma 启动默认允许 Qt/QML JIT 与缓存，不再强制解释器。需要兼容性回退时可在客体中运行：

```sh
KAMOME_QML_INTERPRETER=1 /share/kamome/start-kde.sh --plasma
```

这项优化不等于 GPU 加速：KWin 仍使用 QPainter，外层合成器也仍走软件绘制与 virtio 2D
scanout。后续性能工作的主要剩余项是 DRM/KMS/virgl 或 Venus 类 3D 路径，以及缩小整帧
提交与中间复制。

若使用解压到自定义目录的 Debian QEMU，必须同时提供共享库和设备模块目录。
实际通过的是 QEMU 10.0.13；其 virtio GPU 在 `hw-display-virtio-gpu.so` 中。
普通系统安装通常已配置正确搜索路径。解压工具链示例：

```sh
export LD_LIBRARY_PATH=/path/to/qemu/usr/lib/x86_64-linux-gnu
export QEMU_MODULE_DIR=/path/to/qemu/usr/lib/x86_64-linux-gnu/qemu
export QEMU=/path/to/qemu/usr/bin/qemu-system-aarch64
bash scripts/run_desktop.sh
```

未配置模块目录时，该二进制会报告 `virtio-gpu-device` 不是有效设备。
自动化测试通过命名 FIFO 使用 QMP，不需要监听 TCP 或 Unix socket。

## 构建运行时归档

完成普通 `make build` 后，可统一构建图形归档并启动：

```sh
CLANG=/absolute/path/to/clang make desktop-build
make desktop-run
```

先完成 README 中普通内核和静态 musl 工具链构建。桌面依赖来自锁定的 Alpine
AArch64 musl APK；[PACKAGES.json](../ThirdParty/desktop/PACKAGES.json) 保存版本、
来源 URL、SHA-256、许可证和 source-package 元数据。下载器校验固定输入并提取文件，
不执行包安装脚本；本地验收应用与客户端探针由本工程源码编译，上游 Qt/D-Bus 库
使用对应的未修改二进制。重新构建的直接入口为：

```sh
python3 scripts/fetch_desktop.py
export CLANG=/absolute/path/to/clang
bash scripts/build_dynamic.sh
bash scripts/build_graphics.sh
bash scripts/build_dbus.sh
bash scripts/build_desktop.sh
python3 scripts/build_desktop_archive.py --profile qt --with-dbus \
  --extra-manifest build/graphics/manifest.json
```

生成器收集真实 ELF 的解释器和 DT_NEEDED 闭包、Qt LinuxFB 插件、字体、应用与探针，
写出 `build/desktop/runtime.kar` 和归档清单。缓存中的 APK 或扩展 sysroot 不作为
发布包的重建输入副本交付；重新构建时按锁文件重新下载并校验。发布包保留运行时
归档、锁文件和要求交付的本地构建物。已有 BusyBox/Rust/musl 源归档的交付规则不变。

## Qt 和设备接口的选择

[start-qt.sh](../User/desktop/start-qt.sh) 指定实际 LinuxFB 平台与内建 evdev 管理器：

```text
QT_QPA_PLATFORM=linuxfb:fb=/dev/fb0:nographicsmodeswitch
QT_QPA_FB_NO_LIBINPUT=1
QT_QPA_EVDEV_KEYBOARD_PARAMETERS=/dev/input/event0
QT_QPA_EVDEV_MOUSE_PARAMETERS=/dev/input/event1
QT_QUICK_BACKEND=software
```

`/dev/fb0` 是 c29:0；输入节点为 c13:64 起。驱动根据设备真实能力把键盘排为
event0、相对鼠标排为 event1，避免依赖 QEMU 分配 MMIO 槽的顺序。当前使用显式路径，
没有 udev 热插拔或完整 libinput/seat 会话管理；Qt 启动时的 udev monitor 警告不表示
键鼠事件由其他来源替代。实际输入必须通过上述专项。

framebuffer 固定为 1024×768、每像素 4 字节。Swift 驱动把真实页池页面作为
virtio resource backing，提交带 fence 的 TRANSFER_TO_HOST_2D 与 RESOURCE_FLUSH。
更新是定期刷新，不承诺物理显示器的垂直同步。没有 DRM/KMS、3D、EGL/GPU 加速、
多屏、动态模式设置或硬件光标。实现见 [VirtioGPU.swift](../Sources/VirtioGPU.swift)、
[VirtioInput.swift](../Sources/VirtioInput.swift) 和 [GraphicsDevices.swift](../Sources/GraphicsDevices.swift)。

## 内存和会话边界

| 资源 | 图形配置 |
| --- | --- |
| 模拟 RAM | 3072 MiB；普通串口配置为 2048 MiB |
| 内核堆 / 物理页池 | 256 MiB / 1024 MiB；用户内容、缓存页和页表使用实际页池预算 |
| 启动归档 | QEMU 在物理 0xc0000000 装入；最多占 1 GiB 专用窗口，至 0x100000000；仅 EL1 只读/NX，禁止 EL0 直接访问 |
| inode / 名字槽 | 图形配置各 8192 个；普通配置各 512 个 |
| 普通可写文件 / 只读归档文件 | 单文件上限 128 MiB / 256 MiB；memfd 上限 16 MiB |
| framebuffer | 3 MiB 真实共享页；fd、mmap、fork、部分 unmap 使用实际引用寿命 |

VFS 借用归档数据，避免整库复制进入内核堆。用户文件映射仍消耗页池；私有映射
的只读库页可跨进程复用，写权限提升前完整准备各自的副本；写入重定位副本不能修改
归档或其他进程的页面。CPU/GPU 共享 framebuffer 页，设备映射不能增加
执行权限，只读 fd 的映射也不能升级为可写。实现与所有权回归见
[MMU.md](MMU.md) 和 [BorrowedFileTests.swift](../Tests/host_vfs/BorrowedFileTests.swift)。

D-Bus 验收采用 root 用户的私有 session bus，最多 16 个完成连接；它不是 system bus
或 systemd API 实现。当前没有 inotify，fd 上限也不会因 daemon 请求而伪造扩大；
真实 daemon 在这些警告下完成所测方法与认证。Plasma 专项覆盖实际按需启动的
ActivityManager/KDED 清理；通用服务激活兼容、多用户登录、logind、
polkit、udev、systemd 单元和完整 POSIX 一致性仍需各自实现和验收。

## 复现与证据

```sh
python3 Tests/test_dynamic.py --cycles 2
python3 Tests/test_graphics.py --cycles 2
python3 Tests/test_dbus.py --cycles 2
python3 Tests/test_desktop.py
```

以上入口接受内核位置参数，以及 `--archive`、`--qemu` 和 `--log`。
基础图形与 Qt 接受 `--screenshot`；D-Bus 另写结构化 `--report`。
图形/QT 测试捕获真实 QMP PPM，不能用预先生成的图片替代。

发布门槛使用规范的 `build/dynamic-uart.log`、`build/graphics-uart.log`、
`build/dbus-uart.log`、`build/dbus-release-report.json`、`build/desktop-uart.log`，
以及 `build/graphics-screen.ppm`、`build/desktop-screen.ppm`、
`build/desktop-input-screen.ppm`。Plasma 的必需证据为 `build/plasma-results.txt`、
`build/plasma-uart.log`、`build/plasma-release-report.json`，以及真实桌面、打开启动器、
关闭启动器的 `build/plasma-screen.ppm`、`build/plasma-screen-menu.ppm`、
`build/plasma-screen-closed.ppm`。具体结果和全部文件哈希由发布报告关联。

首轮开发证据包括 `build/dynamic-minimal-results.txt`、
`build/graphics-agent-results.txt`、`build/graphics-agent-uart.log`、
`build/dbus-minimal-first.json`、`build/dbus-minimal-first.log`、
`build/desktop-first-results.txt` 和 `build/desktop-uart.log`。
Qt 实际输入后的截图为 `build/desktop-input-screen.png`。
这些记录只证明各自运行时的输入。交付验收要求当前内核、源码、完整运行时归档
和每个门槛的哈希对应；以发布注册表和 `build/release-results.json` 为准，不固定套件总数。

发布范围中的 `kwin_plasma=true` 仅表示上述单输出软件 Plasma 会话和已列行为。
`wayland_desktop=false` 保留通用完整桌面支持的边界：系统设置、
任意应用启动、多屏、长期运行及其他桌面服务仍需自己的实际验收。构建或依赖下载
不能替代当前映像的会话证据；Qt 或 KWin 的通过记录也不能代替独立 Plasma 门槛。
