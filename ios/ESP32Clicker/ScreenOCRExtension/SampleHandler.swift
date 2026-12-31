import Foundation
import ReplayKit
import Accelerate
import CoreImage
import CoreGraphics
import CoreVideo
import CoreMedia
import Vision

final class SampleHandler: RPBroadcastSampleHandler {
    private let ocrQueue = DispatchQueue(label: "live.ocr.main.queue")
    private let httpQueue = DispatchQueue(label: "live.ocr.http.queue")

    private var config = LiveOCRConfig()
    private var status = LiveOCRStatus()
    private var perKeywordLastHit: [String: TimeInterval] = [:]
    private var lastAnyClickTime: TimeInterval = 0
    private var lastTrigClickTime: TimeInterval = 0     // 触发词上次点击时间（独立于目标词计时）
    private var triggerBurstEndTime: TimeInterval = 0    // 最近一次下发触发连点预计在板端跑完的时刻（期间高频盯屏）
    private var lastTargetClickTime: TimeInterval = 0   // 目标词上次点击时间
    private var lastFrameHadTrigger: Bool = false        // 上一帧是否识别到触发词（决定下一次抓屏识别间隔）
    private var lastAnalyzedTime: TimeInterval = 0

    private var currentArmRequestId: Int = 0
    private var armedStartEpochMs: Double? = nil
    private var pendingBurstCmd: String? = nil
    private var burstExecuted = true
    private var burstHoldUntilEpochMs: Double? = nil
    private var parallelSwitchedToOCR = false // 并行点A模式下：一旦切到 OCR 找字即置 true，之后不再回到点 A

    private var isProcessingFrame = false
    private var lastFrameTime: TimeInterval = 0
    private var lastFrameTimestamp: TimeInterval = 0
    private let frameLock = NSLock()
    private var frameSafeParallelWait: Bool = false   // 仅在 frameLock 内读写，供 ReplayKit 回调线程安全读取
    private var frameSafeTriggerBurstEnd: TimeInterval = 0 // 仅在 frameLock 内读写

    // 去掉 CIContext：改用纯 CPU SIMD vImage 缩放 + 固定复用小 CVPixelBuffer，避免 GPU/色彩空间脏内存占用
    private let fastCmdClient = FastCommandTCPClient(port: 18767)
    private var httpServer: LoopbackHTTPServer?
    private var mainBridgeOK = false
    private var bridgeDetailText = "正在连接主 App 指令接收通道..."
    private let statusCacheLock = NSLock()
    private var cachedStatusData: Data? = nil
    private var lastStatusCacheTime: TimeInterval = 0
    private var frameCounter = 0
    private var didLogFirstOCR = false
    private var lastMemTraceTime: TimeInterval = 0
    private var scaledPixelBuffer: CVPixelBuffer? = nil
    private var scaledW: Int = 0
    private var scaledH: Int = 0
    private lazy var ocrRequest: VNRecognizeTextRequest = {
        let r = VNRecognizeTextRequest()
        // 恢复中文可靠的 accurate 精度（fast 对中文小字识别极差）；仅保留简体+英文（去掉繁体模型减占用）
        r.recognitionLevel = .accurate
        r.recognitionLanguages = ["zh-Hans", "en-US"]
        r.usesLanguageCorrection = true
        r.minimumTextHeight = 0.008
        return r
    }()

    override init() {
        super.init()
        ExtTrace.log("扩展进程 SampleHandler init 完成")
    }

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ExtTrace.log("broadcastStarted 回调进入")

        let server = LoopbackHTTPServer(
            onConfigData: { [weak self] data in self?.applyConfigData(data) },
            onTestData: { [weak self] data in self?.handleTestData(data) },
            statusProvider: { [weak self] in
                // 直接返回预编码缓存快照，HTTP 线程绝不被 ocrQueue 上的一次 OCR 阻塞
                guard let self = self else { return Data() }
                self.statusCacheLock.lock()
                let cached = self.cachedStatusData
                self.statusCacheLock.unlock()
                return cached ?? Data()
            }
        )
        httpServer = server
        server.start()
        ExtTrace.log("LoopbackHTTPServer.start() 已返回")
        fastCmdClient.start()
        ExtTrace.log("fastCmdClient.start() 已返回")
        ocrQueue.async { [weak self] in self?.refreshStatusCache(force: true) }

        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            if let saved = UserDefaults.standard.data(forKey: "liveOCRConfigV1"),
               let decoded = try? JSONDecoder().decode(LiveOCRConfig.self, from: saved) {
                self.config = decoded
            }
            self.syncFrameFlagsToMainLock()
            self.status.broadcasting = true
            self.status.lastAction = "后台抓屏识别已启动（指令由主 App 蓝牙统一发送）"
            ExtTrace.log("开始预热 OCR 模型对象")
            _ = self.ocrRequest
            ExtTrace.log("OCR 模型请求对象预热完成")
            self.startBridgeHeartbeat()
        }
    }

    override func broadcastPaused() {
        ExtTrace.log("broadcastPaused 系统回调")
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播被系统暂停"
        }
    }

    override func broadcastResumed() {
        ExtTrace.log("broadcastResumed 系统回调")
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播继续运行"
        }
    }

    override func broadcastFinished() {
        ExtTrace.log("broadcastFinished 系统回调")
        httpServer?.stop()
        fastCmdClient.stop()
        ocrQueue.async { [weak self] in
            self?.status.broadcasting = false
        }
    }

    private func readFrameTs() -> TimeInterval {
        frameLock.lock()
        defer { frameLock.unlock() }
        return lastFrameTimestamp
    }

    private func resetBusy() {
        frameLock.lock()
        isProcessingFrame = false
        frameLock.unlock()
    }

    // 定期探测主 App 指令接收口（18766），并在状态里如实显示主 App 是否存活
    private func startBridgeHeartbeat() {
        probeMainBridge()
        ocrQueue.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.startBridgeHeartbeat()
        }
    }

    private func probeMainBridge() {
        LoopbackHTTPClient.request(method: "GET", port: 18766, path: "/ping") { [weak self] data in
            let ok = (data != nil)
            self?.ocrQueue.async { [weak self] in
                guard let self = self else { return }
                self.mainBridgeOK = ok
                self.bridgeDetailText = ok ? "主 App 指令通道已连通（点击由主 App 蓝牙发送）" : "主 App 未响应：请确认 App 未彻底划掉且后台保活已开启"
                self.status.bleDetail = self.bridgeDetailText
                self.status.bleReady = ok
            }
        }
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
                case 1: armedStartEpochMs = nowMs + newConfig.effectiveArmDelaySec * 1000.0
                case 2:
                    let tgt = newConfig.armTargetEpochMs ?? nowMs
                    armedStartEpochMs = max(nowMs, tgt)
                default: armedStartEpochMs = nowMs
                }
                burstHoldUntilEpochMs = nil
                parallelSwitchedToOCR = false
                triggerBurstEndTime = 0
                if newConfig.effectiveExternalPreATiming && newConfig.effectivePreAEnabled {
                    // 前置单A已由主App用 ESP32 本地 AT 任务预装：扩展不重复下发单A，只按本地时钟等到单A跑完再实时接管
                    burstExecuted = true
                    let startMs = armedStartEpochMs ?? nowMs
                    let preADurMs = Double(newConfig.effectivePreACount * newConfig.effectivePreAIntervalMs)
                    burstHoldUntilEpochMs = startMs + preADurMs + 180.0
                } else {
                    burstExecuted = !newConfig.effectivePreAEnabled
                }
            }
            self.status.autoClickEffective = newConfig.autoClick
            self.status.keywordsEffective = (newConfig.triggerWordsText ?? "刷新") + " → " + (newConfig.targetWordsText ?? "立即支付")
            self.status.updatedAt = Date().timeIntervalSince1970
            if let encoded = try? JSONEncoder().encode(newConfig) {
                UserDefaults.standard.set(encoded, forKey: "liveOCRConfigV1")
            }
            self.syncFrameFlagsToMainLock()
            self.refreshStatusCache(force: true)
        }
    }

    private func handleTestData(_ data: Data) {
        guard let req = try? JSONDecoder().decode(LiveTestRequest.self, from: data) else { return }
        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            switch req.action {
            case "ping": self.forwardCommandToApp("PING", reason: "手动测试 PING")
            case "tap_center": self.forwardCommandToApp("TAPAT 16384 16384 1 150", reason: "手动测试点击屏幕中心")
            case "stop_click": self.forwardCommandToApp("STOP", reason: "手动停止点击")
            default: break
            }
        }
    }

    // 扩展只抓屏和判断，所有 ESP32 指令通过回环交给主 App 的同一蓝牙通道发出
    private func forwardCommandToApp(_ cmd: String, reason: String) {
        // 优先走常驻 TCP 极速通道（省去每次 TCP 连接握手与关闭开销），未就绪时自动走原 HTTP 兜底
        if fastCmdClient.trySend(cmd) {
            mainBridgeOK = true
            status.bleReady = true
            bridgeDetailText = "常驻极速通道在线（已交主 App 发送蓝牙）"
            status.bleDetail = bridgeDetailText
            status.lastSentCmd = "已交主 App 发送: " + cmd
            return
        }
        guard let body = cmd.data(using: .utf8) else { return }
        LoopbackHTTPClient.request(method: "POST", port: 18766, path: "/cmd", body: body) { [weak self] resp in
            let delivered = (resp != nil)
            self?.ocrQueue.async { [weak self] in
                guard let self = self else { return }
                self.mainBridgeOK = delivered
                self.bridgeDetailText = delivered ? "主 App 已接收指令并下发蓝牙（由主 App 发送）" : "转发失败：主 App 未响应（检查后台保活与 App 是否在前台）"
                self.status.bleDetail = self.bridgeDetailText
                self.status.bleReady = delivered
                if delivered {
                    self.status.lastSentCmd = "已交主 App 发送: " + cmd
                } else {
                    self.status.lastAction = reason + " 失败：主 App 未接收（指令未发出）"
                }
            }
        }
    }

    private func refreshStatusCache(force: Bool) {
        // 在 ocrQueue 上调用：无锁占用 ocrQueue 地刷新缓存快照（节流 0.4s）
        let now = Date().timeIntervalSince1970
        if !force && now - lastStatusCacheTime < 0.4 { return }
        lastStatusCacheTime = now
        var snap = status
        snap.updatedAt = now
        snap.bleReady = mainBridgeOK
        snap.broadcasting = true
        snap.autoClickEffective = config.autoClick
        snap.keywordsEffective = config.keywordsText
        snap.bleDetail = bridgeDetailText
        let lf = readFrameTs()
        if lf > 0 { snap.lastFrameAgeSec = max(0, now - lf) }
        if let data = try? JSONEncoder().encode(snap) {
            statusCacheLock.lock()
            cachedStatusData = data
            statusCacheLock.unlock()
        }
    }

    private func syncFrameFlagsToMainLock() {
        // 在 ocrQueue 上调用：把最新并行/触发盯屏状态写入 frameLock 保护的镜像字段
        frameLock.lock()
        frameSafeParallelWait = config.effectiveParallelMode && !parallelSwitchedToOCR && config.autoClick
        frameSafeTriggerBurstEnd = triggerBurstEndTime
        frameLock.unlock()
    }

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, CMSampleBufferIsValid(sampleBuffer) else { return }

        frameLock.lock()
        lastFrameTimestamp = Date().timeIntervalSince1970
        let nowTs = lastFrameTimestamp
        let grabUptime = ProcessInfo.processInfo.systemUptime
        // 在 frameLock 内只读镜像字段，彻底消除与 ocrQueue 的跨线程数据竞争
        let parallelWait = frameSafeParallelWait
        let watchingBurstFrame = nowTs < frameSafeTriggerBurstEnd
        let frameMinGap: TimeInterval = (parallelWait || watchingBurstFrame) ? 0.02 : 0.15
        if isProcessingFrame || (nowTs - lastFrameTime) < frameMinGap {
            frameLock.unlock()
            return
        }
        isProcessingFrame = true
        lastFrameTime = nowTs
        frameLock.unlock()

        autoreleasepool {
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
                resetBusy(); return
            }
            let srcW = CVPixelBufferGetWidth(pixelBuffer)
            let srcH = CVPixelBufferGetHeight(pixelBuffer)
            guard srcW > 0, srcH > 0 else { resetBusy(); return }

            // 纯 CPU vImage 缩放到固定宽度 640（与原好用版本一致的字号尺度），复用同一块小 CVPixelBuffer（约 3.5MB）
            let scale = 640.0 / Double(srcW)
            let targetW = 640
            let targetH = max(1, Int((Double(srcH) * scale).rounded()))
            guard ensureScaledPixelBuffer(width: targetW, height: targetH), let dstPB = scaledPixelBuffer else {
                resetBusy()
                return
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
            CVPixelBufferLockBaseAddress(dstPB, [])
            var srcBuf = vImage_Buffer(
                data: CVPixelBufferGetBaseAddress(pixelBuffer),
                height: vImagePixelCount(srcH),
                width: vImagePixelCount(srcW),
                rowBytes: CVPixelBufferGetBytesPerRow(pixelBuffer)
            )
            var dstBuf = vImage_Buffer(
                data: CVPixelBufferGetBaseAddress(dstPB),
                height: vImagePixelCount(targetH),
                width: vImagePixelCount(targetW),
                rowBytes: CVPixelBufferGetBytesPerRow(dstPB)
            )
            let vErr = vImageScale_ARGB8888(&srcBuf, &dstBuf, nil, vImage_Flags(kvImageNoFlags))
            CVPixelBufferUnlockBaseAddress(dstPB, [])
            CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly)

            if vErr != kvImageNoError {
                ExtTrace.log("vImage 缩放失败 err=\(vErr)")
                resetBusy()
                return
            }

            frameLock.lock()
            frameCounter += 1
            let fc = frameCounter
            frameLock.unlock()
            if fc == 1 {
                ExtTrace.log("第 1 帧已 vImage 缩放到 \(targetW)x\(targetH)，投递 OCR")
            }
            // isProcessingFrame 在本轮 OCR 结束前保持 true，因此 ocrQueue 上复用 dstPB 绝无并发写冲突
            ocrQueue.async { [weak self] in
                self?.runOCR(scaledPB: dstPB, grabUptime: grabUptime, targetW: targetW, targetH: targetH)
            }
        }
    }

    private func ensureScaledPixelBuffer(width: Int, height: Int) -> Bool {
        if let pb = scaledPixelBuffer, scaledW == width, scaledH == height {
            return true
        }
        scaledPixelBuffer = nil
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb)
        guard status == kCVReturnSuccess, let created = pb else {
            ExtTrace.log("创建缩放小像素缓冲失败 status=\(status)")
            return false
        }
        scaledPixelBuffer = created
        scaledW = width
        scaledH = height
        ExtTrace.log("已创建复用缩放缓冲 \(width)x\(height)")
        return true
    }

    private func runOCR(scaledPB: CVPixelBuffer, grabUptime: TimeInterval, targetW: Int, targetH: Int) {
        defer { syncFrameFlagsToMainLock(); refreshStatusCache(force: false); resetBusy() }
        autoreleasepool {
            _runOCR(scaledPB: scaledPB, nowTs: Date().timeIntervalSince1970, grabUptime: grabUptime, targetW: targetW, targetH: targetH)
        }
    }

    private func _runOCR(scaledPB: CVPixelBuffer, nowTs: TimeInterval, grabUptime: TimeInterval, targetW: Int, targetH: Int) {
        let currentConfig = config
        let earlyNowMs = nowTs * 1000.0
        status.autoClickEffective = currentConfig.autoClick
        status.bleDetail = bridgeDetailText
        status.updatedAt = nowTs

        if currentConfig.autoClick {
            // 提前闸门：定时未到时不跑 OCR（不占用 CPU，也不占用节流计时，到点后第一帧立即识别）
            if let armStart = armedStartEpochMs, earlyNowMs < armStart {
                status.lastAction = String(format: "定时未到：约 %.2f 秒后触发", (armStart - earlyNowMs) / 1000.0)
                return
            }
            // 前置单A执行中（含ESP32预装单A）：只等不识别，避免抢鼠标或抢CPU
            if let holdUntil = burstHoldUntilEpochMs, earlyNowMs < holdUntil {
                status.lastAction = String(format: "前置单A执行中，约 %.2f 秒后进入实时找字", (holdUntil - earlyNowMs) / 1000.0)
                return
            }
        }

        let parallelPreSwitch = currentConfig.effectiveParallelMode && !parallelSwitchedToOCR && currentConfig.autoClick
        // 并行点A等待切换期间：取消额外 OCR 空闲节流，上一帧识别完立刻识别最新帧（帧处理互斥锁保证不重叠）
        let baseScanSec = currentConfig.intervalSec // 触发与目标共用统一识屏间隔
        let watchingBurst = nowTs < triggerBurstEndTime
        let ocrMinGap: TimeInterval = (parallelPreSwitch || watchingBurst) ? 0.02 : max(0.05, baseScanSec)
        if (nowTs - lastAnalyzedTime) < ocrMinGap { return }
        lastAnalyzedTime = nowTs

        let request = ocrRequest // 复用配置好的 VNRecognizeTextRequest，减少每帧分配与发热

        let handler = VNImageRequestHandler(cvPixelBuffer: scaledPB, orientation: .up, options: [:])
        let ocrStartUptime = ProcessInfo.processInfo.systemUptime
        if !didLogFirstOCR {
            didLogFirstOCR = true
            ExtTrace.log("开始首次 accurate OCR（缩放尺寸 \(targetW)x\(targetH)）")
        }
        do {
            try handler.perform([request])
        } catch {
            ExtTrace.log("OCR perform 抛出异常: \(error.localizedDescription)")
            status.lastAction = "OCR 识别异常"
            return
        }
        let computeMsTmp = (ProcessInfo.processInfo.systemUptime - ocrStartUptime) * 1000.0
        if status.ocrFrames == 0 {
            ExtTrace.log(String(format: "首次 OCR 成功完成，耗时 %.0fms，识别条数 %ld", computeMsTmp, (request.results ?? []).count))
        }

        struct HitItem { let raw: String; let norm: String; let x: Double; let y: Double }
        var items: [HitItem] = []
        let ocrComputeMs = (ProcessInfo.processInfo.systemUptime - ocrStartUptime) * 1000.0
        for obs in (request.results ?? []) {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox
            items.append(HitItem(raw: top.string, norm: top.string.components(separatedBy: .whitespacesAndNewlines).joined(),
                                 x: Double(bb.midX) * 100.0, y: (1.0 - Double(bb.midY)) * 100.0))
        }

        status.ocrFrames += 1
        if nowTs - lastMemTraceTime >= 10.0 {
            lastMemTraceTime = nowTs
            ExtTrace.log(String(format: "OCR 运行中：已完成 %ld 帧识别，本帧 %ld 词，耗时 %.0fms", status.ocrFrames, items.count, ocrComputeMs))
        }
        status.autoClickEffective = currentConfig.autoClick
        status.keywordsEffective = currentConfig.keywordsText
        status.bleDetail = bridgeDetailText
        status.lastRecognized = Array(items.map { $0.raw }.prefix(15))
        status.updatedAt = Date().timeIntervalSince1970

        let trigWords = currentConfig.triggerWordList
        let targetWords = currentConfig.targetWordList

        // 找触发词列表里第一个出现在屏幕的词
        var matchedTrig: String? = nil
        for tw in trigWords {
            let tn = tw.components(separatedBy: .whitespacesAndNewlines).joined()
            if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(tn) }) {
                matchedTrig = tw
                break
            }
        }

        lastFrameHadTrigger = (matchedTrig != nil)

        var extraBlock: String? = nil
        for bw in currentConfig.blockKeywordList {
            let bwNorm = bw.components(separatedBy: .whitespacesAndNewlines).joined()
            if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(bwNorm) }) {
                extraBlock = bw
                break
            }
        }

        // A. 开启时刻未到（定时/延时开始）
        let nowMs = nowTs * 1000.0
        if let armStart = armedStartEpochMs, nowMs < armStart {
            status.lastHit = matchedTrig != nil ? "当前有触发词「\(matchedTrig!)」" : "当前无触发词"
            let flowName = currentConfig.effectivePreAEnabled ? "先单A再实时找字" : "实时找字"
            status.lastAction = String(format: "定时未到：约 %.1f 秒后开始「" + flowName + "」（只识别不点击）", (armStart - nowMs) / 1000.0)
            return
        }

        // B. 先执行前置单 A（真正点完再进入实时找字）
        if !burstExecuted {
            burstExecuted = true
            let px = currentConfig.effectivePreAX
            let py = currentConfig.effectivePreAY
            let iv = currentConfig.effectivePreAIntervalMs
            let cnt = currentConfig.effectivePreACount
            let xRaw = Int((min(100, max(0, px)) / 100.0 * 32767.0).rounded())
            let yRaw = Int((min(100, max(0, py)) / 100.0 * 32767.0).rounded())
            let cmd = "AUTOAT \(xRaw) \(yRaw) \(iv) \(cnt)"
            forwardCommandToApp(cmd, reason: "前置单 A 连点")
            lastAnyClickTime = nowTs
            let durMs = Double(cnt * iv)
            burstHoldUntilEpochMs = nowMs + durMs + 350.0 // 等前置单 A 全部点完再实时点击
            status.lastAction = "第一步：先点单 A (\(xRaw),\(yRaw)) 共 \(cnt) 次，点完自动进入实时找字"
            return
        }

        // C. 前置单 A 还在执行：只识别不点实时词，绝不打断单 A
        if let holdUntil = burstHoldUntilEpochMs, nowMs < holdUntil {
            status.lastAction = String(format: "前置单 A 执行中，约 %.1f 秒后自动进入实时找字", (holdUntil - nowMs) / 1000.0)
            return
        }

        // 以下进入实时找字阶段（先 A 已完成）
        if !currentConfig.autoClick {
            status.lastHit = matchedTrig != nil ? "屏幕有触发词「\(matchedTrig!)」" : "无触发词"
            status.lastAction = "实时找字：当前为只识别测试模式（未下发点击）"
            return
        }

        // 触发词与目标词的最小点击间隔已完全分开计时（互不影响、互不拖累）

        // 并行点A（切到OCR即停A）：A 在 ESP32 持续一直点（含 OCR 识别间隙）；一旦无触发词且命中目标条件，立即停止 A 并切换到纯 OCR 实时找字
        if currentConfig.effectiveParallelMode && !parallelSwitchedToOCR {
            var canSwitchNow = false
            if matchedTrig == nil && extraBlock == nil {
                if targetWords.isEmpty {
                    canSwitchNow = true
                } else {
                    for gw in targetWords {
                        let gn = gw.components(separatedBy: .whitespacesAndNewlines).joined()
                        if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(gn) }) {
                            canSwitchNow = true
                            status.lastHit = "并行点A完成：识别到目标词「\(gw)」，停止 A 切换 OCR"
                            break
                        }
                    }
                }
            }

            if canSwitchNow {
                parallelSwitchedToOCR = true
                let ax = currentConfig.effectiveActionX
                let ay = currentConfig.effectiveActionY
                let xRaw = Int((min(100, max(0, ax)) / 100.0 * 32767.0).rounded())
                let yRaw = Int((min(100, max(0, ay)) / 100.0 * 32767.0).rounded())
                let times = max(1, min(20, currentConfig.clickTimes))
                let interval = max(50, min(2000, currentConfig.clickIntervalMs))
                let ocrMsInt = Int(ocrComputeMs.rounded())
                let tGrabStr = String(format: "%.4f", grabUptime)
                forwardCommandToApp("PARA_SWITCH_OCR \(xRaw) \(yRaw) \(times) \(interval) \(ocrMsInt) \(tGrabStr)", reason: "切到OCR停止A并点目标")
                lastAnyClickTime = nowTs
                lastTargetClickTime = nowTs
                status.lastAction = "已切换 OCR：单 A 已停止点击，接下来由实时找字接管（不再回到 A）"
                return
            }

            status.lastHit = matchedTrig != nil ? "持续点 A 中（当前有触发词「\(matchedTrig!)」，未切换）" : "持续点 A 中（等待目标词出现以切换到 OCR）"
            status.lastAction = "点 A 持续进行中（已开启极速连续识别），命中目标条件立即停 A 交给 OCR"
            return
        }

        // 分支 1：有触发词（有刷新）→ 不点目标词
        if let mt = matchedTrig {
            status.lastHit = "有触发词「\(mt)」（不点目标词）"
            if !currentConfig.effectiveTapTriggerOnRefresh {
                status.lastAction = "有触发词「\(mt)」→ 按设置只等待不点，等它消失"
            } else {
                // 上一轮触发动作还在板端执行时：只高频盯屏等它消失，不重发触发指令打断自己的动作序列
                if nowTs < triggerBurstEndTime {
                    status.lastAction = "触发动作执行中：正在高频盯屏，触发词一消失立即打断并切目标"
                    return
                }
                let trigGap = currentConfig.effectiveTrigGapSec
                if trigGap > 0 && nowTs - lastTrigClickTime < trigGap {
                    let remain = max(0.05, trigGap - (nowTs - lastTrigClickTime))
                    status.lastAction = String(format: "触发词点击间隔中（还需 %.2f 秒）", remain)
                    return
                }
                let tx = currentConfig.effectiveTriggerX
                let ty = currentConfig.effectiveTriggerY
                let xRaw = Int((min(100, max(0, tx)) / 100.0 * 32767.0).rounded())
                let yRaw = Int((min(100, max(0, ty)) / 100.0 * 32767.0).rounded())
                let times = currentConfig.effectiveTrigClickTimes
                let interval = currentConfig.effectiveTrigClickIntervalMs
                forwardCommandToApp("FASTAT \(xRaw) \(yRaw) \(times) \(interval)", reason: "点触发位置(极速版)")
                lastTrigClickTime = nowTs
                lastAnyClickTime = nowTs
                triggerBurstEndTime = nowTs + (Double(times * interval) / 1000.0) + 0.08
                status.lastAction = "有触发词 → 极速点触发坐标 (\(xRaw),\(yRaw)) x\(times)×\(interval)ms（动作执行中高频盯屏，消失立即打断）"
            }
            return
        }

        // 分支 2：触发词全没了（刷新没了）→ 立即打断还没做完的触发动作，不等它跑完
        var matchedTarget: String? = nil
        for gw in targetWords {
            let gn = gw.components(separatedBy: .whitespacesAndNewlines).joined()
            if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(gn) }) {
                matchedTarget = gw
                break
            }
        }

        let targetReadyNow = (extraBlock == nil) && (targetWords.isEmpty || matchedTarget != nil)
        if nowTs < triggerBurstEndTime {
            // 若本帧马上就要点目标：FASTAT 在板端自带 stopJob 会直接停掉剩余触发连点，无需多发 STOP 包抢时间
            // 若本帧还不能点目标（目标词未出现或有排除词）：立刻发 STOP 刹停板上剩余触发点击，防止页面跳转多戳
            triggerBurstEndTime = 0
            if !targetReadyNow {
                forwardCommandToApp("STOP", reason: "触发词消失立即刹停剩余触发动作")
                lastTrigClickTime = nowTs
            }
        }

        if let eb = extraBlock {
            status.lastHit = "触发词已消失，剩余触发动作已刹停；含排除词「\(eb)」"
            status.lastAction = "排除词「\(eb)」命中，本次不点目标"
            return
        }

        if targetWords.isEmpty {
            clickTargetPosition(currentConfig, interruptedBurst: true)
            return
        }

        if let gt = matchedTarget {
            clickTargetPosition(currentConfig, matchedWord: gt, interruptedBurst: true)
        } else {
            status.lastHit = "触发词已消失（剩余触发动作已停，当前未识别到目标词）"
            status.lastAction = "正在快速等待目标词（" + targetWords.joined(separator: " / ") + "）"
        }
    }

    private func clickTargetPosition(_ currentConfig: LiveOCRConfig, matchedWord: String? = nil, interruptedBurst: Bool = false) {
        let tGap = currentConfig.effectiveGlobalClickGapSec
        let nowT = nowTsSafe()
        if tGap > 0 && nowT - lastTargetClickTime < tGap {
            let remain = max(0.05, tGap - (nowT - lastTargetClickTime))
            status.lastAction = String(format: "目标词点击间隔中（还需 %.2f 秒）", remain)
            return
        }
        lastTargetClickTime = nowT
        let ax = currentConfig.effectiveActionX
        let ay = currentConfig.effectiveActionY
        let xRaw = Int((min(100, max(0, ax)) / 100.0 * 32767.0).rounded())
        let yRaw = Int((min(100, max(0, ay)) / 100.0 * 32767.0).rounded())
        let times = max(1, min(20, currentConfig.clickTimes))
        let interval = max(50, min(2000, currentConfig.clickIntervalMs))
        triggerBurstEndTime = 0
        forwardCommandToApp("FASTAT \(xRaw) \(yRaw) \(times) \(interval)", reason: "点目标位置(极速打断)")
        lastAnyClickTime = nowT
        let tag = interruptedBurst ? "触发消失即打断" : "刷新没了"
        if let mw = matchedWord {
            status.lastHit = "\(tag)，识别到目标词「\(mw)」"
        } else {
            status.lastHit = "触发词消失即切目标（FASTAT 极速首按）"
        }
        status.lastAction = "已立即打断并发目标 FASTAT (\(xRaw),\(yRaw)) x\(times)×\(interval)ms（板端停旧动作+10ms首按）"
    }

    private func nowTsSafe() -> TimeInterval { Date().timeIntervalSince1970 }
}
