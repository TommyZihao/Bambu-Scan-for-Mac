# S1 USB 热插拔兼容补丁

本目录仅针对 [bambu-scan-macport v0.1.2 的 wineusb](https://github.com/Zhujingxi/bambu-scan-macport/tree/v0.1.2/wine-dlls/wineusb)。`source/unixlib.c` 和 `source/unixlib.h` 保留上游原文，许可见 [MIT License](../LICENSE)。本地改动集中在 `hotplug.patch`。构建时校验两份输入和补丁应用后的源码，未引入 Wine 的源码或头文件。

## 原因与边界

快速拔插后，同一台扫描仪通常获得新的 IOKit 登记号，Windows 设备实例名仍取自序列号或端口位置。上游 [poll_devices](https://github.com/Zhujingxi/bambu-scan-macport/blob/v0.1.2/wine-dlls/wineusb/wineusb.c#L215-L250) 可以在同一轮报告移除和新增。[Wine 11 的总线更新](https://github.com/wine-mirror/wine/blob/wine-11.0/dlls/ntoskrnl.exe/pnp.c#L531-L555) 先添加新设备，再移除旧设备。[同名接口会被复用](https://github.com/wine-mirror/wine/blob/wine-11.0/dlls/ntoskrnl.exe/pnp.c#L1186-L1208)，因此旧设备的移除操作可能禁用新设备刚注册的接口。

补丁先报告移除。等 [Windows 端禁用旧接口并发送 BS_USB_RELEASE](https://github.com/Zhujingxi/bambu-scan-macport/blob/v0.1.2/wine-dlls/wineusb/wineusb.c#L401-L419) 后，在下一次轮询时发布当前新设备。已连接的其他设备继续可见。等待期间其他新接入的受支持设备也会延迟发布。若系统没有返回移除确认，约 5 秒后解除等待，以免设备创建失败导致后续插入一直不可见。过晚返回的确认仍可能产生竞态。额外状态仅在进程内保存最多 8 个登记号和对应的截止时间。

打开 USB 接口和等待异步传输结束时，补丁防止设备对象被并发回收。在上游原有的约 2 秒重试窗口结束后，若一个接口都未打开，则关闭本次句柄并报告未连接，允许下次重新打开。保留上游对部分接口可用的处理、支持的设备列表和轮询频率。

## 构建与验证

需要 macOS、Apple 命令行开发工具和 Python 3。Apple 芯片 Mac 上运行 x86_64 测试还需要 Rosetta 2。脚本不下载依赖。在仓库根目录执行

```sh
bridge/usb/test.sh
bridge/usb/build.sh
```

构建结果位于 `build/usb-dev/wineusb.so`，使用本机临时签名。目标为私有 Wine 副本中的 `lib/wine/x86_64-unix/wineusb.so`，安装名 `wineusb.so`，保留原有 12 项调用表。构建脚本只写入构建目录，不部署到任何 Wine 环境。

离线测试以模拟 IOKit 调用驱动原始和修订后的 Unix 调用表，使用简化的 Wine 同名接口模型比较结果。覆盖连续快速拔插、长时间断开、确认延迟或缺失、多设备、枚举错误、接口迟就绪、打开和关闭期间断开、共享句柄关闭。测试不链接 IOKit，不启动 Wine 或扫描软件。它能验证枚举顺序和返回值，无法确认真实 S1 的固件响应、应用是否主动发起握手及扫描是否恢复。实机验收需要在空闲时分别验证首次连接、快速重插和间隔数秒的重插，并核对应用是否真正恢复在线。
