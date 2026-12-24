import SwiftUI

struct ContentView: View {
    @StateObject private var coordState = CoordState()

    var body: some View {
        TabView {
            HomeMergedView()
                .tabItem { Label("首页", systemImage: "clock.fill") }

            DeviceLogView()
                .tabItem { Label("设备日志", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .environmentObject(coordState)
    }
}

final class CoordState: ObservableObject {
    // 单 A 默认坐标 85, 92
    @Published var x1: String = "85"
    @Published var y1: String = "92"

    var aPair: (Double, Double) {
        (min(100.0, max(0.0, Double(x1) ?? 85.0)), min(100.0, max(0.0, Double(y1) ?? 92.0)))
    }
}

struct HomeMergedView: View {
    @EnvironmentObject var ble: BLEController
    @EnvironmentObject var coordState: CoordState
    @ObservedObject private var hub = LiveOCRSyncHub.shared

    // 运行模式：0=单A，1=实时找字（刷新/立即支付逻辑）
    @State private var modeTab: Int = 1

    @State private var targetHour: String = "04"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMs: String = "0"
    @State private var earlyMsText: String = "0"
    @State private var ifPassedTomorrow: Bool = true

    @State private var intervalMsText: String = "120"
    @State private var singleTimesText: String = "20"
    @State private var singleInfinite: Bool = false
    @State private var countAutoFire: Bool = false

    // 实时找字参数（字符串输入框）
    @State private var trigWordText: String = "刷新"
    @State private var trigXText: String = "50"
    @State private var trigYText: String = "50"
    @State private var actWordText: String = "立即支付"
    @State private var actXText: String = "85"
    @State private var actYText: String = "92"

    @State private var gapSecText: String = "0"
    @State private var scanSecText: String = "0.5"
    @State private var holdMsText: String = "200"
    @State private var tapTimesText: String = "2"
    @State private var blockText: String = ""
    @State private var showSavedTexts = false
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

    private func nextTopOfHour() -> Date {
        let now = Date()
        let cal = Calendar.current
        if let d = cal.nextDate(after: now, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) {
            return d
        }
        let comps = cal.dateComponents([.year, .month, .day, .hour], from: now)
        return (cal.date(from: comps) ?? now).addingTimeInterval(3600)
    }

    private func startNextHourCountdown() {
        let nextHour = nextTopOfHour()
        setQuickTarget(nextHour)
        targetMs = "0"
        ifPassedTomorrow = true
        guard countAutoFire else { return } // 未勾选「到点自动开始」则只做倒计时显示
        if modeTab == 0 {
            doSingleA(immediate: false)
        } else {
            collectLiveInputs()
            guard ble.isChannelReady else { ble.startScanning(); return }
            hub.setKeepAlive(true)
            let targetActual = computeActualFireMs() ?? Int64(Date().timeIntervalSince1970 * 1000.0)
            hub.armLiveNow(mode: 2, delaySec: 0, targetActualMs: targetActual, burstCmd: nil, burstEnabled: false)
        }
    }

    private func intFrom(_ text: String, fallback: Int, minV: Int, maxV: Int) -> Int {
        if let i = Int(text) { return min(maxV, max(minV, i)) }
        if let d = Double(text) { return min(maxV, max(minV, Int(d))) }
        return fallback
    }

    private func doubleFrom(_ text: String, fallback: Double, minV: Double, maxV: Double) -> Double {
        guard let d = Double(text), d.isFinite else { return fallback }
        return min(maxV, max(minV, d))
    }

    private var ivMs: Int { intFrom(intervalMsText, fallback: 120, minV: 30, maxV: 3000) }

    // 把实时文字输入同步到 hub.config（只在点执行/保存按钮时统一收集，平时文本不被覆盖）
    private func collectLiveInputs() {
        hub.config.triggerKeyword = trigWordText
        hub.config.triggerX = doubleFrom(trigXText, fallback: 50, minV: 0, maxV: 100)
        hub.config.triggerY = doubleFrom(trigYText, fallback: 50, minV: 0, maxV: 100)
        hub.config.actionLabel = actWordText
        hub.config.actionX = doubleFrom(actXText, fallback: 85, minV: 0, maxV: 100)
        hub.config.actionY = doubleFrom(actYText, fallback: 92, minV: 0, maxV: 100)
        hub.config.globalClickGapSec = max(0, min(60, doubleFrom(gapSecText, fallback: 0, minV: 0, maxV: 60)))
        hub.config.intervalSec = max(0.3, min(10, doubleFrom(scanSecText, fallback: 0.5, minV: 0.3, maxV: 10)))
        hub.config.cooldownSec = 0 // 同词冷却固定 0 秒，同词不冷却
        hub.config.clickIntervalMs = intFrom(holdMsText, fallback: 200, minV: 50, maxV: 2000)
        hub.config.clickTimes = intFrom(tapTimesText, fallback: 2, minV: 1, maxV: 20)
        hub.config.blockKeywordsText = blockText
        hub.config.burstBeforeLive = false
    }

    private func doSingleA(immediate: Bool) {
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "请先连接鼠标蓝牙通道"
            return
        }
        let a = coordState.aPair
        let tCount = singleInfinite ? 0 : intFrom(singleTimesText, fallback: 20, minV: 1, maxV: 100000)
        if immediate {
            ble.startPositionAutoClick(xPercent: a.0, yPercent: a.1, intervalMs: ivMs, times: tCount)
        } else {
            guard let target = computeActualFireMs() else { showAlert = true; return }
            ble.startTimeSyncedClick(targetEpochMs: target, intervalMs: ivMs, times: tCount, usePosition: true, xPercent: a.0, yPercent: a.1, resyncBefore: true)
        }
    }

    private func doStartLiveClick(autoClick: Bool) {
        collectLiveInputs()
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "请先连接鼠标蓝牙通道再开启"
            return
        }
        hub.setKeepAlive(true)
        if autoClick {
            let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
            hub.config.autoClick = true
            hub.config.armMode = 0
            hub.armLiveNow(mode: 0, delaySec: 0, targetActualMs: nowMs, burstCmd: nil, burstEnabled: false)
        } else {
            hub.config.autoClick = false
            hub.pushNow()
        }
    }

    private func saveParamsAction() {
        collectLiveInputs()
        hub.saveParamsOnly()
    }

    var body: some View {
        NavigationView {
            Form {
                sectionPrepare
                sectionTime
                sectionMode
                sectionTextAndStatus
            }
            .navigationTitle("点击助手")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成（收起键盘）") { hub.hideKeyboard() }
                }
            }
            .alert("时间设置有误", isPresented: $showAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查目标时分秒输入，或开启「顺延」。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            hub.attachBLE(ble)
            // 同步默认参数显示
            trigWordText = hub.config.effectiveTriggerKeyword
            trigXText = String(format: "%.4g", hub.config.effectiveTriggerX)
            trigYText = String(format: "%.4g", hub.config.effectiveTriggerY)
            actWordText = hub.config.effectiveActionLabel
            actXText = String(format: "%.4g", hub.config.effectiveActionX)
            actYText = String(format: "%.4g", hub.config.effectiveActionY)
            gapSecText = String(format: "%.4g", hub.config.globalClickGapSec ?? 0)
            scanSecText = String(format: "%.4g", hub.config.intervalSec)
            holdMsText = String(hub.config.clickIntervalMs)
            tapTimesText = String(hub.config.clickTimes)
            blockText = hub.config.blockKeywordsText ?? ""
        }
    }

    @ViewBuilder
    private var sectionPrepare: some View {
        Section(header: Text("1. 连接与准备")) {
            HStack(spacing: 8) {
                Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                Text(ble.isChannelReady ? "鼠标蓝牙已连接（共用）" : "鼠标未连接").font(.subheadline)
                Spacer()
                Button(ble.isChannelReady ? "断开" : "连接鼠标") {
                    if ble.isChannelReady { ble.disconnect() } else { ble.startScanning() }
                }.font(.caption).buttonStyle(.borderedProminent)
            }.disabled(!ble.isBluetoothReady)

            HStack {
                SystemBroadcastPickerBox().frame(width: 42, height: 42)
                Text("实时找字先点蓝钮开抓屏").font(.caption)
                Spacer()
            }
            Toggle("后台保活（切 App 持续点击）", isOn: Binding(get: { hub.keepAliveEnabled }, set: { hub.setKeepAlive($0) })).font(.caption)
        }
    }

    @ViewBuilder
    private var sectionTime: some View {
        Section(header: Text("2. 时间与整点倒计时")) {
            TimelineView(.periodic(from: Date(), by: 0.05)) { ctx in
                VStack(alignment: .leading, spacing: 2) {
                    Text("现在：" + Self.fmt(ctx.date))
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    Text(countdownLabel(at: ctx.date))
                        .font(.system(size: 12, design: .monospaced)).foregroundColor(.blue)
                }
            }
            HStack(spacing: 5) {
                TextField("时", text: $targetHour).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40)
                Text(":")
                TextField("分", text: $targetMin).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40)
                Text(":")
                TextField("秒", text: $targetSec).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40)
                Text("+")
                TextField("ms", text: $targetMs).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46)
                Toggle("顺延", isOn: $ifPassedTomorrow).font(.caption2)
            }
            HStack(spacing: 8) {
                Button("下一个整点倒计时") { startNextHourCountdown() }
                    .font(.caption).buttonStyle(.borderedProminent)
                Toggle("到点自动开始", isOn: $countAutoFire).font(.caption2)
                Spacer()
            }
            HStack(spacing: 6) {
                Text("提前量(ms)").font(.caption)
                TextField("0", text: $earlyMsText).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 50).font(.caption)
                Button("0") { earlyMsText = "0" }.font(.caption2).buttonStyle(.bordered)
                Button("50") { earlyMsText = "50" }.font(.caption2).buttonStyle(.bordered)
            }
        }
    }

    @ViewBuilder
    private var sectionMode: some View {
        Section(header: Text("3. 模式与参数（全数字输入）")) {
            Picker("模式", selection: $modeTab) {
                Text("单A").tag(0)
                Text("实时找字").tag(1)
            }.pickerStyle(.segmented)
            if modeTab == 0 {
                singleAFields
            } else {
                liveFields
            }
        }
    }

    @ViewBuilder
    private var singleAFields: some View {
        HStack(spacing: 6) {
            Text("点A").font(.caption)
            TextField("85", text: $coordState.x1).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
            TextField("92", text: $coordState.y1).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
            Text("X,Y %").font(.caption2).foregroundColor(.secondary)
            Spacer()
            Button("单击试") { ble.tapAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }.font(.caption2).buttonStyle(.bordered).disabled(!ble.isChannelReady)
        }
        HStack(spacing: 8) {
            Text("间隔(ms)").font(.caption)
            TextField("120", text: $intervalMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 56).font(.caption)
            Text("次数").font(.caption)
            TextField("20", text: $singleTimesText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 56).font(.caption)
            Toggle("无限", isOn: $singleInfinite).font(.caption2)
        }
        HStack(spacing: 10) {
            Button("立即单A连点") { doSingleA(immediate: true) }.font(.caption).buttonStyle(.bordered)
            Button("定时单A") { doSingleA(immediate: false) }.font(.caption).buttonStyle(.borderedProminent)
        }.disabled(!ble.isChannelReady)
        Text("定时单A按上方「实际时刻」触发；点「下一个整点倒计时」会自动按整点定时单A").font(.caption2).foregroundColor(.secondary)
    }

    @ViewBuilder
    private var liveFields: some View {
        HStack(spacing: 4) {
            Text("触发词").font(.caption2)
            TextField("刷新", text: $trigWordText).textFieldStyle(.roundedBorder).frame(width: 50).font(.caption)
            Text("X").font(.caption2)
            TextField("50", text: $trigXText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
            Text("Y").font(.caption2)
            TextField("50", text: $trigYText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
        }
        HStack(spacing: 4) {
            Text("目标词").font(.caption2)
            TextField("立即支付", text: $actWordText).textFieldStyle(.roundedBorder).frame(width: 56).font(.caption)
            Text("X").font(.caption2)
            TextField("85", text: $actXText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
            Text("Y").font(.caption2)
            TextField("92", text: $actYText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
        }
        Toggle("有触发词时去点上方触发坐标（不勾则只等不点）", isOn: Binding(get: { hub.config.tapTriggerOnRefresh ?? true }, set: { hub.config.tapTriggerOnRefresh = $0 })).font(.caption2)

        VStack(spacing: 6) {
            HStack(spacing: 4) {
                Text("两次间隔s").font(.caption2)
                TextField("0", text: $gapSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 42).font(.caption)
                Text("抓屏s").font(.caption2)
                TextField("0.5", text: $scanSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 42).font(.caption)
                Spacer()
            }
            HStack(spacing: 4) {
                Text("单下ms").font(.caption2)
                TextField("200", text: $holdMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
                Text("连点").font(.caption2)
                TextField("2", text: $tapTimesText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 36).font(.caption)
                Spacer()
            }
            HStack(spacing: 4) {
                Text("额外排除词(可空)").font(.caption2)
                TextField("默认空", text: $blockText).font(.caption).textFieldStyle(.roundedBorder)
            }
        }

        HStack(spacing: 8) {
            Button("保存参数") { saveParamsAction() }.font(.caption).buttonStyle(.bordered)
            Text(hub.paramSavedNote).font(.caption2).foregroundColor(.green).lineLimit(1)
            Spacer()
        }

        Button("开始实时找字（自动点击）") { doStartLiveClick(autoClick: true) }
            .font(.subheadline).buttonStyle(.borderedProminent)
        HStack {
            Button("只识别测试") { doStartLiveClick(autoClick: false) }.font(.caption)
            Spacer()
            Text(hub.manualSyncResult).font(.caption2).foregroundColor(.secondary).lineLimit(1)
        }
    }

    @ViewBuilder
    private var sectionTextAndStatus: some View {
        Section(header: Text("4. 文字保存与状态")) {
            textSaveButtonsRow
            Text(hub.textSavedNote).font(.caption2).foregroundColor(.secondary)
            savedTextsDisclosure
            statusSummaryView
        }
    }

    @ViewBuilder
    private var textSaveButtonsRow: some View {
        HStack(spacing: 8) {
            Button("保存文字") {
                self.collectLiveInputs()
                hub.saveRecognizedText()
            }.font(.caption).buttonStyle(.bordered)
            Button("复制识别文字") {
                hub.copyToClipboard(hub.statusObj.lastRecognized.joined(separator: "\n"))
            }.font(.caption2).buttonStyle(.bordered).disabled(hub.statusObj.lastRecognized.isEmpty)
        }
    }

    @ViewBuilder
    private var savedTextsDisclosure: some View {
        DisclosureGroup(savedCountTitle, isExpanded: $showSavedTexts) {
            savedTextRows
        }
    }

    @ViewBuilder
    private var savedTextRows: some View {
        ForEach(hub.savedItems) { item in
            VStack(alignment: .leading, spacing: 3) {
                Text(item.text).font(.caption).lineLimit(2)
                HStack(spacing: 12) {
                    Button("复制") { hub.copyToClipboard(item.text) }.font(.caption2)
                    Button("删除") { hub.deleteItem(item) }.font(.caption2).foregroundColor(.red)
                }
            }
        }
    }

    @ViewBuilder
    private var statusSummaryView: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(hub.statusObj.lastHit).font(.caption)
            Text(hub.statusObj.lastAction).font(.caption).foregroundColor(hub.statusObj.lastAction.contains("安全拦截") ? Color.orange : Color.blue)
            Text(hbBridgeText).font(.caption2).foregroundColor(.secondary)
        }
    }

    private var hbBridgeText: String {
        let ageStr: String
        if let a = hub.statusObj.lastFrameAgeSec {
            ageStr = String(format: "%.1fs", a)
        } else {
            ageStr = "未开"
        }
        let bridgeStr = hub.statusObj.bleReady ? "通" : "断"
        return "心跳:" + ageStr + " 桥:" + bridgeStr + " 最近蓝牙:" + ble.lastSentCommand
    }

    private var savedCountTitle: String {
        return "已保存文字记录 (" + String(hub.savedItems.count) + " 条)"
    }

    private func countdownLabel(at date: Date) -> String {
        guard let target = computeActualFireMs() else { return "未设有效目标时间" }
        let remain = max(0, Double(target) / 1000.0 - date.timeIntervalSince1970)
        let mins = Int(remain) / 60
        let secs = remain - Double(mins * 60)
        return String(format: "距目标还剩 %d分 %.2f秒", mins, secs)
    }

    private static func fmt(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f.string(from: d)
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
