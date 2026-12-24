import Foundation
import ReplayKit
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
    private var lastAnalyzedTime: TimeInterval = 0

    private var currentArmRequestId: Int = 0
    private var armedStartEpochMs: Double? = nil
    private var pendingBurstCmd: String? = nil
    private var burstExecuted = true
    private var burstHoldUntilEpochMs: Double? = nil

    private var isProcessingFrame = false
    private var lastFrameTime: TimeInterval = 0
    private var lastFrameTimestamp: TimeInterval = 0
    private let frameLock = NSLock()

    private var ciContext: CIContext?
    private var httpServer: LoopbackHTTPServer?
    private var mainBridgeOK = false
    private var bridgeDetailText = "正在连接主 App 指令接收通道..."

    override func broadcastStarted(withSetupInfo setupInfo: [String: NSObject]?) {
        ciContext = CIContext()

        let server = LoopbackHTTPServer(
            onConfigData: { [weak self] data in self?.applyConfigData(data) },
            onTestData: { [weak self] data in self?.handleTestData(data) },
            statusProvider: { [weak self] in
                guard let self = self else { return Data() }
                return self.ocrQueue.sync { () -> Data in
                    self.status.updatedAt = Date().timeIntervalSince1970
                    self.status.bleReady = self.mainBridgeOK
                    self.status.broadcasting = true
                    self.status.autoClickEffective = self.config.autoClick
                    self.status.keywordsEffective = self.config.keywordsText
                    self.status.bleDetail = self.bridgeDetailText
                    let lf = self.readFrameTs()
                    if lf > 0 { self.status.lastFrameAgeSec = max(0, Date().timeIntervalSince1970 - lf) }
                    return (try? JSONEncoder().encode(self.status)) ?? Data()
                }
            }
        )
        httpServer = server
        server.start()

        ocrQueue.async { [weak self] in
            guard let self = self else { return }
            if let saved = UserDefaults.standard.data(forKey: "liveOCRConfigV1"),
               let decoded = try? JSONDecoder().decode(LiveOCRConfig.self, from: saved) {
                self.config = decoded
            }
            self.status.broadcasting = true
            self.status.lastAction = "后台抓屏识别已启动（指令由主 App 蓝牙统一发送）"
            self.startBridgeHeartbeat()
        }
    }

    override func broadcastPaused() {
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播被系统暂停"
        }
    }

    override func broadcastResumed() {
        ocrQueue.async { [weak self] in
            self?.status.lastAction = "屏幕直播继续运行"
        }
    }

    override func broadcastFinished() {
        httpServer?.stop()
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
                let bc = (newConfig.effectiveBurstBeforeLive ? (newConfig.initialBurstCmd ?? "") : "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                burstHoldUntilEpochMs = nil
                if bc.isEmpty { pendingBurstCmd = nil; burstExecuted = true }
                else { pendingBurstCmd = bc; burstExecuted = false }
            }
            self.status.autoClickEffective = newConfig.autoClick
            self.status.keywordsEffective = newConfig.keywordsText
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

    override func processSampleBuffer(_ sampleBuffer: CMSampleBuffer, with sampleBufferType: RPSampleBufferType) {
        guard sampleBufferType == .video, CMSampleBufferIsValid(sampleBuffer) else { return }

        frameLock.lock()
        lastFrameTimestamp = Date().timeIntervalSince1970
        let nowTs = lastFrameTimestamp
        if isProcessingFrame || (nowTs - lastFrameTime) < 0.25 {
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

            let scale = 640.0 / Double(srcW)
            let targetW = 640.0
            let targetH = (Double(srcH) * scale).rounded()
            let ciImage = CIImage(cvPixelBuffer: pixelBuffer).transformed(by: CGAffineTransform(scaleX: scale, y: scale))

            var cg: CGImage? = nil
            if let ctx = ciContext {
                cg = ctx.createCGImage(ciImage, from: CGRect(x: 0, y: 0, width: targetW, height: targetH))
            }
            guard let image = cg else { resetBusy(); return }
            ocrQueue.async { [weak self] in
                self?.runOCR(image: image)
            }
        }
    }

    private func runOCR(image: CGImage) {
        defer { resetBusy() }
        autoreleasepool {
            _runOCR(image: image, nowTs: Date().timeIntervalSince1970)
        }
    }

    private func _runOCR(image: CGImage, nowTs: TimeInterval) {
        let currentConfig = config
        if (nowTs - lastAnalyzedTime) < max(0.4, currentConfig.intervalSec) { return }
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
            status.lastAction = "OCR 识别异常"
            return
        }

        struct HitItem { let raw: String; let norm: String; let x: Double; let y: Double }
        var items: [HitItem] = []
        for obs in (request.results ?? []) {
            guard let top = obs.topCandidates(1).first else { continue }
            let bb = obs.boundingBox
            items.append(HitItem(raw: top.string, norm: top.string.components(separatedBy: .whitespacesAndNewlines).joined(),
                                 x: Double(bb.midX) * 100.0, y: (1.0 - Double(bb.midY)) * 100.0))
        }

        status.ocrFrames += 1
        status.autoClickEffective = currentConfig.autoClick
        status.keywordsEffective = currentConfig.keywordsText
        status.bleDetail = bridgeDetailText
        status.lastRecognized = Array(items.map { $0.raw }.prefix(15))
        status.updatedAt = Date().timeIntervalSince1970

        let triggerKw = currentConfig.effectiveTriggerKeyword
        let actionLabel = currentConfig.effectiveActionLabel
        let trigNorm = triggerKw.components(separatedBy: .whitespacesAndNewlines).joined()
        let hasTrigger = items.contains { $0.norm.localizedCaseInsensitiveContains(trigNorm) }

        // 额外排除词（默认空）仅用于额外保护，默认由“刷新在不在”决定
        var extraBlock: String? = nil
        for bw in currentConfig.blockKeywordList {
            let bwNorm = bw.components(separatedBy: .whitespacesAndNewlines).joined()
            if items.contains(where: { $0.norm.localizedCaseInsensitiveContains(bwNorm) }) {
                extraBlock = bw
                break
            }
        }

        // A. 定时开启未到点：只识别，不点击
        let nowMs = nowTs * 1000.0
        if let armStart = armedStartEpochMs, nowMs < armStart {
            status.lastHit = hasTrigger ? "当前有「\(triggerKw)」" : "当前无「\(triggerKw)」"
            status.lastAction = String(format: "定时开启未到点：约 %.1f 秒后自动开始（当前只识别不点击）", (armStart - nowMs) / 1000.0)
            return
        }

        if !burstExecuted {
            burstExecuted = true
            if let bc = pendingBurstCmd, !bc.isEmpty {
                forwardCommandToApp(bc, reason: "前置单 A 连点")
                lastAnyClickTime = nowTs
                let durMs = max(0, min(120000, currentConfig.burstDurationMs ?? 0))
                burstHoldUntilEpochMs = nowMs + durMs + 300.0
                status.lastAction = "前置单 A 连点中，点完自动进入「刷新/立即支付」逻辑"
                return
            }
        }

        if let holdUntil = burstHoldUntilEpochMs, nowMs < holdUntil {
            status.lastAction = String(format: "前置单 A 执行中，%.1f 秒后自动开始实时识别", (holdUntil - nowMs) / 1000.0)
            return
        }

        // B. 全局两次点击最小间隔（默认 0 秒不限制）
        if currentConfig.autoClick {
            let minGap = currentConfig.effectiveGlobalClickGapSec
            if minGap > 0 && nowTs - lastAnyClickTime < minGap {
                let remain = max(0.05, minGap - (nowTs - lastAnyClickTime))
                status.lastAction = String(format: "点击间隔中（还需 %.2f 秒）", remain)
                return
            }
        }

        // C. 核心双态逻辑：有「刷新」不点「立即支付」；「刷新」没了点「立即支付」
        if hasTrigger {
            let tx = currentConfig.effectiveTriggerX
            let ty = currentConfig.effectiveTriggerY
            status.lastHit = "屏幕有「\(triggerKw)」（默认刷新坐标 \(String(format: "%.0f", tx))%, \(String(format: "%.0f", ty))%）"
            if !currentConfig.autoClick {
                status.lastAction = "只识别模式：有「\(triggerKw)」，不点「\(actionLabel)」"
            } else if !currentConfig.effectiveTapTriggerOnRefresh {
                status.lastAction = "有「\(triggerKw)」：按设置暂不点击，等「刷新」消失再点「\(actionLabel)」"
            } else if let eb = extraBlock {
                status.lastAction = "排除词「\(eb)」命中，本次不点"
            } else {
                let xRaw = Int((min(100, max(0, tx)) / 100.0 * 32767.0).rounded())
                let yRaw = Int((min(100, max(0, ty)) / 100.0 * 32767.0).rounded())
                let times = max(1, min(20, currentConfig.clickTimes))
                let interval = max(50, min(2000, currentConfig.clickIntervalMs))
                forwardCommandToApp("TAPAT \(xRaw) \(yRaw) \(times) \(interval)", reason: "点刷新")
                lastAnyClickTime = nowTs
                status.lastAction = "有「\(triggerKw)」→ 已点刷新位置 (\(xRaw),\(yRaw)) x\(times)，暂不点「\(actionLabel)」"
            }
            return
        }

        // 刷新没了 -> 点「立即支付」默认坐标 (85, 92)
        status.lastHit = "屏幕已无「\(triggerKw)」（刷新没了）"
        if !currentConfig.autoClick {
            status.lastAction = "只识别模式：刷新没了（未点「\(actionLabel)」）"
            return
        }
        if let eb = extraBlock {
            status.lastAction = "排除词「\(eb)」命中，本次不点"
            return
        }
        let ax = currentConfig.effectiveActionX
        let ay = currentConfig.effectiveActionY
        let xRaw = Int((min(100, max(0, ax)) / 100.0 * 32767.0).rounded())
        let yRaw = Int((min(100, max(0, ay)) / 100.0 * 32767.0).rounded())
        let times = max(1, min(20, currentConfig.clickTimes))
        let interval = max(50, min(2000, currentConfig.clickIntervalMs))
        forwardCommandToApp("TAPAT \(xRaw) \(yRaw) \(times) \(interval)", reason: "点立即支付")
        lastAnyClickTime = nowTs
        status.lastAction = "刷新没了 → 已点「\(actionLabel)」(\(xRaw),\(yRaw)) x\(times)"
    }
}
