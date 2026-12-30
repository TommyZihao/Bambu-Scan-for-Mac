import SwiftUI

struct HistoryCard: View {
    let title: String
    let unit: String
    let color: Color
    let samples: [PerformanceHistory.Sample]
    let field: KeyPath<PerformanceHistory.Sample, Double?>
    let minimumScale: Double
    var body: some View {
        let current = samples.last.flatMap { $0[keyPath: field] }
        let peak = samples.compactMap { $0[keyPath: field] }.max()
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(title).foregroundStyle(.secondary).font(.callout)
            }
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(current.map { String(format:unit == "GiB" ? "%.2f" : "%.1f", $0) } ?? "—")
                    .font(.system(size: 22, weight: .semibold, design: .rounded))
                    .monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                Text(unit).font(.caption).foregroundStyle(.secondary)
            }
            Canvas { context, size in
                let scale = max(1, minimumScale, peak ?? 0)
                let last = samples.last?.time ?? 0
                var baseline = Path()
                for fraction in [0.0, 0.5, 1.0] {
                    baseline.move(to: CGPoint(x:0, y:size.height*fraction))
                    baseline.addLine(to: CGPoint(x:size.width, y:size.height*fraction))
                }
                context.stroke(baseline, with: .color(.white.opacity(0.10)), lineWidth: 0.8)
                var prior: PerformanceHistory.Sample?
                for item in samples {
                    defer { prior = item }
                    guard let value = item[keyPath: field] else { continue }
                    func point(_ t: Double, _ v: Double) -> CGPoint {
                        CGPoint(x:size.width*(1-(last-t)/PerformanceHistory.extent),
                                y:size.height*(1-v/scale))
                    }
                    let p = point(item.time, value)
                    if let prior, item.time - prior.time <= 6, let previous = prior[keyPath: field] {
                        let a = point(prior.time, previous)
                        var line = Path()
                        line.move(to:a)
                        line.addLine(to:p)
                        context.stroke(line, with:.color(color), style:.init(lineWidth:1.9,lineCap:.round))
                        line.addLine(to:CGPoint(x:p.x,y:size.height))
                        line.addLine(to:CGPoint(x:a.x,y:size.height))
                        line.closeSubpath()
                        context.fill(line, with:.color(color.opacity(0.12)))
                    }
                    context.fill(Path(ellipseIn: CGRect(x:p.x-1.8,y:p.y-1.8,width:3.6,height:3.6)), with:.color(color))
                }
            }.frame(height: 34).padding(.vertical, 3)
        }.frame(maxWidth:.infinity, alignment:.leading)
            .help(peak.map { "最近 90 秒峰值 " + String(format:"%.2f ",$0) + unit } ?? "等待采样")
    }
}

/// Scroll horizontally for long recordings. Only visible columns create buttons.
struct QualityChart: View {
    let report: ScanQuality
    @State private var inspected: Int?
    var body: some View {
        let ceiling = Double(max(1, report.segments.map(\.frames).max() ?? 1))
        let selected = report.segments.first { $0.second == inspected } ?? report.hotspots.first ?? report.segments.first
        VStack(alignment:.leading, spacing:10) {
            HStack(spacing:16) {
                Text("逐秒输入").font(.headline)
                Spacer()
                Label("有标记", systemImage:"circle.fill").foregroundStyle(.mint)
                Label("零标记",systemImage:"circle.fill").foregroundStyle(.orange)
                Label("标记记录未知",systemImage:"circle.fill").foregroundStyle(.secondary)
            }.font(.caption)
            ScrollView(.horizontal) {
                LazyHStack(alignment:.bottom, spacing:2) {
                    ForEach(report.segments) { s in
                        let verified = max(0, s.matchedMarkers)
                        let zero = max(0, s.zeroMarkers)
                        let active = selected?.id == s.id
                        Button {
                            inspected = s.id
                        } label: {
                            VStack(spacing: 0) {
                                Spacer(minLength:0)
                                Rectangle().fill(.gray.opacity(0.6)).frame(height:88*Double(s.frames-verified)/ceiling)
                                Rectangle().fill(.orange).frame(height:88*Double(zero)/ceiling)
                                Rectangle().fill(.mint).frame(height:88*Double(verified-zero)/ceiling)
                                Rectangle().fill(active ? Color.white : Color.clear).frame(height:3).padding(.top,3)
                            }.frame(width:10,height:100).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(s.label + "　" + s.summary)
                            .accessibilityLabel(s.label + "　" + s.summary)
                            .onHover { over in if over { inspected = s.id } }
                    }
                }.frame(height:101)
            }.frame(height:114)
            if let selected {
                Text(selected.label + "　" + selected.summary)
                    .font(.callout.monospacedDigit()).fixedSize(horizontal:false,vertical:true)
            }
            Text("从首帧开始每秒一列，末列可能不足一秒。移动指针或点按查看详情。")
                .foregroundStyle(.secondary).font(.caption)
        }
    }
}
