# 无线启动器

S1 Wireless Lab 是可选的原生启动器。构建时从 macport 0.1.2 的源码编译 Swift 启动流程和 CoreWLAN 服务，保留上游 [MIT 许可](../../LICENSE)。成品仅含一个 ARM64 可执行文件、Info.plist、签名和许可。原版应用、Wine、引擎、预热工具、扫描项目和无线配置均不随这个应用分发。

## 构建与验收

在仓库根目录执行。将 `S1_MACPORT_SOURCE` 指向 macport 0.1.2 源码根目录，`HELPER` 指向正在构建的助手应用。先写好助手的三项组件摘要，再构建子应用，最后签名整个助手。

```sh
./bridge/wireless/host/test.sh "$S1_MACPORT_SOURCE"
mkdir -p "$HELPER/Contents/Helpers"
./bridge/wireless/host/build.sh "$S1_MACPORT_SOURCE" \
  "$HELPER/Contents/Helpers/S1 Wireless Lab.app" "$HELPER/Contents/Info.plist"
```

输出路径须为不存在的绝对路径。省略第三个参数时使用无线实验最初采用的 1.4.0 三个组件摘要。构建入口在私有临时目录调用上一级 `prepare.py` 核对上游输入并应用无线改动，再由 `prepare_host.py` 调整运行路径和生命周期。末行输出 `CDHash=<40 位十六进制>`。调用方应在助手签名前将该值固化到助手，启动前按完整路径、独立标识 `io.github.tommyzihao.s1scanhelper.wlanlab.host` 和该签名摘要深度验签。无需在收件人电脑上编译或重签。

离线测试会构建宿主、复制到包含中文和空格的新位置、按原摘要验签，检查权限声明、无登录回调、签名篡改、已有输出保护，并用合成文件测试原版定位和 Wine 选择。测试不打开宿主或 Bambu Scan，不请求定位，不更改系统网络。

## 运行与回退

- 助手应先按原流程校验 Windows 程序和原版兼容层，确认无其他扫描进程，再把启动配置传给宿主。宿主会自行复核 `/Applications` 及 `~/Applications` 中原版的标识和代码签名，直接使用其中的引擎、PTX 预热程序和 Studio 打开工具。
- 未指定 `BAMBUSCAN_WINE_ROOT` 时使用原版 Wine。均衡优化只接受对应三项摘要计算出的独立 Wine 路径，并复查三个组件及 Wine 加载器。校验失败即停止。
- 先通过原版完成登录。宿主不注册或接收登录 URL，不包含安装、重置数据或清缓存入口。无线连接需为 S1 Wireless Lab 单独确认定位和本地网络权限。不同构建可能需要重新授权。
- 两版共用 Wine 前缀、项目、登录和运行服务。请勿并行运行。回退时先完成并保存扫描，正常退出并等旧进程结束，再从原版启动。请勿删除 BambuScan 数据目录。

跨路径验签和模拟文件测试不覆盖系统首次授权、真实握手、长扫和保存，这些步骤仍需实机验收。
