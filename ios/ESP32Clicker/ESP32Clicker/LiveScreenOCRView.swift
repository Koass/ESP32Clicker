import AVFoundation
import UIKit
import SwiftUI
import ReplayKit

struct SystemBroadcastPickerBox: UIViewRepresentable {
    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let v = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 60, height: 60))
        v.showsMicrophoneButton = false
        let appId = Bundle.main.bundleIdentifier ?? "com.example.ESP32Clicker"
        v.preferredExtension = appId + ".ScreenOCR"
        v.tintColor = UIColor.white
        v.backgroundColor = UIColor.systemBlue
        v.layer.cornerRadius = 10
        v.clipsToBounds = true
        return v
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}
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
    @Published var paramSavedNote: String = ""
    @Published var textSavedNote: String = ""
    @Published var keepAliveEnabled: Bool = true
    private var audioPlayer: AVAudioPlayer?
    private var cmdServer: LoopbackCommandServer?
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

    private init() {
        self.config = LiveOCRConfig()
        // 1) 只加载点击参数（不含任何触发词/目标词）
        if let pdata = UserDefaults.standard.data(forKey: paramsOnlyKey),
           let p = try? JSONDecoder().decode(ClickParamsOnly.self, from: pdata) {
            config.preAX = p.preAX; config.preAY = p.preAY
            config.preAIntervalMs = p.preAIntervalMs; config.preACount = p.preACount
            config.triggerX = p.triggerX; config.triggerY = p.triggerY
            config.actionX = p.actionX; config.actionY = p.actionY
            config.globalClickGapSec = p.globalClickGapSec; config.intervalSec = p.intervalSec
            config.clickIntervalMs = p.clickIntervalMs; config.clickTimes = p.clickTimes
            config.tapTriggerOnRefresh = p.tapTrigger
        } else {
            // 首次使用按用户指定默认参数初始化
            config.preAX = 85; config.preAY = 92
            config.preAIntervalMs = 120; config.preACount = 5
            config.triggerX = 50; config.triggerY = 62
            config.actionX = 85; config.actionY = 92
            config.globalClickGapSec = 0; config.intervalSec = 0.5
            config.clickIntervalMs = 200; config.clickTimes = 2
            config.cooldownSec = 0
            config.tapTriggerOnRefresh = true
        }
        config.cooldownSec = 0 // 同词冷却始终 0（同词不冷却）
        config.preAEnabled = true
        config.burstBeforeLive = false
        config.blockKeywordsText = ""

        // 2) 只加载触发词与目标词文字
        config.triggerWordsText = "刷新"
        config.targetWordsText = "立即支付"
        if let wdata = UserDefaults.standard.data(forKey: wordsLastKey),
           let w = try? JSONDecoder().decode(SavedWordPair.self, from: wdata) {
            config.triggerWordsText = w.triggers
            config.targetWordsText = w.targets
        }
        if let ldata = UserDefaults.standard.data(forKey: wordsListKey),
           let arr = try? JSONDecoder().decode([SavedWordPair].self, from: ldata) {
            savedWords = arr
        }
        if let pdata = UserDefaults.standard.data(forKey: paramListKey),
           let parr = try? JSONDecoder().decode([SavedParamPreset].self, from: pdata) {
            savedParamPresets = parr
        }
        keepAliveEnabled = UserDefaults.standard.object(forKey: "liveOCRKeepAliveEnabled") as? Bool ?? true

        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let t = timer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    func attachBLE(_ ble: BLEController) {
        bleRef = ble
        if cmdServer == nil {
            let srv = LoopbackCommandServer { [weak self] cmd in
                DispatchQueue.main.async {
                    self?.bleRef?.send(cmd)
                }
            }
            srv.start()
            cmdServer = srv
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
        }
        if keepAliveEnabled { startKeepAlive() }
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

    private func tick() {
        if busy || pushingManual { return }
        pushConfig(manual: false)
    }

    func pushNow() {
        if pushingManual { return }
        pushingManual = true
        pushConfig(manual: true)
    }

    private func pushConfig(manual: Bool) {
        busy = true
        guard let cfgData = try? JSONEncoder().encode(config) else {
            busy = false; pushingManual = false
            return
        }
        LoopbackHTTPClient.request(method: "POST", body: cfgData) { [weak self] resp in
            guard let self = self else { return }
            if resp != nil {
                self.bridgeOnline = true
                LoopbackHTTPClient.request(method: "GET") { stData in
                    self.busy = false
                    self.pushingManual = false
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.bridgeOnline = true
                        self.syncNote = "实时扩展在线：配置已自动同步"
                        if manual {
                            let stateText = st.autoClickEffective == true ? "已开启" : "未开启"
                            self.manualSyncResult = "同步成功！扩展当前自动点击：\(stateText)"
                        }
                    } else if manual {
                        self.manualSyncResult = "配置已发送给扩展"
                    }
                }
            } else {
                self.busy = false
                self.pushingManual = false
                self.bridgeOnline = false
                self.syncNote = "等待扩展运行：请先点蓝色按钮开启屏幕直播"
                if manual {
                    self.manualSyncResult = "同步失败：扩展尚未运行（请先开启屏幕直播后等 3 秒再点）"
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
        config.armRequestId = Int(Date().timeIntervalSince1970 * 1000.0)
        manualSyncResult = "正在下发开启计划..."
        pushNow()
    }

    func pauseLiveClick() {
        config.autoClick = false
        pushNow()
    }

    func stopAll() {
        pureATimer?.invalidate()
        pureATimer = nil
        config.autoClick = false
        pushNow()
        testActionSilent("stop_click")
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

    // 保存参数：只保存数值/开关类点击参数，绝不碰触发词和目标词文字
    func saveClickParamsOnly() {
        let p = ClickParamsOnly(
            preAX: config.effectivePreAX, preAY: config.effectivePreAY,
            preAIntervalMs: config.effectivePreAIntervalMs, preACount: config.effectivePreACount,
            triggerX: config.effectiveTriggerX, triggerY: config.effectiveTriggerY,
            actionX: config.effectiveActionX, actionY: config.effectiveActionY,
            globalClickGapSec: config.globalClickGapSec ?? 0, intervalSec: config.intervalSec,
            clickIntervalMs: config.clickIntervalMs, clickTimes: config.clickTimes,
            tapTrigger: config.effectiveTapTriggerOnRefresh
        )
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: paramsOnlyKey)
        }
        savedParamPresets.insert(SavedParamPreset(params: p), at: 0)
        if savedParamPresets.count > 20 { savedParamPresets.removeLast() }
        if let listData = try? JSONEncoder().encode(savedParamPresets) {
            UserDefaults.standard.set(listData, forKey: paramListKey)
        }
        pushNow()
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        paramSavedNote = "参数已保存(" + f.string(from: Date()) + ")，点「读取参数」可取回"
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
        ble.stopAutoClick()
        ble.startPositionAutoClick(xPercent: x, yPercent: y, intervalMs: intervalMs, times: times)
        let cntStr = times == 0 ? "无限循环" : String(times) + "次"
        manualSyncResult = "纯单A已开始：(\(Int(x)),\(Int(y))) 间隔\(intervalMs)ms " + cntStr
        statusObj.lastAction = manualSyncResult
    }

    func schedulePureSingleA(fireEpochMs: Double, x: Double, y: Double, intervalMs: Int, times: Int) {
        pureATimer?.invalidate()
        let nowMs = Date().timeIntervalSince1970 * 1000.0
        if fireEpochMs <= nowMs + 150 {
            startPureSingleA(x: x, y: y, intervalMs: intervalMs, times: times)
            return
        }
        config.autoClick = false
        pushNow()
        let fireDate = Date(timeIntervalSince1970: fireEpochMs / 1000.0)
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        manualSyncResult = "纯单A定时已设好：将于 " + f.string(from: fireDate) + " 开始"
        let t = Timer(fire: fireDate, interval: 0, repeats: false) { [weak self] _ in
            guard let self = self else { return }
            self.pureATimer = nil
            self.startPureSingleA(x: x, y: y, intervalMs: intervalMs, times: times)
        }
        RunLoop.main.add(t, forMode: .common)
        pureATimer = t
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
