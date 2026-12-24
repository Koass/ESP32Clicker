import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            HomeMergedView()
                .tabItem { Label("首页", systemImage: "clock.fill") }

            DeviceLogView()
                .tabItem { Label("设备日志", systemImage: "antenna.radiowaves.left.and.right") }
        }
    }
}

struct HomeMergedView: View {
    @EnvironmentObject var ble: BLEController
    @ObservedObject private var hub = LiveOCRSyncHub.shared

    @State private var targetHour: String = "05"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMs: String = "0"
    @State private var earlyMsText: String = "0"
    @State private var ifPassedTomorrow: Bool = true
    @State private var countAutoFire: Bool = true

    // 触发词与目标词文字（只属于「保存文字」）
    @State private var trigText: String = "刷新"
    @State private var targetText: String = "立即支付"
    @State private var showWordsList = false

    // 点击参数（只属于「保存参数」，全数字输入）
    @State private var axText: String = "85"
    @State private var ayText: String = "92"
    @State private var aIvText: String = "120"
    @State private var preCountText: String = "5"
    @State private var trigXText: String = "50"
    @State private var trigYText: String = "50"
    @State private var actXText: String = "85"
    @State private var actYText: String = "92"
    @State private var gapSecText: String = "0"
    @State private var scanSecText: String = "0.5"
    @State private var holdMsText: String = "200"
    @State private var tapTimesText: String = "2"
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

    private func setTargetDate(_ date: Date) {
        let c = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        targetHour = String(format: "%02d", c.hour ?? 0)
        targetMin = String(format: "%02d", c.minute ?? 0)
        targetSec = String(format: "%02d", c.second ?? 0)
        targetMs = String((Int(round(Double(c.nanosecond ?? 0) / 1_000_000.0))) % 1000)
    }

    private func nextTopOfHour() -> Date {
        let now = Date()
        if let d = Calendar.current.nextDate(after: now, matching: DateComponents(minute: 0, second: 0), matchingPolicy: .nextTime) {
            return d
        }
        return now.addingTimeInterval(3600)
    }

    private func intFrom(_ t: String, fallback: Int, minV: Int, maxV: Int) -> Int {
        if let i = Int(t) { return min(maxV, max(minV, i)) }
        if let d = Double(t) { return min(maxV, max(minV, Int(d))) }
        return fallback
    }

    private func doubleFrom(_ t: String, fallback: Double, minV: Double, maxV: Double) -> Double {
        guard let d = Double(t), d.isFinite else { return fallback }
        return min(maxV, max(minV, d))
    }

    // 收集「文字」到 config（只更新文字字段）
    private func collectWords() {
        hub.config.triggerWordsText = trigText
        hub.config.targetWordsText = targetText
    }

    // 收集「点击参数」到 config（只更新参数数值字段）
    private func collectParams() {
        hub.config.preAX = doubleFrom(axText, fallback: 85, minV: 0, maxV: 100)
        hub.config.preAY = doubleFrom(ayText, fallback: 92, minV: 0, maxV: 100)
        hub.config.preAIntervalMs = intFrom(aIvText, fallback: 120, minV: 30, maxV: 2000)
        hub.config.preACount = intFrom(preCountText, fallback: 5, minV: 1, maxV: 500)
        hub.config.preAEnabled = true
        hub.config.triggerX = doubleFrom(trigXText, fallback: 50, minV: 0, maxV: 100)
        hub.config.triggerY = doubleFrom(trigYText, fallback: 50, minV: 0, maxV: 100)
        hub.config.actionX = doubleFrom(actXText, fallback: 85, minV: 0, maxV: 100)
        hub.config.actionY = doubleFrom(actYText, fallback: 92, minV: 0, maxV: 100)
        hub.config.globalClickGapSec = max(0, min(60, doubleFrom(gapSecText, fallback: 0, minV: 0, maxV: 60)))
        hub.config.intervalSec = max(0.3, min(10, doubleFrom(scanSecText, fallback: 0.5, minV: 0.3, maxV: 10)))
        hub.config.cooldownSec = 0 // 同词冷却固定 0 秒
        hub.config.clickIntervalMs = intFrom(holdMsText, fallback: 200, minV: 50, maxV: 2000)
        hub.config.clickTimes = intFrom(tapTimesText, fallback: 2, minV: 1, maxV: 20)
    }

    // mode: 0=立即开始, 1=延时(用第2区延时? 本页统一用目标时刻mode2/立即mode0), 2=到上方目标时刻开始
    private func startFlow(mode: Int, autoClick: Bool, preAOn: Bool) {
        collectParams()
        collectWords()
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "请先连接鼠标蓝牙通道再开始"
            return
        }
        hub.setKeepAlive(true)
        let nowMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded())
        let targetMsVal = computeActualFireMs() ?? (nowMs + 10000)
        hub.config.preAEnabled = preAOn
        hub.config.cooldownSec = 0
        if autoClick {
            let actualArmMode = preAOn ? mode : 0 // 跳过单A测试时立即进入实时识别
            hub.armLiveNow(mode: actualArmMode, delaySec: 0, targetActualMs: targetMsVal,
                           burstCmd: nil, burstEnabled: preAOn)
            hub.config.preAEnabled = preAOn
            hub.pushNow()
        } else {
            hub.config.autoClick = false
            hub.pushNow()
        }
    }

    private func triggerCountdown(seconds: Double?) {
        if let s = seconds {
            setTargetDate(Date().addingTimeInterval(s))
        } else {
            setTargetDate(nextTopOfHour())
        }
        targetMs = "0"
        ifPassedTomorrow = true
        guard countAutoFire else { return }
        startFlow(mode: 2, autoClick: true, preAOn: true)
    }

    var body: some View {
        NavigationView {
            Form {
                sectionPrepare
                sectionTime
                sectionWords
                sectionParams
                sectionStopStatus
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
                Text("请检查目标时分秒输入。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            hub.attachBLE(ble)
            trigText = hub.config.triggerWordsText ?? "刷新"
            targetText = hub.config.targetWordsText ?? "立即支付"
            axText = String(format: "%.4g", hub.config.effectivePreAX)
            ayText = String(format: "%.4g", hub.config.effectivePreAY)
            aIvText = String(hub.config.effectivePreAIntervalMs)
            preCountText = String(hub.config.effectivePreACount)
            trigXText = String(format: "%.4g", hub.config.effectiveTriggerX)
            trigYText = String(format: "%.4g", hub.config.effectiveTriggerY)
            actXText = String(format: "%.4g", hub.config.effectiveActionX)
            actYText = String(format: "%.4g", hub.config.effectiveActionY)
            gapSecText = String(format: "%.4g", hub.config.globalClickGapSec ?? 0)
            scanSecText = String(format: "%.4g", hub.config.intervalSec)
            holdMsText = String(hub.config.clickIntervalMs)
            tapTimesText = String(hub.config.clickTimes)
        }
    }

    @ViewBuilder
    private var sectionPrepare: some View {
        Section(header: Text("1. 连接与准备")) {
            HStack(spacing: 8) {
                Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                Text(ble.isChannelReady ? "鼠标蓝牙已连接" : "鼠标未连接").font(.subheadline)
                Spacer()
                Button(ble.isChannelReady ? "断开" : "连接鼠标") {
                    if ble.isChannelReady { ble.disconnect() } else { ble.startScanning() }
                }.font(.caption).buttonStyle(.borderedProminent)
            }.disabled(!ble.isBluetoothReady)
            HStack {
                SystemBroadcastPickerBox().frame(width: 42, height: 42)
                Text("先点蓝钮开启屏幕抓屏（先A后实时必需）").font(.caption2)
            }
            Toggle("后台保活（切 App 持续点击）", isOn: Binding(get: { hub.keepAliveEnabled }, set: { hub.setKeepAlive($0) })).font(.caption)
        }
    }

    @ViewBuilder
    private var sectionTime: some View {
        Section(header: Text("2. 时间与倒计时")) {
            TimelineView(.periodic(from: Date(), by: 0.05)) { ctx in
                VStack(alignment: .leading, spacing: 2) {
                    Text("现在：" + Self.fmt(ctx.date))
                        .font(.system(size: 17, weight: .semibold, design: .monospaced))
                    Text(self.countdownLabel(at: ctx.date)).font(.system(size: 12, design: .monospaced)).foregroundColor(.blue)
                }
            }
            HStack(spacing: 4) {
                TextField("时", text: $targetHour).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 38)
                Text(":")
                TextField("分", text: $targetMin).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 38)
                Text(":")
                TextField("秒", text: $targetSec).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 38)
                Text("+")
                TextField("ms", text: $targetMs).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 44)
            }
            HStack(spacing: 6) {
                Button("10秒后") { triggerCountdown(seconds: 10) }.font(.caption2).buttonStyle(.bordered)
                Button("30秒后") { triggerCountdown(seconds: 30) }.font(.caption2).buttonStyle(.bordered)
                Button("下一个整点倒计时") { triggerCountdown(seconds: nil) }.font(.caption2).buttonStyle(.borderedProminent)
            }
            HStack(spacing: 8) {
                Text("提前量ms").font(.caption2)
                TextField("0", text: $earlyMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 50).font(.caption)
                Toggle("点倒计时按钮后自动执行", isOn: $countAutoFire).font(.caption2)
            }
        }
    }

    @ViewBuilder
    private var sectionWords: some View {
        Section(header: Text("3. 文字设置（触发词与目标词）")) {
            HStack(spacing: 6) {
                Text("触发词").font(.caption).frame(width: 42, alignment: .leading)
                TextField("刷新（多个用逗号分隔）", text: $trigText).font(.caption).textFieldStyle(.roundedBorder)
            }
            HStack(spacing: 6) {
                Text("目标词").font(.caption).frame(width: 42, alignment: .leading)
                TextField("立即支付（多个用逗号分隔）", text: $targetText).font(.caption).textFieldStyle(.roundedBorder)
            }
            Text("规则：有任一触发词→不点目标词；触发词消失且识别到任一目标词→点目标坐标。").font(.caption2).foregroundColor(.secondary)
            HStack(spacing: 8) {
                Button("保存文字") {
                    collectWords()
                    hub.saveWordsOnly(triggers: trigText, targets: targetText)
                }.font(.caption).buttonStyle(.bordered)
                Text(hub.textSavedNote).font(.caption2).foregroundColor(.blue).lineLimit(1)
                Spacer()
            }
            DisclosureGroup("已保存的文字组合 (\(hub.savedWords.count))", isExpanded: $showWordsList) {
                ForEach(hub.savedWords) { pair in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("触发:" + pair.triggers + " ｜ 目标:" + pair.targets).font(.caption).lineLimit(2)
                        HStack(spacing: 12) {
                            Button("载入") {
                                self.trigText = pair.triggers
                                self.targetText = pair.targets
                                self.collectWords()
                                hub.pushNow()
                            }.font(.caption2)
                            Button("复制") { hub.copyToClipboard(pair.triggers + ", " + pair.targets) }.font(.caption2)
                            Button("删") { hub.deleteWordPair(pair) }.font(.caption2).foregroundColor(.red)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var sectionParams: some View {
        Section(header: Text("4. 点击参数与执行（先单A，后实时找字）")) {
            paramInputsGroup
            Toggle("有触发词时点触发坐标刷新（不勾则只等不点）", isOn: Binding(get: { hub.config.tapTriggerOnRefresh ?? true }, set: { hub.config.tapTriggerOnRefresh = $0 })).font(.caption2)
            HStack(spacing: 8) {
                Button("保存参数") {
                    collectParams()
                    hub.saveClickParamsOnly()
                }.font(.caption).buttonStyle(.bordered)
                Text(hub.paramSavedNote).font(.caption2).foregroundColor(.green).lineLimit(1)
                Spacer()
            }
            Button("开始：先单A再实时找字（立即）") { startFlow(mode: 0, autoClick: true, preAOn: true) }
                .font(.subheadline).buttonStyle(.borderedProminent)
            HStack(spacing: 10) {
                Button("定时开始（用上方时间）") { startFlow(mode: 2, autoClick: true, preAOn: true) }.font(.caption2).buttonStyle(.bordered)
                Button("跳过单A，只测试实时") { startFlow(mode: 0, autoClick: false, preAOn: false) }.font(.caption2)
            }
        }
    }

    @ViewBuilder
    private var paramInputsGroup: some View {
        VStack(spacing: 6) {
            HStack(spacing: 5) {
                Text("前置A X").font(.caption2).frame(width: 44, alignment: .leading)
                TextField("85", text: $axText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 42).font(.caption)
                Text("Y").font(.caption2)
                TextField("92", text: $ayText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 42).font(.caption)
                Text("次数").font(.caption2)
                TextField("5", text: $preCountText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 38).font(.caption)
            }
            HStack(spacing: 5) {
                Text("前置间隔ms").font(.caption2).frame(width: 58, alignment: .leading)
                TextField("120", text: $aIvText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 50).font(.caption)
                Spacer()
            }
            HStack(spacing: 5) {
                Text("触发坐标").font(.caption2).frame(width: 48, alignment: .leading)
                TextField("50", text: $trigXText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
                TextField("50", text: $trigYText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
                Spacer()
            }
            HStack(spacing: 5) {
                Text("目标坐标").font(.caption2).frame(width: 48, alignment: .leading)
                TextField("85", text: $actXText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
                TextField("92", text: $actYText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 46).font(.caption)
                Spacer()
            }
            HStack(spacing: 5) {
                Text("两次间隔s").font(.caption2)
                TextField("0", text: $gapSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                Text("抓屏s").font(.caption2)
                TextField("0.5", text: $scanSecText).keyboardType(.decimalPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 40).font(.caption)
                Text("单下ms").font(.caption2)
                TextField("200", text: $holdMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 42).font(.caption)
                Text("连点").font(.caption2)
                TextField("2", text: $tapTimesText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 30).font(.caption)
            }
        }
    }

    @ViewBuilder
    private var sectionStopStatus: some View {
        Section {
            Button(action: {
                hub.stopAll()
                ble.stopAutoClick()
            }) {
                HStack {
                    Spacer()
                    Text("停止全部").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                    Spacer()
                }.padding(.vertical, 6)
            }
            .background(Color.red).cornerRadius(8).listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(hub.statusObj.lastHit).font(.caption)
                Text(hub.statusObj.lastAction).font(.caption).foregroundColor(.blue)
                Text(statusFootLine).font(.caption2).foregroundColor(.secondary)
            }
        }
    }

    private var statusFootLine: String {
        let ageStr = hub.statusObj.lastFrameAgeSec.map { String(format: "%.1fs", $0) } ?? "未开"
        return "心跳:" + ageStr + " 桥:" + (hub.statusObj.bleReady ? "通" : "断") + " 蓝牙:" + ble.lastSentCommand
    }

    private func countdownLabel(at date: Date) -> String {
        guard let target = computeActualFireMs() else { return "未设有效时间" }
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
