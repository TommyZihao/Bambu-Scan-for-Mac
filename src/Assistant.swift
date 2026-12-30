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
    private var profile: Profile { Profile(rawValue:choice) ?? .recommended(memory: Runtime.ram) }
    private var linkLabel: String {
        model.link == .online && !model.device.hasPrefix("S1") ? "日志曾显示在线" : model.link.rawValue
    }
    private let update = Timer.publish(every:3,on:.main,in:.common).autoconnect()
    var body: some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:12) {
                Image(nsImage:NSApplication.shared.applicationIconImage).resizable().frame(width:54,height:54)
                VStack(alignment:.leading,spacing:5) {
                    Text("S1 扫描助手").font(.system(size:25,weight:.bold))
                    Text("社区兼容版  ·  \(Runtime.metal?.name ?? "Mac")  ·  \(Runtime.ram) GB").foregroundStyle(.secondary)
                }
                Spacer()
                Button {model.refresh()} label:{Label("刷新",systemImage:"arrow.clockwise")}
                    .disabled(model.busy).keyboardShortcut("r")
            }
            HStack(spacing:18) {
                Label(model.device,systemImage:"cable.connector")
                    .foregroundStyle(model.device.hasPrefix("S1") ? mint : .secondary)
                Divider().frame(height:15)
                Label(model.running ? linkLabel : "Bambu Scan 未启动",systemImage:"waveform.path.ecg")
                    .foregroundStyle(model.link == .online && model.running && model.device.hasPrefix("S1") ? mint : .white.opacity(0.78))
                Spacer()
                Label(model.rosetta ? "Rosetta 2" : "检查 Rosetta",systemImage:model.rosetta ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(.secondary)
            }.font(.callout).padding(.horizontal,7)
            Panel {
                if !model.ready {
                    ProgressView("正在检查本机环境…").padding()
                } else if !model.rosetta {
                    Text("需要 Rosetta 2").font(.headline)
                    Text("请按 Apple 的说明安装 Rosetta，然后点刷新。")
                    Link("打开 Apple 安装说明 ↗", destination:URL(string:"https://support.apple.com/zh-cn/102527")!)
                } else if model.setup {
                    setup
                } else {
                    settings
                }
                if model.busy {
                    HStack{ProgressView().controlSize(.small);Text(model.message).font(.callout)}
                }
            }
            Panel {
                resources
                Divider()
                results
            }
            Panel { backups }
            HStack(spacing:20) {
                Button {model.folder(Runtime.projects)} label: {Label("项目文件夹",systemImage:"folder")}
                Button {model.folder(Runtime.exports)} label: {Label("导出文件夹",systemImage:"square.and.arrow.up")}
                Spacer()
                Link("项目与帮助 ↗",destination:repo)
            }.buttonStyle(.plain).font(.callout).foregroundStyle(.secondary).padding(.horizontal,6)
        }
        .frame(width:680).padding(.horizontal,26).padding(.top,30).padding(.bottom,22)
        .background(LinearGradient(colors:[Color(red:0.065,green:0.16,blue:0.18),ink,Color(red:0.07,green:0.09,blue:0.14)],startPoint:.topLeading,endPoint:.bottomTrailing).ignoresSafeArea())
        .preferredColorScheme(.dark).tint(mint)
        .onAppear { model.start(profile: profile, automatically: autoOpen) }
        .onChange(of: autoBackup) { _, _ in model.resetBackupTrigger() }
        .onReceive(update) {_ in model.refresh(full:false)}
        .alert("请检查运行环境",isPresented:Binding(get:{model.problem != nil},set:{if !$0 {model.problem=nil}})) {
            Button("好") {model.problem=nil}
        } message: {Text(model.problem ?? "")}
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
        }.labelsHidden().pickerStyle(.segmented).controlSize(.large).disabled(model.busy)
        Text((choice == -1 ? "自动选择「\(profile.label)」 · " : "") + profile.summary)
            .foregroundStyle(.secondary).font(.callout).lineLimit(2)
        HStack {
            VStack(alignment:.leading,spacing:4) {
                Text(Device.advice(status:model.device,link:model.link))
                Text(model.running ? "已在运行，无需再次启动。更改配置下次启动生效。" : "首次启动需等待 Metal 编译完成。")
                    .foregroundStyle(.secondary)
            }
                .font(.callout).foregroundStyle(.secondary)
            Spacer()
            Button {model.launch(profile)} label: {
                Label(model.running ? "Bambu Scan 运行中" : "启动 Bambu Scan",systemImage:model.running ? "checkmark" : "play.fill")
                    .fontWeight(.semibold).foregroundStyle(model.running || model.busy ? Color.white : ink).padding(.horizontal,6)
            }.controlSize(.large).buttonStyle(.borderedProminent).disabled(model.running || model.busy)
        }
    }
    @ViewBuilder private var resources: some View {
        HStack(spacing:10) {
            stat("扫描软件 CPU", percent(model.live.cpuPercent))
            stat("常驻内存合计", model.live.residentBytes.map {
                String(format:"%.2f GiB",Double($0) / 1_073_741_824)
            } ?? "—")
            stat("整机 GPU", percent(model.live.systemGPUPercent))
            stat("每百帧匹配失败", model.stats?.failureRatio.map { String(format:"%.1f 次", $0 * 100) } ?? "—")
        }
        Text("CPU 每核计 100%，内存可能重复计入共享页。匹配失败按最近扫描的激光帧数折算。")
            .font(.caption).foregroundStyle(.secondary)
    }

    private func percent(_ value: Double?) -> String {
        value.map { String(format: "%.0f%%", $0) } ?? "—"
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
        HStack {
            Text("最近一次激光扫描").font(.headline)
            if let s = model.stats {
                Text(String(s.start.dropLast(4))).foregroundStyle(.secondary).font(.caption).monospacedDigit()
            }
            Spacer()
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
            Text("扫描后会在此显示本机日志中的激光帧数、标记点和点云统计。")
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
