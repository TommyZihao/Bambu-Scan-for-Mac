# 离线贴图线程实验

仅在隔离的 macport 0.1.2 测试进程中对项目副本做测量。助手和发行包不会加载本目录中的代码。

## 测量方式

Bambu Scan 01.00.00.50 在这份手柄项目上，进入可见性检测时请求 30 个 OpenMP 线程。随后初始化视角、计算最佳视角和调整接缝时会再次请求 30 个线程。Wine 11.0 的 `omp_set_num_threads` 设置进程默认值，显式并行区有单独的设置。这里记录的是传入 Wine 的默认值，不能从中推断实际繁忙的核心数。

实验组件只对请求值 30 进行对照。它在调用时读取测试盘的 `phase.txt`，只识别 12 或 16 两个值，原值与传入值均记录到 `omp.tsv`。记录包括时间、set、线程号、原值和传入值。除 `omp_set_num_threads` 外保留上游转发和兼容逻辑。

控制脚本根据同一线程的贴图进度，在 49.5% 时为可见性检测准备参数，在 66.825% 时为最佳视角计算准备参数。每次观察到一条新请求后就撤下参数文件。撤下文件不会立刻修改已经传入 Wine 的线程数。要等下一次请求才会恢复，故影响范围可能覆盖相邻操作。不要在同一进程并行处理其他项目。

## 复查

`build.sh` 使用 LLVM、LLD、MinGW-w64 的头文件和导入库，以及 macport 仓库的源码。脚本校验上游输入，在 build 下生成独立副本，只打印输出文件位置。各目录使用绝对路径。

- `S1_MACPORT_SOURCE` 指向 macport 源码根目录。
- `MINGW_HEADERS` 指向包含 windows.h 的目录。
- `MINGW_LIB` 指向包含 x86_64 的 libkernel32.a 和 libuser32.a 的目录。可用 `MINGW_CRT` 指定 libmsvcrt.a 的完整路径。

隔离目录应有单独的 Wine 运行时、独立前缀 wine、隔离配置 isolated.sb 和仅供本次试验的 work 目录。应用的 D 盘指向 work。使用单独的启动器禁用 USB 和网络，把应用日志写入 test.log。控制脚本只检查目录布局，不负责创建隔离环境、加载实验组件或操作应用。禁止将实验 DLL 放进日常使用的运行时。

每轮开始建网前在隔离目录启动一次控制脚本。比较时使用同一份未改动的输入点云、相同参数和相同的记录组件。

```sh
python3 "$REPO/tools/texture_lab/control.py" --next --visibility 12
python3 "$REPO/tools/texture_lab/control.py" --next
python3 "$REPO/tools/texture_lab/control.py" --next --view 16
python3 "$REPO/tools/texture_lab/control.py" --next --visibility 16
```

每轮结束后核对 test.log 和 work/omp.tsv 的线程号、请求时间、传入值、下一次恢复请求和贴图成功消息。进度上报与线程请求可能相差几毫秒。跳过漏改、多改、进度错位的轮次。计算各阶段耗时使用 [建模计时工具](../../docs/PERFORMANCE-LAB.md)。这些进度值不能直接用于其他版本或生产调度。

## 单线程并行区实验

[solo.patch](solo.patch) 针对 Wine 11.0 的 `dlls/vcomp/main.c`，沿用该文件的 LGPL-2.1-or-later 许可，见 [Wine 许可](../../bridge/memory/COPYING.LIB)。仅单成员团队和团队外的线程使用私有任务结构，动态循环初始化和领取分块时跳过全局锁。多成员团队仍使用原来的锁。没有改变分块大小和次序要求，也没有改变 macport 的 vcomp140 转发器。

按 [Wine 构建脚本](../../bridge/memory/build.sh) 中的源包摘要、工具链和 configure 选项准备独立目录。在解压后的 Wine 11.0 源码根目录用 `patch -F 0 -p1 < /绝对路径/solo.patch`，在配置目录调用 `gmake dlls/vcomp/x86_64-windows/vcomp.dll`。在**临时副本**中替换 `lib/wine/x86_64-windows/vcomp.dll`，分别对原始和实验运行目录执行以下命令。

```sh
./tests/vcomp_probe.sh /临时副本/wine
```

测试使用独立的临时 Wine 前缀。先核对递减、非整除尾块、零步长、单元素、引导式调度、并行嵌套、无屏障切换及索引覆盖，再计时 8 个线程各发起 4 次内层循环，每次领取 65,536 个单元素块。结果只反映调度开销。整项目复测没有稳定收益，未将补丁加入应用构建。

## 多线程动态循环调度实验

[schedule.patch](schedule.patch) 单独应用到原始 Wine 11.0 的 `dlls/vcomp/main.c`，与 solo.patch 二选一。沿用 [LGPL-2.1-or-later](../../bridge/memory/COPYING.LIB)。每个任务用一个 64 位原子值同时记录循环代次和剩余迭代数，避免较慢线程跨入后续 nowait 循环领取任务。只在初始化时使用全局锁，单成员团队在本线程领取。应用构建不使用这个补丁。

使用 [Wine 构建脚本](../../bridge/memory/build.sh) 的校验值、工具链和 configure 选项。在两个独立目录解压源码，基准组不打补丁。实验组配置前在源码根目录运行第一条命令，再在两组各自的配置目录运行第二条。REPO 指向本仓库的绝对路径。

```sh
patch -F 0 -p1 < "$REPO/tools/texture_lab/schedule.patch"
gmake -j6 dlls/vcomp/x86_64-windows/vcomp.dll dlls/vcomp/tests/x86_64-windows/vcomp_test.exe
```

用包含 clang、lld-link 的 LLVM 工具链和对应的 MinGW-w64 头文件、库构建独立测试程序。脚本会打印产物路径。

```sh
MINGW_HEADERS=/path/to/include MINGW_LIB=/path/to/x86_64-w64-mingw32/lib \
  bash "$REPO/tools/texture_lab/build-schedule-test.sh"
```

仅在各自的临时 Wine 副本中替换 `lib/wine/x86_64-windows/vcomp.dll`。使用独立临时 WINEPREFIX，依次运行各组的 `vcomp_test.exe vcomp` 和 `schedule_test.exe`，无需连接扫描仪。检查退出码和 Wine 测试结果。后者先验证 128 轮无屏障切换、正反步长、尾块、嵌套及迭代覆盖，再以 178,615 个单元素块计时。每种线程数预热一次，输出三行 CSV，依次为线程数、轮次、微秒数。

两组 Wine 测试均执行 32,446 项，其中 2 项标记 todo，0 项失败，另跳过 1 项。先测实验组，再测重编原库。1、2、12、30 线程下，原库三轮中位数分别为 2,156、29,967、45,511、199,039 微秒，实验组分别为 1,134、5,791、38,985、43,552 微秒。合成测试只反映领取分块的成本。[真实项目对照](../../docs/PERF-180.md)没有观察到建模耗时下降。

## 逐次核对贴图线程请求

同一线程有时在几十毫秒内发出多次请求。为区分视角初始化、最佳视角和接缝附近的请求，可以用 [plan.py](plan.py) 在建网前写入整轮计划。构建和隔离方式沿用上面的 `build.sh` 实验。每轮只打开同一项目的工作副本，先运行一条命令，看到 Ready 后再开始建网。等脚本核对成功再进行下一轮。不要同时运行 control.py。

```sh
python3 "$REPO/tools/texture_lab/plan.py" 1 30 30 30 30 30 30 30 30
python3 "$REPO/tools/texture_lab/plan.py" 2 24 30 16 30 16 16 30 30
python3 "$REPO/tools/texture_lab/plan.py" 3 24 30 16 30 30 30 30 30
```

第一个参数是同一进程中递增的轮号（1–9999）。其后八个参数依次用于本轮前八次请求 30 个默认线程的调用，只接受 12、16、24、30。测试组件读取 4 位轮号和 8 个两位数。没有计划、格式错误、轮号回退或八次用完时保留原请求。原来的两字节控制文件仍可使用。

仅对本次 01.00.00.50 样本，第 1 次调用处于可见性检测起点，第 3 次处于最佳视角计算区间，第 5、6 次位于局部颜色与接缝处理区间。请求影响可延续至下次调用。脚本事后核对调用时间、线程、次数、传入值及 SDK 计时。其他线程调用、缺少阶段、跨午夜或并发作业等情况应舍弃整轮。实测数字见[性能对照](../../docs/PERF-180.md)。请勿把这些调用顺序用于自动判断日常项目的处理阶段。
