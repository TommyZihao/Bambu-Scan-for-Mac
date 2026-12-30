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
    @State private var confirmRepair = false
    private var profile: Profile { Profile(rawValue:choice) ?? model.automaticProfile }
    private var linkLabel: String {
        model.link == .online && !model.device.hasPrefix("S1") ? "软件已握手 · 请核对连接方式" : model.link.rawValue
    }
    private var linkAdvice: String {
        if model.wiredID != nil && model.running {
            if model.waitingForHandshake {
                return "USB 已接入，等待软件握手。助手会先等 \(Int(HandshakeGrace.duration)) 秒。"
            }
            if model.link == .unknown || model.link == .waiting {
                return "尚未确认本次握手。请先核对 Bambu Scan 的设备状态。"
            }
        }
        return Device.advice(status: model.device, link: model.link)
    }
    private let update = Timer.publish(every:3,on:.main,in:.common).autoconnect()
    var body: some View {
        VStack(spacing:14) {
            HStack(spacing:12) {
                Image(nsImage:NSApplication.shared.applicationIconImage).resizable().frame(width:50,height:50)
                VStack(alignment:.leading,spacing:4) {
                    Text("S1 扫描助手").font(.system(size:23,weight:.bold))
                    Text("\(Runtime.metal?.name ?? "Mac")  ·  \(Runtime.ram) GB  ·  社区版 \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment:.trailing, spacing:4) {
                    Label(model.running ? linkLabel : "Bambu Scan 未启动",systemImage:"waveform.path.ecg")
                        .foregroundStyle(model.link == .online && model.running ? mint : .white.opacity(0.85))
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
                ForEach(["总览", "扫描质量", "体检", "备份与恢复"], id:\.self) { Text($0).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.large)
            if model.busy {
                HStack { ProgressView().controlSize(.small); Text(model.message).font(.callout); Spacer() }
            }
            ScrollView {
                VStack(alignment:.leading, spacing:12) {
                    switch page {
                    case "扫描质量":
                        qualityPage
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
                if model.backingUp {
                    ProgressView().controlSize(.small)
                    Text("备份中")
                } else if !model.backupText.isEmpty {
                    Button(model.backupFailed ? "查看备份提示" : "查看备份结果") { page = "备份与恢复" }
                        .foregroundStyle(model.backupFailed ? .orange : mint)
                }
                Link("项目与帮助 ↗",destination:repo)
            }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary).padding(.horizontal,6)
        }
        .frame(minWidth:740,idealWidth:760,maxWidth:1100,minHeight:480,idealHeight:654,maxHeight:980)
        .padding(.horizontal,23).padding(.top,29).padding(.bottom,16)
        .background(LinearGradient(colors:[Color(red:0.065,green:0.16,blue:0.18),ink,Color(red:0.07,green:0.09,blue:0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(mint)
        .onAppear { model.start(profile: Profile(rawValue:choice), automatically: autoOpen) }
        .onChange(of: page) { _, _ in
            model.selectQuality(page == "扫描质量")
            if page == "体检" { copied = false; model.inspect() }
        }
        .onChange(of: autoBackup) { _, _ in model.resetBackupTrigger() }
        .onReceive(update) {_ in model.refresh(full:false)}
        .alert("请检查运行环境",isPresented:Binding(get:{model.problem != nil},set:{if !$0 {model.problem=nil}})) {
            Button("好") {model.problem=nil}
        } message: {Text(model.problem ?? "")}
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
                Text("自动备份依赖蓝光暂停记录，请保持助手运行。红外散斑请手动保存和备份。若系统崩溃，尚未写入磁盘的修改可能丢失。")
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
            Spacer()
            Text("过去 90 秒　·　每 3 秒采样").font(.caption).foregroundStyle(.secondary)
        }
        HStack(spacing:20) {
            HistoryCard(title:"扫描进程 CPU",unit:"%",color:mint,samples:model.history.samples,field:\.cpu,minimumScale:100)
            HistoryCard(title:"整机 GPU",unit:"%",color:.cyan,samples:model.history.samples,field:\.gpu,minimumScale:100)
            HistoryCard(title:"常驻内存合计",unit:"GiB",color:.purple,samples:model.history.samples,field:\.gib,minimumScale:Double(Runtime.ram))
            HistoryCard(title:"蓝光输入",unit:"FPS",color:.orange,samples:model.history.samples,field:\.input,minimumScale:60)
        }
        if let warning = model.history.warning {
            Label(warning,systemImage:"viewfinder.circle").foregroundStyle(.orange).font(.callout)
        } else {
            Text("CPU 每核计 100%，内存可能重复计入共享页。输入按近 2 秒激光帧估算，暂停或无新数据时留空。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func infrared(_ reading: SpeckleStatus) -> some View {
        VStack(alignment:.leading, spacing:8) {
            HStack {
                Label("最近一次红外散斑匹配",systemImage:"viewfinder").font(.headline)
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

    @ViewBuilder private var qualityPage: some View {
        if let current = model.recentInfrared { Panel { infrared(current) } }
        Panel {
            HStack {
                Text(model.recentInfrared == nil ? "最近一段蓝光扫描" : "蓝光历史记录").font(.headline)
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
            Label("无线连接",systemImage:"wifi").font(.headline)
            Text("先保存项目，在 Bambu Scan 中选择无线连接。请按系统提示允许定位与本地网络访问。连接 S1 热点时，Mac 可能无法继续通过 Wi-Fi 上网。")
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
            Toggle("暂停后自动备份",isOn:$autoBackup).toggleStyle(.switch)
                .controlSize(.small).font(.callout)
            Spacer()
            Button("备份最近项目") { model.backup() }
                .disabled(model.busy || model.backingUp || !model.installed)
                .help("按最近写入的非空 EPJ 选择项目。请先暂停，等写入结束。")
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
        Text(autoBackup ? "保持助手运行。自动备份上限 20 GB，暂停副本可能无法建网，请仍在 Bambu Scan 中完成并保存。" :
             "请先完成并保存扫描。暂停副本可能无法建网，直接改写可能丢失数据，请用「从备份恢复」。")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
    }

    @ViewBuilder private var results: some View {
        if let current = model.recentInfrared { infrared(current) } else { blueResults }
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
            Text("这里显示蓝光扫描的帧数、标记点和点云统计。红外散斑请在 Bambu Scan 查看。")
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
