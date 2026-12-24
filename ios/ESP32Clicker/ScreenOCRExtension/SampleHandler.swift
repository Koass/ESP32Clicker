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
    private var cmdQueue: [String] = []
    private var awaitingWrite = false
    private let queue: DispatchQueue
    private let peripheralName: () -> String
    private let onStateChange: (Bool) -> Void
    private let onDetail: (String) -> Void

    private let nusUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    private let rxUUID  = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    private let hidUUID = CBUUID(string: "1812")

    init(queue: DispatchQueue, peripheralName: @escaping () -> String,
         onStateChange: @escaping (Bool) -> Void, onDetail: @escaping (String) -> Void) {
        self.queue = queue
        self.peripheralName = peripheralName
        self.onStateChange = onStateChange
        self.onDetail = onDetail
        super.init()
        central = CBCentralManager(delegate: self, queue: queue)
    }

    func sendCommand(_ cmd: String) {
        cmdQueue.append(cmd)
        if cmdQueue.count > 30 { cmdQueue.removeFirst() }
        drain()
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
            } else {
                guard !awaitingWrite else {
                    cmdQueue.insert(cmd, at: 0)
                    return
                }
                awaitingWrite = true
                p.writeValue(data, for: rx, type: .withResponse)
                return
            }
        }
    }

    private func connectKnown() {
        guard peripheral == nil else { return }
        guard central.state == .poweredOn else { return }
        onDetail("正在搜索 ESP32-Mouse 蓝牙设备...")
        let targetName = peripheralName()
        let connected = central.retrieveConnectedPeripherals(withServices: [hidUUID])
        if let p = connected.first(where: { ($0.name ?? "") == targetName }) {
            connect(p)
            return
        }
        central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        queue.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self else { return }
            if self.central.isScanning { self.central.stopScan() }
            if self.peripheral == nil { self.connectKnown() }
        }
    }

    private func connect(_ p: CBPeripheral) {
        onDetail("正在连接 \(p.name ?? "设备") ...")
        if central.isScanning { central.stopScan() }
        peripheral = p
        p.delegate = self
        central.connect(p, options: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            onDetail("扩展蓝牙已就绪，开始查找 ESP32")
            connectKnown()
        case .unauthorized:
            onDetail("蓝牙权限未授权：请到 iPhone 设置里允许扩展使用蓝牙")
        case .poweredOff:
            onDetail("手机蓝牙处于关闭状态")
        default:
            onDetail("扩展蓝牙状态 code=\(central.state.rawValue)")
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let name = (advertisementData[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""
        if name == peripheralName() {
            connect(peripheral)
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        onDetail("已连上蓝牙链路，正在发现点击服务 NUS...")
        peripheral.delegate = self
        peripheral.discoverServices([nusUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        onStateChange(false)
        queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in self?.connectKnown() }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        if self.peripheral?.identifier == peripheral.identifier {
            self.peripheral = nil
            self.rxChar = nil
            self.awaitingWrite = false
            onStateChange(false)
            onDetail("与鼠标链路断开，正在自动重连...")
        }
        queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.connectKnown() }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard let services = peripheral.services, let s = services.first(where: { $0.uuid == nusUUID }) else { return }
        peripheral.discoverCharacteristics([rxUUID], for: s)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard let chars = service.characteristics, let rx = chars.first(where: { $0.uuid == rxUUID }) else { return }
        rxChar = rx
        onStateChange(true)
        onDetail("点击通道已就绪，可随时下发点击指令")
        drain()
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        drain()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        awaitingWrite = false
        drain()
    }
}

final class SampleHandler: RPBroadcastSampleHandler {
    private let bleQueue = DispatchQueue(label: "screen.ocr.ble.queue")
    private let stateLock = NSLock()
    private var isProcessingFrame = false
    private var lastFrameTime: TimeInterval = 0
    private var ciContext: CIContext?

    private var config = LiveOCRConfig()
    private var status = LiveOCRStatus()
    private var perKeywordLastHit: [String: TimeInterval] = [:]
    private var lastAnyClickTime: TimeInterval = 0
    private var bleClient: BLECommandClient?
    private var httpServer: LoopbackHTTPServer?
    private var bleReadyFlag = false
    private var bleDetailString = "初始化蓝牙中"
    private var lastSentCmdString = "尚未发送点击指令"
    private var broadcasting = false

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            self.broadcasting = true
            self.status.broadcasting = true
            self.status.updatedAt = Date().timeIntervalSince1970
            self.ciContext = CIContext()
            // 恢复上一次保存在扩展本地的配置
            if let saved = UserDefaults.standard.data(forKey: "liveOCRConfigV1"),
               let decoded = try? JSONDecoder().decode(LiveOCRConfig.self, from: saved) {
                self.stateLock.lock()
                self.config = decoded
                self.stateLock.unlock()
            }
            self.bleClient = BLECommandClient(queue: self.bleQueue,
                                              peripheralName: { [weak self] in self?.config.peripheralName ?? "ESP32-Mouse" },
                                              onStateChange: { [weak self] ready in
                                                  self?.bleReadyFlag = ready
                                                  self?.status.bleReady = ready
                                              },
                                              onDetail: { [weak self] text in
                                                  self?.bleDetailString = text
                                                  self?.status.bleDetail = text
                                              })
        }

        let server = LoopbackHTTPServer(
            onConfigData: { [weak self] data in
                self?.applyConfigData(data)
            },
            statusProvider: { [weak self] in
                guard let self = self else { return Data() }
                return self.bleQueue.sync { () -> Data in
                    self.status.updatedAt = Date().timeIntervalSince1970
                    self.status.bleReady = self.bleReadyFlag
                    self.status.broadcasting = self.broadcasting
                    self.status.autoClickEffective = self.config.autoClick
                    self.status.keywordsEffective = self.config.keywordsText
                    self.status.bleDetail = self.bleDetailString
                    self.status.lastSentCmd = self.lastSentCmdString
                    return (try? JSONEncoder().encode(self.status)) ?? Data()
                }
            }
        )
        httpServer = server
        server.start()
    }

    override func broadcastPaused() {
        bleQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播已暂停"
        }
    }

    override func broadcastResumed() {
        bleQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播继续中"
        }
    }

    override func broadcastFinished() {
        bleQueue.async { [weak self] in
            self?.broadcasting = false
            self?.status.broadcasting = false
            self?.httpServer?.stop()
        }
    }

    private func applyConfigData(_ data: Data) {
        guard let newConfig = try? JSONDecoder().decode(LiveOCRConfig.self, from: data) else { return }
        bleQueue.async { [weak self] in
            guard let self = self else { return }
            self.stateLock.lock()
            self.config = newConfig
            self.stateLock.unlock()
            self.status.lastAction = "已同步新配置（关键词 \(newConfig.keywordList.count) 个，自动点击\(newConfig.autoClick ? "开" : "关")）"
            self.status.updatedAt = Date().timeIntervalSince1970
            if let encoded = try? JSONEncoder().encode(newConfig) {
                UserDefaults.standard.set(encoded, forKey: "liveOCRConfigV1")
            }
        }
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, CMSampleBufferIsValid(sampleBuffer) else { return }

        // 快速检查节流与忙碌标志，不阻塞 ReplayKit 帧投递
        stateLock.lock()
        let nowTs = Date().timeIntervalSince1970
        let interval = config.intervalSec
        if isProcessingFrame || (nowTs - lastFrameTime) < interval {
            stateLock.unlock()
            return
        }
        isProcessingFrame = true
        lastFrameTime = nowTs
        let currentConfig = config
        stateLock.unlock()

        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                resetBusy()
                return
            }
            // 缩放到宽 640 像素以控制内存占用（扩展内存上限约 50MB）并加速 OCR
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
            bleQueue.async { [weak self] in
                self?.runOCRAndClick(image: image, config: currentConfig)
            }
        }
    }

    private func resetBusy() {
        stateLock.lock()
        isProcessingFrame = false
        stateLock.unlock()
    }

    private func runOCRAndClick(image: CGImage, config: LiveOCRConfig) {
        defer { resetBusy() }
        autoreleasepool {
            self._runOCR(image: image, config: config)
        }
    }

    private func _runOCR(image: CGImage, config: LiveOCRConfig) {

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
            let clean = top.string.replacingOccurrences(of: " ", with: "")
            items.append(HitItem(raw: top.string, norm: clean, x: xPct, y: yPct))
        }

        status.ocrFrames += 1
        status.lastRecognized = Array(items.map { $0.raw }.prefix(15))
        status.updatedAt = Date().timeIntervalSince1970

        let keywords = config.keywordList
        if keywords.isEmpty {
            status.lastAction = "未设置关键词（仅显示识别结果）"
            return
        }

        let now = Date().timeIntervalSince1970
        if config.autoClick {
            let minGap = config.effectiveGlobalClickGapSec
            if now - lastAnyClickTime < minGap {
                let remain = max(0.1, minGap - (now - lastAnyClickTime))
                status.lastAction = String(format: "距下次自动点击还需 %.1f 秒（点击间隔生效中）", remain)
                return
            }
        }
        for kw in keywords {
            let lastHitTime = perKeywordLastHit[kw] ?? 0
            if now - lastHitTime < config.cooldownSec {
                continue // 该关键词还在冷却中
            }
            let kwNorm = kw.replacingOccurrences(of: " ", with: "")
            if let hit = items.first(where: { $0.norm.localizedCaseInsensitiveContains(kwNorm) }) {
                perKeywordLastHit[kw] = now
                status.lastHit = "命中「\(kw)」-> 文字「\(hit.raw)」(\(String(format: "%.1f", hit.x))%, \(String(format: "%.1f", hit.y))%)"

                if !config.autoClick {
                    status.lastAction = "识别模式：未开启自动点击（未点击）"
                } else if !bleReadyFlag {
                    status.lastAction = "命中但 ESP32 蓝牙控制未就绪（本次未点击）"
                } else {
                    let xRaw = Int((max(0, min(100, hit.x)) / 100.0 * 32767.0).rounded())
                    let yRaw = Int((max(0, min(100, hit.y)) / 100.0 * 32767.0).rounded())
                    let times = max(1, min(20, config.clickTimes))
                    let interval = max(50, min(1000, config.clickIntervalMs))
                    let cmdText = "TAPAT \(xRaw) \(yRaw) \(times) \(interval)"
                    bleClient?.sendCommand(cmdText)
                    lastSentCmdString = cmdText
                    lastAnyClickTime = now
                    status.lastAction = "已发送点击：(\(xRaw),\(yRaw)) x\(times)，蓝牙点击已下发"
                }
                return
            }
        }
        if status.ocrFrames % 3 == 0 {
            status.lastAction = "未命中目标关键词（持续扫描中）"
        }
    }
}
