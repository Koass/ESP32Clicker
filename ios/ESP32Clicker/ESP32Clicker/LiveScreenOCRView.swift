import AVFoundation
import MediaPlayer
import UIKit
import SwiftUI
import ReplayKit

struct SystemBroadcastPickerBox: UIViewRepresentable {
    // 动态从 App 包内 PlugIns/*.appex/Info.plist 读取实际签名后的扩展 Bundle ID。
    // Sideloadly 重签可能改写扩展 ID，若写死 AppID + ".ScreenOCR" 会导致「尝试开始无效的直播会话」。
    static func embeddedExtensionBundleId() -> String? {
        let fm = FileManager.default
        var pluginDirs: [URL] = []
        if let builtIn = Bundle.main.builtInPlugInsURL {
            pluginDirs.append(builtIn)
        }
        pluginDirs.append(URL(fileURLWithPath: Bundle.main.bundlePath).appendingPathComponent("PlugIns"))
        for dir in pluginDirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            let appexURLs = items.filter { $0.pathExtension == "appex" }
            for url in appexURLs {
                let infoURL = url.appendingPathComponent("Info.plist")
                guard let data = try? Data(contentsOf: infoURL),
                      let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] else { continue }
                if let nsExt = plist["NSExtension"] as? [String: Any],
                   let point = nsExt["NSExtensionPointIdentifier"] as? String,
                   point != "com.apple.broadcast-services-upload" {
                    continue
                }
                if let bid = plist["CFBundleIdentifier"] as? String, !bid.isEmpty {
                    return bid
                }
            }
        }
        return nil
    }

    private static func applyConfig(to v: RPSystemBroadcastPickerView) {
        v.showsMicrophoneButton = false
        // 找到真实内嵌扩展则精准指定；找不到则不设 preferredExtension，让系统弹出可用抓屏列表（避免写死错 ID 报无效会话）
        v.preferredExtension = embeddedExtensionBundleId()
        v.tintColor = UIColor.white
        v.backgroundColor = UIColor.systemBlue
        v.layer.cornerRadius = 10
        v.clipsToBounds = true
    }

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 62, height: 52))
        Self.applyConfig(to: v)
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {
        Self.applyConfig(to: uiView)
    }
}

struct SavedTextItem: Identifiable, Codable {
    let id: UUID
    var title: String
    var text: String
}

final class LiveOCRSyncHub: ObservableObject {
    static let shared = LiveOCRSyncHub()

    @Published var config: LiveOCRConfig
    @Published var rules: [OCRRuleItem] = [] {
        didSet {
            config.rules = rules
            config.keywordsText = rules.map { $0.keyword }.joined(separator: "\n")
        }
    }
    @Published var savedItems: [SavedTextItem] = [] // legacy 保留字段不用于新 UI
    @Published var savedWords: [SavedWordPair] = []
    @Published var savedParamPresets: [SavedParamPreset] = []
    @Published var statusObj = LiveOCRStatus()
    @Published var bridgeOnline: Bool = false
    @Published var syncNote: String = "开启实时屏幕直播后，配置会自动同步给后台扩展"
    @Published var manualSyncResult: String = ""
    @Published var extensionTraceLogs: [String] = []
    @Published var lastSwitchLatencyText: String = ""
    @Published var phoneModelInfoText: String = ""
    @Published var phoneAutoPresetNote: String = ""
    @Published var autoIPhone13PresetEnabled: Bool = true
    @Published var autoIPadPresetEnabled: Bool = true
    private var didScheduleStartupAutoCalib = false
    @Published var paramSavedNote: String = ""
    @Published var textSavedNote: String = ""
    @Published var keepAliveEnabled: Bool = true
    // 音量- 紧急停止脚本
    @Published var volumeStopEnabled: Bool = UserDefaults.standard.object(forKey: "volumeMinusStopEnabled") as? Bool ?? true
    @Published var volumeStopNote: String = ""
    private var volObservation: NSKeyValueObservation?
    private var lastObservedVol: Float = 0.5
    private var volumeRestoreTarget: Float = 0.5
    private var ignoreVolUntil: TimeInterval = 0
    private var mpVolumeView: MPVolumeView?
    // 猫眼网络时间校对状态与偏移量（offset = 猫眼服务器时间 - 本机系统时间，单位 ms）
    @Published var timeCalibStatus: String = "未校对：当前使用本机系统时间"
    @Published var isTimeCalibrated: Bool = false
    @Published var timeCalibOffsetMs: Double = 0
    @Published var timeCalibRunning: Bool = false
    private var timeCalibSamples: [(offset: Double, rtt: Double)] = []
    private var anchorLocalMonoMs: Double = 0
    private var anchorCalibEpochMs: Double = 0
    private let timeCalibOffsetKey = "maoyanTimeCalibOffsetMsV1"
    private var audioPlayer: AVAudioPlayer?
    private var cmdServer: LoopbackCommandServer?
    private var fastCmdServer: FastCommandTCPServer?
    private weak var bleRef: BLEController?
    private var observerAdded = false

    private let cfgKey = "liveOCRUserConfigSavedV1"
    private let itemsKey = "liveOCRSavedTextItemsV1"
    private var timer: Timer?
    private var busy = false
    private var pushingManual = false

    private let paramsOnlyKey = "clickParamsOnlySeparateV1"
    private let paramListKey = "clickParamPresetListV1"
    private let wordsLastKey = "wordsPairCurrentSeparateV1"
    private let wordsListKey = "wordsPairListSeparateV1"
    private var pureATimer: Timer?
    // 并行点A模式：OCR 插点坐标与恢复点 A 的串行调度状态
    private var parallelSessionActive: Bool = false
    private var parallelTapBusy: Bool = false
    private var parallelResumeWorkItem: DispatchWorkItem?

    private init() {
        self.config = LiveOCRConfig()
        autoIPhone13PresetEnabled = UserDefaults.standard.object(forKey: "autoApplyIPhone13Preset") as? Bool ?? true
        autoIPadPresetEnabled = UserDefaults.standard.object(forKey: "autoApplyIPadPreset") as? Bool ?? true
        phoneModelInfoText = DeviceModelHelper.marketingName + "（" + DeviceModelHelper.machineIdentifier + "）"
        // 1) 只加载点击参数（不含任何触发词/目标词）
        if let pdata = UserDefaults.standard.data(forKey: paramsOnlyKey),
           let p = try? JSONDecoder().decode(ClickParamsOnly.self, from: pdata) {
            applyClickParamsToConfig(p)
        } else {
            applyClickParamsToConfig(ClickParamsOnly.iPhone13Default)
        }
        // 一次性把旧默认 5 次迁移到新默认 35 次（用户若改过其他次数则保留）
        if !UserDefaults.standard.bool(forKey: "preACountDefault35MigratedV1") {
            if config.preACount == 5 { config.preACount = 35 }
            UserDefaults.standard.set(true, forKey: "preACountDefault35MigratedV1")
        }
        // 一次性把触发词旧默认（1下/120ms 或空值）升级为新的默认 5下/100ms，并回写本地存档防止下次冷启动又读回旧值
        if !UserDefaults.standard.bool(forKey: "trigSpeedDefault5x100MigratedV1") {
            if config.trigClickTimes == nil || (config.trigClickTimes == 1 && (config.trigClickIntervalMs ?? 120) == 120) {
                config.trigClickTimes = 5
                config.trigClickIntervalMs = 100
            }
            UserDefaults.standard.set(true, forKey: "trigSpeedDefault5x100MigratedV1")
            if let d0 = try? JSONEncoder().encode(currentClickParamsSnapshot()) {
                UserDefaults.standard.set(d0, forKey: paramsOnlyKey)
            }
        }

        config.cooldownSec = 0 // 同词冷却始终 0（同词不冷却）
        config.preAEnabled = true
        config.burstBeforeLive = false
        config.blockKeywordsText = ""

        // 2) 只加载触发词与目标词文字（默认目标词包含「确认」）
        config.triggerWordsText = "刷新"
        config.targetWordsText = "立即支付, 确认"
        if let wdata = UserDefaults.standard.data(forKey: wordsLastKey),
           let w = try? JSONDecoder().decode(SavedWordPair.self, from: wdata) {
            config.triggerWordsText = w.triggers
            config.targetWordsText = w.targets
        }
        // 一次性给已有用户的目标词补上「确认」（保留用户原有目标词；若用户故意清空目标词则尊重留空）
        if !UserDefaults.standard.bool(forKey: "targetWordsConfirmAddedV1") {
            let rawT = config.targetWordsText ?? ""
            if !rawT.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                _ = ensureTargetWord("确认")
            }
            UserDefaults.standard.set(true, forKey: "targetWordsConfirmAddedV1")
        }
        if let ldata = UserDefaults.standard.data(forKey: wordsListKey),
           let arr = try? JSONDecoder().decode([SavedWordPair].self, from: ldata) {
            savedWords = arr
        }
        if let pdata = UserDefaults.standard.data(forKey: paramListKey),
           let parr = try? JSONDecoder().decode([SavedParamPreset].self, from: pdata) {
            savedParamPresets = parr
        }
        // iphone13 默认参数升级为 触发4下×100ms/间隔0s、目标2下×200ms/间隔0s（一次性覆盖旧 iphone13 默认方案一次）
        if !UserDefaults.standard.bool(forKey: "iphone13Preset4x2MigratedV1") {
            if let idx = savedParamPresets.firstIndex(where: { $0.name == "iphone13" }) {
                let ep = savedParamPresets[idx].params
                // 仅当现有 iphone13 仍是旧默认（坐标85/92且触发2下目标1下）才覆盖；用户改过的一律保留
                if ep.preAX == 85 && ep.preAY == 92 && ep.actionX == 85 && ep.actionY == 92 && ep.trigClickTimes == 2 && ep.clickTimes == 1 {
                    savedParamPresets[idx] = SavedParamPreset(params: ClickParamsOnly.iPhone13Default, name: "iphone13")
                    persistParamPresetsList()
                }
            } else {
                savedParamPresets.insert(SavedParamPreset(params: ClickParamsOnly.iPhone13Default, name: "iphone13"), at: 0)
                persistParamPresetsList()
            }
            UserDefaults.standard.set(true, forKey: "iphone13Preset4x2MigratedV1")
        } else if !savedParamPresets.contains(where: { $0.name == "iphone13" }) {
            savedParamPresets.insert(SavedParamPreset(params: ClickParamsOnly.iPhone13Default, name: "iphone13"), at: 0)
            persistParamPresetsList()
        }
        // ipad 默认参数：单A(90,96)、目标(90,96)（一次性更新已种入的 ipad 方案一次）
        if !UserDefaults.standard.bool(forKey: "ipadPresetPos90x96MigratedV1") {
            if let idx = savedParamPresets.firstIndex(where: { $0.name == "ipad" }) {
                let ep = savedParamPresets[idx].params
                // 仅当现有 ipad 仍是旧默认坐标 (85,92) 才升级为 (90,96)；用户自定义过坐标的一律保留
                if ep.preAX == 85 && ep.preAY == 92 && ep.actionX == 85 && ep.actionY == 92 {
                    savedParamPresets[idx] = SavedParamPreset(params: ClickParamsOnly.iPadDefault, name: "ipad")
                    persistParamPresetsList()
                }
            } else {
                savedParamPresets.insert(SavedParamPreset(params: ClickParamsOnly.iPadDefault, name: "ipad"), at: 0)
                persistParamPresetsList()
            }
            UserDefaults.standard.set(true, forKey: "ipadPresetPos90x96MigratedV1")
        } else if !savedParamPresets.contains(where: { $0.name == "ipad" }) {
            savedParamPresets.insert(SavedParamPreset(params: ClickParamsOnly.iPadDefault, name: "ipad"), at: 0)
            persistParamPresetsList()
        }
        // iPad 触发词坐标默认改为 (50,58)：更新已种入的 ipad 方案，并同步 iPad 本机未改过默认 Y62 的当前触发坐标
        if !UserDefaults.standard.bool(forKey: "ipadPresetTrig50x58MigratedV1") {
            if let idx = savedParamPresets.firstIndex(where: { $0.name == "ipad" }) {
                savedParamPresets[idx].params.triggerX = 50
                savedParamPresets[idx].params.triggerY = 58
                persistParamPresetsList()
            }
            if DeviceModelHelper.isIPad && config.effectiveTriggerX == 50 && config.effectiveTriggerY == 62 {
                config.triggerX = 50
                config.triggerY = 58
                if let d = try? JSONEncoder().encode(currentClickParamsSnapshot()) {
                    UserDefaults.standard.set(d, forKey: paramsOnlyKey)
                }
            }
            UserDefaults.standard.set(true, forKey: "ipadPresetTrig50x58MigratedV1")
        }
        // 启动自动识别设备型号：iPad / iPhone13 且各自开关开启时自动套用对应参数（绝不自动开始点击）
        applyAutoPresetForCurrentDevice(isStartup: true)
        keepAliveEnabled = UserDefaults.standard.object(forKey: "liveOCRKeepAliveEnabled") as? Bool ?? true

        // 恢复上次猫眼校准的偏移量（沿用校准后的时间基准）
        if let savedOff = UserDefaults.standard.object(forKey: timeCalibOffsetKey) as? NSNumber {
            let off = savedOff.doubleValue
            anchorLocalMonoMs = ProcessInfo.processInfo.systemUptime * 1000.0
            anchorCalibEpochMs = Date().timeIntervalSince1970 * 1000.0 + off
            timeCalibOffsetMs = off
            isTimeCalibrated = true
            let absOff = Int(abs(off).rounded())
            let dirStr = off > 0 ? "慢" : (off < 0 ? "快" : "持平")
            timeCalibStatus = "已载入上次猫眼校准（本机比猫眼" + dirStr + "\(absOff)ms），开抢前建议再校对一次"
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let t = timer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    func attachBLE(_ ble: BLEController) {
        bleRef = ble
        // 进入首页立即尝试自动连接蓝牙
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak ble] in
            ble?.autoConnectIfIdle()
        }
        // 每次冷启动延迟 10 秒再自动校准猫眼时间（给 App 与蓝牙启动留出充足时间，也可提前手动点校对）
        if !didScheduleStartupAutoCalib {
            didScheduleStartupAutoCalib = true
            let calibTimeText = timeCalibStatus
            timeCalibStatus = calibTimeText + "（启动 10 秒后将自动校对）"
            DispatchQueue.main.asyncAfter(deadline: .now() + 10.0) { [weak self] in
                guard let self = self else { return }
                if self.timeCalibRunning { return }
                self.timeCalibStatus = "启动延迟 10 秒自动校准：正在连接猫眼时间校准服务器…"
                self.calibrateWithMaoyan()
            }
        }
        // 让 BLE 对时（TIME）直接对准猫眼校准后的时间轴
        ble.externalClockProvider = { [weak self] in
            guard let self = self else { return Date().timeIntervalSince1970 * 1000.0 }
            return self.calibratedNowEpochMs()
        }
        if cmdServer == nil {
            let srv = LoopbackCommandServer(onCommand: { [weak self] cmd in
                DispatchQueue.main.async {
                    self?.handleIncomingLoopbackCommand(cmd)
                }
            }, onTrace: { [weak self] line in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.extensionTraceLogs.append(line)
                    if self.extensionTraceLogs.count > 60 {
                        self.extensionTraceLogs.removeFirst(self.extensionTraceLogs.count - 60)
                    }
                }
            })
            srv.start()
            cmdServer = srv
        }
        if fastCmdServer == nil {
            let fsrv = FastCommandTCPServer { [weak self] cmd in
                DispatchQueue.main.async {
                    self?.handleIncomingLoopbackCommand(cmd)
                }
            }
            fsrv.start(port: 18767)
            fastCmdServer = fsrv
        }
        if !observerAdded {
            observerAdded = true
            NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
                guard let info = note.userInfo,
                      let typeVal = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                      let type = AVAudioSession.InterruptionType(rawValue: typeVal),
                      type == .ended else { return }
                if self?.keepAliveEnabled == true { self?.startKeepAlive() }
            }
            NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                guard let self = self, self.volumeStopEnabled else { return }
                // 回到前台时重新确保监听器挂载有效
                if self.volObservation == nil { self.startVolumeStopWatch() }
            }
        }
        if keepAliveEnabled { startKeepAlive() }
        // 默认开启「按音量-紧急停止脚本」：首次升级自动开启一次；已开启时确保监听器已挂载并抬音量基准
        if !UserDefaults.standard.bool(forKey: "volumeMinusDefaultOnMigratedV1") {
            UserDefaults.standard.set(true, forKey: "volumeMinusDefaultOnMigratedV1")
            volumeStopEnabled = true
            UserDefaults.standard.set(true, forKey: "volumeMinusStopEnabled")
            startVolumeStopWatch() // 冷启动只挂监听，不静默篡改系统音量；用户手动开关时才调基准音量
            volumeStopNote = "已默认开启音量-紧急停止监听"
        } else if volumeStopEnabled {
            startVolumeStopWatch()
        }
    }

    // MARK: - 音量- 键紧急停止

    func setVolumeStop(_ enabled: Bool) {
        volumeStopEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "volumeMinusStopEnabled")
        if enabled {
            // 开启时顺便把系统音量提到适中位置，保证音量- 按键一定有音量变化可检测
            let cur = AVAudioSession.sharedInstance().outputVolume
            if cur < 0.2 { restoreSystemVolume(0.35) }
            startVolumeStopWatch()
            let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
            volumeStopNote = "已开启音量-停止监听（" + f.string(from: Date()) + "）"
        } else {
            stopVolumeStopWatch()
            volumeStopNote = "已关闭音量-停止"
        }
    }

    private func ensureMPVolumeView() {
        if mpVolumeView == nil {
            let v = MPVolumeView(frame: CGRect(x: 2, y: 2, width: 4, height: 4))
            v.showsRouteButton = false
            v.showsVolumeSlider = true
            v.alpha = 0.01
            v.isUserInteractionEnabled = false
            mpVolumeView = v
        }
        guard let v = mpVolumeView, v.superview == nil else { return }
        if let win = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .flatMap({ $0.windows })
            .first(where: { $0.isKeyWindow }) ?? UIApplication.shared.windows.first {
            win.addSubview(v)
        }
    }

    private func startVolumeStopWatch() {
        stopVolumeStopWatch()
        ensureMPVolumeView()
        let session = AVAudioSession.sharedInstance()
        // 确保音频会话处于活跃状态（后台也能收到音量变化回调）
        if keepAliveEnabled { startKeepAlive() }
        else {
            try? session.setCategory(.playback, options: [.mixWithOthers])
            try? session.setActive(true)
        }
        let cur = session.outputVolume
        lastObservedVol = cur
        volumeRestoreTarget = cur < 0.15 ? 0.3 : cur

        volObservation = session.observe(\.outputVolume, options: [.new]) { [weak self] sess, change in
            let newVol = change.newValue ?? sess.outputVolume
            DispatchQueue.main.async {
                guard let self = self, self.volumeStopEnabled else { return }
                let nowTs = Date().timeIntervalSince1970
                if nowTs < self.ignoreVolUntil {
                    self.lastObservedVol = newVol
                    return
                }
                // 音量下降视为按下音量-
                if newVol < self.lastObservedVol - 0.004 {
                    self.lastObservedVol = newVol
                    self.triggerVolumeStop()
                } else {
                    self.lastObservedVol = newVol
                    if newVol < 0.12 { self.volumeRestoreTarget = 0.3 }
                }
            }
        }
    }

    private func stopVolumeStopWatch() {
        volObservation?.invalidate()
        volObservation = nil
    }

    private func triggerVolumeStop() {
        stopAll() // 停止一切点击（含并行A、定时任务、实时找字）并下发 STOP
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        volumeStopNote = "已触发停止！音量- 按下于 " + f.string(from: Date()) + "，所有脚本已停"
        manualSyncResult = "音量- 紧急停止已生效：所有自动点击均已停止"
        // 恢复音量到基准值，方便下一次继续按音量- 仍能触发
        restoreSystemVolume(volumeRestoreTarget)
    }

    private func restoreSystemVolume(_ target: Float) {
        ignoreVolUntil = Date().timeIntervalSince1970 + 0.75
        lastObservedVol = target
        ensureMPVolumeView()
        guard let slider = mpVolumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider else { return }
        slider.setValue(target, animated: false)
        slider.sendActions(for: .valueChanged)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self = self else { return }
            let cur = AVAudioSession.sharedInstance().outputVolume
            if abs(cur - target) > 0.04, let s = self.mpVolumeView?.subviews.first(where: { $0 is UISlider }) as? UISlider {
                s.setValue(target, animated: false)
                s.sendActions(for: .valueChanged)
            }
        }
    }

    func setKeepAlive(_ enabled: Bool) {
        keepAliveEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "liveOCRKeepAliveEnabled")
        if enabled { startKeepAlive() } else { stopKeepAlive() }
    }

    private func silentWavURL() -> URL? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("live_keepalive_silence.wav")
        if FileManager.default.fileExists(atPath: url.path) { return url }
        let sampleRate: UInt32 = 8000
        let dataSize = UInt32(sampleRate * 2)
        var data = Data()
        func u32(_ v: UInt32) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 4)) }
        func u16(_ v: UInt16) { var x = v.littleEndian; data.append(Data(bytes: &x, count: 2)) }
        data.append(Data("RIFF".utf8)); u32(36 + dataSize)
        data.append(Data("WAVE".utf8))
        data.append(Data("fmt ".utf8)); u32(16); u16(1); u16(1)
        u32(sampleRate); u32(sampleRate * 2); u16(2); u16(16)
        data.append(Data("data".utf8)); u32(dataSize)
        var tinyPCM = [UInt8](repeating: 0, count: Int(dataSize))
        for i in stride(from: 0, to: tinyPCM.count, by: 2) { tinyPCM[i] = 2 }
        data.append(contentsOf: tinyPCM)
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func startKeepAlive() {
        guard let url = silentWavURL() else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, options: [.mixWithOthers])
        try? session.setActive(true)
        if audioPlayer == nil {
            audioPlayer = try? AVAudioPlayer(contentsOf: url)
            audioPlayer?.numberOfLoops = -1
            audioPlayer?.volume = 0.05
        }
        if audioPlayer?.isPlaying != true {
            audioPlayer?.play()
        }
    }

    private func stopKeepAlive() {
        audioPlayer?.stop()
        audioPlayer = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: cfgKey)
        }
    }

    private func persistItems() {
        if let data = try? JSONEncoder().encode(savedItems) {
            UserDefaults.standard.set(data, forKey: itemsKey)
        }
    }

    private func loadItems() {
        if let data = UserDefaults.standard.data(forKey: itemsKey),
           let arr = try? JSONDecoder().decode([SavedTextItem].self, from: data) {
            savedItems = arr
        }
    }

    private var lastAutoBLEScanAttempt: TimeInterval = 0

    private func tick() {
        // 持续自动连蓝牙：未连接且非手动断开时，每 8 秒补一次自动扫描（用户手动点「断开」则不自动连）
        let nowUptime = ProcessInfo.processInfo.systemUptime
        if nowUptime - lastAutoBLEScanAttempt >= 8.0 {
            lastAutoBLEScanAttempt = nowUptime
            bleRef?.autoConnectIfIdle()
        }
        if busy || pushingManual { return }
        pushConfig(manual: false)
    }

    func pushNow() {
        if pushingManual || busy {
            pushAgainAfterCurrent = true
            return
        }
        pushingManual = true
        pushConfig(manual: true)
    }

    private var pushAgainAfterCurrent = false

    private func finishPushCycle() {
        busy = false
        pushingManual = false
        if pushAgainAfterCurrent {
            pushAgainAfterCurrent = false
            DispatchQueue.main.async { [weak self] in
                self?.pushNow()
            }
        }
    }

    private func pushConfig(manual: Bool) {
        busy = true
        guard let cfgData = try? JSONEncoder().encode(config) else {
            finishPushCycle()
            return
        }
        LoopbackHTTPClient.request(method: "POST", body: cfgData) { [weak self] resp in
            guard let self = self else { return }
            if resp != nil {
                self.bridgeOnline = true
                LoopbackHTTPClient.request(method: "GET") { stData in
                    self.finishPushCycle()
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.bridgeOnline = true
                        self.syncNote = "实时扩展在线：配置已自动同步"
                        if manual && !self.pushAgainAfterCurrent {
                            let stateText = st.autoClickEffective == true ? "已开启" : "未开启"
                            self.manualSyncResult = "同步成功！扩展当前自动点击：\(stateText)"
                        }
                    } else if manual {
                        self.manualSyncResult = "配置已发送给扩展"
                    }
                }
            } else {
                let code = LoopbackSecurity.lastStatusCode
                self.finishPushCycle()
                self.bridgeOnline = false
                self.syncNote = "等待扩展运行：需要实时找字时请点蓝色按钮开启屏幕直播"
                if manual {
                    if code == 403 {
                        self.manualSyncResult = "同步失败：回环鉴权被拒绝（HTTP 403），请彻底划掉 App 和抓屏后重开"
                    } else if code != 0 {
                        self.manualSyncResult = "同步失败：扩展返回 HTTP \(code)"
                    } else if !self.config.autoClick {
                        // 纯蓝牙单A/停止等不依赖扩展实时识别的操作：保留蓝牙成功提示，不弹“扩展尚未运行”
                        self.syncNote = "纯蓝牙模式运行中（未开启抓屏扩展，属正常状态）"
                    } else {
                        self.manualSyncResult = "扩展未连接：实时找字/并行识别需先点首页蓝钮开启系统屏幕直播，开好后等 3 秒再点开始"
                    }
                }
            }
        }
    }

    /// 按所选开启时机武装并开启实时找字（mode: 0=立即, 1=延时秒, 2=上方目标时刻）
    func armLiveNow(mode: Int, delaySec: Double, targetActualMs: Int64, burstCmd: String?, burstEnabled: Bool, burstDurationMs: Double = 0) {
        config.autoClick = true
        config.armMode = mode
        config.armDelaySec = delaySec
        config.armTargetEpochMs = Double(targetActualMs)
        config.burstBeforeLive = burstEnabled
        config.initialBurstCmd = burstCmd
        config.burstDurationMs = burstDurationMs
        let nowMsId = Int(Date().timeIntervalSince1970 * 1000.0)
        config.armRequestId = max(nowMsId, (config.armRequestId ?? 0) + 1) // 单调递增防同毫秒碰撞
        manualSyncResult = "正在下发开启计划..."
        pushNow()
    }

    func pauseLiveClick() {
        config.autoClick = false
        pushNow()
    }

    func stopAll() {
        resetParallelSession()
        pureATimer?.invalidate()
        pureATimer = nil
        config.autoClick = false
        config.externalPreATiming = false
        config.parallelMode = false
        pushNow()
        testActionSilent("stop_click")
        // 直接停掉主 App 蓝牙通道上的循环连点（即使抓屏扩展未运行也能停掉无限点A）
        bleRef?.stopAutoClick()
    }

    func resetParallelSession() {
        parallelSessionActive = false
        parallelTapBusy = false
        parallelResumeWorkItem?.cancel()
        parallelResumeWorkItem = nil
    }

    func beginParallelSession() {
        lastSwitchLatencyText = ""
        resetParallelSession()
        parallelSessionActive = true
    }

    /// 处理扩展经 18766 发来的指令：PARA_SWITCH_OCR 会「彻底停止 A 点击并切到 OCR 接管」，PARA_TAPAT 插点后恢复 A，其余指令原样转发蓝牙
    private static let loopbackCmdRegex: NSRegularExpression? = {
        let pat = "^(STOP|PING|TAP|FASTAT \\d{1,5} \\d{1,5} \\d{1,5} \\d{1,5}|TAPAT \\d{1,5} \\d{1,5} \\d{1,5} \\d{1,5}|MOVEAT \\d{1,5} \\d{1,5}|MOVE -?\\d{1,4} -?\\d{1,4}|AUTOAT \\d{1,5} \\d{1,5} \\d{1,5} \\d{1,5})$"
        return try? NSRegularExpression(pattern: pat)
    }()

    private func handleIncomingLoopbackCommand(_ cmd: String) {
        // 入口先拒绝任何换行/回车/控制字符与超长指令（同时覆盖 PARA_ 分支与普通转发分支）
        guard cmd.utf8.count <= 1024, !LoopbackSecurity.containsControlChars(cmd) else { return }
        if cmd.hasPrefix("PARA_SWITCH_OCR ") {
            guard parallelSessionActive else { return }
            // 立即关闭并行 A 会话并取消任何待恢复任务，确保 A 永久停止
            parallelSessionActive = false
            parallelTapBusy = false
            parallelResumeWorkItem?.cancel()
            parallelResumeWorkItem = nil

            let parts = cmd.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
            bleRef?.stopAutoClick() // 立即下发 STOP 停掉板上无限点 A 循环
            if parts.count >= 5,
               let tx = Int(parts[1]), let ty = Int(parts[2]),
               let times = Int(parts[3]), let ivMs = Int(parts[4]) {
                let cmdFast = "FASTAT \(tx) \(ty) \(max(1, min(20, times))) \(max(50, min(2000, ivMs)))"
                bleRef?.send(cmdFast)
            }

            // 计算实测耗时：tFrameGrabUptime 是扩展拿到该帧画面的 systemUptime（同一台手机，时钟同源）
            let nowUptime = ProcessInfo.processInfo.systemUptime
            if parts.count >= 7, let tGrab = Double(parts[6]), let ocrMsVal = Double(parts[5]) {
                let totalMs = max(0, (nowUptime - tGrab) * 1000.0)
                let linkMs = max(0, totalMs - ocrMsVal)
                let line = String(format: "切OCR实测：画面到发出停A指令 %d ms（其中OCR识别 %d ms、回环+下发 %d ms）；目标首按再约10ms", Int(totalMs.rounded()), Int(ocrMsVal.rounded()), Int(linkMs.rounded()))
                lastSwitchLatencyText = line
                manualSyncResult = "已切换到 OCR 并停止 A！" + line
                statusObj.lastAction = manualSyncResult
            } else {
                manualSyncResult = "已切换到 OCR：A 点击已停止，后续由实时找字接管"
                statusObj.lastAction = manualSyncResult
            }
            return
        }

        guard cmd.hasPrefix("PARA_TAPAT ") else {
            // 严格整串正则白名单：参数个数与字符类型完全固定，任何多余字符/换行/参数均拒绝
            if let re = Self.loopbackCmdRegex {
                let range = NSRange(cmd.startIndex..<cmd.endIndex, in: cmd)
                if re.firstMatch(in: cmd, options: [], range: range) != nil {
                    bleRef?.send(cmd)
                }
            }
            return
        }
        guard parallelSessionActive, config.autoClick else { return }
        // 上一次插点还没恢复完 A 时忽略重复触发，避免同一词停在屏幕上把 A 反复打断
        guard !parallelTapBusy else { return }

        let parts = cmd.components(separatedBy: .whitespaces).filter { !$0.isEmpty }
        guard parts.count >= 8,
              let tx = Int(parts[1]), let ty = Int(parts[2]),
              let times = Int(parts[3]), let ivMs = Int(parts[4]),
              let ax = Int(parts[5]), let ay = Int(parts[6]),
              let aIv = Int(parts[7]) else {
            return
        }
        let safeTimes = max(1, min(20, times))
        let safeIv = max(50, min(2000, ivMs))
        let tapDurSec = Double(safeTimes * safeIv) / 1000.0

        parallelTapBusy = true
        // 1. 停止板上的无限点 A 循环并去点目标/触发坐标（固件 startJob 顺序执行，不会打架）
        bleRef?.send("STOP")
        bleRef?.send("TAPAT \(tx) \(ty) \(safeTimes) \(safeIv)")
        statusObj.lastAction = "并行单点：插点坐标(\(tx),\(ty)) x\(safeTimes)，随后自动接着点 A"

        // 2. 点完后恢复无限点 A（times=0 表示无限循环）
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.parallelResumeWorkItem = nil
            guard self.parallelSessionActive, self.config.autoClick else { return }
            self.bleRef?.send("AUTOAT \(ax) \(ay) \(max(30, min(10000, aIv))) 0")
            self.parallelTapBusy = false
        }
        parallelResumeWorkItem?.cancel()
        parallelResumeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + tapDurSec + 0.22, execute: work)
    }

    func testAction(_ action: String) {
        manualSyncResult = "已发送测试指令..."
        LoopbackHTTPClient.request(method: "POST", path: "/test", body: encodeTest(action)) { [weak self] resp in
            guard let self = self else { return }
            if resp != nil {
                LoopbackHTTPClient.request(method: "GET") { stData in
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.manualSyncResult = "测试已执行，请查看下方状态"
                    } else {
                        self.manualSyncResult = "测试请求已执行"
                    }
                }
            } else {
                self.manualSyncResult = "操作未送达：实时扩展尚未运行（请先开启屏幕直播）"
            }
        }
    }

    private func testActionSilent(_ action: String) {
        LoopbackHTTPClient.request(method: "POST", path: "/test", body: encodeTest(action)) { _ in }
    }

    private func encodeTest(_ action: String) -> Data {
        return (try? JSONEncoder().encode(LiveTestRequest(action: action))) ?? Data()
    }

    func addRule() {
        var next = OCRRuleItem(keyword: "", x: 50, y: 50)
        if let last = rules.last { next.x = last.x; next.y = last.y }
        rules.append(next)
    }

    func removeRule(id: UUID) {
        rules.removeAll { $0.id == id }
    }

    private func applyClickParamsToConfig(_ p: ClickParamsOnly) {
        config.preAX = p.preAX; config.preAY = p.preAY
        config.preAIntervalMs = p.preAIntervalMs; config.preACount = p.preACount
        config.triggerX = p.triggerX; config.triggerY = p.triggerY
        config.actionX = p.actionX; config.actionY = p.actionY
        config.globalClickGapSec = p.globalClickGapSec
        config.intervalSec = max(0.05, min(10, p.intervalSec))
        config.clickIntervalMs = p.clickIntervalMs; config.clickTimes = p.clickTimes
        config.tapTriggerOnRefresh = p.tapTrigger
        config.trigClickTimes = p.trigClickTimes ?? 4
        config.trigClickIntervalMs = p.trigClickIntervalMs ?? 100
        config.trigGapSec = p.trigGapSec ?? 0
        config.trigIntervalSec = config.intervalSec // 识屏间隔统一
    }

    func setAutoIPhone13PresetEnabled(_ on: Bool) {
        autoIPhone13PresetEnabled = on
        UserDefaults.standard.set(on, forKey: "autoApplyIPhone13Preset")
        if on {
            applyAutoPresetForCurrentDevice(isStartup: false)
        } else {
            phoneAutoPresetNote = "已关闭自动套用 iphone13 参数（当前参数保持不动）"
        }
    }

    func setAutoIPadPresetEnabled(_ on: Bool) {
        autoIPadPresetEnabled = on
        UserDefaults.standard.set(on, forKey: "autoApplyIPadPreset")
        if on {
            applyAutoPresetForCurrentDevice(isStartup: false)
        } else {
            phoneAutoPresetNote = "已关闭自动套用 ipad 参数（当前参数保持不动）"
        }
    }

    private func applyNamedPresetByName(_ presetName: String, fallback: ClickParamsOnly) {
        let preset = savedParamPresets.first(where: { $0.name == presetName })?.params ?? fallback
        applyClickParamsToConfig(preset)
        if let d = try? JSONEncoder().encode(currentClickParamsSnapshot()) {
            UserDefaults.standard.set(d, forKey: paramsOnlyKey)
        }
        // iphone13 / ipad 两套方案目标词都确保包含「确认」（不删用户其它目标词，不改触发词）
        _ = ensureTargetWord("确认")
        NotificationCenter.default.post(name: Notification.Name("LiveOCRPresetAutoApplied"), object: nil)
    }

    // 若目标词列表里还没有指定词则追加（如「确认」），并同步持久化当前文字组合（不写触发词、不插入历史组合列表）
    @discardableResult
    func ensureTargetWord(_ word: String) -> String {
        let w = word.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !w.isEmpty else { return config.targetWordsText ?? "" }
        let currentRaw = config.targetWordsText ?? ""
        let list = LiveOCRConfig.splitWords(currentRaw)
        if list.contains(w) { return currentRaw }
        let newRaw: String
        if list.isEmpty {
            newRaw = w
        } else {
            newRaw = currentRaw.trimmingCharacters(in: .whitespacesAndNewlines) + ", " + w
        }
        config.targetWordsText = newRaw
        let pair = SavedWordPair(triggers: config.triggerWordsText ?? "刷新", targets: newRaw)
        if let d = try? JSONEncoder().encode(pair) {
            UserDefaults.standard.set(d, forKey: wordsLastKey)
        }
        return newRaw
    }

    private func applyAutoPresetForCurrentDevice(isStartup: Bool) {
        let prefix = isStartup ? "启动识别到 " : "已识别 "
        if DeviceModelHelper.isIPad {
            guard autoIPadPresetEnabled else {
                phoneAutoPresetNote = "识别设备为 iPad（自动套用 ipad 参数已关闭）"
                return
            }
            applyNamedPresetByName("ipad", fallback: ClickParamsOnly.iPadDefault)
            phoneAutoPresetNote = prefix + "iPad：自动使用「ipad」参数（仅套参数未开点击）"
            return
        }
        if DeviceModelHelper.isIPhone13Family {
            guard autoIPhone13PresetEnabled else {
                phoneAutoPresetNote = "识别设备为 iPhone13（自动套用 iphone13 参数已关闭）"
                return
            }
            applyNamedPresetByName("iphone13", fallback: ClickParamsOnly.iPhone13Default)
            phoneAutoPresetNote = prefix + "iPhone13：自动使用「iphone13」参数（仅套参数未开点击）"
            return
        }
        phoneAutoPresetNote = "识别设备为 " + DeviceModelHelper.marketingName + "，非 iPhone13/iPad 指定机型，保持当前通用参数"
    }

    private func currentClickParamsSnapshot() -> ClickParamsOnly {
        return ClickParamsOnly(
            preAX: config.effectivePreAX, preAY: config.effectivePreAY,
            preAIntervalMs: config.effectivePreAIntervalMs, preACount: config.effectivePreACount,
            triggerX: config.effectiveTriggerX, triggerY: config.effectiveTriggerY,
            actionX: config.effectiveActionX, actionY: config.effectiveActionY,
            globalClickGapSec: config.globalClickGapSec ?? 0, intervalSec: config.intervalSec,
            clickIntervalMs: config.clickIntervalMs, clickTimes: config.clickTimes,
            tapTrigger: config.effectiveTapTriggerOnRefresh,
            trigClickTimes: config.effectiveTrigClickTimes,
            trigClickIntervalMs: config.effectiveTrigClickIntervalMs,
            trigGapSec: config.effectiveTrigGapSec,
            trigIntervalSec: config.intervalSec
        )
    }

    private func persistParamPresetsList() {
        if savedParamPresets.count > 60 { savedParamPresets.removeLast(savedParamPresets.count - 60) }
        if let listData = try? JSONEncoder().encode(savedParamPresets) {
            UserDefaults.standard.set(listData, forKey: paramListKey)
        }
    }

    // 保存参数：只保存数值/开关类点击参数，绝不碰触发词和目标词文字
    func saveClickParamsOnly() {
        let p = currentClickParamsSnapshot()
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: paramsOnlyKey)
        }
        savedParamPresets.insert(SavedParamPreset(params: p), at: 0)
        persistParamPresetsList()
        pushNow()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        paramSavedNote = "参数已保存(" + f.string(from: Date()) + ")，点「读取参数」可取回"
    }

    // 按自定义名字保存当前点击参数（如 iphone13）：同名方案直接覆盖更新，方便以后一键调用
    @discardableResult
    func saveNamedParamPreset(named rawName: String) -> Bool {
        let clean = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            paramSavedNote = "请先填写方案名字（例如 iphone13）再保存"
            return false
        }
        let p = currentClickParamsSnapshot()
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: paramsOnlyKey)
        }
        savedParamPresets.removeAll { ($0.name ?? "").trimmingCharacters(in: .whitespacesAndNewlines) == clean }
        savedParamPresets.insert(SavedParamPreset(params: p, name: clean), at: 0)
        persistParamPresetsList()
        pushNow()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        paramSavedNote = "已把当前这套参数存为「" + clean + "」（" + f.string(from: Date()) + "），下次点「" + clean + "」即可一键读取"
        return true
    }

    // 读取：从磁盘读回上次「保存参数」存下的参数（不读取任何文字）
    func loadSavedParamsFromDisk() -> ClickParamsOnly? {
        guard let pdata = UserDefaults.standard.data(forKey: paramsOnlyKey),
              let p = try? JSONDecoder().decode(ClickParamsOnly.self, from: pdata) else {
            paramSavedNote = "还没有保存过参数，请先点「保存参数」"
            return nil
        }
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        paramSavedNote = "已读取已保存参数（" + f.string(from: Date()) + " 读取）"
        return p
    }

    func deleteParamPreset(_ item: SavedParamPreset) {
        savedParamPresets.removeAll { $0.id == item.id }
        if let listData = try? JSONEncoder().encode(savedParamPresets) {
            UserDefaults.standard.set(listData, forKey: paramListKey)
        }
    }

    // 读取：从磁盘读回上次「保存文字」存下的触发词与目标词（不改动点击参数）
    func loadLastWordsFromDisk() -> SavedWordPair? {
        guard let wdata = UserDefaults.standard.data(forKey: wordsLastKey),
              let w = try? JSONDecoder().decode(SavedWordPair.self, from: wdata) else {
            textSavedNote = "还没有保存过文字，请先点「保存文字」"
            return nil
        }
        textSavedNote = "已读取上次保存的文字"
        return w
    }

    // 纯单A：直接由主 App 蓝牙下发 AUTOAT（times=0 表示无限循环，直到手动停止），不依赖抓屏扩展
    func startPureSingleA(x: Double, y: Double, intervalMs: Int, times: Int) {
        pureATimer?.invalidate()
        pureATimer = nil
        config.autoClick = false
        pushNow()
        guard let ble = bleRef else {
            manualSyncResult = "蓝牙未连接：请先连接鼠标再开始单A"
            return
        }
        // 固件 startJob 自身会先停旧任务，直接发一条 AUTOAT 比先发 STOP 再发 AUTOAT 更快
        ble.startPositionAutoClick(xPercent: x, yPercent: y, intervalMs: intervalMs, times: times)
        let cntStr = times == 0 ? "无限循环" : String(times) + "次"
        manualSyncResult = "单点已开始：(\(Int(x)),\(Int(y))) 间隔\(intervalMs)ms " + cntStr
        statusObj.lastAction = manualSyncResult
    }

    /// 把定时任务提前预装进 ESP32 本地微秒定时器（先用猫眼校准时间对时，再下发 AT 准点任务）
    /// 到点由 ESP32 本地按下，不再经过手机 OCR、回环网络和蓝牙临时发送，彻底消除到点延迟。
    func preloadExactJobOnESP32(targetMaoyanMs: Int64, intervalMs: Int, times: Int, x: Double, y: Double) -> Bool {
        guard let ble = bleRef, ble.isChannelReady else {
            manualSyncResult = "蓝牙未连接：无法预装到 ESP32 准点任务"
            return false
        }
        pureATimer?.invalidate()
        pureATimer = nil
        config.autoClick = false
        // 静默通知扩展暂停自动点击（不占用手动推送锁、不覆盖下方预装进度提示）
        if let data = try? JSONEncoder().encode(config) {
            LoopbackHTTPClient.request(method: "POST", body: data) { _ in }
        }
        ble.stopAutoClick()
        manualSyncResult = "正在预装准点任务到 ESP32（先按猫眼时间对时，再下发AT）…"
        statusObj.lastAction = "准点任务预装中：到点由 ESP32 本地微秒计时器直接按下"
        let ivClamped = max(30, intervalMs)
        let cntClamped = max(0, times)
        let xRaw = BLEController.percentToRaw(x)
        let yRaw = BLEController.percentToRaw(y)
        ble.syncClockWithDevice { [weak self, weak ble] ok in
            guard let self = self else { return }
            if ok, let b = ble {
                b.send("AT \(targetMaoyanMs) \(ivClamped) \(cntClamped) \(xRaw) \(yRaw)")
                self.manualSyncResult = "已下发 ESP32 准点定时任务！下方「蓝牙回执」出现 OK AT in 即预装成功，到点由 ESP32 本地直接按下"
                self.statusObj.lastAction = self.manualSyncResult
            } else {
                self.manualSyncResult = "预装失败：ESP32 对时超时，请检查蓝牙连接后重试（或时间改近一点）"
            }
        }
        return true
    }

    func schedulePureSingleA(fireEpochMs: Double, x: Double, y: Double, intervalMs: Int, times: Int) {
        pureATimer?.invalidate()
        // fireEpochMs 为「猫眼校准后时间轴」上的目标 Unix 毫秒，用校准后当前时间换算剩余延迟
        let delaySec = max(0.05, (fireEpochMs - calibratedNowEpochMs()) / 1000.0)
        let fireDate = Date(timeIntervalSince1970: fireEpochMs / 1000.0)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        if delaySec <= 0.2 {
            manualSyncResult = "已到点，立即开始单点"
            startPureSingleA(x: x, y: y, intervalMs: intervalMs, times: times)
            return
        }
        config.autoClick = false
        pushNow()
        manualSyncResult = "单点定时已设好（按校准后时间）：将于 " + f.string(from: fireDate) + " 开始"
        let t = Timer(timeInterval: delaySec, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.pureATimer = nil
            self.startPureSingleA(x: x, y: y, intervalMs: intervalMs, times: times)
        }
        RunLoop.main.add(t, forMode: .common)
        pureATimer = t
    }

    // MARK: - 猫眼网络时间校对

    /// 当前校准后的 Unix 时间戳（毫秒）；未校对时返回本机时间。使用单调时钟锚点防止系统改时间导致跳变。
    func calibratedNowEpochMs() -> Double {
        if isTimeCalibrated {
            return anchorCalibEpochMs + (ProcessInfo.processInfo.systemUptime * 1000.0 - anchorLocalMonoMs)
        }
        return Date().timeIntervalSince1970 * 1000.0
    }

    func calibratedDate() -> Date {
        Date(timeIntervalSince1970: calibratedNowEpochMs() / 1000.0)
    }

    /// 连接猫眼官方演出服务器取毫秒 serverTime，采样 6 次并按最低往返延迟样本消除网络延迟偏差
    func calibrateWithMaoyan() {
        guard !timeCalibRunning else { return }
        timeCalibRunning = true
        timeCalibStatus = "正在连接猫眼时间校准服务器（采样 6 次，约 2 秒）..."
        timeCalibSamples = []
        fetchOneMaoyanSample(index: 0, total: 6)
    }

    private func fetchOneMaoyanSample(index: Int, total: Int) {
        guard index < total else {
            finishMaoyanCalibration()
            return
        }
        let bases = [
            "https://yanchu.maoyan.com/myshow/ajax/performances/rob/main",
            "https://yanchu.maoyan.com/myshow/ajax/performances/calendar/0"
        ]
        let baseUrl = bases[index % bases.count]
        let cacheBust = String(Int(Date().timeIntervalSince1970 * 1000.0)) + String(index)
        guard let url = URL(string: baseUrl + "?_cal=" + cacheBust) else {
            fetchOneMaoyanSample(index: index + 1, total: total)
            return
        }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 4.0
        cfg.timeoutIntervalForResource = 5.0
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpShouldSetCookies = false
        cfg.urlCache = nil
        let session = URLSession(configuration: cfg)
        var req = URLRequest(url: url)
        req.setValue("no-cache, no-store", forHTTPHeaderField: "Cache-Control")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        req.setValue("https://show.maoyan.com/", forHTTPHeaderField: "Referer")

        let m0 = ProcessInfo.processInfo.systemUptime * 1000.0
        let task = session.dataTask(with: req) { [weak self] data, _, error in
            let m1 = ProcessInfo.processInfo.systemUptime * 1000.0
            let localEndMs = Date().timeIntervalSince1970 * 1000.0
            session.finishTasksAndInvalidate()
            var parsedOffset: Double? = nil
            var rttVal: Double = 0
            if error == nil, let d = data,
               let obj = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
               let attr = obj["attrMaps"] as? [String: Any],
               let stNum = attr["serverTime"] as? NSNumber {
                rttVal = max(1.0, m1 - m0)
                // serverTime 为服务端生成响应时刻；加上回程延迟估计 rtt/2 得到精确的本机钟偏移
                parsedOffset = stNum.doubleValue - localEndMs + rttVal / 2.0
            }
            let offCopy = parsedOffset
            let rttCopy = rttVal
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let off = offCopy {
                    self.timeCalibSamples.append((offset: off, rtt: rttCopy))
                }
                self.fetchOneMaoyanSample(index: index + 1, total: total)
            }
        }
        task.resume()
    }

    private func finishMaoyanCalibration() {
        timeCalibRunning = false
        guard !timeCalibSamples.isEmpty else {
            timeCalibStatus = "校对失败：无法连接猫眼时间校准服务器，请检查网络后重试（本次未改动时间）"
            return
        }
        let sorted = timeCalibSamples.sorted { $0.rtt < $1.rtt }
        let take = min(3, max(1, sorted.count / 2))
        let best = Array(sorted.prefix(take))
        let avgOffset = best.map { $0.offset }.reduce(0, +) / Double(best.count)
        let avgRtt = best.map { $0.rtt }.reduce(0, +) / Double(best.count)

        anchorLocalMonoMs = ProcessInfo.processInfo.systemUptime * 1000.0
        anchorCalibEpochMs = Date().timeIntervalSince1970 * 1000.0 + avgOffset
        timeCalibOffsetMs = avgOffset
        isTimeCalibrated = true
        UserDefaults.standard.set(avgOffset, forKey: timeCalibOffsetKey)

        let offRounded = Int(avgOffset.rounded())
        let absOff = abs(offRounded)
        let diffText: String
        if offRounded > 0 {
            diffText = "本机比猫眼慢 \(absOff) ms（已加回 \(absOff) ms）"
        } else if offRounded < 0 {
            diffText = "本机比猫眼快 \(absOff) ms（已减回 \(absOff) ms）"
        } else {
            diffText = "本机与猫眼偏差 0 ms"
        }
        timeCalibStatus = "校对成功！时间偏差：\(diffText)，往返延迟约 \(Int(avgRtt.rounded()))ms。现在起全部按猫眼校准时间计时"
    }

    // 保存文字：只保存触发词与目标词文字组合，绝不改点击参数存档
    func saveWordsOnly(triggers: String, targets: String) {
        let t = triggers.trimmingCharacters(in: .whitespacesAndNewlines)
        let g = targets.trimmingCharacters(in: .whitespacesAndNewlines)
        let pair = SavedWordPair(triggers: t, targets: g)
        savedWords.insert(pair, at: 0)
        if savedWords.count > 30 { savedWords.removeLast() }
        if let ldata = try? JSONEncoder().encode(savedWords) {
            UserDefaults.standard.set(ldata, forKey: wordsListKey)
        }
        if let lastData = try? JSONEncoder().encode(pair) {
            UserDefaults.standard.set(lastData, forKey: wordsLastKey)
        }
        config.triggerWordsText = t
        config.targetWordsText = g
        pushNow()
        textSavedNote = "触发词/目标词已保存(共" + String(savedWords.count) + "组)"
    }

    func deleteWordPair(_ pair: SavedWordPair) {
        savedWords.removeAll { $0.id == pair.id }
        if let ldata = try? JSONEncoder().encode(savedWords) {
            UserDefaults.standard.set(ldata, forKey: wordsListKey)
        }
    }

    func saveParamsOnly() {
        persistConfig()
        pushNow()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        paramSavedNote = "参数已保存(" + f.string(from: Date()) + ")"
    }

    func saveCurrentText() {
        let trimmed = config.keywordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        let preview = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(20))
        savedItems.insert(SavedTextItem(id: UUID(), title: preview, text: trimmed), at: 0)
        if savedItems.count > 50 { savedItems.removeLast() }
        persistItems()
        textSavedNote = "文字已保存(共\(savedItems.count)条)"
    }

    func saveRecognizedText() {
        let joined = statusObj.lastRecognized.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty { return }
        let first = String(statusObj.lastRecognized.first?.prefix(12) ?? "识别文字")
        savedItems.insert(SavedTextItem(id: UUID(), title: "识别：" + first, text: joined), at: 0)
        if savedItems.count > 50 { savedItems.removeLast() }
        persistItems()
        textSavedNote = "文字已保存(共\(savedItems.count)条)"
    }

    func deleteItem(_ item: SavedTextItem) {
        savedItems.removeAll { $0.id == item.id }
        persistItems()
    }

    func loadItem(_ item: SavedTextItem) {
        config.keywordsText = item.text
        pushNow()
    }

    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
        textSavedNote = "已复制到剪贴板"
    }

    func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}
