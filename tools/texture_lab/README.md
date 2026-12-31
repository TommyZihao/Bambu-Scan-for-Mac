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
