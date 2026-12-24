import SwiftUI

// 跨页面共享的坐标 A / B 百分比配置
final class CoordState: ObservableObject {
    @Published var x1: String = "50.0"
    @Published var y1: String = "50.0"
    @Published var x2: String = "50.0"
    @Published var y2: String = "65.0"

    var aPair: (Double, Double) {
        (min(100.0, max(0.0, Double(x1) ?? 50.0)), min(100.0, max(0.0, Double(y1) ?? 50.0)))
    }
    var bPair: (Double, Double) {
        (min(100.0, max(0.0, Double(x2) ?? 50.0)), min(100.0, max(0.0, Double(y2) ?? 65.0)))
    }
}

struct PositionPreset: Identifiable, Codable {
    let id: UUID
    var name: String
    var x: Double
    var y: Double
}

struct ContentView: View {
    @StateObject private var ocrVM = OCRViewModel()
    @StateObject private var coordState = CoordState()

    var body: some View {
        TabView {
            TimeHomeView()
                .tabItem { Label("定时点击", systemImage: "clock.fill") }

            CoordView()
                .tabItem { Label("坐标点击", systemImage: "scope") }

            OCRTabView()
                .tabItem { Label("文字识别", systemImage: "text.viewfinder") }

            DeviceLogView()
                .tabItem { Label("设备日志", systemImage: "antenna.radiowaves.left.and.right") }

            LiveScreenOCRView()
                .tabItem { Label("实时找字", systemImage: "eye.fill") }
        }
        .environmentObject(ocrVM)
        .environmentObject(coordState)
    }
}

// MARK: - 页签 1：定时点击（时间放最上面）

struct TimeHomeView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var coordState: CoordState

    @State private var targetHour: String = "20"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMs: String = "0"
    @State private var earlyMsText: String = "0" // 提前量(ms)，正数提前触发，负数延后
    @State private var aOnlyTimes: Int = 3       // 先单独点 A 的次数
    @State private var ifPassedTomorrow: Bool = true
    @State private var mode: Int = 0             // 0=单A 1=A↔B 2=先A后AB 3=当前光标
    @State private var intervalMs: Double = 100
    @State private var infinite: Bool = false
    @State private var times: Int = 10
    @State private var showAlert = false

    private var earlyMsClamped: Int64 {
        let raw = Int64(earlyMsText) ?? 0
        return min(60000, max(-5000, raw))
    }

    private func computeTargetMs() -> Int64? {
        guard let h = Int(targetHour), (0...23).contains(h),
              let m = Int(targetMin), (0...59).contains(m),
              let s = Int(targetSec), (0...59).contains(s) else { return nil }
        let msOff = Int(targetMs) ?? 0
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = h; comps.minute = m; comps.second = s
        guard let base = Calendar.current.date(from: comps) else { return nil }
        var ts = base.timeIntervalSince1970 + Double(msOff) / 1000.0
        let nowTs = Date().timeIntervalSince1970
        if ts <= nowTs - 0.05 {
            if ifPassedTomorrow { ts += 86400 } else { return nil }
        }
        return Int64((ts * 1000.0).rounded())
    }

    private func computeActualFireMs() -> Int64? {
        guard let t = computeTargetMs() else { return nil }
        return t - earlyMsClamped
    }

    private func setQuickTarget(_ date: Date) {
        let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        targetHour = String(format: "%02d", c.hour ?? 0)
        targetMin = String(format: "%02d", c.minute ?? 0)
        targetSec = String(format: "%02d", c.second ?? 0)
        targetMs = String((Int(round(Double(c.nanosecond ?? 0) / 1_000_000.0))) % 1000)
    }

    private func doStartImmediate() {
        let tCount = infinite ? 0 : times
        let a = coordState.aPair
        let b = coordState.bPair
        if mode == 0 {
            ble.startPositionAutoClick(xPercent: a.0, yPercent: a.1, intervalMs: Int(intervalMs), times: tCount)
        } else if mode == 1 {
            ble.startDualClick(x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, intervalMs: Int(intervalMs), rounds: tCount)
        } else if mode == 2 {
            ble.startABSequence(x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1,
                                intervalMs: Int(intervalMs), aOnlyCount: aOnlyTimes, abRounds: tCount)
        } else {
            ble.startAutoClick(intervalMs: Int(intervalMs), times: tCount)
        }
    }

    private func doStartScheduled() {
        guard let actualMs = computeActualFireMs() else {
            showAlert = true
            return
        }
        let tCount = infinite ? 0 : times
        let a = coordState.aPair
        let b = coordState.bPair
        // 传入固件的 actualMs 已扣除提前量，由 ESP32 在该实际时刻准点触发
        if mode == 0 {
            ble.startTimeSyncedClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), times: tCount, usePosition: true, xPercent: a.0, yPercent: a.1, resyncBefore: true)
        } else if mode == 1 {
            ble.startTimeSyncedDualClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), rounds: tCount, x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, resyncBefore: true)
        } else if mode == 2 {
            ble.startTimeSyncedABSequence(targetEpochMs: actualMs, intervalMs: Int(intervalMs), aOnlyCount: aOnlyTimes, abRounds: tCount, x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, resyncBefore: true)
        } else {
            ble.startTimeSyncedClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), times: tCount, usePosition: false, xPercent: 0, yPercent: 0, resyncBefore: true)
        }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("当前时间 / 目标时刻（含提前点击量）")) {
                    TimelineView(.periodic(from: Date(), by: 0.05)) { ctx in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("现在：" + ContentViewTimeText.format(ctx.date))
                                .font(.system(size: 19, weight: .semibold, design: .monospaced))
                            if ble.isScheduledWaiting && ble.scheduledTargetEpochMs > 0 {
                                let remain = Double(ble.scheduledTargetEpochMs) / 1000.0 - ctx.date.timeIntervalSince1970
                                Text(remain > 0 ? String(format: "距实际触发还剩 %.2f 秒", remain) : "正在触发...")
                                    .font(.caption).foregroundColor(.orange)
                            }
                        }
                    }
                    HStack(spacing: 5) {
                        TextField("时", text: $targetHour).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text(":")
                        TextField("分", text: $targetMin).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text(":")
                        TextField("秒", text: $targetSec).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text("+")
                        TextField("ms", text: $targetMs).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                        Text("毫秒").font(.caption).foregroundColor(.secondary)
                    }
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button("+10秒") { setQuickTarget(Date().addingTimeInterval(10)); ifPassedTomorrow = false }.buttonStyle(.bordered).font(.caption)
                            Button("+30秒") { setQuickTarget(Date().addingTimeInterval(30)); ifPassedTomorrow = false }.buttonStyle(.bordered).font(.caption)
                            Button("下一整分") {
                                let next = Calendar.current.date(byAdding: .minute, value: 1, to: Date())!
                                let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: next)
                                setQuickTarget(Calendar.current.date(from: c) ?? next)
                                targetMs = "0"; ifPassedTomorrow = true
                            }.buttonStyle(.bordered).font(.caption)
                            Button("20:00") { targetHour="20"; targetMin="00"; targetSec="00"; targetMs="0"; ifPassedTomorrow=true }.buttonStyle(.bordered).font(.caption)
                        }
                    }

                    HStack(spacing: 8) {
                        Text("提前量：").font(.subheadline)
                        TextField("0", text: $earlyMsText)
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.center)
                            .textFieldStyle(.roundedBorder).frame(width: 62)
                        Text("ms").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("0") { earlyMsText = "0" }.font(.caption2).buttonStyle(.bordered)
                        Button("50") { earlyMsText = "50" }.font(.caption2).buttonStyle(.bordered)
                        Button("100") { earlyMsText = "100" }.font(.caption2).buttonStyle(.bordered)
                        Button("200") { earlyMsText = "200" }.font(.caption2).buttonStyle(.bordered)
                    }
                    HStack {
                        Text(earlyMsClamped >= 0
                             ? "提前 \(earlyMsClamped) ms 触发（正数提前，负数延后）"
                             : "延后 \(-earlyMsClamped) ms 触发")
                            .font(.caption2).foregroundColor(.secondary)
                        Spacer()
                        if let fireMs = computeActualFireMs() {
                            Text("实际触发 " + ContentViewTimeText.format(Date(timeIntervalSince1970: Double(fireMs) / 1000.0)))
                                .font(.system(size: 11, weight: .medium, design: .monospaced)).foregroundColor(.blue)
                        }
                    }
                    Toggle("今天已过则顺延到明天", isOn: $ifPassedTomorrow).font(.subheadline)
                }

                Section(header: Text("点击模式与参数")) {
                    Picker("模式", selection: $mode) {
                        Text("单A").tag(0)
                        Text("A↔B").tag(1)
                        Text("先A后AB").tag(2)
                        Text("光标").tag(3)
                    }
                    .pickerStyle(.segmented)

                    if mode == 0 {
                        Text(String(format: "只在点 A 位置连点：X %.1f%%，Y %.1f%%", coordState.aPair.0, coordState.aPair.1)).font(.caption).foregroundColor(.secondary)
                    } else if mode == 1 {
                        Text(String(format: "A↔B 交替：A(%.1f%%,%.1f%%) ↔ B(%.1f%%,%.1f%%)", coordState.aPair.0, coordState.aPair.1, coordState.bPair.0, coordState.bPair.1)).font(.caption).foregroundColor(.secondary)
                    } else if mode == 2 {
                        Text(String(format: "先只点 A 共 %d 次，随后接着点 B，再进入 A↔B 循环", aOnlyTimes)).font(.caption).foregroundColor(.secondary)
                    } else {
                        Text("在当前圆形光标停留处点击").font(.caption).foregroundColor(.secondary)
                    }

                    if mode == 2 {
                        Stepper("先单独点 A：\(aOnlyTimes) 次", value: $aOnlyTimes, in: 1...500, step: 1).font(.subheadline)
                    }

                    HStack {
                        Text("间隔 \(Int(intervalMs))ms").font(.subheadline)
                        Slider(value: $intervalMs, in: 80...1000, step: 10)
                    }
                    Toggle(infiniteLabel, isOn: $infinite).font(.subheadline)
                    if !infinite {
                        Stepper(timesLabel, value: $times, in: 1...10000, step: 5).font(.subheadline)
                    }
                }

                Section {
                    HStack {
                        Circle().fill(ble.clockSynced ? Color.green : Color.gray).frame(width: 8, height: 8)
                        Text(ble.clockSyncStatus).font(.caption2).foregroundColor(.secondary).lineLimit(1)
                        Spacer()
                        Button("对时") { ble.syncClockWithDevice() }.font(.caption).disabled(!ble.isChannelReady || ble.isSyncingClock)
                    }
                    Button("立即开始（当前模式）") { doStartImmediate() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!ble.isChannelReady)
                    Button(earlyMsClamped != 0 ? "到目标时刻准时执行（按提前量触发）" : "到目标时刻准时执行") { doStartScheduled() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!ble.isChannelReady)

                    Button(action: { ble.stopAutoClick() }) {
                        HStack {
                            Spacer()
                            Text("停止所有点击").fontWeight(.bold).foregroundColor(.white)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .background(Color.red)
                    .cornerRadius(8)
                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                }

                if !ble.isChannelReady {
                    Section {
                        HStack {
                            Text("控制通道未连接").font(.caption).foregroundColor(.orange)
                            Spacer()
                            Button("去连接 ESP32") {
                                if ble.isScanning { ble.stopScan() }
                                ble.startScanning()
                            }.font(.caption)
                        }
                    }
                }
            }
            .navigationTitle("定时点击")
            .alert("时间设置有误", isPresented: $showAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查时分秒输入（0~23 时、0~59 分秒），或开启「顺延到明天」。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private var infiniteLabel: String {
        return mode == 2 ? "随后 AB 阶段无限轮循环" : "无限循环直到手动停止"
    }

    private var timesLabel: String {
        if mode == 2 { return "随后 AB 轮数 \(times) 轮（1轮=A+B）" }
        if mode == 1 { return "轮数 \(times) 轮（1轮=A+B）" }
        return "点击次数 \(times) 次"
    }
}

private enum ContentViewTimeText {
    static func format(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: d)
    }
}

// MARK: - 页签 2：坐标点击（点 A / 点 B 精简版）

struct CoordView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var coordState: CoordState
    @EnvironmentObject var ocrVM: OCRViewModel

    @State private var dualInterval: Double = 200
    @State private var rounds: Int = 5
    @State private var infiniteDual: Bool = false
    @State private var showPresets = false
    @State private var presets: [PositionPreset] = []
    private let presetsKey = "savedPositionPresetsV2"

    private var x1Binding: Binding<Double> {
        Binding(get: { Double(coordState.x1) ?? 50 }, set: { coordState.x1 = String(format: "%.1f", $0) })
    }
    private var y1Binding: Binding<Double> {
        Binding(get: { Double(coordState.y1) ?? 50 }, set: { coordState.y1 = String(format: "%.1f", $0) })
    }
    private var x2Binding: Binding<Double> {
        Binding(get: { Double(coordState.x2) ?? 50 }, set: { coordState.x2 = String(format: "%.1f", $0) })
    }
    private var y2Binding: Binding<Double> {
        Binding(get: { Double(coordState.y2) ?? 65 }, set: { coordState.y2 = String(format: "%.1f", $0) })
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("点 A 坐标（屏幕百分比 0~100）")) {
                    HStack(spacing: 8) {
                        Text("X")
                        TextField("X%", text: $coordState.x1).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("Y")
                        TextField("Y%", text: $coordState.y1).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("%").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("单击") { ble.tapAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }
                            .buttonStyle(.borderedProminent).font(.footnote)
                            .disabled(!ble.isChannelReady)
                    }
                    HStack { Text("X").font(.caption2); Slider(value: x1Binding, in: 0...100, step: 0.1) }
                    HStack { Text("Y").font(.caption2); Slider(value: y1Binding, in: 0...100, step: 0.1) }
                    HStack {
                        Button("移动光标到 A") { ble.moveAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }
                            .buttonStyle(.bordered).font(.caption)
                            .disabled(!ble.isChannelReady)
                        Spacer()
                        Button("填入 OCR 选中文字") {
                            if let item = ocrVM.selectedItem {
                                let p = ocrVM.finalPercents(for: item)
                                coordState.x1 = String(format: "%.2f", p.0)
                                coordState.y1 = String(format: "%.2f", p.1)
                            }
                        }
                        .font(.caption)
                        .disabled(ocrVM.selectedItem == nil)
                    }
                }

                Section(header: Text("点 B 坐标与双坐标操作")) {
                    HStack(spacing: 8) {
                        Text("X")
                        TextField("X%", text: $coordState.x2).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("Y")
                        TextField("Y%", text: $coordState.y2).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 64)
                        Text("%").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("单击 B") { ble.tapAt(xPercent: coordState.bPair.0, yPercent: coordState.bPair.1) }
                            .buttonStyle(.bordered).font(.footnote)
                            .disabled(!ble.isChannelReady)
                    }
                    HStack { Text("X").font(.caption2); Slider(value: x2Binding, in: 0...100, step: 0.1) }
                    HStack { Text("Y").font(.caption2); Slider(value: y2Binding, in: 0...100, step: 0.1) }
                    HStack {
                        Button("填入 OCR 到 B") {
                            if let item = ocrVM.selectedItem {
                                let p = ocrVM.finalPercents(for: item)
                                coordState.x2 = String(format: "%.2f", p.0)
                                coordState.y2 = String(format: "%.2f", p.1)
                            }
                        }.font(.caption)
                        .disabled(ocrVM.selectedItem == nil)
                        Spacer()
                        Button("A ↔ B 交换") {
                            let x = coordState.x1, y = coordState.y1
                            coordState.x1 = coordState.x2; coordState.y1 = coordState.y2
                            coordState.x2 = x; coordState.y2 = y
                        }.font(.caption)
                    }
                }

                Section(header: Text("执行（单点 A 连点 / A→B 双坐标）")) {
                    HStack {
                        Text("双点间隔 \(Int(dualInterval))ms").font(.subheadline)
                        Slider(value: $dualInterval, in: 80...2000, step: 10)
                    }
                    Toggle("无限轮循环", isOn: $infiniteDual).font(.subheadline)
                    if !infiniteDual {
                        Stepper("轮数 \(rounds)（1轮=点A+B）", value: $rounds, in: 1...5000, step: 1).font(.subheadline)
                    }
                    HStack(spacing: 8) {
                        Button("顺序点一轮 A→B") {
                            ble.startDualClick(x1Percent: coordState.aPair.0, y1Percent: coordState.aPair.1,
                                               x2Percent: coordState.bPair.0, y2Percent: coordState.bPair.1,
                                               intervalMs: Int(dualInterval), rounds: 1)
                        }.font(.caption).buttonStyle(.bordered)

                        Button("A↔B 交替连点") {
                            ble.startDualClick(x1Percent: coordState.aPair.0, y1Percent: coordState.aPair.1,
                                               x2Percent: coordState.bPair.0, y2Percent: coordState.bPair.1,
                                               intervalMs: Int(dualInterval), rounds: infiniteDual ? 0 : rounds)
                        }.font(.caption).buttonStyle(.borderedProminent)

                        Button("停止") { ble.stopAutoClick() }.font(.caption).buttonStyle(.bordered).foregroundColor(.red)
                    }
                    .disabled(!ble.isChannelReady)
                }

                Section {
                    DisclosureGroup("常用坐标收藏", isExpanded: $showPresets) {
                        Button("收藏当前点 A") {
                            let a = coordState.aPair
                            presets.append(PositionPreset(id: UUID(), name: String(format: "A (%.1f%%, %.1f%%)", a.0, a.1), x: a.0, y: a.1))
                            save()
                        }.font(.caption)
                        ForEach(presets) { p in
                            HStack {
                                Text(p.name).font(.caption)
                                Spacer()
                                Button("载入A") { coordState.x1 = String(format: "%.2f", p.x); coordState.y1 = String(format: "%.2f", p.y) }.font(.caption2)
                                Button("删") {
                                    presets.removeAll { $0.id == p.id }
                                    save()
                                }.font(.caption2).foregroundColor(.red)
                            }
                        }
                    }
                }
            }
            .navigationTitle("坐标点击")
            .onAppear { load() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    private func load() {
        if let d = UserDefaults.standard.data(forKey: presetsKey),
           let arr = try? JSONDecoder().decode([PositionPreset].self, from: d) {
            presets = arr
        }
    }
    private func save() {
        if let d = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(d, forKey: presetsKey)
        }
    }
}

// MARK: - 页签 3：文字识别 OCR

struct OCRTabView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var ocrVM: OCRViewModel
    @EnvironmentObject var coordState: CoordState
    @State private var showPicker = false
    @State private var delaySec: Int = 5

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("导入屏幕截图")) {
                    HStack(spacing: 10) {
                        Button("粘贴截图识别") { ocrVM.pasteFromClipboard() }
                            .buttonStyle(.borderedProminent).font(.footnote)
                        Button("相册选图") { showPicker = true }
                            .buttonStyle(.bordered).font(.footnote)
                    }
                    .sheet(isPresented: $showPicker) {
                        ImagePickerSheet(onPick: { img in ocrVM.recognize(image: img) },
                                         onDismiss: { showPicker = false })
                    }
                    HStack {
                        if ocrVM.isProcessing { ProgressView().padding(.trailing, 4) }
                        Text(ocrVM.statusText).font(.caption).foregroundColor(.secondary)
                    }
                    if let img = ocrVM.sourceImage {
                        Image(uiImage: img).resizable().scaledToFit().frame(maxHeight: 100)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .cornerRadius(6)
                    }
                    TextField("关键词筛选（如：领取 / 购买 / 确定）", text: $ocrVM.keyword)
                        .font(.subheadline).textFieldStyle(.roundedBorder)
                    Text("请用电源+音量上键截全屏图，不要裁剪，坐标才准确。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section(header: Text("对选中的文字执行")) {
                    if let sel = ocrVM.selectedItem {
                        let p = ocrVM.finalPercents(for: sel)
                        Text("「\(sel.text)」 (\(String(format: "%.1f", p.0))%, \(String(format: "%.1f", p.1))%)")
                            .font(.subheadline).fontWeight(.medium)
                        HStack {
                            Button("X-1") { ocrVM.fineOffsetX -= 1 }.font(.caption2).buttonStyle(.bordered)
                            Button("X+1") { ocrVM.fineOffsetX += 1 }.font(.caption2).buttonStyle(.bordered)
                            Button("Y-1") { ocrVM.fineOffsetY -= 1 }.font(.caption2).buttonStyle(.bordered)
                            Button("Y+1") { ocrVM.fineOffsetY += 1 }.font(.caption2).buttonStyle(.bordered)
                            Button("清零") { ocrVM.fineOffsetX = 0; ocrVM.fineOffsetY = 0 }.font(.caption2).buttonStyle(.bordered)
                        }
                        HStack {
                            Button("移动光标") { ble.moveAt(xPercent: p.0, yPercent: p.1) }.font(.caption).buttonStyle(.bordered)
                            Button("点此文字") { ble.tapAt(xPercent: p.0, yPercent: p.1) }.font(.caption).buttonStyle(.borderedProminent)
                            Spacer()
                            Button("设为坐标 A") { coordState.x1 = String(format: "%.2f", p.0); coordState.y1 = String(format: "%.2f", p.1) }.font(.caption)
                            Button("设为坐标 B") { coordState.x2 = String(format: "%.2f", p.0); coordState.y2 = String(format: "%.2f", p.1) }.font(.caption)
                        }
                        .disabled(!ble.isChannelReady)
                        .opacity(!ble.isChannelReady ? 0.5 : 1.0)

                        Stepper("延时 \(delaySec) 秒后点此文字", value: $delaySec, in: 1...60, step: 1).font(.subheadline)
                        Button("设定延时点击（点完去切 App）") {
                            let targetMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) + Int64(delaySec * 1000)
                            ble.startTimeSyncedClick(targetEpochMs: targetMs, intervalMs: 200, times: 1,
                                                     usePosition: true, xPercent: p.0, yPercent: p.1, resyncBefore: false)
                        }
                        .buttonStyle(.bordered).font(.caption)
                        .disabled(!ble.isChannelReady)
                    } else {
                        Text("暂无选中文字").font(.caption).foregroundColor(.secondary)
                    }
                }

                Section(header: Text("候选文字（点击选中）")) {
                    if ocrVM.filteredItems.isEmpty {
                        Text("空").font(.caption).foregroundColor(.secondary)
                    }
                    ForEach(Array(ocrVM.filteredItems.prefix(60))) { item in
                        Button(action: { ocrVM.selectedID = item.id }) {
                            HStack {
                                Text(item.text).font(.subheadline)
                                    .foregroundColor(ocrVM.selectedItem?.id == item.id ? .blue : .primary)
                                    .lineLimit(1)
                                Spacer()
                                Text(String(format: "%.0f%%,%.0f%%", item.xPercent, item.yPercent))
                                    .font(.caption2).foregroundColor(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("文字识别")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}

// MARK: - 页签 4：设备连接、配对恢复与日志

struct DeviceLogView: View {
    @EnvironmentObject var ble: BLEController

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("蓝牙控制通道")) {
                    HStack {
                        Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                        Text(ble.statusText).font(.subheadline).fixedSize(horizontal: false, vertical: true)
                    }
                    if ble.isChannelReady {
                        HStack {
                            Button("断开连接") { ble.disconnect() }.foregroundColor(.red).font(.subheadline)
                            Spacer()
                            Button("重置蓝牙配对") { ble.clearPairingAndReset() }.font(.caption)
                        }
                    } else {
                        Button(ble.isScanning ? "停止扫描" : "扫描并自动连接 ESP32-Mouse") {
                            if ble.isScanning { ble.stopScan() } else { ble.startScanning() }
                        }.disabled(!ble.isBluetoothReady)
                    }
                }

                if !ble.discoveredDevices.isEmpty {
                    Section(header: Text("搜索到的设备")) {
                        ForEach(ble.discoveredDevices) { dev in
                            Button(action: { ble.connect(to: dev.peripheral) }) {
                                HStack {
                                    Text(dev.name).foregroundColor(.primary)
                                    Spacer()
                                    Text("\(dev.rssi)dBm").font(.caption).foregroundColor(.secondary)
                                }
                            }
                        }
                    }
                }

                Section(header: Text("配对问题处理")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("遇到 Peer removed pairing information：").font(.caption).fontWeight(.medium)
                        Text("1. 手机设置→蓝牙→忽略 ESP32-Mouse，开关一次蓝牙后重新配对。\n2. 或连接后点上方「重置蓝牙配对」；也可长按板载 BOOT 键 5 秒清空配对。")
                            .font(.caption2).foregroundColor(.secondary)
                    }
                    Text("鼠标点击需开启：设置 → 辅助功能 → 触控 → 辅助触控。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section(header: Text("光标微调与日志")) {
                    HStack(spacing: 8) {
                        Button("←") { ble.move(dx: -25, dy: 0) }.buttonStyle(.bordered)
                        Button("↑") { ble.move(dx: 0, dy: -25) }.buttonStyle(.bordered)
                        Button("↓") { ble.move(dx: 0, dy: 25) }.buttonStyle(.bordered)
                        Button("→") { ble.move(dx: 25, dy: 0) }.buttonStyle(.bordered)
                        Spacer()
                        Button("单击") { ble.tap() }.buttonStyle(.borderedProminent).font(.caption)
                        Button("PING") { ble.sendTestPing() }.buttonStyle(.bordered).font(.caption)
                    }
                    .font(.caption)
                    .disabled(!ble.isChannelReady)

                    Text("最近回执：\(ble.lastReply)").font(.caption2).foregroundColor(.secondary).lineLimit(1)
                    ForEach(Array(ble.logs.prefix(25))) { item in
                        HStack(alignment: .top) {
                            Text(item.time).font(.system(size: 10, design: .monospaced)).foregroundColor(.secondary)
                            Text(item.text).font(.system(size: 11, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .navigationTitle("设备与日志")
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
