import SwiftUI
import Combine

@main
struct S1Assistant: App {
    init() { Launcher.commandLine() }
    var body: some Scene {
        Window("S1 扫描助手",id:"scanner") {
            Dashboard()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {CommandGroup(replacing:.newItem) {}}
    }
}

private let mint = Color(red:0.40,green:0.94,blue:0.78)
private let ink = Color(red:0.045,green:0.085,blue:0.11)
private let repo = URL(string:"https://github.com/TommyZihao/Bambu-Scan-for-Mac")!

private struct Panel<Content:View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment:.leading,spacing:12){content}
            .frame(maxWidth:.infinity,alignment:.leading)
            .padding(16)
            .background(.white.opacity(0.06),in:RoundedRectangle(cornerRadius:18))
            .overlay(RoundedRectangle(cornerRadius:18).stroke(.white.opacity(0.09)))
    }
}

struct Dashboard: View {
    @StateObject private var model = ScanModel()
    @AppStorage("launchProfile") private var choice = -1
    @AppStorage("autoOpen") private var autoOpen = false
    @AppStorage("autoBackup") private var autoBackup = false
    @State private var page = "总览"
    @State private var copied = false
    @State private var replaceRecording = false
    @State private var selectedClient: ClientShelf.Entry?
    @State private var confirmRepair = false
    private var profile: Profile { Profile(rawValue:choice) ?? model.automaticProfile }
    private var linkLabel: String {
        if let phase = model.connection?.wirelessPhase { return phase.rawValue }
        if model.screenSync != nil { return "电脑正在采集 · 请核对机身画面" }
        if model.link == .unknown, model.onlineAtPause { return "暂停时在线 · 当前状态待确认" }
        if model.link == .online, let status = model.flowStatus { return "已握手 · " + status }
        if model.link == .online, model.connection?.evidence.wirelessHandshake == true { return "无线握手已确认" }
        return model.link == .online && !model.device.hasPrefix("S1") ? "软件已握手 · 请核对连接方式" : model.link.rawValue
    }
    private var linkAdvice: String {
        if let phase = model.connection?.wirelessPhase {
            switch phase {
            case .waiting:
                return "若正在扫描，请先确认暂停并保存项目。Bambu Scan 通常会自动重试。准备继续无线扫描时，请保持热点连接，先别反复点连接。"
            case .prolonged:
                return "约 90 秒内仍未确认恢复。请保存项目，再核对 Mac 当前连接的热点和 S1 无线模式。长扫建议改用 USB 3 直连。"
            case .silent:
                return "扫描结果暂停更新。请核对预览和点云，若持续不动，点一次暂停并等待确认。保存前请保持热点连接。"
            }
        }
        if model.screenSync != nil {
            return "在电脑上暂停后，等按钮变为「继续扫描」，再决定续扫或保存。"
        }
        if model.processing != nil, model.link == .unknown || model.link == .waiting {
            return "设备状态待确认。请先核对处理进度，等项目保存后再尝试重连。"
        }
        if model.link == .unknown, model.onlineAtPause {
            return "最近一次暂停成功时设备在线。当前连接状态还待确认，请在 Bambu Scan 核对并保存项目。"
        }
        if model.link == .online, model.flowStatus != nil {
            return "握手已完成，扫描数据仍需单独核对。请先在 Bambu Scan 确认预览、点云和暂停状态，避免直接拔线。"
        }
        if model.connection?.needsAttention == true {
            return "本次设备检查有异常，请先在 Bambu Scan 核对设备提示。"
        }
        if model.link == .online, model.connection?.evidence.wirelessHandshake == true {
            return "无线已连接。收起 Wi-Fi 菜单，等新项目预览稳定后在 Mac 上点一次开始。保存完成后再切网。"
        }
        if model.running, model.link != .online, model.wiredID == nil,
           model.showingInfrared ? model.infrared?.interrupted == true : model.stats?.interrupted == true {
            return "上次扫描遇到设备断连。请先确认暂停并保存项目，待设备空闲后用 USB 3 数据线直连 Mac。"
        }
        if model.link != .online, model.connection?.error == .hotspot {
            return "热点连接曾报错。保持 Bambu Scan 打开，从 Mac 的 Wi-Fi 菜单选中自己的 S1 热点，再等待设备上线。"
        }
        if model.wiredID != nil && model.running {
            if model.waitingForHandshake {
                return "USB 已接入，等待软件握手。若仍未上线，重连选项将在约 \(model.retrySeconds) 秒后可用。"
            }
            if model.link == .unknown {
                return "USB 已接入，近期日志中未见连接状态。长扫时请先核对 Bambu Scan 的预览和点云，避免直接拔线。"
            }
            if model.link == .waiting {
                return "尚未确认本次握手。请先核对 Bambu Scan 的设备状态。"
            }
        }
        return Device.advice(status: model.device, link: model.link)
    }
    private let update = Timer.publish(every:3,on:.main,in:.common).autoconnect()
    var body: some View {
        VStack(spacing:14) {
            #if S1_WIRELESS_LAB
            Label("无线实验版 · 与正式版共用项目，请勿同时打开两个扫描程序", systemImage:"wifi")
                .font(.callout).foregroundStyle(.orange)
            #endif
            HStack(spacing:12) {
                Image(nsImage:NSApplication.shared.applicationIconImage).resizable().frame(width:50,height:50)
                VStack(alignment:.leading,spacing:4) {
                    Text("S1 扫描助手 · 候选 21").font(.system(size:23,weight:.bold))
                    Text("\(Runtime.metal?.name ?? "Mac")  ·  \(Runtime.ram) GB  ·  v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment:.trailing, spacing:4) {
                    Label(model.running ? linkLabel : "Bambu Scan 未启动",systemImage:"waveform.path.ecg")
                        .foregroundStyle(model.running && (model.flowStatus != nil || model.screenSync != nil) ? .orange : (model.link == .online && model.running ? mint : .white.opacity(0.85)))
                    Text(model.device).font(.callout).foregroundStyle(.secondary)
                }
                Button {
                    model.refresh()
                    refreshPage()
                } label: { Image(systemName:"arrow.clockwise") }
                    .controlSize(.large).keyboardShortcut("r")
                    .disabled(model.busy || model.checking).help("刷新当前页面")
            }
            Picker("功能",selection:$page) {
                ForEach(["总览", "连接", "扫描质量", "版本", "体检", "备份与恢复"], id:\.self) { Text($0).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            if model.running, let sync = model.screenSync {
                Label(sync.message, systemImage:"exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
            } else if model.running, let warning = model.flowWarning {
                Label(warning, systemImage:"exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
            if model.wifiStatus == .repeated {
                Label("附近网络列表反复更新。请收起 Wi-Fi 菜单，离开系统设置的 Wi-Fi 页面，保持热点连接。",
                      systemImage:"wifi.exclamationmark")
                    .font(.callout).foregroundStyle(.orange).fixedSize(horizontal:false,vertical:true)
                    .frame(maxWidth:.infinity,alignment:.leading)
            }
            if model.ready, let warning = model.storage.warning {
                Label(model.storage.label + " · " + warning, systemImage:"externaldrive.badge.exclamationmark")
                    .foregroundStyle(model.storage.level == .critical ? .red : .orange)
                    .font(.callout).frame(maxWidth:.infinity,alignment:.leading)
            }
            if model.busy {
                HStack { ProgressView().controlSize(.small); Text(model.message).font(.callout); Spacer() }
            }
            ScrollView {
                VStack(alignment:.leading, spacing:12) {
                    if page == "版本" || (model.running && (page == "总览" || page == "连接") &&
                        (model.link == .online || model.connection?.needsAttention == true)) {
                        compatibilityPanel
                    }
                    if let task = model.processing, page == "总览" || page == "连接" {
                        Panel {
                            HStack {
                                Label(task.stage, systemImage: "clock").font(.headline)
                                Spacer()
                                if let percent = task.percent {
                                    Text("最近上报 \(percent)%").monospacedDigit().foregroundStyle(mint)
                                }
                            }
                            if let percent = task.percent {
                                ProgressView(value: Double(percent), total: 100).tint(mint)
                            }
                            Text(task.note).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    switch page {
                    case "连接":
                        connectionPage
                    case "扫描质量":
                        qualityPage
                    case "版本":
                        clientPanel
                    case "体检":
                        diagnosticPage
                    case "备份与恢复":
                        Panel { backups }
                        instructions
                    default:
                        Panel {
                            if !model.ready {
                                ProgressView("正在检查本机环境…").padding()
                            } else if !model.rosetta || model.setup {
                                instructions
                                if model.rosetta { setup }
                            } else { settings }
                        }
                        Panel { resources }
                        Panel { results }
                    }
                }.padding(.horizontal, 2).padding(.bottom,2)
            }.id(page)
            HStack(spacing:20) {
                Button {model.folder(Runtime.projects)} label: {Label("项目文件夹",systemImage:"folder")}
                Button {model.folder(Runtime.exports)} label: {Label("导出文件夹",systemImage:"square.and.arrow.up")}
                Spacer()
                if model.journal.recording {
                    Button("正在记录连接") { page = "连接" }.foregroundStyle(mint)
                }
                if model.backingUp {
                    ProgressView().controlSize(.small)
                    Text("备份中")
                } else if !model.backupText.isEmpty {
                    Button(model.backupFailed || model.missedPause ? "查看备份提示" : "查看备份结果") { page = "备份与恢复" }
                        .foregroundStyle(model.backupFailed || model.missedPause ? .orange : mint)
                }
                Link("项目与帮助 ↗",destination:repo)
            }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary).padding(.horizontal,6)
        }
        .frame(minWidth:740,idealWidth:760,maxWidth:1100,minHeight:480,idealHeight:654,maxHeight:980)
        .padding(.horizontal,23).padding(.top,29).padding(.bottom,16)
        .background(LinearGradient(colors:[Color(red:0.065,green:0.16,blue:0.18),ink,Color(red:0.07,green:0.09,blue:0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(mint)
        .onAppear { model.start(profile: Profile(rawValue:choice), automatically: autoOpen) }
        .onDisappear { model.dashboardClosed() }
        .onChange(of: page) { _, _ in
            model.selectConnection(page == "连接")
            model.selectQuality(page == "扫描质量")
            if page == "版本" { model.refresh() }
            if page == "体检" { copied = false; model.inspect() }
        }
        .onChange(of: autoBackup) { _, _ in model.resetBackupTrigger() }
        .onReceive(update) {_ in model.refresh(full:false)}
        .alert("请检查运行环境",isPresented:Binding(get:{model.problem != nil},set:{if !$0 {model.problem=nil}})) {
            Button("好") {model.problem=nil}
        } message: {Text(model.problem ?? "")}
        .alert("切换本地客户端？",isPresented:Binding(get:{selectedClient != nil},set:{if !$0 {selectedClient = nil}}),
               presenting:selectedClient) { entry in
            Button("取消",role:.cancel) { selectedClient = nil }
            Button("切换") { selectedClient = nil; model.manageClient(entry) }
        } message: { entry in
            Text("将校验并启用 \(entry.version) 的本地副本，当前程序目录会保留。所有助手共用此客户端。请先另行备份项目，切换不会回退项目格式、设备固件或设置。")
        }
        .alert("重新准备兼容组件？",isPresented:$confirmRepair) {
            Button("取消",role:.cancel) {}
            Button("继续") { copied = false; model.inspect(repair:true) }
        } message: {
            Text("只处理助手的独立 Wine 副本。已有的旧副本会保留。请先保存项目并退出 Bambu Scan。")
        }
    }

    private func refreshPage() {
        if page == "体检" { copied = false; model.inspect() }
        if page == "扫描质量" { model.loadQuality(force:true) }
    }

    @ViewBuilder private var instructions: some View {
        if page == "备份与恢复" {
            Panel {
                Label("保留可恢复的项目",systemImage:"externaldrive.badge.checkmark").font(.headline)
                Text("1. 在 Bambu Scan 暂停并等写入结束，再点“备份最近项目”。")
                Text("2. 点击“从备份恢复”，选择含 project.bspr 的项目文件夹。")
                Text("3. 从 Bambu Scan 打开 D 盘中新建的 S1-Work 副本。保留备份原件。")
                Text("自动备份需要明确的正常暂停记录。蓝光混合跟踪、断连或日志不全时，请保存后手动备份。")
                    .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        } else {
            Text("首次安装").font(.headline)
            HStack {
                Label("1　Rosetta 2",systemImage:model.rosetta ? "checkmark.circle.fill":"circle")
                Spacer()
                Label("2　安装兼容层",systemImage:model.mac != nil ? "checkmark.circle.fill":"circle")
                Spacer()
                Label("3　导入扫描软件",systemImage:model.installed ? "checkmark.circle.fill":"circle")
            }.foregroundStyle(mint).font(.callout)
            if !model.rosetta {
                Link("按 Apple 的说明安装 Rosetta 2，完成后点刷新 ↗", destination:URL(string:"https://support.apple.com/zh-cn/102527")!)
            }
        }
    }

    @ViewBuilder private var setup: some View {
        Text(model.needsMac ? "准备兼容层" : "导入 Bambu Scan").font(.headline)
        Text(model.needsMac ? "从 GitHub 下载 macport 0.1.2（183 MB），校验后安装到你的应用程序目录。" : "从拓竹官网下载 01.00.00.50（1.17 GB），校验后在本机解包。请先确认适用的软件许可。")
            .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        HStack {
            Button("下载并安装…") {model.askDownload=true}.buttonStyle(.borderedProminent)
            Button(model.needsMac ? "选择本地 DMG…" : "选择本地 EXE…") {model.chooseFile()}
            Spacer()
            if model.running {Text("请先退出 Bambu Scan").foregroundStyle(.orange)}
        }.disabled(model.busy || model.running)
        .alert(model.needsMac ? "安装社区兼容层？" : "下载并解包拓竹软件？",isPresented:$model.askDownload) {
            Button("取消",role:.cancel){}
            Button("继续"){model.install()}
        } message: {
            Text(model.needsMac ? "来源为 GitHub 上的 Zhujingxi/bambu-scan-macport。它使用本地签名，未经 Apple 公证，请确认信任来源。" : "来源为拓竹 public-cdn.bblmw.cn。安装时不会更新设备固件。请在完成前保持助手运行。")
        }
    }
    @ViewBuilder private var settings: some View {
        HStack {
            Text("启动配置").font(.headline)
            Spacer()
            Toggle("打开助手时启动 Bambu Scan", isOn: $autoOpen)
                .toggleStyle(.switch).controlSize(.small).font(.callout)
                .help("启动助手时按住 Option 可临时跳过。已在运行时不会重启。")
        }
        Picker("启动配置",selection:$choice) {
            Text("自动").tag(-1)
            ForEach(Profile.allCases) { option in Text(option.label).tag(option.rawValue) }
        }.labelsHidden().pickerStyle(.segmented).controlSize(.large).disabled(model.busy || model.reconnect.isArmed)
        Text(choice == -1 && profile == .original ? "自动检查未通过。请到「体检」核对版本，再手动选择配置。" : (choice == -1 ? "自动选择「\(profile.label)」 · " : "") + profile.summary)
            .foregroundStyle(.secondary).font(.callout).lineLimit(2)
        if Runtime.usesChinesePaths(Locale.preferredLanguages.first) {
            Text(profile == .original ? "原版设置下请用英文和数字命名项目，避免红外扫描时路径读取失败。" :
                "启动时启用简体中文路径兼容。项目名建议保留默认值，避免表情和生僻字。")
                .font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            VStack(alignment:.leading,spacing:4) {
                Text(linkAdvice)
                Text(model.running ? (model.reconnect.isArmed || autoBackup ? "重连或自动备份需要助手保持运行，可最小化窗口。" : "退出助手后仍可扫描。更改配置下次启动生效。") : "首次启动需等待 Metal 编译完成。")
                    .foregroundStyle(.secondary)
            }
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            if model.reconnect.isArmed || (model.running && model.wiredID != nil && model.link != .online && !model.waitingForHandshake) {
                Button(model.reconnect.isArmed ? "取消重连" : "退出后自动重连") { model.toggleReconnect(Profile(rawValue:choice)) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!model.reconnect.isArmed && (model.checking || model.backingUp || model.busy))
                    .help("请先保存项目并正常退出。助手在五分钟内等待原 USB 设备，确认旧进程退出后启动一次。")
            } else {
                Button {model.launch(Profile(rawValue:choice))} label: {
                Label(model.running ? "Bambu Scan 运行中" : "启动 Bambu Scan",systemImage:model.running ? "checkmark" : "play.fill")
                    .fontWeight(.semibold).foregroundStyle(model.running || model.busy ? Color.white : ink).padding(.horizontal,6)
                }.controlSize(.large).buttonStyle(.borderedProminent).disabled(model.running || model.busy)
            }
        }
        if let note = model.reconnect.message {
            Label(note,systemImage:"arrow.triangle.2.circlepath").font(.callout).foregroundStyle(mint)
        }
    }
    @ViewBuilder private var resources: some View {
        HStack {
            Text("实时负载").font(.headline)
            if model.ready {
                Label(model.storage.label, systemImage:"internaldrive").font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            Text("过去 90 秒　·　每 3 秒采样").font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing:20) {
            HistoryCard(title:"扫描进程 CPU",unit:"%",color:mint,samples:model.history.samples,field:\.cpu,minimumScale:100)
            HistoryCard(title:"整机 GPU",unit:"%",color:.cyan,samples:model.history.samples,field:\.gpu,minimumScale:100)
            HistoryCard(title:"常驻内存合计",unit:"GiB",color:.purple,samples:model.history.samples,field:\.gib,minimumScale:Double(Runtime.ram))
            HistoryCard(title:model.showingInfrared ? "成功匹配" : "蓝光输入",unit:model.showingInfrared ? "次/秒" : "FPS",
                        color:.orange,samples:model.history.samples,field:\.input,minimumScale:model.showingInfrared ? (model.infrared?.combined == true ? 20 : 16) : 60)
        }
        if model.flowWarning == nil || !model.running {
            Text("CPU 每核计 100%，共享内存可能重复计入。" + (model.showingInfrared ? "曲线统计近期成功匹配消息，暂停或无新记录时留空。" : "输入按近 2 秒激光帧估算，暂停或无新数据时留空。"))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var compatibilityPanel: some View {
        let result = model.compatibility
        let known = result.state == .known
        let pending = result.state == .pending
        return Panel {
            HStack {
                Label(result.state.rawValue, systemImage: known ? "checkmark.seal" :
                        (pending ? "clock" : "exclamationmark.triangle"))
                    .foregroundStyle(known ? mint : (pending ? Color.secondary : .orange)).font(.headline)
                Spacer()
                if page == "版本" {
                    Button("重新核对") { model.refresh() }.disabled(model.busy)
                } else { Button("查看版本") { page = "版本" } }
            }
            Text(result.summary.components(separatedBy:"\n")[0]).font(.callout).monospacedDigit()
            Text(result.advice).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    @ViewBuilder private var clientPanel: some View {
        Panel {
            Label("有线实测记录",systemImage:"cable.connector").font(.headline)
            Text("固件 \(Compatibility.testedFirmware) · Bambu Scan \(Compatibility.clientVersion) · macport \(Compatibility.portVersion)")
                .monospacedDigit()
            Text("此前测试使用 M3 Max 和 USB 3 直连。其他固件请先短扫验证。助手不会写入设备固件。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        Panel {
            HStack {
                Label("本地客户端版本库",systemImage:"archivebox").font(.headline)
                Spacer()
                Button("保存当前副本") { model.manageClient(nil) }.disabled(!model.clientOK)
            }
            Text("仅保存客户端程序目录，约 1.5 GB。当前仅接受 01.00.00.50。不同副本共用项目和设置，不能替代项目备份。操作前请退出 Bambu Scan。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            ForEach(model.clients) { entry in
                HStack {
                    Text("Bambu Scan \(entry.version)").monospacedDigit()
                    Text(String(entry.seal.prefix(10))).font(.caption.monospaced()).foregroundStyle(.secondary)
                    Spacer()
                    Button("校验并切换") { selectedClient = entry }
                }
            }
            if !model.clientNote.isEmpty { Text(model.clientNote).font(.callout).foregroundStyle(mint) }
            if !model.clients.isEmpty {
                Button("在访达中显示") { NSWorkspace.shared.open(ClientShelf.local.root) }
            }
        }.disabled(model.running || model.busy || model.backingUp || model.checking || model.reconnect.isArmed)
    }

    @ViewBuilder private var connectionPage: some View {
        #if S1_WIRELESS_HOST
        Panel {
            HStack {
                Label("S1 热点直连 · 实验性", systemImage:"wifi").font(.headline)
                Spacer()
                Button("启动无线版") { model.launch(.tuned, wireless:true) }
                    .disabled(model.running || model.busy || model.backingUp || model.reconnect.isArmed ||
                              model.wiredID != nil || !model.installed || model.mac == nil)
                    .buttonStyle(.borderedProminent)
            }
            Text("先在原版完成登录并退出，拔下 USB。无线版使用均衡优化，仅本次生效。请为 S1 Wireless Lab 核对定位和本地网络权限，再从 Mac 加入 S1 热点。期间可能无法上网。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
        #endif
        Panel {
            HStack {
                Label("设备连接", systemImage:model.connection?.evidence.wirelessHandshake == true ? "wifi" : "cable.connector").font(.headline)
                Spacer()
                Text(linkLabel).fontWeight(.medium)
                    .foregroundStyle(model.flowStatus != nil ? .orange : (model.link == .online ? mint : .secondary))
                Button("重新检查") { model.refresh() }.disabled(model.busy)
            }
            if let s = model.connection {
                Grid(alignment:.leading, horizontalSpacing:22, verticalSpacing:9) {
                    GridRow { Text("Mac 识别").foregroundStyle(.secondary); Text(model.device) }
                    GridRow { Text("无线搜索").foregroundStyle(.secondary); Text(s.search) }
                    if let traffic = s.traffic {
                        GridRow {
                            Text("整机 Wi-Fi 接收").foregroundStyle(.secondary)
                            Text(traffic.rawValue).foregroundStyle(traffic == .receiveErrors ? .orange : Color.primary)
                        }
                    }
                    if model.wifiStatus != .off {
                        GridRow {
                            Text("系统 Wi-Fi 列表").foregroundStyle(.secondary)
                            switch model.wifiStatus {
                            case .observing: Text("观察中，暂未发现反复更新")
                            case .repeated: Text("近期反复更新，可能影响扫描流畅度").foregroundStyle(.orange)
                            case .unavailable: Text("无法接收系统通知，请手动收起网络列表")
                            case .off: EmptyView()
                            }
                        }
                    }
                    GridRow {
                        Text("设备握手").foregroundStyle(.secondary)
                        Text(s.handshake + (s.evidence.failedAttempts > 0 ? " · 近期有 \(s.evidence.failedAttempts) 条失败记录" : ""))
                    }
                    GridRow { Text("设备检查").foregroundStyle(.secondary); Text(s.checks).foregroundStyle(s.needsAttention ? .orange : Color.primary) }
                }.font(.body).fixedSize(horizontal:false,vertical:true)
                Divider()
                Text(linkAdvice).font(.callout)
                Text("连接信息来自近期日志，旧失败可能已恢复。无线握手确认或记录期间会统计整张网卡的接收情况，包含其他应用。助手不主动搜网，不读取网络名称或密码。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            } else { ProgressView("正在读取本次连接状态…").controlSize(.small) }
        }
        Panel {
            HStack {
                Label("离线连接记录", systemImage:"clock.arrow.circlepath").font(.headline)
                if model.journal.recording {
                    Text("已记录 \(model.journal.elapsed) 秒").foregroundStyle(mint).monospacedDigit()
                } else if !model.journal.events.isEmpty {
                    Text("已停止 · \(model.journal.events.count) 条").foregroundStyle(.secondary)
                }
                Spacer()
                Button(model.journal.recording ? "停止记录" : "开始记录") {
                    if !model.journal.recording && !model.journal.events.isEmpty { replaceRecording = true }
                    else { model.toggleJournal() }
                }.buttonStyle(.borderedProminent)
                Button("导出摘要…") { model.save(model.journal.report, name:"S1-connection.txt") }
                    .disabled(model.journal.events.isEmpty)
            }.alert("重新记录连接？",isPresented:$replaceRecording) {
                Button("取消",role:.cancel) {}
                Button("重新记录",role:.destructive) { model.toggleJournal() }
            } message: { Text("这会清空当前记录。需要保留请先导出。") }
            Text("每 3 秒检查一次，最多记录 15 分钟或 300 条变化。仅保存在内存中，退出前请导出。摘要不含网络名、地址、设备编号或原始日志。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            if !model.journal.events.isEmpty {
                Divider()
                Text("最近的变化").font(.callout.weight(.medium))
                ForEach(Array(model.journal.events.indices.suffix(5).reversed()), id:\.self) { i in
                    let event = model.journal.events[i]
                    HStack(alignment:.top) {
                        Text("+\(event.seconds)s").monospacedDigit().foregroundStyle(mint).frame(width:55,alignment:.leading)
                        Text(event.snapshot.summary).fixedSize(horizontal:false,vertical:true)
                    }.font(.caption)
                }
            }
        }
        Panel {
            Label("推荐 USB 3 直连 · 无线连接（实验性）",systemImage:"cable.connector").font(.headline)
            Text("长时间扫描优先使用原装数据线直连 Mac，等待 Bambu Scan 显示在线。下面的步骤仅用于无线测试。").font(.callout)
            Text("设备空闲时拔掉 USB。保持 Bambu Scan 打开，从菜单栏加入 S1 热点。收起网络列表并离开系统设置的 Wi-Fi 页面，等软件显示在线后再扫。期间可能无法上网，保存后请手动切回原网络。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func infraredDetails(_ ir: InfraredStats) -> some View {
        let phase: String = switch ir.state {
        case .scanning: "扫描中"
        case .pausing: "正在暂停"
        case .paused: ir.interrupted ? "断连后已暂停" : "已暂停"
        case .ended: "历史记录"
        }
        return VStack(alignment:.leading, spacing:10) {
            HStack {
                Label((ir.combined ? "蓝光混合 · " : "红外散斑 · ") + phase, systemImage:"viewfinder").font(.headline)
                Text(String(ir.start.dropLast(4))).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Button("备份最近项目") { model.backup() }
                    .disabled(ir.isActive || model.busy || model.backingUp || !model.installed)
                Button("导出统计…") { model.save(ir.matchingCSV, name:"S1-matching.csv") }
            }
            if ir.combined {
                Text("纹理 / 几何 / 标记点 · 此处按成功匹配次数统计，无法换算激光输入帧率。保存后请手动备份。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
            if ir.interrupted, let n = ir.silentSeconds {
                Text("设备离线前约 \(String(format:"%.2f",n)) 秒未见新的匹配结果。").font(.callout).foregroundStyle(.orange)
            }
            HStack(spacing:10) {
                stat("时长（秒）",String(format:"%.1f",ir.seconds))
                stat("成功消息",value(ir.successes))
                stat("失败消息",value(ir.failures))
                stat("成功次数 / 秒",ir.rate.map { String(format:"%.2f",$0) } ?? "—")
                stat("点云峰值",value(ir.pointPeak))
            }
            Divider()
            HStack(spacing:10) {
                stat("间隔超过 200 毫秒（次）",value(ir.longGaps))
                stat("最长间隔（毫秒）",value(ir.longestGapMS))
                stat("最多连续失败（次）",value(ir.peakFailures))
            }
            Text("间隔按主线程相邻匹配结果计算，包含失败。连续失败时仍在产生结果，可尝试移回已扫区域。两项都不能直接判断丢包。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Text((ir.complete ? "已核对本次暂停。" : "仅统计可读取的记录，区间可能不完整。") + "匹配消息不能代表已保存帧数或扫描质量。请在 Bambu Scan 完成并保存。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func infrared(_ reading: SpeckleStatus) -> some View {
        VStack(alignment:.leading, spacing:8) {
            HStack {
                Label("最近一次匹配记录",systemImage:"viewfinder").font(.headline)
                Text(String(reading.timestamp.dropLast(4))).foregroundStyle(.secondary).font(.caption).monospacedDigit()
                Spacer()
                Button("备份最近项目") { model.backup() }
                    .disabled(model.busy || model.backingUp || !model.installed)
            }
            Text("匹配成功记录　·　帧索引 \(reading.index)").font(.body.weight(.medium)).foregroundStyle(mint)
            Text("索引从 0 开始，无法据此确认保存帧数或点云质量。请在 Bambu Scan 中完成并保存，再手动备份。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    private var roundComparison: some View {
        let rows = model.rounds.rows
        return Panel {
            HStack {
                Label("本次暂停对比",systemImage:"tablecells").font(.headline)
                Spacer()
                Button("导出对比…") { model.save(model.rounds.csv, name:"S1-rounds.csv") }
            }
            Grid(alignment:.leading, horizontalSpacing:12, verticalSpacing:7) {
                GridRow {
                    Text("轮次"); Text("统计项"); Text("时长"); Text("速率")
                    Text("失败消息"); Text("点云峰值"); Text("最长间隔"); Text("暂停")
                }.foregroundStyle(.secondary)
                ForEach(Array(rows.indices.suffix(5).reversed()), id:\.self) { i in
                    let r = rows[i]
                    GridRow {
                        Text("\(i+1)"); Text(r.label)
                        Text(r.seconds < 0 ? "—" : String(format:"%.1f 秒",r.seconds))
                        Text(r.rate.map { String(format:"%.2f ",$0) + r.unit } ?? "—")
                        Text(value(r.failures)); Text(value(r.peak))
                        Text(r.longestGapMS < 0 ? "—" : String(format:"%.2f 秒", Double(r.longestGapMS) / 1000))
                            .help("匹配结果间隔超过 200 毫秒的次数为 \(value(r.longGaps))，连续失败峰值为 \(value(r.peakFailures))。")
                        Text(r.interrupted ? "遇到断连" : "已暂停").foregroundStyle(r.interrupted ? .orange : Color.primary)
                    }
                }
            }.font(.callout).monospacedDigit()
            Text("显示最近 5 段，最多保留 12 段。最长间隔按主线程匹配消息计算，无法据此判断无线丢包。蓝光输入帧率和匹配次数不能直接比较。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    @ViewBuilder private var qualityPage: some View {
        if let ir = model.infrared { Panel { infraredDetails(ir) } }
        else if let current = model.recentInfrared { Panel { infrared(current) } }
        if !model.rounds.rows.isEmpty { roundComparison }
        Panel {
            HStack {
                Text(model.showingInfrared ? "激光帧历史记录" : "最近一段激光输入").font(.headline)
                Spacer()
                if model.analyzing { ProgressView().controlSize(.small) }
                Button("重新分析") {model.loadQuality(force:true)}.disabled(model.analyzing)
                if let q = model.quality {
                    Menu("导出报告") {
                        Button("文本报告…") { model.save(q.text, name:"S1-quality.txt") }
                        Button("逐秒 CSV…") { model.save(q.csv, name:"S1-quality.csv") }
                    }.fixedSize()
                }
            }
            if let q = model.quality {
                HStack {
                    stat("输入帧",value(q.frames))
                    stat("可核对标记帧",value(q.matchedMarkers))
                    stat("零标记帧",value(q.zeroMarkers))
                    stat("匹配失败消息",value(q.observedFailures))
                    stat("每百帧失败消息",model.stats?.failureRatio.map { String(format:"%.1f",$0*100) } ?? "—")
                }
                if let advice = q.advice {
                    Label(advice,systemImage:"lightbulb").font(.callout).foregroundStyle(mint)
                }
                if !q.complete {
                    Text("采集中或部分记录缺失，已观察到的消息数无法代表完整结果。")
                        .foregroundStyle(.secondary).font(.callout)
                }
            } else if !model.analysisNote.isEmpty { Text(model.analysisNote).foregroundStyle(.secondary) }
        }
        if let report = model.quality {
            Panel { QualityChart(report:report) }
            Panel {
                Text("建议复查的时段").font(.headline)
                if report.hotspots.isEmpty {
                    Text("现有日志中没有可定位的问题时段。").foregroundStyle(.secondary)
                }
                ForEach(report.hotspots) { s in
                    HStack(alignment:.top) {
                        Text(s.label).fontWeight(.medium).foregroundStyle(.orange).frame(width:100,alignment:.leading)
                        Text(s.summary).fixedSize(horizontal:false,vertical:true)
                    }.font(.callout.monospacedDigit())
                }
                Divider()
                Text("标记数按唯一帧号核对，失败消息按记录时间统计。缺少标记记录与识别到零个标记点分开显示。报告只包含相对时间和统计结果。")
                    .foregroundStyle(.secondary).font(.caption).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private func severity(_ level: DiagnosticLevel) -> Color {
        switch level {
        case .ok: return mint
        case .warning: return .orange
        case .error: return .red
        case .info: return .cyan
        }
    }

    @ViewBuilder private var diagnosticPage: some View {
        Panel {
            HStack {
                if model.checking { ProgressView().controlSize(.small) }
                Text(model.checking ? "检查运行环境…" : model.diagnostic?.headline ?? "本机体检").font(.headline)
                Spacer()
                Button("重新检查") { copied = false; model.inspect() }.disabled(model.checking || model.busy)
                if let report = model.diagnostic {
                    Button(copied ? "已复制摘要" : "复制脱敏摘要") {
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(report.summary,forType:.string)
                    }.disabled(model.checking)
                }
            }
            if let report = model.diagnostic {
                Text("自动选择「\(report.recommended.label)」 · " + report.reason).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
                if report.canRepair {
                    Button(report.repairTitle) { confirmRepair = true }
                        .disabled(model.busy || model.checking || model.running || model.backingUp)
                        .buttonStyle(.borderedProminent)
                }
            }
            if !model.diagnosticNote.isEmpty { Text(model.diagnosticNote).fixedSize(horizontal:false,vertical:true) }
        }
        if let report = model.diagnostic {
            Panel {
                ForEach(report.items) { item in
                    HStack(alignment:.top,spacing:12) {
                        Text(item.level.rawValue).font(.caption.weight(.semibold))
                            .foregroundStyle(severity(item.level))
                            .frame(width:52,height:21)
                            .background(severity(item.level).opacity(0.11),in:Capsule())
                        Text(item.title).frame(width:132,alignment:.leading)
                        VStack(alignment:.leading,spacing:4) {
                            Text(item.detail)
                            if !item.advice.isEmpty { Text(item.advice).font(.callout).foregroundStyle(.secondary) }
                        }.fixedSize(horizontal:false,vertical:true)
                        Spacer(minLength:0)
                    }
                    if item.id != report.items.last?.id { Divider() }
                }
            }
        }
        Panel {
            Label("无线连接（实验性）",systemImage:"wifi").font(.headline)
            Text("先保存项目，核对 macport 的定位和本地网络权限。从菜单栏加入 S1 热点后，请收起列表并离开系统设置的 Wi-Fi 页面。期间可能无法上网，结束后请手动切回原网络。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Text("体检只反映检查时的状态，切换连接后请点“重新检查”。").font(.caption)
            Divider()
            Label("红外散斑", systemImage:"viewfinder").font(.headline)
            Text("「均衡优化」包含实验性红外内存兼容。请先保存项目，选「红外散斑」并短扫暂停，确认正常后再长扫。")
                .foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        }
    }

    @ViewBuilder private var backups: some View {
        HStack {
            Text("本机备份").font(.headline)
            Spacer()
            Text(model.storage.label).foregroundStyle(.secondary).font(.callout)
        }
        HStack {
            Toggle("暂停后自动备份",isOn:$autoBackup).toggleStyle(.switch).disabled(model.backingUp)
                .controlSize(.small).font(.callout)
            Spacer()
            Button("备份最近项目") { model.backup() }
                .disabled(model.busy || model.backingUp || !model.installed || model.infrared?.isActive == true)
                .help("按最近写入的非空 EPJ 选择项目。请先暂停，等写入结束。")
            Button("校验备份…") { model.makeWorkingCopy(verifyOnly:true) }
                .disabled(model.busy || model.backingUp)
            Button("从备份恢复…") { model.makeWorkingCopy() }
                .disabled(model.busy || model.backingUp || !model.installed)
                .help("在 D 盘创建新的工作副本。不会覆盖当前项目或原始备份。")
            Button("查看备份") { model.folder(model.backupFolder) }.disabled(!model.hasBackups)
        }
        if !model.backupText.isEmpty {
            Text(model.backupText).font(.callout)
                .foregroundStyle(model.backupFailed ? .orange : mint).lineLimit(2)
                .help(model.backupText)
        }
        if model.missedPause {
            HStack {
                Label("之前有一项备份操作未确认完成，请检查项目并手动备份。", systemImage:"exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout)
                Spacer()
                Button("知道了") { model.missedPause = false }
            }
        }
        Text("新备份包含 SHA-256 校验单，移动时请保留整个时间戳目录。旧备份只能检查结构和可读性。")
            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
        Text(autoBackup ? "保持助手运行。自动备份上限 20 GB，暂停副本可能无法建网，请仍在 Bambu Scan 中完成并保存。" :
             "请先完成并保存扫描。暂停副本可能无法建网，直接改写可能丢失数据，请用「从备份恢复」。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
    }

    @ViewBuilder private var results: some View {
        if let ir = model.infrared { infraredDetails(ir) }
        else if let current = model.recentInfrared { infrared(current) }
        else { blueResults }
    }

    @ViewBuilder private var blueResults: some View {
        HStack {
            Text("最近一次蓝光扫描").font(.headline)
            if let s = model.stats {
                Text(String(s.start.dropLast(4))).foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
            Spacer()
            Button("备份最近项目") { model.backup() }
                .disabled(model.busy || model.backingUp || !model.installed)
            Button("导出统计…") {model.export()}.disabled(model.stats == nil)
        }
        if let s = model.stats {
            HStack(spacing:10) {
                stat("激光帧 / 秒",s.fps < 0 ? "—" : String(format:"%.2f",s.fps))
                stat("激光帧数",value(s.frames))
                stat("标记点峰值",value(s.markerMax))
                stat("匹配失败次数",value(s.failures))
                stat("点云峰值",value(s.pointPeak))
            }
            if let advice = s.advice {
                Label(advice,systemImage:"viewfinder.circle").font(.callout)
                    .foregroundStyle(mint).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:8) {
                Image(systemName:"info.circle")
                Text(s.coverageAdvice ?? (s.complete ? "已检测到暂停或结束。输入帧率无法说明拼接质量或保存状态。" : "采集中或日志不完整。横线表示缺少数据。"))
                    .fixedSize(horizontal:false,vertical:true)
            }.foregroundStyle(.secondary).font(.callout)
        } else {
            Text("暂无可读的蓝光帧或匹配记录。扫描后可在这里查看统计。")
                .foregroundStyle(.secondary).padding(.vertical,16)
        }
    }
    private func value(_ number:Int) -> String {number < 0 ? "—" : number.formatted()}
    private func stat(_ label:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:6) {
            Text(label).font(.callout).foregroundStyle(.secondary)
            Text(value).font(.system(size:21,weight:.semibold,design:.rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
}
