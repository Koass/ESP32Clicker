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

    // runMode: 0 = 单A, 1 = 单A后实时找字
    @State private var runMode: Int = 1
    @State private var intervalMsText: String = "120"
    @State private var singleTimesText: String = "20"
    @State private var singleInfinite: Bool = false
    @State private var preAText: String = "5"
    @State private var armDelayText: String = "5"
    @State private var gapSecText: String = "0.5"
    @State private var scanSecText: String = "1.0"
    @State private var cooldownSecText: String = "0"
    @State private var holdMsText: String = "120"
    @State private var tapTimesText: String = "1"
    @State private var showAdv = false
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

    private var ivMs: Int { intFrom(intervalMsText, fallback: 120, minV: 30, maxV: 3000) }
    private var singleTimesInt: Int { intFrom(singleTimesText, fallback: 20, minV: 1, maxV: 100000) }
    private var preACount: Int { intFrom(preAText, fallback: 5, minV: 1, maxV: 1000) }
    private var armDelayDouble: Double { doubleFrom(armDelayText, fallback: 5, minV: 0, maxV: 300) }

    private func intFrom(_ text: String, fallback: Int, minV: Int, maxV: Int) -> Int {
        if let i = Int(text) { return min(maxV, max(minV, i)) }
        if let d = Double(text) { return min(maxV, max(minV, Int(d))) }
        return fallback
    }

    private func doubleFrom(_ text: String, fallback: Double, minV: Double, maxV: Double) -> Double {
        guard let d = Double(text), d.isFinite else { return fallback }
        return min(maxV, max(minV, d))
    }

    private func percentBinding(_ b: Binding<Double>) -> Binding<String> {
        Binding(
            get: { String(format: "%.4g", b.wrappedValue) },
            set: { b.wrappedValue = min(100.0, max(0.0, Double($0) ?? 0)) }
        )
    }

    private func buildPreACmd() -> String {
        let a = coordState.aPair
        let xRaw = BLEController.percentToRaw(a.0)
        let yRaw = BLEController.percentToRaw(a.1)
        return "AUTOAT \(xRaw) \(yRaw) \(ivMs) \(preACount)"
    }

    private func preADurationMs() -> Double {
        Double(preACount * ivMs)
    }

    // 纯单 A 模式：立即或定时连点
    private func doSingleA(immediate: Bool) {
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "请先连接鼠标蓝牙通道"
            return
        }
        let a = coordState.aPair
        let tCount = singleInfinite ? 0 : singleTimesInt
        if immediate {
            ble.startPositionAutoClick(xPercent: a.0, yPercent: a.1, intervalMs: ivMs, times: tCount)
        } else {
            guard let target = computeActualFireMs() else { showAlert = true; return }
            ble.startTimeSyncedClick(targetEpochMs: target, intervalMs: ivMs, times: tCount, usePosition: true, xPercent: a.0, yPercent: a.1, resyncBefore: true)
        }
    }

    // 单A后实时找字：开始（立即或按开启时机），单A点完自动切实时找字
    private func doPreAThenLive(autoClick: Bool) {
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "请先连接鼠标蓝牙通道再开启"
            return
        }
        hub.setKeepAlive(true)
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        if autoClick {
            let modeVal = hub.config.armMode ?? 0
            let targetActual = computeActualFireMs() ?? (nowMs + 3000)
            hub.armLiveNow(
                mode: modeVal,
                delaySec: armDelayDouble,
                targetActualMs: modeVal == 2 ? targetActual : nowMs,
                burstCmd: buildPreACmd(),
                burstEnabled: true,
                burstDurationMs: preADurationMs()
            )
        } else {
            // 只识别测试：跳过单 A，直接测试规则是否命中
            hub.config.burstBeforeLive = false
            hub.config.autoClick = false
            hub.pushNow()
        }
    }

    var body: some View {
        NavigationView {
            Form {
                sectionPrepare
                sectionTime
                sectionModeAndRules
                sectionStopAndStatus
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
                Text("请检查目标时分秒输入，或开启「顺延到明天」。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            hub.attachBLE(ble)
            gapSecText = String(format: "%.4g", hub.config.globalClickGapSec ?? 0.5)
            scanSecText = String(format: "%.4g", hub.config.intervalSec)
            cooldownSecText = "0"
            holdMsText = String(hub.config.clickIntervalMs)
            tapTimesText = String(hub.config.clickTimes)
            armDelayText = String(format: "%.4g", hub.config.armDelaySec ?? 5.0)
        }
        .onChange(of: gapSecText) { v in hub.config.globalClickGapSec = max(0, min(60, self.doubleFrom(v, fallback: 0.5, minV: 0, maxV: 60))) }
        .onChange(of: scanSecText) { v in hub.config.intervalSec = max(0.2, min(10, self.doubleFrom(v, fallback: 1.0, minV: 0.2, maxV: 10))) }
        .onChange(of: cooldownSecText) { v in hub.config.cooldownSec = max(0, min(60, self.doubleFrom(v, fallback: 0, minV: 0, maxV: 60))) }
        .onChange(of: holdMsText) { v in hub.config.clickIntervalMs = self.intFrom(v, fallback: 120, minV: 50, maxV: 2000) }
        .onChange(of: tapTimesText) { v in hub.config.clickTimes = self.intFrom(v, fallback: 1, minV: 1, maxV: 20) }
    }

    @ViewBuilder
    private var sectionPrepare: some View {
        Section(header: Text("1. 连接与准备")) {
            HStack(spacing: 8) {
                Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                Text(ble.isChannelReady ? "鼠标蓝牙已连接（全功能共用）" : "鼠标未连接").font(.subheadline)
                Spacer()
                Button(ble.isChannelReady ? "断开" : "连接鼠标") {
                    if ble.isChannelReady { ble.disconnect() } else { ble.startScanning() }
                }.font(.caption).buttonStyle(.borderedProminent)
            }.disabled(!ble.isBluetoothReady)

            HStack {
                SystemBroadcastPickerBox().frame(width: 44, height: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text("实时找字需点左边蓝钮开抓屏").font(.caption)
                    Text("纯单 A 连点不用开抓屏").font(.caption2).foregroundColor(.secondary)
                }
            }
            Toggle("后台保活（切 App 后持续点击）", isOn: Binding(get: { hub.keepAliveEnabled }, set: { hub.setKeepAlive($0) })).font(.subheadline)
        }
    }

    @ViewBuilder
    private var sectionTime: some View {
        Section(header: Text("2. 时间设置")) {
            TimelineView(.periodic(from: Date(), by: 0.05)) { ctx in
                Text("现在：" + ContentViewTimeText.format(ctx.date))
                    .font(.system(size: 18, weight: .semibold, design: .monospaced))
            }
            HStack(spacing: 5) {
                TextField("时", text: $targetHour).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 44)
                Text(":")
                TextField("分", text: $targetMin).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 44)
                Text(":")
                TextField("秒", text: $targetSec).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 44)
                Text("+")
                TextField("ms", text: $targetMs).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 52)
                Toggle("顺延", isOn: $ifPassedTomorrow).font(.caption2)
            }
            HStack(spacing: 6) {
                Button("+10秒") { setQuickTarget(Date().addingTimeInterval(10)); ifPassedTomorrow = false }.buttonStyle(.bordered).font(.caption2)
                Button("下一整分") {
                    let next = Calendar.current.date(byAdding: .minute, value: 1, to: Date())!
                    let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: next)
                    setQuickTarget(Calendar.current.date(from: c) ?? next)
                    targetMs = "0"; ifPassedTomorrow = true
                }.buttonStyle(.bordered).font(.caption2)
                Button("20:00") { targetHour="20"; targetMin="00"; targetSec="00"; targetMs="0"; ifPassedTomorrow=true }.buttonStyle(.bordered).font(.caption2)
            }
            HStack(spacing: 6) {
                Text("提前量").font(.subheadline)
                TextField("0", text: $earlyMsText).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 52)
                Text("ms").font(.caption2).foregroundColor(.secondary)
                Button("0") { earlyMsText = "0" }.font(.caption2).buttonStyle(.bordered)
                Button("50") { earlyMsText = "50" }.font(.caption2).buttonStyle(.bordered)
                Button("100") { earlyMsText = "100" }.font(.caption2).buttonStyle(.bordered)
                Spacer()
                if let f = computeActualFireMs() {
                    Text("实际 " + ContentViewTimeText.format(Date(timeIntervalSince1970: Double(f)/1000.0)).suffix(12))
                        .font(.system(size: 11, design: .monospaced)).foregroundColor(.blue)
                }
            }
        }
    }

    @ViewBuilder
    private var sectionModeAndRules: some View {
        Section(header: Text("3. 模式与参数")) {
            Picker("运行模式", selection: $runMode) {
                Text("单A").tag(0)
                Text("单A后实时找字").tag(1)
            }.pickerStyle(.segmented)

            HStack(spacing: 6) {
                Text("点 A:").font(.caption)
                TextField("X", text: $coordState.x1).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 52).font(.caption)
                TextField("Y", text: $coordState.y1).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 52).font(.caption)
                Text("%").font(.caption2).foregroundColor(.secondary)
                Spacer()
                Button("测试单击 A") { ble.tapAt(xPercent: coordState.aPair.0, yPercent: coordState.aPair.1) }
                    .font(.caption2).buttonStyle(.bordered).disabled(!ble.isChannelReady)
            }

            HStack(spacing: 8) {
                Text("单 A 间隔(ms)").font(.caption)
                TextField("120", text: $intervalMsText).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 64).font(.caption)
                Spacer()
            }

            if runMode == 0 {
                HStack(spacing: 8) {
                    Toggle("无限", isOn: $singleInfinite).font(.caption)
                    if !singleInfinite {
                        Text("次数").font(.caption)
                        TextField("20", text: $singleTimesText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 58).font(.caption)
                    }
                    Spacer()
                }
                HStack(spacing: 10) {
                    Button("立即单A连点") { doSingleA(immediate: true) }.font(.caption).buttonStyle(.bordered)
                    Button("到上方时刻定时单A") { doSingleA(immediate: false) }.font(.caption).buttonStyle(.borderedProminent)
                }.disabled(!ble.isChannelReady)
            } else {
                preAFields
                liveRulesFields
            }
        }
    }

    @ViewBuilder
    private var preAFields: some View {
        HStack(spacing: 8) {
            Text("前置单 A 次数").font(.caption)
            TextField("5", text: $preAText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 58).font(.caption)
            Text("次（点完切实时找字）").font(.caption2).foregroundColor(.secondary)
            Spacer()
        }
        Divider()
        HStack {
            Text("实时规则（文字 → X, Y）").font(.caption)
            Spacer()
        }
    }

    @ViewBuilder
    private var liveRulesFields: some View {
        Picker("点击位置方式", selection: Binding(get: { hub.config.effectiveClickFixedPos }, set: { hub.config.clickFixedPos = $0 })) {
            Text("按各行坐标").tag(true)
            Text("点文字本身").tag(false)
        }.pickerStyle(.segmented)

        ForEach($hub.rules, id: \.id) { ruleBinding in
            HStack(spacing: 5) {
                TextField("文字 如:立即预订", text: ruleBinding.keyword).font(.caption).textFieldStyle(.roundedBorder)
                TextField("X", text: percentBinding(ruleBinding.x)).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                TextField("Y", text: percentBinding(ruleBinding.y)).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                Button("删") { hub.removeRule(id: ruleBinding.wrappedValue.id) }.font(.caption2).foregroundColor(.red)
            }
        }

        HStack(spacing: 8) {
            Button("+ 添加一行") { hub.addRule() }.font(.caption2).buttonStyle(.bordered)
            Button("示例（预订/确定）") {
                hub.rules = [OCRRuleItem(keyword: "立即预订", x: 50, y: 50), OCRRuleItem(keyword: "确定", x: 90, y: 96)]
                hub.pushNow()
            }.font(.caption2).buttonStyle(.bordered)
            Spacer()
        }

        TextField("排除词（有则不点，默认：支付）", text: Binding(get: { hub.config.blockKeywordsText ?? "支付" }, set: { hub.config.blockKeywordsText = $0 }))
            .font(.subheadline).textFieldStyle(.roundedBorder)

        Picker("开启时机（单A何时开始）", selection: Binding(get: { hub.config.armMode ?? 0 }, set: { hub.config.armMode = $0 })) {
            Text("立即").tag(0)
            Text("延时").tag(1)
            Text("到上方时刻").tag(2)
        }.pickerStyle(.segmented)

        if (hub.config.armMode ?? 0) == 1 {
            HStack(spacing: 8) {
                Text("延时秒数开始单A").font(.caption)
                TextField("5", text: $armDelayText).keyboardType(.numbersAndPunctuation).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 58).font(.caption)
                Text("秒").font(.caption2).foregroundColor(.secondary)
                Spacer()
            }
        }

        DisclosureGroup("高级参数（数字输入）", isExpanded: $showAdv) {
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    Text("两次点击间隔(秒，0不限)").font(.caption2).frame(width: 132, alignment: .leading)
                    TextField("0.5", text: $gapSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Text("抓屏识别间隔(秒)").font(.caption2).frame(width: 132, alignment: .leading)
                    TextField("1.0", text: $scanSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Text("同词冷却(秒，0不冷却)").font(.caption2).frame(width: 132, alignment: .leading)
                    TextField("0", text: $cooldownSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Text("每次命中单下间隔(ms)").font(.caption2).frame(width: 132, alignment: .leading)
                    TextField("120", text: $holdMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                    Spacer()
                }
                HStack(spacing: 6) {
                    Text("每次命中连点几下").font(.caption2).frame(width: 132, alignment: .leading)
                    TextField("1", text: $tapTimesText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 54)
                    Spacer()
                }
            }
            HStack {
                Button("保存规则文字") { hub.saveCurrentText() }.font(.caption)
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

        Button("开始「单A后实时找字」") { doPreAThenLive(autoClick: true) }
            .font(.subheadline).buttonStyle(.borderedProminent)
        HStack {
            Button("跳过单A，只测试规则") { doPreAThenLive(autoClick: false) }.font(.caption2)
            Spacer()
            Text(hub.manualSyncResult).font(.caption2).foregroundColor(.secondary).lineLimit(2)
        }
    }

    @ViewBuilder
    private var sectionStopAndStatus: some View {
        Section {
            Button(action: {
                hub.stopAll()
                ble.stopAutoClick()
            }) {
                HStack {
                    Spacer()
                    Text("停止全部（单A连点 + 实时找字）").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                    Spacer()
                }
                .padding(.vertical, 6)
            }
            .background(Color.red).cornerRadius(8).listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))

            VStack(alignment: .leading, spacing: 4) {
                Text(hub.statusObj.autoClickEffective == true ? "实时找字状态：自动点击" : "实时找字状态：只识别/未开启")
                    .font(.caption).foregroundColor(hub.statusObj.autoClickEffective == true ? .green : .secondary)
                Text("抓屏心跳：" + (hub.statusObj.lastFrameAgeSec.map { String(format: "%.1f 秒前收到画面", $0) } ?? "未开启直播") +
                     " ｜ 指令桥：" + (hub.statusObj.bleReady ? "已连通" : "未连通"))
                    .font(.caption2).foregroundColor(.secondary)
                Text(hub.statusObj.lastHit).font(.caption)
                Text(hub.statusObj.lastAction).font(.caption).foregroundColor(hub.statusObj.lastAction.contains("安全拦截") ? .orange : .blue)
                Text("主 App 最近写入蓝牙：" + ble.lastSentCommand).font(.caption2).foregroundColor(.secondary)
            }
        }
    }
}






private enum ContentViewTimeText {
    static func format(_ d: Date) -> String {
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
