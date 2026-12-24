import SwiftUI

struct ContentView: View {
    @StateObject private var coordState = CoordState()

    var body: some View {
        TabView {
            HomeMergedView()
                .tabItem { Label("首页", systemImage: "clock.fill") }

            CoordView()
                .tabItem { Label("坐标点击", systemImage: "scope") }

            DeviceLogView()
                .tabItem { Label("设备日志", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .environmentObject(coordState)
    }
}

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

struct HomeMergedView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var coordState: CoordState
    @ObservedObject private var hub = LiveOCRSyncHub.shared

    @State private var targetHour: String = "20"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMs: String = "0"
    @State private var earlyMsText: String = "0"
    @State private var ifPassedTomorrow: Bool = true
    @State private var mode: Int = 0
    @State private var aOnlyTimes: Int = 3
    @State private var intervalMs: Double = 100
    @State private var infinite: Bool = false
    @State private var times: Int = 10
    @State private var armDelaySec: Double = 5
    @State private var showSaved = false
    @State private var showAlert = false

    private var earlyMsClamped: Int64 {
        min(60000, max(-5000, Int64(earlyMsText) ?? 0))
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

    private var unifiedStatusText: String {
        if ble.isChannelReady { return "鼠标蓝牙通道已就绪（手动控制与实时找字共用这一条）" }
        return "鼠标未连接：点下方「连接鼠标」（实时找字也走这一条）"
    }

    private var modeSummaryText: String {
        let a = coordState.aPair, b = coordState.bPair
        switch mode {
        case 0: return String(format: "只在点 A 连点：(%.1f%%, %.1f%%)", a.0, a.1)
        case 1: return String(format: "A↔B 交替：(%.1f%%,%.1f%%) ↔ (%.1f%%,%.1f%%)", a.0, a.1, b.0, b.1)
        case 2: return "先只点 A \(aOnlyTimes) 次，随后点 B 并进入 A↔B 循环"
        default: return "在当前圆形光标停留处点击"
        }
    }

    private func buildBurstCmd() -> String {
        let a = coordState.aPair, b = coordState.bPair
        let x1 = BLEController.percentToRaw(a.0), y1 = BLEController.percentToRaw(a.1)
        let x2 = BLEController.percentToRaw(b.0), y2 = BLEController.percentToRaw(b.1)
        let iv = Int(intervalMs)
        let rounds = infinite ? 10 : max(1, times)
        switch mode {
        case 0: return "AUTOAT \(x1) \(y1) \(max(30, iv)) \(rounds)"
        case 1: return "DUAL \(x1) \(y1) \(x2) \(y2) \(max(80, iv)) \(rounds)"
        case 2: return "ABSEQ \(x1) \(y1) \(x2) \(y2) \(max(80, iv)) \(aOnlyTimes) \(rounds)"
        default: return "AUTO \(max(30, iv)) \(rounds)"
        }
    }

    private func doStartImmediate() {
        let tCount = infinite ? 0 : times
        let a = coordState.aPair, b = coordState.bPair
        switch mode {
        case 0: ble.startPositionAutoClick(xPercent: a.0, yPercent: a.1, intervalMs: Int(intervalMs), times: tCount)
        case 1: ble.startDualClick(x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, intervalMs: Int(intervalMs), rounds: tCount)
        case 2: ble.startABSequence(x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, intervalMs: Int(intervalMs), aOnlyCount: aOnlyTimes, abRounds: tCount)
        default: ble.startAutoClick(intervalMs: Int(intervalMs), times: tCount)
        }
    }

    private func doStartScheduled() {
        guard let actualMs = computeActualFireMs() else { showAlert = true; return }
        let tCount = infinite ? 0 : times
        let a = coordState.aPair, b = coordState.bPair
        switch mode {
        case 0: ble.startTimeSyncedClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), times: tCount, usePosition: true, xPercent: a.0, yPercent: a.1, resyncBefore: true)
        case 1: ble.startTimeSyncedDualClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), rounds: tCount, x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, resyncBefore: true)
        case 2: ble.startTimeSyncedABSequence(targetEpochMs: actualMs, intervalMs: Int(intervalMs), aOnlyCount: aOnlyTimes, abRounds: tCount, x1Percent: a.0, y1Percent: a.1, x2Percent: b.0, y2Percent: b.1, resyncBefore: true)
        default: ble.startTimeSyncedClick(targetEpochMs: actualMs, intervalMs: Int(intervalMs), times: tCount, usePosition: false, xPercent: 0, yPercent: 0, resyncBefore: true)
        }
    }

    private func doArmLive() {
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "鼠标蓝牙通道未连接：已自动开始搜索，请先连上鼠标再开启实时找字"
            return
        }
        if !hub.keepAliveEnabled { hub.setKeepAlive(true) }
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let targetActual = computeActualFireMs() ?? (nowMs + 5000)
        let modeVal = hub.config.armMode ?? 0
        hub.armLiveNow(
            mode: modeVal,
            delaySec: armDelaySec,
            targetActualMs: modeVal == 2 ? targetActual : nowMs,
            burstCmd: buildBurstCmd(),
            burstEnabled: (modeVal != 0) && hub.config.effectiveBurstBeforeLive
        )
    }

    var body: some View {
        NavigationView {
            Form {
                sectionBle
                sectionTime
                sectionClick
                sectionLive
                sectionRun
                sectionStatus
            }
            .navigationTitle("定时与实时找字")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成（收起键盘）") { hub.hideKeyboard() }
                }
            }
            .alert("时间设置有误", isPresented: $showAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查目标时分秒输入，或开启「顺延到明天」。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear { hub.attachBLE(ble) }
    }

    @ViewBuilder
    private var sectionBle: some View {
                Section(header: Text("统一蓝牙鼠标通道")) {
                    HStack(spacing: 8) {
                        Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                        Text(unifiedStatusText).font(.caption)
                    }
                    HStack(spacing: 8) {
                        Button("连接鼠标") { ble.startScanning() }.font(.caption).buttonStyle(.borderedProminent)
                        Button("断开蓝牙") { ble.disconnect() }.font(.caption).buttonStyle(.bordered)
                        Button("重连鼠标") {
                            ble.disconnect()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { ble.startScanning() }
                        }.font(.caption).buttonStyle(.bordered)
                    }
                    .disabled(!ble.isBluetoothReady)
                }
    }

    @ViewBuilder
    private var sectionTime: some View {
                Section(header: Text("时间与提前量（定时点击 / 定时开启实时找字共用）")) {
                    TimelineView(.periodic(from: Date(), by: 0.05)) { ctx in
                        Text("现在：" + ContentViewTimeText.format(ctx.date))
                            .font(.system(size: 19, weight: .semibold, design: .monospaced))
                    }
                    HStack(spacing: 5) {
                        TextField("时", text: $targetHour).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text(":")
                        TextField("分", text: $targetMin).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text(":")
                        TextField("秒", text: $targetSec).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                        Text("+")
                        TextField("ms", text: $targetMs).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                        Text("ms").font(.caption2).foregroundColor(.secondary)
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
                        TextField("0", text: $earlyMsText).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 60)
                        Text("ms").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("0") { earlyMsText = "0" }.font(.caption2).buttonStyle(.bordered)
                        Button("50") { earlyMsText = "50" }.font(.caption2).buttonStyle(.bordered)
                        Button("100") { earlyMsText = "100" }.font(.caption2).buttonStyle(.bordered)
                        Button("200") { earlyMsText = "200" }.font(.caption2).buttonStyle(.bordered)
                    }
                    HStack {
                        Text(earlyMsClamped >= 0 ? "提前 \(earlyMsClamped)ms" : "延后 \(-earlyMsClamped)ms").font(.caption2).foregroundColor(.secondary)
                        Spacer()
                        if let f = computeActualFireMs() {
                            Text("实际时刻 " + ContentViewTimeText.format(Date(timeIntervalSince1970: Double(f)/1000.0)))
                                .font(.system(size: 11, design: .monospaced)).foregroundColor(.blue)
                        }
                    }
                    Toggle("今天已过则顺延到明天", isOn: $ifPassedTomorrow).font(.subheadline)
                }
    }

    @ViewBuilder
    private var sectionClick: some View {
                Section(header: Text("定时 / 首轮连点模式与参数")) {
                    Picker("模式", selection: $mode) {
                        Text("单A").tag(0)
                        Text("A↔B").tag(1)
                        Text("先A后AB").tag(2)
                        Text("光标").tag(3)
                    }.pickerStyle(.segmented)
                    Text(modeSummaryText).font(.caption).foregroundColor(.secondary)
                    if mode == 2 {
                        Stepper("先单独点 A：\(aOnlyTimes) 次", value: $aOnlyTimes, in: 1...500, step: 1).font(.subheadline)
                    }
                    HStack {
                        Text("间隔 \(Int(intervalMs))ms").font(.subheadline)
                        Slider(value: $intervalMs, in: 80...1000, step: 10)
                    }
                    Toggle("无限循环直到手动停止", isOn: $infinite).font(.subheadline)
                    if !infinite {
                        Stepper("次数/轮数：\(times)", value: $times, in: 1...10000, step: 5).font(.subheadline)
                    }
                }
    }

    @ViewBuilder
    private var sectionLive: some View {
                Section(header: Text("实时找字（自动看屏识别文字点击）")) {
                    HStack {
                        Text("规则填空列表（文字 → X,Y 坐标）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        SystemBroadcastPickerBox().frame(width: 42, height: 42)
                        Button("收起键盘") { hub.hideKeyboard() }.font(.caption)
                    }
                    VStack(spacing: 6) {
                        Picker("命中后点击位置", selection: Binding(get: { hub.config.effectiveClickFixedPos }, set: { hub.config.clickFixedPos = $0 })) {
                            Text("按右侧坐标").tag(true)
                            Text("点文字本身").tag(false)
                        }.pickerStyle(.segmented)

                        ForEach($hub.rules, id: \.id) { ruleBinding in
                            HStack(spacing: 5) {
                                TextField("文字 如:立即预订", text: ruleBinding.keyword)
                                    .font(.caption).textFieldStyle(.roundedBorder)
                                TextField("X", text: percentBinding(ruleBinding.x))
                                    .keyboardType(.decimalPad).multilineTextAlignment(.center)
                                    .textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                                TextField("Y", text: percentBinding(ruleBinding.y))
                                    .keyboardType(.decimalPad).multilineTextAlignment(.center)
                                    .textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                                Button("删") { hub.removeRule(id: ruleBinding.wrappedValue.id) }
                                    .font(.caption2).foregroundColor(.red)
                            }
                        }

                        HStack(spacing: 8) {
                            Button("+ 添加一行点击项") { hub.addRule() }.font(.caption).buttonStyle(.bordered)
                            Button("填入示例两行") {
                                hub.rules = [
                                    OCRRuleItem(keyword: "立即预订", x: 50, y: 50),
                                    OCRRuleItem(keyword: "确定", x: 90, y: 96)
                                ]
                                hub.pushNow()
                            }.font(.caption2).buttonStyle(.bordered)
                        }
                    }
                    TextField("排除词（有则不点目标，默认：支付）", text: Binding(get: { hub.config.blockKeywordsText ?? "支付" }, set: { hub.config.blockKeywordsText = $0 }))
                        .font(.subheadline).textFieldStyle(.roundedBorder)
                    VStack(spacing: 6) {
                        Picker("命中后点击位置", selection: Binding(get: { hub.config.effectiveClickFixedPos }, set: { hub.config.clickFixedPos = $0 })) {
                            Text("点文字本身").tag(false)
                            Text("点指定位置").tag(true)
                        }.pickerStyle(.segmented)

                        if hub.config.effectiveClickFixedPos {
                            HStack(spacing: 8) {
                                Text("点 X").font(.caption)
                                TextField("50", text: Binding(get: { String(format: "%.1f", hub.config.effectiveFixedX) }, set: { hub.config.fixedXPercent = min(100, max(0, Double($0) ?? 50)) }))
                                    .keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                                Text("% Y").font(.caption)
                                TextField("50", text: Binding(get: { String(format: "%.1f", hub.config.effectiveFixedY) }, set: { hub.config.fixedYPercent = min(100, max(0, Double($0) ?? 50)) }))
                                    .keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                                Text("%").font(.caption)
                                Spacer()
                                Button("取坐标页点 A") {
                                    hub.config.fixedXPercent = coordState.aPair.0
                                    hub.config.fixedYPercent = coordState.aPair.1
                                }.font(.caption2).buttonStyle(.bordered)
                            }
                        }
                    }
                    Toggle("后台保活（切 App 后持续发蓝牙指令）", isOn: Binding(get: { hub.keepAliveEnabled }, set: { hub.setKeepAlive($0) })).font(.subheadline)
                    Toggle("实时自动点击（关闭则只识别）", isOn: Binding(get: { hub.config.autoClick }, set: { hub.config.autoClick = $0; hub.pushNow() })).font(.subheadline)
                    Picker("开启时机", selection: Binding(get: { hub.config.armMode ?? 0 }, set: { hub.config.armMode = $0 })) {
                        Text("立即开启").tag(0)
                        Text("延时开启").tag(1)
                        Text("定时开启").tag(2)
                    }.pickerStyle(.segmented)

                    if (hub.config.armMode ?? 0) != 0 {
                        VStack(spacing: 6) {
                            if (hub.config.armMode ?? 0) == 1 {
                                HStack {
                                    Text("延时 \(Int(armDelaySec))s 开启").font(.caption)
                                    Slider(value: $armDelaySec, in: 1...60, step: 1)
                                }
                            } else {
                                Text("将在上方「实际时刻」自动开启实时点击（到点前只识别不点击）").font(.caption2).foregroundColor(.secondary)
                            }
                            Toggle("开启前先执行一轮上方连点任务", isOn: Binding(get: { hub.config.effectiveBurstBeforeLive }, set: { hub.config.burstBeforeLive = $0 })).font(.caption)
                        }
                    }

                    DisclosureGroup("高级间隔与文字收藏", isExpanded: $showSaved) {
                        VStack(spacing: 6) {
                            HStack {
                                Text("两次自动点击间隔 \(String(format: "%.1f", hub.config.globalClickGapSec ?? 3.0))s").font(.caption)
                                Slider(value: Binding(get: { hub.config.globalClickGapSec ?? 3.0 }, set: { hub.config.globalClickGapSec = $0 }), in: 0.5...20, step: 0.5)
                            }
                            HStack {
                                Text("抓屏间隔 \(String(format: "%.1f", hub.config.intervalSec))s").font(.caption)
                                Slider(value: Binding(get: { hub.config.intervalSec }, set: { hub.config.intervalSec = $0 }), in: 0.5...3.0, step: 0.1)
                            }
                            HStack {
                                Text("同词冷却 \(Int(hub.config.cooldownSec))s").font(.caption)
                                Slider(value: Binding(get: { hub.config.cooldownSec }, set: { hub.config.cooldownSec = $0 }), in: 1...15, step: 1)
                            }
                            HStack {
                                Text("单下间隔 \(hub.config.clickIntervalMs)ms").font(.caption)
                                Slider(value: Binding(get: { Double(hub.config.clickIntervalMs) }, set: { hub.config.clickIntervalMs = Int($0) }), in: 50...1000, step: 50)
                            }
                            Stepper("每次命中点 \(hub.config.clickTimes) 下", value: Binding(get: { hub.config.clickTimes }, set: { hub.config.clickTimes = $0 }), in: 1...10).font(.caption)
                        }
                        HStack {
                            Button("保存当前文字") { hub.saveCurrentText() }.font(.caption)
                            Button("保存识别文字") { hub.saveRecognizedText() }.font(.caption).disabled(hub.statusObj.lastRecognized.isEmpty)
                        }
                        ForEach(hub.savedItems) { item in
                            HStack {
                                Text(item.title).font(.caption).lineLimit(1)
                                Spacer()
                                Button("载入") { hub.loadItem(item) }.font(.caption2)
                                Button("复制") { hub.copyToClipboard(item.text) }.font(.caption2)
                                Button("删") { hub.deleteItem(item) }.font(.caption2).foregroundColor(.red)
                            }
                        }
                    }
                }
    }

    @ViewBuilder
    private var sectionRun: some View {
                Section(header: Text("执行（普通定时连点 与 开启实时找字）")) {
                    HStack(spacing: 8) {
                        Button("立即执行上方连点") { doStartImmediate() }.font(.caption).buttonStyle(.bordered)
                        Button("到目标时刻定时连点") { doStartScheduled() }.font(.caption).buttonStyle(.borderedProminent)
                    }
                    .disabled(!ble.isChannelReady)

                    Button("保存并开启实时找字（按上方开启时机）") { doArmLive() }
                        .buttonStyle(.borderedProminent)

                    HStack {
                        Button("暂停实时自动点击") { hub.pauseLiveClick() }.font(.caption)
                        Spacer()
                        Button("停止所有点击") {
                            hub.stopAll()
                            ble.stopAutoClick()
                        }.font(.system(size: 12, weight: .bold)).foregroundColor(.white)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                            .background(Color.red).cornerRadius(8)
                    }
                    Text(hub.manualSyncResult.isEmpty ? "提示：开启系统直播后，点上方「保存并开启实时找字」即按所选时机执行。" : hub.manualSyncResult)
                        .font(.caption2).foregroundColor(.secondary)
                }
    }

    @ViewBuilder
    private var sectionStatus: some View {
                Section(header: Text("实时状态回传（切回本页查看）")) {
                    Text(hub.statusObj.autoClickEffective == true ? "扩展当前自动点击：已开启" : "扩展当前自动点击：未开启（只识别不点击）")
                        .font(.subheadline).foregroundColor(hub.statusObj.autoClickEffective == true ? .green : .orange)
                    Text("抓屏心跳：" + (hub.statusObj.lastFrameAgeSec.map { String(format: "%.1f 秒前收到画面", $0) } ?? "未收到画面"))
                        .font(.caption2).foregroundColor((hub.statusObj.lastFrameAgeSec ?? 99) < 5 ? .green : .orange)
                    Text("指令桥状态：" + (hub.statusObj.bleDetail ?? "检查中")).font(.caption2)
                    Text("主 App 最近写入蓝牙：" + ble.lastSentCommand).font(.caption2).foregroundColor(.blue)
                    Text(hub.statusObj.lastHit).font(.subheadline)
                    Text(hub.statusObj.lastAction).font(.caption).foregroundColor(hub.statusObj.lastAction.contains("安全拦截") ? .orange : .blue)
                    HStack(spacing: 10) {
                        Button("测试发PING") { ble.sendTestPing() }.font(.caption).buttonStyle(.bordered)
                        Button("测试点击屏幕中心") { ble.tapAt(xPercent: 50, yPercent: 50) }.font(.caption).buttonStyle(.bordered)
                    }.disabled(!ble.isChannelReady)
                }
    }

    private func percentBinding(_ b: Binding<Double>) -> Binding<String> {
        Binding(
            get: { String(format: "%.4g", b.wrappedValue) },
            set: { b.wrappedValue = min(100.0, max(0.0, Double($0) ?? 0)) }
        )
    }

}

private enum ContentViewTimeText {
    static func format(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: d)
    }
}

struct CoordView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var coordState: CoordState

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
                        Button("单击 A") { ble.tapAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }
                            .buttonStyle(.borderedProminent).font(.footnote).disabled(!ble.isChannelReady)
                    }
                    HStack { Text("X").font(.caption2); Slider(value: x1Binding, in: 0...100, step: 0.1) }
                    HStack { Text("Y").font(.caption2); Slider(value: y1Binding, in: 0...100, step: 0.1) }
                    HStack {
                        Button("只移动光标到 A") { ble.moveAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }
                            .buttonStyle(.bordered).font(.caption).disabled(!ble.isChannelReady)
                        Spacer()
                        Button("复制 A 到 B") {
                            coordState.x2 = coordState.x1; coordState.y2 = coordState.y1
                        }.font(.caption)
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
                            .buttonStyle(.bordered).font(.footnote).disabled(!ble.isChannelReady)
                    }
                    HStack { Text("X").font(.caption2); Slider(value: x2Binding, in: 0...100, step: 0.1) }
                    HStack { Text("Y").font(.caption2); Slider(value: y2Binding, in: 0...100, step: 0.1) }
                    HStack {
                        Button("只移动光标到 B") { ble.moveAt(xPercent: coordState.bPair.0, yPercent: coordState.bPair.1) }
                            .buttonStyle(.bordered).font(.caption).disabled(!ble.isChannelReady)
                        Spacer()
                        Button("A ↔ B 交换") {
                            let x = coordState.x1, y = coordState.y1
                            coordState.x1 = coordState.x2; coordState.y1 = coordState.y2
                            coordState.x2 = x; coordState.y2 = y
                        }.font(.caption)
                    }
                }

                Section(header: Text("执行（顺序点 A→B / A↔B 交替连点）")) {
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
                    }.disabled(!ble.isChannelReady)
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
                                Button("删") { presets.removeAll { $0.id == p.id }; save() }.font(.caption2).foregroundColor(.red)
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
                        Text("遇到 Peer removed pairing information：").font(.system(size: 12, weight: .medium))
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
