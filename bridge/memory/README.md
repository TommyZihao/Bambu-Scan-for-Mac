# Wine 11.0 内存统计补丁

本目录为可选的 **x86_64 Unix 模块 `ntdll.so`** 提供完整的本地构建材料。仅供与该模块兼容的 Wine 11.0 运行环境使用。切勿将它覆盖到原应用、Windows 的 `ntdll.dll` 或系统目录。

## 变更和限制

2026-12-30 修改 `dlls/ntdll/unix/system.c` 的 `get_performance_info`。默认关闭。只有为目标 Wine 进程设置环境变量 `S1_PHYSICAL_BUDGET=1`，且 macOS 返回可信的内存总量和页统计时，才启用保守估计。

- 将空闲页和非活跃页的估计总量扣除四分之一，按 Wine 的 Windows 页大小折算可用页数。若结果为零，保留 Wine 原有的 `HW_USERMEM` 回退。
- 计算提交上限时仅在物理内存上增加一页，保留 Wine 的兼容处理。这一页记作空闲。不会将 macOS 的交换空间另算作可用预算。
- 例如物理内存 48 GiB、空闲和非活跃共 16 GiB 时，模拟测试中可用量返回 12 GiB。若总量读数失败、页统计失败或估计大于总量，保留上游计算路径。

这仅影响来宾应用看见的统计值。它不会更改系统交换策略、限制实际分配或增加物理内存，也不能保证扫描成功或提速。取消该进程的环境变量并重新启动即可关闭该策略。完全回退时选用未修改的原运行环境。

## 归档与许可

Wine 项目作者版权所有 © 1993–2026。原文件含 Marcus Meissner 等作者的版权声明，完整名单见归档根目录 `AUTHORS`。原模块、此修改及本目录构建和测试代码使用 **GNU LGPL 2.1 或任何更高版本**。保留上游 [LICENSE](LICENSE) 与 [COPYING.LIB](COPYING.LIB) 原文，包括免责说明。

- 上游 [Wine 11.0 源码](https://dl.winehq.org/wine/source/11.0/wine-11.0.tar.xz) 为 33,172,240 字节。SHA-256 为 `c07a6857933c1fc60dff5448d79f39c92481c1e9db5aa628db9d0358446e0701`。
- `physical-budget.patch` 是唯一的源码修改。脚本额外用 `ac_cv_func_pipe2=no` 固定配置探测，避免在旧版系统上依赖 macOS 27 的 `pipe2`。
- 分发本模块时，请在同一发行介质随附整个构建输出的 `source/` 目录，包括原始归档、补丁、脚本、测试、许可、说明和校验单，并注明用到了修改过的 Wine。源码目录可独立复制，允许按上述许可修改、重建并在兼容的独立运行环境中替换、调试和再分发该库。请保留此项自由。其他组件各自的许可仍适用。

## 离线重建

使用 Apple Silicon Mac、Rosetta 2、Apple Command Line Tools、macOS 26 SDK、ARM Homebrew 的 `llvm`、`lld`、`make` 和 GNU Bison。验证环境使用 Apple Clang 21.0.0、SDK 26.5、LLVM 和 LLD 23.1.2、GNU Make 4.4.1、Bison 3.8.2。建议预留 1 GiB 磁盘。脚本不下载依赖、不安装软件，也不启动 Wine 或扫描程序。

先将整个源码目录复制到本机并进入该目录。发行版有 `SHA256SUMS`，可核对文件完整性。校验单随包提供，仍须从可信渠道获取整个发行包。

```sh
/usr/bin/shasum -a 256 -c SHA256SUMS
/bin/bash ./build.sh "$HOME/s1-wine-build"
```

输出目录必须尚不存在，父目录须存在且可写。若从代码仓库构建，需另备上面列出的原始归档，通过脚本第二参数传入。工具安装位置不同时可指定绝对路径。

```sh
S1_BISON_ROOT=/opt/homebrew/opt/bison \
S1_SDKROOT="$(/usr/bin/xcrun --sdk macosx26.5 --show-sdk-path)" \
/bin/bash ./build.sh "$HOME/s1-wine-rebuild" "$HOME/Downloads/wine-11.0.tar.xz"
```

脚本先验证归档散列和许可原文，再以无模糊匹配模式应用补丁。在同一组模拟的 Mach、sysctl 读数下分别编译和测试补丁前后的真实函数，覆盖 4 KiB 与 16 KiB 宿主页、精确开关值及异常回退。然后只构建 `dlls/ntdll/ntdll.so`，检查目标架构、SDK、动态依赖、导出符号、路径泄漏与 `pipe2`，并进行本地临时签名。此签名不证明发行者身份。

成功后得到 `ntdll.so` 与 `source/`，不包含编译日志、个人设置或项目。不同工具链或签名可能产生不同的二进制散列。上述离线测试没有验证真实扫描、大型项目或所有 macOS 版本的兼容性。
