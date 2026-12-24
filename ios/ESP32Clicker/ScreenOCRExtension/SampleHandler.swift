import Foundation
import ReplayKit
import CoreImage
import CoreGraphics
import CoreVideo
import CoreMedia
import Vision
import CoreBluetooth

final class BLECommandClient: NSObject, CBCentralManagerDelegate, CBPeripheralDelegate {
    private var central: CBCentralManager!
    private var peripheral: CBPeripheral?
    private var rxChar: CBCharacteristic?
    private var connecting = false
    private var cmdQueue: [String] = []
    private var awaitingWrite = false
    private let queue: DispatchQueue
    private let onStateChange: (Bool) -> Void
    private let onDetail: (String) -> Void
    private let onWriteSent: (String) -> Void

    private let nusUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let rxUUID  = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let hidUUID = CBUUID(string: "1812")

    init(queue: DispatchQueue,
         onStateChange: @escaping (Bool) -> Void, onDetail: @escaping (String) -> Void,
         onWriteSent: @escaping (String) -> Void) {
        self.queue = queue
        self.onStateChange = onStateChange
        self.onDetail = onDetail
        self.onWriteSent = onWriteSent
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
        startWatchdog()
    }

    private var targetNameStorage = "ESP32-Mouse"
    private var manualStopped = false

    func setPeripheralName(_ name: String) {
        queue.async { [weak self] in
            self?.targetNameStorage = name
        }
    }

    func sendCommand(_ cmd: String) {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.cmdQueue.append(cmd)
            if self.cmdQueue.count > 20 { self.cmdQueue.removeFirst(self.cmdQueue.count - 20) }
            if self.peripheral == nil { self.connectKnown() }
            self.drain()
        }
    }

    func forceReconnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.manualStopped = false
            self.forceReconnectNow()
        }
    }

    func stopAutoConnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.manualStopped = true
            if let p = self.peripheral {
                self.central.cancelPeripheralConnection(p)
            }
            self.peripheral = nil
            self.rxChar = nil
            self.connecting = false
            self.onStateChange(false)
            self.onDetail("已通过统一蓝牙按钮断开（停止自动重连）")
        }
    }

    func resumeAutoConnect() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.manualStopped = false
            self.connectKnown()
        }
    }

    private func forceReconnectNow() {
        if let p = peripheral {
            central.cancelPeripheralConnection(p)
        }
        peripheral = nil
        rxChar = nil
        connecting = false
        awaitingWrite = false
        onStateChange(false)
        onDetail("手动重连：正在重新搜索 ESP32-Mouse ...")
        queue.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.connectKnown() }
    }

    private func startWatchdog() {
        queue.asyncAfter(deadline: .now() + 4.0) { [weak self] in
            guard let self = self else { return }
            if self.central.state == .poweredOn && !self.manualStopped {
                if self.peripheral == nil {
                    self.connectKnown()
                } else if self.peripheral?.state == .disconnected && !self.connecting {
                    self.peripheral = nil
                    self.rxChar = nil
                    self.onStateChange(false)
                    self.connectKnown()
                }
            }
            self.startWatchdog()
        }
    }

    private func drain() {
        guard let p = peripheral, p.state == .connected, let rx = rxChar else { return }
        while !cmdQueue.isEmpty {
            let cmd = cmdQueue.removeFirst()
            let data = Data((cmd + "\n").utf8)
            if rx.properties.contains(.writeWithoutResponse) {
                guard p.canSendWriteWithoutResponse else {
                    cmdQueue.insert(cmd, at: 0)
                    return
                }
                p.writeValue(data, for: rx, type: .withoutResponse)
                onWriteSent(cmd)
            } else {
                guard !awaitingWrite else {
                    cmdQueue.insert(cmd, at: 0)
                    return
                }
                awaitingWrite = true
                p.writeValue(data, for: rx, type: .withResponse)
                onWriteSent(cmd)
                return
            }
        }
    }

    private func connectKnown() {
        if manualStopped { return }
        guard peripheral == nil else { return }
        guard central.state == .poweredOn else {
            if central.state == .unauthorized {
                onDetail("蓝牙权限未授权：请到 iPhone 设置里允许扩展使用蓝牙")
            }
            return
        }
        let targetName = targetNameStorage
        onDetail("正在搜索 ESP32-Mouse 蓝牙设备...")

        let connected = central.retrieveConnectedPeripherals(withServices: [hidUUID])
        if let p = connected.first(where: { ($0.name ?? "") == targetName }) {
            connect(p)
            return
        }

        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self else { return }
            if self.central.isScanning { self.central.stopScan() }
            if self.peripheral == nil {
                self.onDetail("未搜到 \(targetName)：确认鼠标在广播且手机蓝牙已开启")
                self.connectKnown()
            }
        }
    }

    private func connect(_ p: CBPeripheral) {
        onDetail("正在连接 \(p.name ?? "设备") ...")
        if central.isScanning { central.stopScan() }
        peripheral = p
        connecting = true
        p.delegate = self
        central.connect(p, options: nil)

        // 7 秒连接超时保护，防止永久卡在 connecting 状态
        queue.asyncAfter(deadline: .now() + 7.0) { [weak self] in
            guard let self = self else { return }
            if let cur = self.peripheral, cur.identifier == p.identifier && cur.state != .connected {
                self.onDetail("连接超时，正在取消并重新尝试连接...")
                self.central.cancelPeripheralConnection(cur)
                self.peripheral = nil
                self.rxChar = nil
                self.connecting = false
                self.onStateChange(false)
                self.connectKnown()
            }
        }
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            onDetail("扩展蓝牙已就绪，开始查找 ESP32")
            connectKnown()
        case .unauthorized:
            onStateChange(false)
            onDetail("蓝牙权限未授权：请到 iPhone 设置里允许扩展使用蓝牙")
        case .poweredOff:
            onStateChange(false)
            onDetail("手机蓝牙处于关闭状态")
        default:
            onDetail("扩展蓝牙状态 code=\(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        if name == targetNameStorage && self.peripheral == nil {
            connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connecting = false
        onDetail("已连上蓝牙链路，正在发现点击服务 NUS...")
        peripheral.delegate = self
        peripheral.discoverServices([nusUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        // 关键修复：连接失败必须清空 peripheral 和 connecting，否则 guard peripheral == nil 会永久拦截后续重连！
        if self.peripheral?.identifier == peripheral.identifier {
            self.peripheral = nil
            self.rxChar = nil
        }
        connecting = false
        awaitingWrite = false
        onStateChange(false)
        let errText = error?.localizedDescription ?? "未知错误"
        onDetail("连接失败（\(errText)），2 秒后自动重试...")
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in self?.connectKnown() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if self.peripheral?.identifier == peripheral.identifier {
            self.peripheral = nil
            self.rxChar = nil
            self.connecting = false
            self.awaitingWrite = false
            onStateChange(false)
            onDetail("与鼠标链路断开，1.5 秒后自动重连...")
        }
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.connectKnown() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if error != nil || !(peripheral.services ?? []).contains(where: { $0.uuid == nusUUID }) {
            onDetail("未发现 NUS 串口服务，断开重连重试中...")
            central.cancelPeripheralConnection(peripheral)
            return
        }
        if let s = peripheral.services?.first(where: { $0.uuid == nusUUID }) {
            peripheral.discoverCharacteristics([rxUUID], for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let rx = service.characteristics?.first(where: { $0.uuid == rxUUID }) {
            rxChar = rx
            onStateChange(true)
            onDetail("点击通道已就绪，可随时下发点击指令")
            drain()
        } else {
            onDetail("未找到 NUS 写入特征，断开重连重试...")
            central.cancelPeripheralConnection(peripheral)
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        drain()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        awaitingWrite = false
        if error != nil {
            onStateChange(false)
        }
        drain()
    }
}

final class SampleHandler: RPBroadcastSampleHandler {
    private let ocrQueue = DispatchQueue(label: "screen.ocr.vision.queue") // OCR 与参数/状态队列
    private let bleQueue = DispatchQueue(label: "screen.ocr.ble.queue")   // 专属于蓝牙的独立队列
    private let httpQueue = DispatchQueue(label: "screen.ocr.http.queue") // 回环 HTTP 服务队列

    private var config = LiveOCRConfig()
    private var status = LiveOCRStatus()
    private var perKeywordLastHit: [String: TimeInterval] = [:]
    private var lastAnyClickTime: TimeInterval = 0
    private var lastSentCmdString = "尚未下发任何点击指令"
    private var bleReadyFlag = false
    private var bleDetailString = "初始化蓝牙中"
    private var broadcasting = false

    private var isProcessingFrame = false
    private var lastFrameTime: TimeInterval = 0
    private var lastFrameTimestamp: TimeInterval = 0
    private let frameLock = NSLock() // 只保护跨线程的抓屏节流/心跳字段

    private var ciContext: CIContext?
    private var currentArmRequestId: Int = 0
    private var armedStartEpochMs: Double? = nil
    private var pendingBurstCmd: String? = nil
    private var burstExecuted = true
    private var bleClient: BLECommandClient?
    private var httpServer: LoopbackHTTPServer?

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        let server = LoopbackHTTPServer(
            onConfigData: { [weak self] data in self?.applyConfigData(data) },
            onTestData: { [weak self] data in self?.handleTestData(data) },
            statusProvider: { [weak self] in
                guard let self = self else { return Data() }
                return self.ocrQueue.sync { () -> Data in
                    self.status.updatedAt = Date().timeIntervalSince1970
                    self.status.bleReady = self.bleReadyFlag
                    self.status.broadcasting = self.broadcasting
                    self.status.autoClickEffective = self.config.autoClick
                    self.status.keywordsEffective = self.config.keywordsText
                    self.status.bleDetail = self.bleDetailString
                    self.status.lastSentCmd = self.lastSentCmdString
                    let lf = self.readLastFrameTimestamp()
                    if lf > 0 {
                        self.status.lastFrameAgeSec = max(0, Date().timeIntervalSince1970 - lf)
                    }
                    return (try? JSONEncoder().encode(self.status)) ?? Data()
                }
            }
        )
        httpServer = server
        server.start()

        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            self.broadcasting = true
            self.status.broadcasting = true
            self.ciContext = CIContext()
            if let saved = UserDefaults.standard.data(forKey: "liveOCRConfigV1"),
               let decoded = try? JSONDecoder().decode(LiveOCRConfig.self, from: saved) {
                self.config = decoded
            }
            self.setupBLEClient()
            self.bleClient?.setPeripheralName(self.config.peripheralName)
        }
    }

    private func setupBLEClient() {
        // 仅在 ocrQueue 上调用
        let client = BLECommandClient(
            queue: self.bleQueue,
            onStateChange: { [weak self] ready in
                self?.ocrQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.bleReadyFlag = ready
                    self.status.bleReady = ready
                }
            },
            onDetail: { [weak self] text in
                self?.ocrQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.bleDetailString = text
                    self.status.bleDetail = text
                }
            },
            onWriteSent: { [weak self] cmd in
                self?.ocrQueue.async { [weak self] in
                    guard let self = self else { return }
                    self.lastSentCmdString = "已写入蓝牙: " + cmd
                    self.status.lastSentCmd = self.lastSentCmdString
                }
            }
        )
        self.bleClient = client
    }

    override func broadcastPaused() {
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播已被系统暂停（可手动恢复）"
        }
    }

    override func broadcastResumed() {
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播继续运行中"
        }
    }

    override func broadcastFinished() {
        httpServer?.stop()
        ocrQueue.async { [weak self] in
            self?.broadcasting = false
            self?.status.broadcasting = false
        }
    }

    private func readLastFrameTimestamp() -> TimeInterval {
        frameLock.lock()
        defer { frameLock.unlock() }
        return lastFrameTimestamp
    }

    private func applyConfigData(_ data: Data) {
        guard let newConfig = try? JSONDecoder().decode(LiveOCRConfig.self, from: data) else { return }
        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            self.config = newConfig
            let reqId = newConfig.armRequestId ?? 0
            if newConfig.armRequestId != nil && reqId != currentArmRequestId {
                currentArmRequestId = reqId
                let nowMs = Date().timeIntervalSince1970 * 1000.0
                switch newConfig.effectiveArmMode {
                case 1:
                    armedStartEpochMs = nowMs + newConfig.effectiveArmDelaySec * 1000.0
                case 2:
                    let tgt = newConfig.armTargetEpochMs ?? nowMs
                    armedStartEpochMs = max(nowMs, tgt)
                default:
                    armedStartEpochMs = nowMs
                }
                let bc = (newConfig.effectiveBurstBeforeLive ? (newConfig.initialBurstCmd ?? "") : "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if bc.isEmpty {
                    pendingBurstCmd = nil
                    burstExecuted = true
                } else {
                    pendingBurstCmd = bc
                    burstExecuted = false
                }
            }
            self.status.autoClickEffective = newConfig.autoClick
            self.status.keywordsEffective = newConfig.keywordsText
            self.bleClient?.setPeripheralName(newConfig.peripheralName)
            self.status.lastAction = "已同步新配置（关键词 \(newConfig.keywordList.count) 个，自动点击\(newConfig.autoClick ? "开" : "关")）"
            self.status.updatedAt = Date().timeIntervalSince1970
            if let encoded = try? JSONEncoder().encode(newConfig) {
                UserDefaults.standard.set(encoded, forKey: "liveOCRConfigV1")
            }
        }
    }

    private func handleTestData(_ data: Data) {
        guard let req = try? JSONDecoder().decode(LiveTestRequest.self, from: data) else { return }
        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            if self.bleClient == nil { self.setupBLEClient() }
            switch req.action {
            case "ble_reconnect":
                self.bleClient?.forceReconnect()
                self.status.lastAction = "手动测试：已触发蓝牙强制重连"
            case "ble_stop":
                self.bleClient?.stopAutoConnect()
                self.status.lastAction = "已按统一按钮断开蓝牙并停止扩展自动重连"
            case "ble_start":
                self.bleClient?.resumeAutoConnect()
                self.status.lastAction = "已按统一按钮恢复蓝牙自动连接"
            case "stop_click":
                self.bleClient?.sendCommand("STOP")
                self.status.lastAction = "已下发停止指令 STOP 给 ESP32"
            case "ping":
                self.bleClient?.sendCommand("PING")
                self.status.lastAction = "手动测试：已请求发送 PING"
            case "tap_center":
                self.bleClient?.sendCommand("TAPAT 16384 16384 1 150")
                self.status.lastAction = "手动测试：已请求点击屏幕正中心（16384,16384）"
            default:
                break
            }
            self.status.updatedAt = Date().timeIntervalSince1970
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, CMSampleBufferIsValid(sampleBuffer) else { return }

        frameLock.lock()
        lastFrameTimestamp = Date().timeIntervalSince1970
        let nowTs = lastFrameTimestamp
        frameLock.unlock()

        // 用原子式占位避免重叠执行 OCR；读取间隔放 ocrQueue 太绕，这里直接读取安全常量 0.35s 做硬下限节流，精确间隔在 ocrQueue 内再控制一次
        frameLock.lock()
        if isProcessingFrame || (nowTs - lastFrameTime) < 0.25 {
            frameLock.unlock()
            return
        }
        isProcessingFrame = true
        lastFrameTime = nowTs
        frameLock.unlock()

        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                resetBusy()
                return
            }
            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            guard srcW > 0, srcH > 0 else { resetBusy(); return }

            let scale = 640.0 / Double(srcW)
            let targetW = 640.0
            let targetH = (Double(srcH) * scale).rounded()

            let ciImage = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            var cgImage: CGImage? = nil
            if let ctx = ciContext {
                cgImage = ctx.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            } else {
                let newCtx = CIContext()
                cgImage = newCtx.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            }
            guard let image = cgImage else {
                resetBusy()
                return
            }
            ocrQueue.async { [weak self] in
                self?.runOCRAndClick(image: image)
            }
        }
    }

    private func resetBusy() {
        frameLock.lock()
        isProcessingFrame = false
        frameLock.unlock()
    }

    private func runOCRAndClick(image: CGImage) {
        defer { resetBusy() }
        let nowTs = Date().timeIntervalSince1970
        autoreleasepool {
            _runOCR(image: image, nowTs: nowTs)
        }
    }

    private func _runOCR(image: CGImage, nowTs: TimeInterval) {
        let currentConfig = config
        // 二次精确间隔控制（按用户设定的 intervalSec）
        if (nowTs - lastAnalyzedTime) < max(0.4, currentConfig.intervalSec) {
            return
        }
        lastAnalyzedTime = nowTs

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.008

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        do {
            try handler.perform([request])
        } catch {
            status.lastAction = "OCR 识别异常：\(error.localizedDescription)"
            return
        }

        struct HitItem { let raw: String; let norm: String; let x: Double; let y: Double }
        var items: [HitItem] = []
        for obs in (request.results ?? []) {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox
            let xPct = Double(bb.midX) * 100.0
            let yPct = (1.0 - Double(bb.midY)) * 100.0
            let clean = top.string.components(separatedBy: .whitespacesAndNewlines).joined()
            items.append(HitItem(raw: top.string, norm: clean, x: xPct, y: yPct))
        }

        status.ocrFrames += 1
        status.autoClickEffective = currentConfig.autoClick
        status.keywordsEffective = currentConfig.keywordsText
        status.bleDetail = bleDetailString
        status.lastSentCmd = lastSentCmdString
        status.lastRecognized = Array(items.map { $0.raw }.prefix(15))
        status.updatedAt = Date().timeIntervalSince1970

        let keywords = currentConfig.keywordList
        let blockList = currentConfig.blockKeywordList
        var blockHitWord: String? = nil
        for bw in blockList {
            let bwNorm = bw.components(separatedBy: .whitespacesAndNewlines).joined()
            if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(bwNorm) }) {
                blockHitWord = bw
                break
            }
        }

        // A. 检查定时后开启是否已到点（未到点只识别，不点击也不消耗冷却）
        let nowMs = nowTs * 1000.0
        if let armStart = armedStartEpochMs, nowMs < armStart {
            for kw in keywords {
                let kwNorm = kw.components(separatedBy: .whitespacesAndNewlines).joined()
                if let hit = items.first(where: { $0.norm.localizedCaseInsensitiveContains(kwNorm) }) {
                    status.lastHit = "预览命中「\(hit.raw)」(\(String(format: "%.1f", hit.x))%, \(String(format: "%.1f", hit.y))%)"
                    break
                }
            }
            status.lastAction = String(format: "实时点击定时开启中：约 %.1f 秒后自动开启（当前只识别不点击）", (armStart - nowMs) / 1000.0)
            return
        }

        if keywords.isEmpty {
            status.lastAction = blockHitWord != nil ? "屏幕含排除词「\(blockHitWord!)」，保护中（未设关键词）" : "未设置关键词（仅显示识别结果）"
            return
        }

        // B. 到达开启时刻且需要先执行一轮首轮任务
        if !burstExecuted {
            burstExecuted = true
            if let bc = pendingBurstCmd, !bc.isEmpty {
                if bleReadyFlag {
                    bleClient?.sendCommand(bc)
                    lastAnyClickTime = nowTs // 给首轮任务留出间隔缓冲再开始实时点击
                    status.lastAction = "已到开启时刻：已先下发首轮任务（\(bc)），下一轮起开始实时找字"
                } else {
                    status.lastAction = "已到开启时刻，但首轮任务因蓝牙未就绪未发出"
                }
                return
            }
        }

        // C. 冷却判断
        if currentConfig.autoClick {
            let minGap = currentConfig.effectiveGlobalClickGapSec
            if nowTs - lastAnyClickTime < minGap {
                let remain = max(0.1, minGap - (nowTs - lastAnyClickTime))
                status.lastAction = String(format: "距下次自动点击还需 %.1f 秒（点击间隔生效中）", remain)
                return
            }
        }

        // D. 关键词匹配 + 排除词安全拦截
        for kw in keywords {
            let lastHitTime = perKeywordLastHit[kw] ?? 0
            if nowTs - lastHitTime < currentConfig.cooldownSec {
                continue
            }
            let kwNorm = kw.components(separatedBy: .whitespacesAndNewlines).joined()
            if let hit = items.first(where: { $0.norm.localizedCaseInsensitiveContains(kwNorm) }) {
                // 排除词拦截（默认含“支付”就不点目标字，如“确认”）——不点、不消耗冷却
                if let bw = blockHitWord {
                    status.lastHit = "看到目标「\(kw)」，但屏幕含排除词「\(bw)」"
                    status.lastAction = "安全拦截：屏幕含「\(bw)」，已跳过点击「\(kw)」（未下发指令）"
                    return
                }

                perKeywordLastHit[kw] = nowTs
                status.lastHit = "命中「\(kw)」-> 文字「\(hit.raw)」(\(String(format: "%.1f", hit.x))%, \(String(format: "%.1f", hit.y))%)"

                if !currentConfig.autoClick {
                    status.lastAction = "已命中文字，但自动点击开关为关（未下发指令）"
                } else if !bleReadyFlag {
                    status.lastAction = "命中但 ESP32 蓝牙控制未就绪（本次未点击）"
                } else {
                    let xRaw = Int((max(0, min(100, hit.x)) / 100.0 * 32767.0).rounded())
                    let yRaw = Int((max(0, min(100, hit.y)) / 100.0 * 32767.0).rounded())
                    let times = max(1, min(20, currentConfig.clickTimes))
                    let interval = max(50, min(1000, currentConfig.clickIntervalMs))
                    let cmdText = "TAPAT \(xRaw) \(yRaw) \(times) \(interval)"
                    bleClient?.sendCommand(cmdText)
                    lastAnyClickTime = nowTs
                    status.lastAction = "已下发点击任务：(\(xRaw),\(yRaw)) x\(times)（写入蓝牙后上方指令列显示已写入）"
                }
                return
            }
        }
        if let bw = blockHitWord {
            status.lastAction = "屏幕含排除词「\(bw)」，安全保护中（当前未命中目标关键词）"
        } else {
            status.lastAction = "未命中当前关键词（" + keywords.joined(separator: " / ") + "）"
        }
    }

    private var lastAnalyzedTime: TimeInterval = 0
}
