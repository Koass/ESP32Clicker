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

    // 执行模式：1=单点（原纯单A），2=只实时找字，3=并行单点（原并行点A）
    @State private var execMode: Int = 3

    @State private var targetHour: String = "00"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMs: String = "0"
    @State private var didInitDefaultTargetTime = false
    @State private var earlyMsText: String = "700"
    @State private var ifPassedTomorrow: Bool = true
    @State private var countAutoFire: Bool = true
    @State private var pendingDeletePreset: SavedParamPreset? = nil
    @State private var showDeletePresetConfirm = false
    @State private var traceExpanded = false

    // 触发词与目标词文字（只属于「保存文字 / 读取文字」）
    @State private var trigText: String = "刷新"
    @State private var targetText: String = "立即支付, 确认"
    @State private var showWordsList = false
    @State private var showParamsList = false
    @State private var presetNameText: String = "iphone13"
    @AppStorage("homeSection4Expanded") private var section4Expanded: Bool = false

    // 点击参数（只属于「保存参数 / 读取参数」，一行一个参数）
    @State private var axText: String = "85"
    @State private var ayText: String = "92"
    @State private var aIvText: String = "120"
    @State private var preCountText: String = "35"
    @State private var trigXText: String = "50"
    @State private var trigYText: String = "62"
    @State private var actXText: String = "85"
    @State private var actYText: String = "92"
    @State private var gapSecText: String = "0"
    @State private var scanSecText: String = "0.2"
    @State private var holdMsText: String = "200"
    @State private var tapTimesText: String = "2"
    @State private var trigTimesText: String = "4"
    @State private var trigIvMsText: String = "100"
    @State private var trigGapText: String = "0"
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
        let nowTs = hub.calibratedNowEpochMs() / 1000.0
        if ts <= nowTs - 0.05 {
            if ifPassedTomorrow {
                ts = Calendar.current.date(byAdding: .day, value: 1, to: Date(timeIntervalSince1970: ts))?.timeIntervalSince1970 ?? (ts + 86400)
            } else { return nil }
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
        let now = hub.calibratedDate()
        if let d = Calendar.current.nextDate(after: now, matching: DateComponents(minute: 0, second: 0, nanosecond: 0), matchingPolicy: .nextTime, direction: .forward) {
            return d
        }
        let comps = Calendar.current.dateComponents([.year, .month, .day, .hour], from: now)
        let startOfHour = Calendar.current.date(from: comps) ?? now
        return startOfHour.addingTimeInterval(3600)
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

    private func fmtNum(_ d: Double) -> String {
        String(format: "%.4g", d)
    }

    private func collectWords() {
        hub.config.triggerWordsText = trigText
        hub.config.targetWordsText = targetText
    }

    private func collectParams() {
        hub.config.preAX = doubleFrom(axText, fallback: 85, minV: 0, maxV: 100)
        hub.config.preAY = doubleFrom(ayText, fallback: 92, minV: 0, maxV: 100)
        hub.config.preAIntervalMs = intFrom(aIvText, fallback: 120, minV: 30, maxV: 10000)
        hub.config.preACount = intFrom(preCountText, fallback: 35, minV: 0, maxV: 100000)
        hub.config.triggerX = doubleFrom(trigXText, fallback: 50, minV: 0, maxV: 100)
        hub.config.triggerY = doubleFrom(trigYText, fallback: 62, minV: 0, maxV: 100)
        hub.config.actionX = doubleFrom(actXText, fallback: 85, minV: 0, maxV: 100)
        hub.config.actionY = doubleFrom(actYText, fallback: 92, minV: 0, maxV: 100)
        hub.config.globalClickGapSec = max(0, min(60, doubleFrom(gapSecText, fallback: 0, minV: 0, maxV: 60)))
        hub.config.intervalSec = max(0.05, min(10, doubleFrom(scanSecText, fallback: 0.2, minV: 0.05, maxV: 10)))
        hub.config.cooldownSec = 0
        hub.config.clickIntervalMs = intFrom(holdMsText, fallback: 200, minV: 50, maxV: 2000)
        hub.config.clickTimes = intFrom(tapTimesText, fallback: 2, minV: 1, maxV: 20)
        hub.config.trigClickTimes = intFrom(trigTimesText, fallback: 4, minV: 1, maxV: 20)
        hub.config.trigClickIntervalMs = intFrom(trigIvMsText, fallback: 100, minV: 50, maxV: 2000)
        hub.config.trigGapSec = max(0, min(60, doubleFrom(trigGapText, fallback: 0, minV: 0, maxV: 60)))
        hub.config.trigIntervalSec = hub.config.intervalSec
    }

    private func applyParams(_ p: ClickParamsOnly) {
        axText = fmtNum(p.preAX)
        ayText = fmtNum(p.preAY)
        aIvText = String(p.preAIntervalMs)
        preCountText = String(p.preACount)
        trigXText = fmtNum(p.triggerX)
        trigYText = fmtNum(p.triggerY)
        actXText = fmtNum(p.actionX)
        actYText = fmtNum(p.actionY)
        gapSecText = fmtNum(p.globalClickGapSec)
        scanSecText = fmtNum(p.intervalSec)
        holdMsText = String(p.clickIntervalMs)
        tapTimesText = String(p.clickTimes)
        trigTimesText = String(p.trigClickTimes ?? 4)
        trigIvMsText = String(p.trigClickIntervalMs ?? 100)
        trigGapText = fmtNum(p.trigGapSec ?? 0)
        hub.config.tapTriggerOnRefresh = p.tapTrigger
        collectParams()
        hub.pushNow()
    }

    private func applyDefaultParams() {
        applyParams(ClickParamsOnly.iPhone13Default)
        hub.paramSavedNote = "已恢复 iphone13 默认参数（触发4下×100ms间隔0s、目标2下×200ms间隔0s）"
    }

    private func readSavedParams() {
        if let p = hub.loadSavedParamsFromDisk() {
            applyParams(p)
        }
    }

    private func readSavedWords() {
        if let w = hub.loadLastWordsFromDisk() {
            trigText = w.triggers
            targetText = w.targets
            collectWords()
            hub.pushNow()
        }
    }

    private func stopAllActions() {
        hub.stopAll()
        ble.stopAutoClick()
        hub.manualSyncResult = "已全部停止（单A、定时与实时找字均已停止）"
    }

    private func syncTextFieldsFromConfig() {
        axText = fmtNum(hub.config.effectivePreAX)
        ayText = fmtNum(hub.config.effectivePreAY)
        aIvText = String(hub.config.effectivePreAIntervalMs)
        preCountText = String(hub.config.preACount ?? 35)
        trigXText = fmtNum(hub.config.effectiveTriggerX)
        trigYText = fmtNum(hub.config.effectiveTriggerY)
        actXText = fmtNum(hub.config.effectiveActionX)
        actYText = fmtNum(hub.config.effectiveActionY)
        gapSecText = fmtNum(hub.config.globalClickGapSec ?? 0)
        scanSecText = fmtNum(hub.config.intervalSec)
        holdMsText = String(hub.config.clickIntervalMs)
        tapTimesText = String(hub.config.clickTimes)
        trigTimesText = String(hub.config.effectiveTrigClickTimes)
        trigIvMsText = String(hub.config.effectiveTrigClickIntervalMs)
        trigGapText = fmtNum(hub.config.effectiveTrigGapSec)
    }

    private func modeHintText() -> String {
        switch execMode {
        case 1:
            return "当前：单点。定时开始会提前预装进 ESP32，到点板子直接按下（次数0=无限），无需开抓屏。"
        case 2:
            return "当前：纯实时找字——跳过单点，到点直接识别点击（需先点右上角蓝钮开抓屏）。"
        default:
            return "当前：并行单点极速切换——先一直点A（期间连续识别），命中目标立即停A并以FASTAT极速交给OCR，切换后下方显示实测毫秒数。"
        }
    }

    private func startByMode(timed: Bool) {
        collectParams()
        collectWords()
        guard ble.isChannelReady else {
            ble.startScanning()
            hub.manualSyncResult = "正在自动连接鼠标蓝牙，稍候再试（也可点第1区「自动连接」）"
            return
        }
        let localNowMs = Date().timeIntervalSince1970 * 1000.0
        let targetMsVal: Int64
        if timed {
            guard let t = computeActualFireMs() else {
                showAlert = true
                return
            }
            targetMsVal = t
        } else {
            targetMsVal = Int64(hub.calibratedNowEpochMs().rounded())
        }
        // 扩展端用本机时钟倒计时：将「校准后目标时刻 - 校准后当前时刻」的剩余时长换算到本机时钟
        let remainDelayMs = max(0.0, Double(targetMsVal) - hub.calibratedNowEpochMs())
        let armLocalTargetMs = timed ? Int64((localNowMs + remainDelayMs).rounded()) : Int64(localNowMs.rounded())
        hub.setKeepAlive(true)
        hub.resetParallelSession()
        hub.config.parallelMode = false

        if execMode == 3 {
            let ax = doubleFrom(axText, fallback: 85, minV: 0, maxV: 100)
            let ay = doubleFrom(ayText, fallback: 92, minV: 0, maxV: 100)
            let iv = intFrom(aIvText, fallback: 120, minV: 30, maxV: 10000)
            hub.config.parallelMode = true
            hub.config.preAEnabled = false
            hub.config.externalPreATiming = false
            let remainMs = Double(targetMsVal) - hub.calibratedNowEpochMs()

            if timed && remainMs > 1800 {
                // 用 ESP32 本地 AT times=0 预装无限点 A：到点准点一直点 A，扩展在旁并行识别
                if hub.preloadExactJobOnESP32(targetMaoyanMs: targetMsVal, intervalMs: iv, times: 0, x: ax, y: ay) {
                    hub.config.parallelMode = true
                    hub.config.preAEnabled = false
                    hub.beginParallelSession()
                    hub.armLiveNow(mode: 2, delaySec: 0, targetActualMs: armLocalTargetMs, burstCmd: nil, burstEnabled: false)
                    hub.manualSyncResult = "并行单点已预装：到点先一直点 A，OCR 命中目标后自动停 A 并切换 OCR"
                    return
                }
            }

            hub.beginParallelSession()
            ble.startPositionAutoClick(xPercent: ax, yPercent: ay, intervalMs: iv, times: 0)
            hub.config.parallelMode = true
            hub.config.preAEnabled = false
            hub.armLiveNow(mode: 0, delaySec: 0, targetActualMs: armLocalTargetMs, burstCmd: nil, burstEnabled: false)
            hub.manualSyncResult = "并行单点已开始：先一直点 A（含识别间隙），命中目标后自动停 A 切到 OCR"
        } else if execMode == 1 {
            let cnt = intFrom(preCountText, fallback: 35, minV: 0, maxV: 100000)
            let iv = intFrom(aIvText, fallback: 120, minV: 30, maxV: 10000)
            let x = doubleFrom(axText, fallback: 85, minV: 0, maxV: 100)
            let y = doubleFrom(ayText, fallback: 92, minV: 0, maxV: 100)
            hub.config.preACount = cnt
            hub.config.preAIntervalMs = iv
            hub.config.externalPreATiming = false
            let remainMs = Double(targetMsVal) - hub.calibratedNowEpochMs()
            if timed && remainMs > 1800 {
                // 提前预装进 ESP32 本地微秒定时器，到点准点按下，零蓝牙延迟
                if hub.preloadExactJobOnESP32(targetMaoyanMs: targetMsVal, intervalMs: iv, times: cnt, x: x, y: y) {
                    return
                }
            }
            ble.stopAutoClick()
            if timed {
                hub.schedulePureSingleA(fireEpochMs: Double(targetMsVal), x: x, y: y, intervalMs: iv, times: cnt)
            } else {
                hub.startPureSingleA(x: x, y: y, intervalMs: iv, times: cnt)
            }
        } else {
            ble.stopAutoClick()
            hub.config.preAEnabled = false
            hub.config.externalPreATiming = false
            hub.armLiveNow(mode: timed ? 2 : 0, delaySec: 0, targetActualMs: armLocalTargetMs, burstCmd: nil, burstEnabled: false)
            hub.config.preAEnabled = false
            hub.config.externalPreATiming = false
            hub.pushNow()
        }
    }

    private func triggerCountdown(seconds: Double?) {
        if let s = seconds {
            setTargetDate(hub.calibratedDate().addingTimeInterval(s))
        } else {
            setTargetDate(nextTopOfHour())
        }
        targetMs = "0"
        ifPassedTomorrow = true
        if countAutoFire {
            startByMode(timed: true)
        }
    }

    private func previewLine(_ label: String, _ raw: String) -> String {
        let list = LiveOCRConfig.splitWords(raw)
        if list.isEmpty { return label + "：未填写" }
        return label + "（已识别 \(list.count) 个）：" + list.joined(separator: "、")
    }

    private func presetLine1(_ p: ClickParamsOnly) -> String {
        "A(\(fmtNum(p.preAX)),\(fmtNum(p.preAY))) iv\(p.preAIntervalMs)ms×\(p.preACount)  触(\(fmtNum(p.triggerX)),\(fmtNum(p.triggerY)))  目(\(fmtNum(p.actionX)),\(fmtNum(p.actionY)))"
    }

    private var formContent: some View {
        Form {
            sectionTime
            sectionPrepare
            sectionWords
            sectionParams
            sectionStopStatus
        }
    }

    // 放在普通视图层级里的大标题右侧（iOS 17.2.x 下 RPSystemBroadcastPickerView 放导航栏 ToolbarItem 会导致启动无效会话）
    private var topHeaderBar: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 8) {
                Text("点击助手")
                    .font(.system(size: 28, weight: .bold))
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 1) {
                    Text("点蓝钮").font(.system(size: 12, weight: .bold))
                    Text("开抓屏").font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(.blue)
                SystemBroadcastPickerBox()
                    .frame(width: 62, height: 52)
            }
            Text("内嵌抓屏扩展：" + (SystemBroadcastPickerBox.embeddedExtensionBundleId() ?? "未检测到（请用 Sideloadly 连扩展一起签）"))
                .font(.caption2)
                .foregroundColor(SystemBroadcastPickerBox.embeddedExtensionBundleId() == nil ? Color.red : Color.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 4)
    }

    var body: some View {
        NavigationView {
            ZStack {
                Color(UIColor.systemGroupedBackground).ignoresSafeArea()
                VStack(spacing: 0) {
                    topHeaderBar
                        .frame(maxWidth: 860, alignment: .leading)
                    formContent
                        .frame(maxWidth: 860)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("点击助手")
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarHidden(true)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成（收起键盘）") { hub.hideKeyboard() }.buttonStyle(.bordered)
                }
            }
            .alert("时间设置有误", isPresented: $showAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请检查目标时分秒输入。")
            }
            .confirmationDialog("确定删除这个已保存的参数方案吗？", isPresented: $showDeletePresetConfirm, titleVisibility: .visible) {
                Button("删除方案", role: .destructive) {
                    if let item = self.pendingDeletePreset {
                        hub.deleteParamPreset(item)
                        hub.paramSavedNote = "已删除方案「" + item.displayTitle + "」"
                    }
                    self.pendingDeletePreset = nil
                }
                Button("取消", role: .cancel) { self.pendingDeletePreset = nil }
            } message: {
                Text(self.pendingDeletePreset?.displayTitle ?? "")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
        .onAppear {
            hub.attachBLE(ble)
            trigText = hub.config.triggerWordsText ?? "刷新"
            targetText = hub.config.targetWordsText ?? "立即支付, 确认"
            syncTextFieldsFromConfig()
            if !didInitDefaultTargetTime {
                didInitDefaultTargetTime = true
                setTargetDate(nextTopOfHour())
                targetMs = "0"
                ifPassedTomorrow = true
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSNotification.Name("LiveOCRPresetAutoApplied"))) { _ in
            // 仅在自动套用方案真正发生时同步一次输入框，绝不监听 config 每次变动覆盖用户打字
            self.syncTextFieldsFromConfig()
            self.targetText = self.hub.config.targetWordsText ?? self.targetText
        }
    }

    @ViewBuilder
    private var sectionTime: some View {
        Section(header: Text("1. 自动连接、定时开始与时间校对")) {
            Group {
                HStack(spacing: 8) {
                    Circle().fill(ble.isChannelReady ? Color.green : Color.orange).frame(width: 9, height: 9)
                    Text(ble.isChannelReady ? ("已连接：" + ble.connectedDeviceName) : (ble.isBluetoothReady ? "自动连接鼠标中…" : "请先开启蓝牙")).font(.subheadline).lineLimit(1)
                    Spacer()
                    Button(ble.isChannelReady ? "断开" : "自动连接") {
                        if ble.isChannelReady { ble.disconnect() } else { ble.startScanning() }
                    }.font(.caption).buttonStyle(.borderedProminent)
                }.disabled(!ble.isBluetoothReady)
                Text("单机独占：同一时间只连 1 台设备。换另一台用时，在旧设备点「断开」即可自动交接。").font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
            TimelineView(.periodic(from: Date(), by: 0.05)) { _ in
                VStack(alignment: .leading, spacing: 2) {
                    Text((self.hub.isTimeCalibrated ? "现在（猫眼校准）：" : "现在（本机时间）：") + Self.fmt(self.hub.calibratedDate()))
                        .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    Text(self.countdownLabel()).font(.system(size: 12, design: .monospaced)).foregroundColor(.blue)
                }
            }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Button(hub.timeCalibRunning ? "正在校对…" : "猫眼时间校对") { hub.calibrateWithMaoyan() }
                        .font(.caption).buttonStyle(.borderedProminent).disabled(hub.timeCalibRunning)
                    Text("启动10秒后自动校对；定时全按猫眼时间").font(.caption2).foregroundColor(.secondary)
                }
                Text(hub.timeCalibStatus)
                    .font(.caption2)
                    .foregroundColor(hub.isTimeCalibrated ? Color.green : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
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
                TextField("700", text: $earlyMsText).keyboardType(.numberPad).multilineTextAlignment(.center).textFieldStyle(.roundedBorder).frame(width: 50).font(.caption)
                Toggle("点倒计时按钮后自动执行", isOn: $countAutoFire).font(.caption2)
            }
            Picker("执行模式", selection: $execMode) {
                Text("单点").tag(1)
                Text("纯实时").tag(2)
                Text("并行单点").tag(3)
            }.pickerStyle(.segmented)
            HStack(spacing: 8) {
                Button("定时开始") { startByMode(timed: true) }.font(.subheadline).buttonStyle(.borderedProminent)
                Button("立即开始") { startByMode(timed: false) }.font(.subheadline).buttonStyle(.bordered)
                Spacer()
                Button("停止") { stopAllActions() }.font(.caption).foregroundColor(.red).buttonStyle(.bordered)
            }
            Text(modeHintText()).font(.caption2).foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var sectionPrepare: some View {
        Section(header: Text("2. 抓屏状态、后台保活与紧急停止")) {
            HStack(spacing: 8) {
                Circle().fill(captureActiveNow ? Color.green : Color.gray).frame(width: 8, height: 8)
                Text(captureActiveNow ? "屏幕抓屏运行中" : "抓屏未开启：点顶部「点击助手」右侧蓝钮开启（单点模式不用开）").font(.caption2).foregroundColor(.secondary).lineLimit(2)
            }
            if SystemBroadcastPickerBox.embeddedExtensionBundleId() == nil {
                Text("未检测到内嵌抓屏扩展 ScreenOCRExtension：请用 Sideloadly 签名时勾选/一起签入扩展，否则系统抓屏会提示无效会话。").font(.caption2).foregroundColor(.red).lineLimit(3)
            }
            DisclosureGroup("扩展诊断日志（抓屏秒退时展开看最后几条）", isExpanded: $traceExpanded) {
                if hub.extensionTraceLogs.isEmpty {
                    Text("暂无扩展回传日志：若开了抓屏仍为空，说明扩展进程连初始化都没跑起来。").font(.caption2).foregroundColor(.secondary)
                } else {
                    ForEach(Array(hub.extensionTraceLogs.suffix(15).enumerated()), id: \.offset) { item in
                        Text(item.element).font(.system(size: 10, design: .monospaced)).foregroundColor(.primary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                HStack(spacing: 10) {
                    Button("复制诊断日志") { hub.copyToClipboard(hub.extensionTraceLogs.joined(separator: "\n")) }.font(.caption).buttonStyle(.bordered)
                    Button("清空") { hub.extensionTraceLogs.removeAll() }.font(.caption).buttonStyle(.bordered)
                }
            }.font(.caption)
            Toggle("后台保活（切 App 持续点击）", isOn: Binding(get: { hub.keepAliveEnabled }, set: { hub.setKeepAlive($0) })).font(.caption)
            Toggle("按音量-键紧急停止脚本", isOn: Binding(get: { hub.volumeStopEnabled }, set: { hub.setVolumeStop($0) })).font(.caption)
            if hub.volumeStopEnabled {
                VStack(alignment: .leading, spacing: 2) {
                    Text("按音量-立即停全部点击（后台切 App 也有效）；音量会自动调回原值方便下次再按").font(.caption2).foregroundColor(.secondary)
                    if !hub.volumeStopNote.isEmpty {
                        Text(hub.volumeStopNote).font(.caption2).foregroundColor(.red)
                    }
                }
            }
        }
    }

    private var captureActiveNow: Bool {
        if let age = hub.statusObj.lastFrameAgeSec, age < 2.0 { return true }
        return hub.bridgeOnline && (hub.statusObj.bleReady || hub.statusObj.ocrFrames > 0)
    }

    @ViewBuilder
    private var sectionWords: some View {
        Section(header: Text("3. 触发词与目标词（支持一次填多个）")) {
            VStack(alignment: .leading, spacing: 4) {
                Text("触发词（有任一出现就不点目标；多个用逗号/空格/、分隔）").font(.caption2).foregroundColor(.secondary)
                TextField("刷新, 加载中, 请稍候", text: $trigText).font(.callout).textFieldStyle(.roundedBorder)
                Text(previewLine("触发词", trigText)).font(.caption2).foregroundColor(.blue).lineLimit(2)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("目标词（所有触发词消失且命中任一目标词时点目标坐标；留空则直接点）").font(.caption2).foregroundColor(.secondary)
                TextField("立即支付, 确认支付, 马上支付", text: $targetText).font(.callout).textFieldStyle(.roundedBorder)
                Text(previewLine("目标词", targetText)).font(.caption2).foregroundColor(.green).lineLimit(2)
            }
            HStack(spacing: 8) {
                Button("保存文字") {
                    collectWords()
                    hub.saveWordsOnly(triggers: trigText, targets: targetText)
                }.font(.caption).buttonStyle(.bordered)
                Button("读取文字") { readSavedWords() }.font(.caption).buttonStyle(.bordered)
                Text(hub.textSavedNote).font(.caption2).foregroundColor(.blue).lineLimit(2)
            }
            DisclosureGroup("已保存的文字组合 (\(hub.savedWords.count))", isExpanded: $showWordsList) {
                ForEach(hub.savedWords) { pair in
                    VStack(alignment: .leading, spacing: 3) {
                        Text("触发:" + pair.triggers + " ｜ 目标:" + pair.targets).font(.caption).lineLimit(2)
                        HStack(spacing: 12) {
                            Button("读取") {
                                self.trigText = pair.triggers
                                self.targetText = pair.targets
                                self.collectWords()
                                hub.pushNow()
                                hub.textSavedNote = "已读取这组文字"
                            }.font(.caption).buttonStyle(.borderedProminent)
                            Button("复制") { hub.copyToClipboard(pair.triggers + ", " + pair.targets) }.font(.caption).buttonStyle(.bordered)
                            Spacer()
                            Button("删除") { hub.deleteWordPair(pair) }.font(.caption).buttonStyle(.bordered).tint(.red)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var sectionParams: some View {
        Section {
            Group {
                Text("识别设备：" + hub.phoneModelInfoText).font(.caption2).foregroundColor(.secondary)
                Toggle("识别到 iPhone13 自动套用 iphone13 参数", isOn: Binding(get: { hub.autoIPhone13PresetEnabled }, set: { hub.setAutoIPhone13PresetEnabled($0) })).font(.caption2)
                Toggle("识别到 iPad 自动套用 ipad 参数", isOn: Binding(get: { hub.autoIPadPresetEnabled }, set: { hub.setAutoIPadPresetEnabled($0) })).font(.caption2)
                Text("一键切换方案（也可下方输入名字另存）：").font(.caption2).foregroundColor(.secondary)
                if !self.namedParamPresets.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(self.namedParamPresets) { item in
                                Button(action: {
                                    self.presetNameText = item.name ?? ""
                                    self.applyParams(item.params)
                                    if let nm = item.name, nm == "ipad" || nm == "iphone13" {
                                        self.targetText = self.hub.ensureTargetWord("确认")
                                        self.hub.pushNow()
                                    }
                                    hub.paramSavedNote = "已一键读取参数方案「" + (item.name ?? item.savedAt) + "」"
                                }) {
                                    HStack(spacing: 4) {
                                        Image(systemName: "bolt.fill").font(.caption2)
                                        Text(item.name ?? item.savedAt).font(.caption)
                                    }.padding(.horizontal, 8).padding(.vertical, 4)
                                }.buttonStyle(.borderedProminent).tint(.blue)
                            }
                        }
                    }
                }
                Text(hub.paramSavedNote).font(.caption2).foregroundColor(.green).lineLimit(2)
                if !hub.phoneAutoPresetNote.isEmpty {
                    Text(hub.phoneAutoPresetNote).font(.caption2).foregroundColor(.blue).lineLimit(2)
                }
            }
            if section4Expanded {
                Group {

                    Group {
                        paramRow("单A 坐标 X", $axText, unit: "%", hint: "85")
                        paramRow("单A 坐标 Y", $ayText, unit: "%", hint: "92")
                        paramRow("单A 点击间隔", $aIvText, unit: "ms", hint: "120", isDecimal: false)
                        paramRow("单A 次数(0无限)", $preCountText, unit: "次", hint: "35", isDecimal: false)
                    }
                    Text("— 触发词独立参数（有触发词时生效）—").font(.caption2).foregroundColor(.orange)
                    Group {
                        paramRow("触发词坐标 X", $trigXText, unit: "%", hint: "50")
                        paramRow("触发词坐标 Y", $trigYText, unit: "%", hint: DeviceModelHelper.isIPad ? "58" : "62")
                        paramRow("触发词连点数", $trigTimesText, unit: "下", hint: "4", isDecimal: false)
                        paramRow("触发词单下间隔", $trigIvMsText, unit: "ms", hint: "100", isDecimal: false)
                        paramRow("触发词两次最小间隔", $trigGapText, unit: "秒", hint: "0")
                    }
                    Text("— 目标词参数（触发词消失后生效）—").font(.caption2).foregroundColor(.blue)
                    Group {
                        paramRow("目标词坐标 X", $actXText, unit: "%", hint: "85")
                        paramRow("目标词坐标 Y", $actYText, unit: "%", hint: "92")
                        paramRow("目标词连点数", $tapTimesText, unit: "下", hint: "2", isDecimal: false)
                        paramRow("目标词单下间隔", $holdMsText, unit: "ms", hint: "200", isDecimal: false)
                        paramRow("目标词两次最小间隔", $gapSecText, unit: "秒", hint: "0")
                        paramRow("统一抓屏识别间隔", $scanSecText, unit: "秒", hint: "0.2")
                    }
    
                }
                Group {
                Toggle("有触发词时点触发坐标（不勾则只等不点）", isOn: Binding(get: { hub.config.tapTriggerOnRefresh ?? true }, set: { hub.config.tapTriggerOnRefresh = $0 })).font(.caption2)
                    HStack(spacing: 8) {
                        Button("保存参数") {
                            collectParams()
                            hub.saveClickParamsOnly()
                        }.font(.caption).buttonStyle(.bordered)
                        Button("读取参数") { readSavedParams() }.font(.caption).buttonStyle(.bordered)
                        Button("恢复默认") { applyDefaultParams() }.font(.caption).buttonStyle(.bordered)
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        TextField("方案名字", text: $presetNameText)
                            .font(.caption)
                            .textFieldStyle(.roundedBorder)
                            .frame(minWidth: 80, maxWidth: 120)
                        Button("把当前参数存为此名字") {
                            self.collectParams()
                            if self.hub.saveNamedParamPreset(named: self.presetNameText) {
                                self.hub.hideKeyboard()
                            }
                        }.font(.caption).buttonStyle(.borderedProminent)
                        Spacer()
                    }
                    DisclosureGroup("已保存的参数方案 (\(hub.savedParamPresets.count))", isExpanded: $showParamsList) {
                        ForEach(hub.savedParamPresets) { item in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.displayTitle).font(.caption).fontWeight(.semibold)
                                Text(item.savedAt + " 保存").font(.caption2).foregroundColor(.secondary)
                                Text(presetLine1(item.params)).font(.caption2)
                                Text(presetDetailLine(item.params)).font(.caption2).foregroundColor(.secondary)
                                HStack(spacing: 14) {
                                    Button("读取此方案") {
                                        self.applyParams(item.params)
                                        if let nm = item.name { self.presetNameText = nm }
                                        hub.paramSavedNote = "已读取参数方案「" + item.displayTitle + "」（方案保留在列表中）"
                                    }.font(.caption).buttonStyle(.borderedProminent)
                                    Spacer()
                                    Button("删除") {
                                        self.pendingDeletePreset = item
                                        self.showDeletePresetConfirm = true
                                    }.font(.caption).buttonStyle(.bordered).tint(.red)
                                }
                            }
                        }
                    }
                }
            } else {
                Text(section4CollapsedSummary())
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
            }
        } header: {
            Button(action: { self.section4Expanded.toggle() }) {
                HStack(spacing: 6) {
                    Text(section4HeaderTitle)
                        .font(.subheadline)
                        .foregroundColor(.primary)
                    Spacer()
                    Image(systemName: section4Expanded ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }.buttonStyle(.plain)
        }
    }

    private var section4HeaderTitle: String {
        section4Expanded ? "4. 点击参数（展开中，点此收起）" : "4. 点击参数（已收起，点这里展开）"
    }

    private func section4CollapsedSummary() -> String {
        let t1 = "目标(" + actXText + "," + actYText + ") 连" + tapTimesText + "下×" + holdMsText + "ms ｜ 触发(" + trigXText + "," + trigYText + ") 连" + trigTimesText + "下×" + trigIvMsText + "ms"
        let t2 = "统一识屏间隔 " + scanSecText + " 秒（最小可填0.05）；点标题展开修改或保存。"
        return t1 + "\n" + t2
    }

    @ViewBuilder
    private func paramRow(_ title: String, _ text: Binding<String>, unit: String, hint: String, isDecimal: Bool = true) -> some View {
        HStack(spacing: 8) {
            Text(title).font(.callout)
            Spacer()
            TextField(hint, text: text)
                .keyboardType(isDecimal ? .decimalPad : .numberPad)
                .multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder)
                .frame(width: 88)
                .font(.callout)
            Text(unit).font(.caption).foregroundColor(.secondary).frame(width: 24, alignment: .leading)
        }
    }

    private var namedParamPresets: [SavedParamPreset] {
        hub.savedParamPresets.filter { item in
            guard let n = item.name else { return false }
            return !n.isEmpty
        }
    }

    private func presetDetailLine(_ p: ClickParamsOnly) -> String {
        "间隔\(fmtNum(p.globalClickGapSec))s 抓屏\(fmtNum(p.intervalSec))s 单下\(p.clickIntervalMs)ms×\(p.clickTimes)"
    }

    @ViewBuilder
    private var sectionStopStatus: some View {
        Section {
            Button(action: { stopAllActions() }) {
                HStack {
                    Spacer()
                    Text("停止全部").font(.system(size: 14, weight: .bold)).foregroundColor(.white)
                    Spacer()
                }.padding(.vertical, 6)
            }
            .background(Color.red).cornerRadius(8).listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
            VStack(alignment: .leading, spacing: 3) {
                Text(hub.manualSyncResult).font(.caption).foregroundColor(.blue)
                if !hub.lastSwitchLatencyText.isEmpty {
                    Text(hub.lastSwitchLatencyText).font(.caption).foregroundColor(.orange)
                }
                Text("蓝牙回执：" + ble.lastReply).font(.caption2).foregroundColor(.purple)
                Text("最近识别文字：" + (hub.statusObj.lastRecognized.isEmpty ? "暂无（确认抓屏已开且当前屏幕有清晰文字）" : hub.statusObj.lastRecognized.prefix(10).joined(separator: " ｜ ")))
                    .font(.caption2).foregroundColor(.secondary).lineLimit(3)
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

    private func countdownLabel() -> String {
        guard let target = computeActualFireMs() else { return "未设有效时间" }
        let remain = max(0, (Double(target) - hub.calibratedNowEpochMs()) / 1000.0)
        let mins = Int(remain) / 60
        let secs = remain - Double(mins * 60)
        let tag = hub.isTimeCalibrated ? "（按猫眼时间）" : "（按本机时间）"
        return String(format: "距目标还剩 %d分 %.2f秒 ", mins, secs) + tag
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
                            Button("断开连接") { ble.disconnect() }.foregroundColor(.red).font(.subheadline).buttonStyle(.bordered)
                            Spacer()
                            Button("重置蓝牙配对") { ble.clearPairingAndReset() }.font(.caption).buttonStyle(.bordered)
                        }
                    } else {
                        Button(ble.isScanning ? "停止扫描" : "扫描并自动连接鼠标蓝牙") {
                            if ble.isScanning { ble.stopScan() } else { ble.startScanning() }
                        }.disabled(!ble.isBluetoothReady).buttonStyle(.borderedProminent)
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
