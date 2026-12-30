# Bambu-Scan-for-Mac

<img src="docs/icon.png" width="104" align="right" alt="S1 扫描助手图标">

**拓竹 S1 三维扫描仪的 Mac 启动助手**。在 Apple 芯片 Mac 上准备兼容环境、启动 Bambu Scan、查看设备和运行负载，并在本机备份和恢复项目。

[下载 1.1.1 安装包](https://github.com/TommyZihao/Bambu-Scan-for-Mac/releases/download/v1.1.1/S1-Scan-for-Mac-1.1.1-arm64.dmg) · [校验值与发布说明](https://github.com/TommyZihao/Bambu-Scan-for-Mac/releases/tag/v1.1.1) · [实测报告](docs/TESTING.md) · [M3 Max 与原生 Metal 对照](docs/GPU.md) · [扫描时间线和单次实测](docs/PROFILE.md)

> 本项目由社区独立维护，与拓竹官方无隶属关系。助手是原生 SwiftUI 应用，扫描功能由用户在本机安装的 **Windows 版 Bambu Scan** 提供，运行依赖 [Zhujingxi 的 macport](https://github.com/Zhujingxi/bambu-scan-macport/tree/v0.1.2)。实验性调度改动来自 [danielkaramyshev 的 PR #26](https://github.com/Zhujingxi/bambu-scan-macport/pull/26)。

## 第一次使用

需要 Apple 芯片、macOS 26 或以上、Metal 3 和 [Rosetta 2](https://support.apple.com/zh-cn/102527)。建议预留至少 20 GB 可用空间，处理大项目需要更多。已实测 M3 Max、48 GB、macOS 27.2.1 和有线 S1。其他机型、无线连接和新系统版本仍需验证。

1. 从发布页下载 DMG，核对 SHA-256。把 **S1 扫描助手** 拖到“应用程序”，推出磁盘映像后打开。
2. 助手和社区兼容层使用本机临时签名，未经 Apple 公证。请先核对来源，确认信任后按 [Apple 安全打开 App 指南](https://support.apple.com/zh-cn/102445) 单独允许应用。无需关闭系统安全检查。
3. 按提示安装兼容层和导入拓竹程序。已有匹配版本会直接复用。每一步都可以选择本地安装包，下载和本地导入使用相同的摘要校验。
4. 开启 S1，用支持 USB 3 的线缆直连，按系统提示允许配件连接。选择配置，点 **启动 Bambu Scan**。首次编译可能需要十几分钟或更久。等待设备在线，再从 Bambu Scan 新建扫描。
5. 暂停后在助手查看激光帧数、处理速率、标记点峰值、匹配失败事件和点云峰值。可导出数值 CSV。**项目需在 Bambu Scan 中完成并保存**，助手的统计和 CSV 无法还原模型。

### 软件从哪里来

此 DMG 包含助手、一个开源的 x86_64 桥接库、图标和许可说明。收件人自行下载以下依赖，需遵守各自许可。

| 依赖 | 下载来源 | SHA-256 |
| --- | --- | --- |
| macport 0.1.2，183 MB | [GitHub Releases](https://github.com/Zhujingxi/bambu-scan-macport/releases/download/v0.1.2/BambuScan-0.1.2-arm64.dmg) | `c4a70991dd701e9b1e9ee2ee33ba2ff759e4a4e41c6584487dbf258d6c006c98` |
| Bambu Scan 01.00.00.50，1.17 GB | [拓竹下载服务器](https://public-cdn.bblmw.cn/general_pkg/prod/scanner_software_install/20261126_203659_251/Bambu_Scan_01.00.00.50_public_win64.exe) | `fb4f9f0d15bfd5a819b118d2b567a25596da520d1fab309056dcfa9e2f7c0013` |

下载地址和文件版本固定。链接失效时可选同版本的本地文件。校验不通过时请停止安装。助手不会替换已有同名应用或覆盖已存在的程序文件，也不会给设备刷写固件。

## 启动配置

默认选 **自动**。助手按统一内存容量选取下表中的一档。32 GiB 及以上使用均衡优化，较小容量使用稳健编译。这是保守的启动策略，尚未在全部机型上比较。升级时保留已有的手动配置。

打开 **打开助手时启动 Bambu Scan** 后，下次双击助手就会按所选配置启动。按住 Option 打开可临时跳过。若 Bambu Scan 已在运行，助手只显示状态。此开关默认关闭。

| 配置 | Metal 首次编译 | GPU 请求排队 |
| --- | --- | --- |
| 均衡优化 | 限制大型任务并发 | 在独立 Wine 副本中使用公平锁，实验性 |
| 稳健编译 | 限制大型任务并发 | 使用 macport 原版库 |
| 原版设置 | 兼容层默认值 | 使用 macport 原版库 |

前两档使用 macport 0.1.2 的编译预算参数，上限取 16 GiB 与实际内存的较小值，再由上游取三分之一作为任务调度预算。该参数只影响编译排队，不限制 Bambu Scan 可用内存。首次编译可能更慢，仍可能触发 Metal 服务重试。保留可用缓存，避免重复编译。

均衡优化在 macport 的 CUDA 客户端使用公平互斥锁，减少多个线程等同一把锁时的长尾等待。它不改变拓竹的扫描算法。详见[并发测试](bridge/README.md)。更换配置时先保存并退出 Bambu Scan，再用助手启动。直接打开 Bambu Scan (macport) 也能回到原版。三个配置共用项目和登录状态。

## 查看负载和扫描质量

每 3 秒在后台刷新。CPU 和常驻内存合计来自可识别的扫描进程，单核按 100% 计，内存合计可能重复计入共享页。整机 GPU 包括其他软件。多实例无法区分时或系统没有提供数据时显示横线。最近一段激光帧的统计与当前系统负载时间范围不同。每百帧匹配失败次数按日志事件折算，无法推算显示帧率、丢帧率或扫描精度。

暂停后如果只核对到部分标记记录，助手会显示能核对的帧数，匹配失败次数保持空白。请用 **备份最近项目** 手动备份，并在 Bambu Scan 中完成和保存项目。此时无需仅为补齐日志重扫。标记或点数日志后续补写时，助手会重新统计。

## 备份与恢复

**请在 Bambu Scan 点「完成扫描」并保存。** 暂停后能看到点数，仍可能只有原始扫描数据。在测试中，有些暂停副本能打开、显示点数和标记点，但无法直接生成网格。把其他模型导入同一个项目再保存，未完成扫描可能从该副本中消失。请保留原始备份。

- **备份最近项目** 会在默认项目目录及其 `tmp` 中，按非空 `.epj` 最后写入时间选择项目。先暂停并等写盘完成。它可能与当前选中的项目不同。
- **暂停后自动备份** 默认关闭。开启后保持助手运行。助手会检查本次启动后的新暂停记录及匹配的文件时间。会话不完整、已经恢复扫描或有多个候选时会跳过。失败时请检查提示并手动备份。不会补备启动前的历史扫描。
- **查看备份** 打开 `~/Library/Application Support/S1ScanBackups/`。没有新版备份时，助手会查找已有的 `BambuScan Backups` 文件夹。优先使用同卷 APFS 克隆。没有变化时复用同名项目的最近一份相同副本。若新备份会令目录总逻辑大小超过 20 GB，自动备份暂停，手动备份仍可用。创建副本时要求项目大小之外另有至少 5 GB 空闲空间。助手不自动删除历史副本。
- **从备份恢复…** 选择含 `project.bspr`、`project.json` 和 `scans` 的项目文件夹。助手会在导出目录创建唯一的 `S1-Work-…` 工作副本并在访达中选中。用 Bambu Scan 的「打开项目」进入 D 盘，选择新文件夹里的 `project.bspr`。重复恢复不会覆盖原件或其他副本。

打开已保存项目、备份或查看统计无需接 S1。备份与工作副本包含原始数据，可能含设备信息，均只保存在本机。请另做异盘备份，分享时请只分发发布页的 DMG。

## 遇到问题

- **能看到 USB 但设备未上线**。前者来自 macOS 的 USB 设备列表，后者来自 Bambu Scan 最近的状态记录。等待握手和自动重试。持续失败时，先保存退出，检查线缆、配件权限和设备电源，关闭占用扫描仪的其他程序，再启动一次。
- **有激光帧但没有点云**。先让多个标记点同时入镜，在已识别区域停稳，再缓慢移动。激光帧率衡量重建输入，无法独立反映跟踪质量。
- **统计缺失或显示横线**。助手仅解析最近可读的激光日志。文件轮换、截断、尚未写完或软件版本变化都可能影响结果，建议退出 Bambu Scan 前导出统计。
- **切回原版或卸载**。先保存项目并退出应用。移除助手及 `~/Library/Application Support/S1ScanHelper/` 即可移除独立运行副本。请保留 `~/Library/Application Support/BambuScan/`，那里包含本机项目和账户环境。

## 隐私与构建

助手从 IOKit 读取 S1 的 USB 接入状态，不主动占用设备或开启激光。统计只读本机普通日志，导出的 CSV 不含时间戳、账号、设备序列号或模型。助手不上传统计，也不包含 Windows 客户端、固件、用户数据或 Metal 缓存。兼容层和拓竹客户端有各自的网络行为。

源码构建需要 Apple 命令行开发工具、macOS 26 或更新的 SDK 和 Python 3.9+。桥接库回归测试还需要 Rosetta 2。在 Apple 芯片 Mac 上进入仓库后执行以下命令。

```sh
./test.sh
./package.sh
```

只构建应用可用 `./build.sh`，生成位置记录在 `build/app-path`。DMG 和校验文件位于 `dist/`。打包仅从源码构建，无需本机已有扫描项目。已安装后可使用以下命令检查环境或输出数字统计。

```sh
helper="/Applications/S1 扫描助手.app/Contents/MacOS/S1ScanHelper"
open "/Applications/S1 扫描助手.app" --args --dashboard  # 本次跳过自动启动
"$helper" --check
"$helper" --stats
```

助手源码采用 [MIT 许可](LICENSE)。桥接代码保留[上游许可](bridge/LICENSE)与作者署名。各商标、第三方程序及固件的权利归各自权利人所有。
