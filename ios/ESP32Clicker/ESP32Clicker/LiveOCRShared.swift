import Foundation
import Darwin
import Network
import UIKit
import CryptoKit

// MARK: - 回环通道安全基元（强制 127.0.0.1 监听 + 来源校验 + 共享令牌鉴权）
enum LoopbackSecurity {
    // 派生令牌：对固定常量做 HMAC-SHA256 在运行时计算（二进制无明文 token 字符串，且主 App 与扩展 100% 一致，不受 Sideloadly 重签 bundle id / identifierForVendor 差异影响）
    static let token: String = {
        let key = SymmetricKey(data: Data("ESP32Clicker.Loopback.Salt.v3.Key".utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data("esp32clicker-loopback-shared-secret-payload-v3".utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }()
    static var lastStatusCode: Int = 0

    static func loopbackParams(port: UInt16, tcpOptions: NWProtocolTCP.Options? = nil) -> NWParameters {
        let p: NWParameters
        if let t = tcpOptions {
            p = NWParameters(tls: nil, tcp: t)
        } else {
            p = NWParameters.tcp
        }
        p.allowLocalEndpointReuse = true
        p.acceptLocalOnly = true
        // 只锁 host 为 127.0.0.1 回环地址，端口用 .any 由 NWListener(using:on:) 的指定端口决定（防端口冲突导致监听启动失败）
        p.requiredLocalEndpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port.any)
        return p
    }

    static func isLoopbackConnection(_ conn: NWConnection) -> Bool {
        guard case .hostPort(let host, _) = conn.endpoint else { return false }
        switch host {
        case .ipv4(let v4):
            return v4.rawValue.first == UInt8(127)
        case .ipv6(let v6):
            let b = Array(v6.rawValue)
            if b.count != 16 { return false }
            // 原生 ::1 回环
            if b.dropLast().allSatisfy({ $0 == 0 }) && b.last == 1 { return true }
            // IPv4-mapped ::ffff:127.x.x.x
            if b[0..<10].allSatisfy({ $0 == 0 }) && b[10] == 255 && b[11] == 255 && b[12] == 127 { return true }
            return false
        default:
            // 不接受域名形式的 endpoint，杜绝 127.evil.com 之类主机名误判
            return false
        }
    }

    static func containsControlChars(_ text: String) -> Bool {
        return text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
    }

    static func hasValidTokenHeader(_ headerText: String) -> Bool {
        for line in headerText.components(separatedBy: "\r\n") where line.lowercased().hasPrefix("x-auth-token:") {
            let val = line.dropFirst("x-auth-token:".count).trimmingCharacters(in: .whitespaces)
            return val == token
        }
        return false
    }
}

struct OCRRuleItem: Codable {
    var id: UUID = UUID()
    var keyword: String
    var x: Double
    var y: Double
    var enabled: Bool

    init(keyword: String, x: Double, y: Double, enabled: Bool = true) {
        self.keyword = keyword
        self.x = x
        self.y = y
        self.enabled = enabled
    }

    enum CodingKeys: String, CodingKey {
        case keyword, x, y, enabled
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.keyword = try c.decodeIfPresent(String.self, forKey: .keyword) ?? ""
        self.x = try c.decodeIfPresent(Double.self, forKey: .x) ?? 50.0
        self.y = try c.decodeIfPresent(Double.self, forKey: .y) ?? 50.0
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        self.id = UUID()
    }
}

struct LiveOCRConfig: Codable {
    var keywordsText: String = "领取\n立即购买\n确定"
    var autoClick: Bool = false
    var intervalSec: Double = 0.2 // 统一抓屏识别间隔（触发与目标共用），默认 0.2s
    var cooldownSec: Double = 0.0
    var clickTimes: Int = 1
    var clickIntervalMs: Int = 120
    var peripheralName: String = "ESP32-Mouse"
    var globalClickGapSec: Double? = nil // 两次任意自动点击之间的最小间隔（秒），可选以兼容旧存档
    var trigClickTimes: Int? = nil        // 触发词每次连点数（独立于目标词），默认 5
    var trigClickIntervalMs: Int? = nil   // 触发词连点单下间隔（ms），默认 100
    var trigGapSec: Double? = nil         // 触发词两次点击最小间隔（秒），默认 0（与目标词计时互不影响）
    var trigIntervalSec: Double? = nil    // 屏幕上有触发词时的抓屏识别间隔（秒），默认 0.5
    // 以下均为新增可选字段，保证旧本地存档 JSON 解码不失败
    var blockKeywordsText: String? = nil      // 排除词（有支付则不点），nil 时默认 "支付"
    var armMode: Int? = nil                   // 0=立即开启, 1=延时N秒开启, 2=到目标时刻开启
    var armDelaySec: Double? = nil            // 延时开启秒数
    var armTargetEpochMs: Double? = nil       // 目标开启时刻（Unix 毫秒）
    var armRequestId: Int? = nil              // 每次点击「开启实时找字」生成新编号，扩展据此重新计时
    var burstBeforeLive: Bool? = nil          // 开启实时找字前是否先执行一轮首轮连点
    var initialBurstCmd: String? = nil        // 首轮连点指令字符串
    var clickFixedPos: Bool? = nil            // true=识别到文字后点击指定坐标，false/nil=点击文字本身
    var fixedXPercent: Double? = nil          // 指定位置 X% (0~100)
    var fixedYPercent: Double? = nil          // 指定位置 Y% (0~100)
    var rules: [OCRRuleItem]? = nil            // 多条 识别文字->坐标 规则填空列表（优先于单一关键词）
    var burstDurationMs: Double? = nil        // 前置单A连点预计耗时毫秒（点完再开启实时找字）
    var triggerKeyword: String? = nil         // 触发词（默认“刷新”）
    var actionLabel: String? = nil            // 目标词标签（默认“立即支付”）
    var triggerX: Double? = nil               // 刷新坐标 X%（默认 50）
    var triggerY: Double? = nil               // 刷新坐标 Y%（默认 50）
    var actionX: Double? = nil                // 立即支付坐标 X%（默认 85）
    var actionY: Double? = nil                // 立即支付坐标 Y%（默认 92）
    var tapTriggerOnRefresh: Bool? = nil      // 有刷新时是否点刷新坐标（默认 true，不勾则只等待）
    var triggerWordsText: String? = nil
    var targetWordsText: String? = nil
    var preAEnabled: Bool? = nil
    var preAX: Double? = nil
    var preAY: Double? = nil
    var preAIntervalMs: Int? = nil
    var preACount: Int? = nil
    var externalPreATiming: Bool? = nil   // true=前置单A已由主App预装到ESP32本地AT任务，扩展不重复下发只等hold结束
    var parallelMode: Bool? = nil         // true=并行点A模式：A在ESP32持续无限点，OCR并行识别，命中时插点坐标后自动恢复点A

    var effectiveClickFixedPos: Bool {
        clickFixedPos ?? true // 默认使用规则右侧坐标点击，可切换为点文字本身
    }

    func effectiveRules() -> [OCRRuleItem] {
        if let r = rules, !r.isEmpty {
            return r.filter { $0.enabled && !$0.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        }
        return keywordList.map { OCRRuleItem(keyword: $0, x: effectiveFixedX, y: effectiveFixedY) }
    }

    var effectiveFixedX: Double {
        min(100.0, max(0.0, fixedXPercent ?? 50.0))
    }

    var effectiveFixedY: Double {
        min(100.0, max(0.0, fixedYPercent ?? 50.0))
    }

    var triggerWordList: [String] {
        let t = (triggerWordsText ?? "刷新")
        return LiveOCRConfig.splitWords(t)
    }

    var targetWordList: [String] {
        let t = (targetWordsText ?? "立即支付, 确认")
        return LiveOCRConfig.splitWords(t)
    }

    static func splitWords(_ t: String) -> [String] {
        return t.components(separatedBy: CharacterSet(charactersIn: ",，、\n\r;； /|\t")).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var effectivePreAEnabled: Bool { preAEnabled ?? true }
    var effectiveExternalPreATiming: Bool { externalPreATiming ?? false }
    var effectiveParallelMode: Bool { parallelMode ?? false }
    var effectivePreAX: Double { min(100.0, max(0.0, preAX ?? 85.0)) }
    var effectivePreAY: Double { min(100.0, max(0.0, preAY ?? 92.0)) }
    var effectivePreAIntervalMs: Int { max(30, min(10000, preAIntervalMs ?? 120)) }
    var effectivePreACount: Int { max(1, min(100000, preACount ?? 35)) }

    var effectiveBlockKeywordsText: String {
        blockKeywordsText ?? "" // 默认不排除词，避免“支付”挡住“立即支付”
    }

    var effectiveTriggerKeyword: String {
        let t = (triggerKeyword ?? "刷新").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "刷新" : t
    }

    var effectiveActionLabel: String {
        let t = (actionLabel ?? "立即支付").trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "立即支付" : t
    }

    var effectiveTriggerX: Double { min(100.0, max(0.0, triggerX ?? 50.0)) }
    var effectiveTriggerY: Double { min(100.0, max(0.0, triggerY ?? 62.0)) }
    var effectiveTrigClickTimes: Int { max(1, min(20, trigClickTimes ?? 4)) }
    var effectiveTrigClickIntervalMs: Int { max(50, min(2000, trigClickIntervalMs ?? 100)) }
    var effectiveTrigGapSec: Double { max(0.0, min(60.0, trigGapSec ?? 0)) }
    var effectiveTrigIntervalSec: Double { max(0.05, min(10.0, trigIntervalSec ?? intervalSec)) }
    var effectiveActionX: Double { min(100.0, max(0.0, actionX ?? 85.0)) }
    var effectiveActionY: Double { min(100.0, max(0.0, actionY ?? 92.0)) }

    var effectiveTapTriggerOnRefresh: Bool {
        tapTriggerOnRefresh ?? true
    }

    var blockKeywordList: [String] {
        let sep = CharacterSet(charactersIn: "\n\r,，;；、 \t")
        return effectiveBlockKeywordsText
            .components(separatedBy: sep)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var effectiveArmMode: Int {
        armMode ?? 0
    }

    var effectiveArmDelaySec: Double {
        max(0.5, min(300.0, armDelaySec ?? 5.0))
    }

    var effectiveBurstBeforeLive: Bool {
        burstBeforeLive ?? false
    }

    var effectiveGlobalClickGapSec: Double {
        max(0.0, min(60.0, globalClickGapSec ?? 0.5)) // 0 表示不限制两次点击间隔
    }

    var keywordList: [String] {
        let separators = CharacterSet(charactersIn: "\n\r,，;；、")
        return keywordsText
            .components(separatedBy: separators)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}

struct LiveOCRStatus: Codable {
    var broadcasting: Bool = false
    var bleReady: Bool = false
    var ocrFrames: Int = 0
    var lastRecognized: [String] = []
    var lastHit: String = "尚未命中目标文字"
    var lastAction: String = "等待屏幕帧"
    var updatedAt: TimeInterval = 0
    var autoClickEffective: Bool? = nil
    var keywordsEffective: String? = nil
    var bleDetail: String? = nil
    var lastSentCmd: String? = nil
    var lastFrameAgeSec: Double? = nil
}

// MARK: - 扩展端微型回环 HTTP 服务（127.0.0.1:18765，不依赖 App Groups）

// 扩展启动黑匣子诊断：通过带鉴权的回环 HTTP 把扩展各生死节点与实时物理内存 MB 发给主 App 显示
// 即使随后扩展被 jetsam 杀掉，主 App 里也已经落好了死亡前最后一步的记录。
enum ExtTrace {
    static func footprintMB() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { infoPtr in
            infoPtr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return -1 }
        return Int(info.phys_footprint / (1024 * 1024))
    }

    static func log(_ msg: String) {
        let clean = msg.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        let line = String(format: "%.2fs [内存%ldMB] %@", ProcessInfo.processInfo.systemUptime.truncatingRemainder(dividingBy: 10000.0), footprintMB(), clean)
        guard let data = line.data(using: .utf8), data.count < 1500 else { return }
        LoopbackHTTPClient.request(method: "POST", port: 18766, path: "/trace", body: data) { _ in }
    }
}

final class LoopbackHTTPServer {
    private var listener: NWListener?
    private var activeConns = 0
    private let queue = DispatchQueue(label: "loopback.http.server")
    private let onConfigData: (Data) -> Void
    private let onTestData: (Data) -> Void
    private let statusProvider: () -> Data

    init(onConfigData: @escaping (Data) -> Void, onTestData: @escaping (Data) -> Void, statusProvider: @escaping () -> Data) {
        self.onConfigData = onConfigData
        self.onTestData = onTestData
        self.statusProvider = statusProvider
    }

    func start() {
        stop()
        do {
            let params = LoopbackSecurity.loopbackParams(port: 18765)
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: 18765)!)
            l.newConnectionHandler = { [weak self] conn in
                guard let self = self else { conn.cancel(); return }
                guard LoopbackSecurity.isLoopbackConnection(conn), self.activeConns < 16 else {
                    conn.cancel()
                    return
                }
                self.activeConns += 1
                self.handleConnection(conn)
            }
            l.stateUpdateHandler = { st in
                switch st {
                case .ready:
                    ExtTrace.log("18765 回环监听 ready")
                case .failed(let err):
                    ExtTrace.log("18765 回环监听失败: \(err.localizedDescription)")
                default:
                    break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            ExtTrace.log("NWListener 创建抛出异常")
            listener = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in self?.activeConns = 0 }
    }

    private func handleConnection(_ conn: NWConnection) {
        var counted = true
        conn.stateUpdateHandler = { [weak self] st in
            if case .cancelled = st {
                if counted { counted = false; self?.activeConns = max(0, (self?.activeConns ?? 1) - 1) }
            } else if case .failed = st {
                if counted { counted = false; self?.activeConns = max(0, (self?.activeConns ?? 1) - 1) }
            }
        }
        conn.start(queue: queue)
        receiveRequest(conn, buffer: Data())
    }

    private func receiveRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = buffer
            if let data = data { buf.append(data) }

            if let headerRange = buf.range(of: Data([13, 10, 13, 10])) {
                let headerData = buf.subdata(in: 0..<headerRange.lowerBound)
                let headerText = String(data: headerData, encoding: .utf8) ?? ""
                let lines = headerText.components(separatedBy: "\r\n")
                let firstLine = lines.first ?? ""
                // 鉴权：无有效共享令牌直接 403，绝不执行配置修改或返回状态
                guard LoopbackSecurity.hasValidTokenHeader(headerText) else {
                    self.respond(conn, Data("forbidden".utf8), statusCode: 403)
                    return
                }
                var contentLength = 0
                for line in lines.dropFirst() {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
                guard contentLength >= 0 && contentLength <= 65536 else {
                    self.respond(conn, Data("bad length".utf8), statusCode: 403)
                    return
                }
                let bodyStart = headerRange.upperBound
                if buf.count - bodyStart >= contentLength || isComplete {
                    let body = contentLength > 0 ? buf.subdata(in: bodyStart..<(bodyStart + min(contentLength, max(0, buf.count - bodyStart)))) : Data()
                    if firstLine.hasPrefix("POST") && firstLine.contains("/test") {
                        self.onTestData(body)
                        self.respond(conn, self.statusProvider())
                    } else if firstLine.hasPrefix("POST") {
                        self.onConfigData(body)
                        self.respond(conn, self.statusProvider())
                    } else {
                        self.respond(conn, self.statusProvider())
                    }
                    return
                }
            }

            if isComplete {
                self.respond(conn, self.statusProvider())
                return
            }
            if buf.count > 65536 {
                conn.cancel()
                return
            }
            self.receiveRequest(conn, buffer: buf)
        }
    }

    private func respond(_ conn: NWConnection, _ body: Data, statusCode: Int = 200) {
        let reason = (statusCode == 200) ? "OK" : "Forbidden"
        let head = "HTTP/1.1 \(statusCode) \(reason)\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var packet = Data(head.utf8)
        packet.append(body)
        conn.send(content: packet, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

// MARK: - 主 App 端回环客户端（用原始 TCP 发送 HTTP，不受 ATS 限制）

enum LoopbackHTTPClient {
    static func request(method: String, port: UInt16 = 18765, path: String? = nil, body: Data? = nil, completion: @escaping (Data?) -> Void) {
        let q = DispatchQueue(label: "loopback.http.client")
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!)
        let conn = NWConnection(to: endpoint, using: .tcp)
        let lock = NSLock()
        var finished = false

        func finishOnce(_ result: Data?, _ httpCode: Int = 0) {
            lock.lock()
            let already = finished
            finished = true
            lock.unlock()
            if already { return }
            conn.cancel()
            DispatchQueue.main.async {
                LoopbackSecurity.lastStatusCode = httpCode
                completion(result)
            }
        }

        q.asyncAfter(deadline: .now() + 1.5) {
            finishOnce(nil, 0)
        }

        conn.stateUpdateHandler = { state in
            switch state {
            case .ready:
                let reqPath = path ?? (method == "POST" ? "/config" : "/status")
                var text = "\(method) \(reqPath) HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Auth-Token: \(LoopbackSecurity.token)\r\nConnection: close\r\n"
                let payload = body ?? Data()
                if method == "POST" {
                    text += "Content-Type: application/json\r\nContent-Length: \(payload.count)\r\n"
                }
                text += "\r\n"
                var packet = Data(text.utf8)
                packet.append(payload)
                conn.send(content: packet, completion: .contentProcessed { _ in
                    LoopbackHTTPClient.receiveAll(conn, buffer: Data()) { data, code in
                        finishOnce(data, code ?? 0)
                    }
                })
            case .failed, .cancelled:
                finishOnce(nil, 0)
            default:
                break
            }
        }
        conn.start(queue: q)
    }

    private static func receiveAll(_ conn: NWConnection, buffer: Data, finish: @escaping (Data?, Int?) -> Void) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 131072) { data, _, isComplete, error in
            if let data = data, !data.isEmpty {
                var all = buffer
                all.append(data)
                if let headerRange = all.range(of: Data([13, 10, 13, 10])) {
                    let headerData = all.subdata(in: 0..<headerRange.lowerBound)
                    let headerText = String(data: headerData, encoding: .utf8) ?? ""
                    let firstLine = headerText.components(separatedBy: "\r\n").first ?? ""
                    var code = 0
                    let parts = firstLine.components(separatedBy: " ")
                    if parts.count >= 2 { code = Int(parts[1]) ?? 0 }
                    var contentLength = -1
                    for line in headerText.components(separatedBy: "\r\n") {
                        if line.lowercased().hasPrefix("content-length:") {
                            contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? -1
                        }
                    }
                    if contentLength >= 0 && contentLength <= 65536 && all.count - headerRange.upperBound >= contentLength {
                        if code == 200 {
                            finish(all.subdata(in: headerRange.upperBound..<(headerRange.upperBound + contentLength)), 200)
                        } else {
                            finish(nil, code > 0 ? code : 0)
                        }
                        return
                    }
                    if all.count > 65536 { finish(nil, code > 0 ? code : 0); return }
                }
                receiveAll(conn, buffer: all, finish: finish)
            } else if isComplete || error != nil {
                if let headerRange = buffer.range(of: Data([13, 10, 13, 10])),
                   String(data: buffer.subdata(in: 0..<headerRange.lowerBound), encoding: .utf8)?.hasPrefix("HTTP/1.1 200") == true {
                    finish(buffer.subdata(in: headerRange.upperBound..<buffer.count), 200)
                } else {
                    finish(nil, 0)
                }
            } else {
                receiveAll(conn, buffer: buffer, finish: finish)
            }
        }
    }
}

struct LiveTestRequest: Codable {
    var action: String // "ping" | "tap_center" | "ble_reconnect"
}

// MARK: - 主 App 端指令接收服务（127.0.0.1:18766，供扩展把点击指令转交给主 App 蓝牙发送）

final class LoopbackCommandServer {
    private var listener: NWListener?
    private var activeConns = 0
    private let queue = DispatchQueue(label: "app.cmd.server.queue")
    private let onCommand: (String) -> Void
    private let onTrace: ((String) -> Void)?

    init(onCommand: @escaping (String) -> Void, onTrace: ((String) -> Void)? = nil) {
        self.onCommand = onCommand
        self.onTrace = onTrace
    }

    func start() {
        stop()
        do {
            let params = LoopbackSecurity.loopbackParams(port: 18766)
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: 18766)!)
            l.newConnectionHandler = { [weak self] conn in
                guard let self = self else { conn.cancel(); return }
                guard LoopbackSecurity.isLoopbackConnection(conn), self.activeConns < 16 else {
                    conn.cancel()
                    return
                }
                self.activeConns += 1
                self.handle(conn, buffer: Data())
            }
            l.start(queue: queue)
            listener = l
        } catch {
            listener = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in self?.activeConns = 0 }
    }

    private func handle(_ conn: NWConnection, buffer: Data) {
        var counted = true
        conn.stateUpdateHandler = { [weak self] st in
            if case .cancelled = st {
                if counted { counted = false; self?.activeConns = max(0, (self?.activeConns ?? 1) - 1) }
            } else if case .failed = st {
                if counted { counted = false; self?.activeConns = max(0, (self?.activeConns ?? 1) - 1) }
            }
        }
        conn.start(queue: queue)
        receive(conn, buffer: buffer)
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var buf = buffer
            if let d = data { buf.append(d) }

            if let r = buf.range(of: Data([13, 10, 13, 10])) {
                let headText = String(data: buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) ?? ""
                let lines = headText.components(separatedBy: "\r\n")
                let first = lines.first ?? ""
                guard LoopbackSecurity.hasValidTokenHeader(headText) else {
                    self.reply(conn, "Forbidden", statusCode: 403)
                    return
                }
                var clen = 0
                for line in lines.dropFirst() where line.lowercased().hasPrefix("content-length:") {
                    clen = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                }
                guard clen >= 0 && clen <= 16384 else {
                    self.reply(conn, "Bad Length", statusCode: 403)
                    return
                }
                let bodyStart = r.upperBound
                if buf.count - bodyStart >= clen || isComplete {
                    let avail = max(0, buf.count - bodyStart)
                    let bodyData = clen > 0 ? buf.subdata(in: bodyStart..<(bodyStart + min(clen, avail))) : Data()
                    if first.hasPrefix("POST") {
                        // 抓屏扩展诊断回传通道（只接受白名单 /trace 路径与纯文本记录，绝不作为蓝牙命令执行）
                        if first.range(of: #"POST\s+/trace(?:\s|\?)"#, options: .regularExpression) != nil {
                            let txt = (String(data: bodyData, encoding: .utf8) ?? "")
                                .replacingOccurrences(of: "\r", with: " ")
                                .replacingOccurrences(of: "\n", with: " ")
                                .trimmingCharacters(in: .whitespacesAndNewlines)
                            let clipped = String(txt.prefix(300))
                            if !clipped.isEmpty { self.onTrace?(clipped) }
                            self.reply(conn, "OK")
                            return
                        }
                        let cmd = String(data: bodyData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        // 严格拒绝内嵌换行/回车/控制字符，杜绝 "TAPAT 1 1\nCLEARBONDS" 多行注入绕过白名单
                        if LoopbackSecurity.containsControlChars(cmd) || cmd.utf8.count > 1024 {
                            self.reply(conn, "Bad Command", statusCode: 403)
                            return
                        }
                        if !cmd.isEmpty { self.onCommand(cmd) }
                        self.reply(conn, "OK")
                    } else {
                        self.reply(conn, "ALIVE")
                    }
                    return
                }
            }
            if isComplete {
                self.reply(conn, "OK")
                return
            }
            if buf.count > 65536 {
                self.reply(conn, "Too Large", statusCode: 403)
                return
            }
            self.receive(conn, buffer: buf)
        }
    }

    private func reply(_ conn: NWConnection, _ text: String, statusCode: Int = 200) {
        let reason = (statusCode == 200) ? "OK" : "Forbidden"
        let b = Data(text.utf8)
        let head = "HTTP/1.1 \(statusCode) \(reason)\r\nContent-Type: text/plain\r\nContent-Length: \(b.count)\r\nConnection: close\r\n\r\n"
        var all = Data(head.utf8)
        all.append(b)
        conn.send(content: all, completion: .contentProcessed { _ in conn.cancel() })
    }
}

// 仅用于「保存参数」的数据结构（不包含任何触发词/目标词文字！）
struct ClickParamsOnly: Codable {
    var preAX: Double
    var preAY: Double
    var preAIntervalMs: Int
    var preACount: Int
    var triggerX: Double
    var triggerY: Double
    var actionX: Double
    var actionY: Double
    var globalClickGapSec: Double
    var intervalSec: Double
    var clickIntervalMs: Int
    var clickTimes: Int
    var tapTrigger: Bool
    var trigClickTimes: Int? = nil
    var trigClickIntervalMs: Int? = nil
    var trigGapSec: Double? = nil
    var trigIntervalSec: Double? = nil
}

// 用于「保存文字」的文字组合结构（只包含触发词与目标词）
struct SavedWordPair: Identifiable, Codable {
    var id: UUID
    var triggers: String
    var targets: String

    init(triggers: String, targets: String) {
        self.id = UUID()
        self.triggers = triggers
        self.targets = targets
    }
}

// 已保存的「点击参数方案」列表项（用于保存后再次读取）
struct SavedParamPreset: Identifiable, Codable {
    var id: UUID
    var params: ClickParamsOnly
    var savedAt: String
    var name: String? = nil

    init(params: ClickParamsOnly, name: String? = nil) {
        self.id = UUID()
        self.params = params
        self.name = (name?.isEmpty == false) ? name : nil
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        self.savedAt = f.string(from: Date())
    }

    var displayTitle: String {
        if let n = name, !n.isEmpty { return n }
        return savedAt + " 保存"
    }
}

// MARK: - 常驻 TCP 极速指令通道（端口 18767，避免每次新建/关闭 TCP 连接的握手开销）

final class FastCommandTCPServer {
    private let onLine: (String) -> Void
    private let queue = DispatchQueue(label: "app.fast.tcp.server.queue")
    private var listener: NWListener?
    private var activeConns = 0
    private var activeCtxs: [ObjectIdentifier: ConnCtx] = [:]

    private final class ConnCtx {
        let conn: NWConnection
        var buf = Data()
        var authed = false
        var closed = false
        init(conn: NWConnection) { self.conn = conn }
    }

    init(onLine: @escaping (String) -> Void) {
        self.onLine = onLine
    }

    func start(port: UInt16 = 18767) {
        stop()
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 5
            tcp.keepaliveInterval = 5
            tcp.noDelay = true
            let params = LoopbackSecurity.loopbackParams(port: port, tcpOptions: tcp)
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            listener = l
            l.newConnectionHandler = { [weak self] conn in
                guard let self = self else { conn.cancel(); return }
                guard LoopbackSecurity.isLoopbackConnection(conn), self.activeConns < 16 else {
                    conn.cancel()
                    return
                }
                self.activeConns += 1
                self.accept(conn)
            }
            l.stateUpdateHandler = { _ in }
            l.start(queue: queue)
        } catch {
            listener = nil
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        queue.async { [weak self] in
            guard let self = self else { return }
            for ctx in self.activeCtxs.values { ctx.conn.cancel() }
            self.activeCtxs.removeAll()
            self.activeConns = 0
        }
    }

    private func closeCtx(_ ctx: ConnCtx) {
        if !ctx.closed {
            ctx.closed = true
            activeCtxs.removeValue(forKey: ObjectIdentifier(ctx.conn))
            activeConns = activeCtxs.count
            ctx.conn.cancel()
        }
    }

    private func accept(_ conn: NWConnection) {
        let ctx = ConnCtx(conn: conn)
        activeCtxs[ObjectIdentifier(conn)] = ctx
        activeConns = activeCtxs.count
        conn.start(queue: queue)
        receiveLoop(ctx)
    }

    private func receiveLoop(_ ctx: ConnCtx) {
        ctx.conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self, !ctx.closed else { return }
            if let d = data, !d.isEmpty {
                ctx.buf.append(d)
                if ctx.buf.count > 65536 { self.closeCtx(ctx); return }
                while let idx = ctx.buf.firstIndex(of: 0x0A) {
                    let lineData = ctx.buf.subdata(in: 0..<idx)
                    ctx.buf = ctx.buf.subdata(in: (idx + 1)..<ctx.buf.count)
                    if idx > 2048 { self.closeCtx(ctx); return }
                    guard let line = String(data: lineData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !line.isEmpty else { continue }
                    if !ctx.authed {
                        // 第一条有效数据必须是 AUTH 握手行，否则直接断开，绝不执行任何指令
                        guard line == "AUTH " + LoopbackSecurity.token else {
                            self.closeCtx(ctx)
                            return
                        }
                        ctx.authed = true
                        continue
                    }
                    if !line.hasPrefix("__PING") {
                        if LoopbackSecurity.containsControlChars(line) { self.closeCtx(ctx); return }
                        self.onLine(line)
                    }
                }
            }
            if isComplete || error != nil {
                self.closeCtx(ctx)
                return
            }
            self.receiveLoop(ctx)
        }
    }
}

final class FastCommandTCPClient {
    private let queue = DispatchQueue(label: "ext.fast.tcp.client.queue")
    private let port: UInt16
    private var conn: NWConnection?
    private var ready = false
    private var pingTimer: DispatchSourceTimer?
    private var stopped = false

    init(port: UInt16 = 18767) {
        self.port = port
    }

    func start() {
        queue.async { [weak self] in
            self?.stopped = false
            self?.connectIfNeeded()
        }
    }

    private func connectIfNeeded() {
        if stopped { return }
        if conn != nil { return }
        let tcp = NWProtocolTCP.Options()
        tcp.enableKeepalive = true
        tcp.keepaliveIdle = 5
        tcp.keepaliveInterval = 5
        tcp.noDelay = true
        let params = NWParameters(tls: nil, tcp: tcp)
        let ep = NWEndpoint.hostPort(host: NWEndpoint.Host("127.0.0.1"), port: NWEndpoint.Port(rawValue: port)!)
        let c = NWConnection(to: ep, using: params)
        conn = c
        ready = false
        c.stateUpdateHandler = { [weak self] st in
            guard let self = self else { return }
            switch st {
            case .ready:
                // 先发送鉴权握手行，TCP 有序字节流保证服务端在任何指令前先完成鉴权
                c.send(content: Data(("AUTH " + LoopbackSecurity.token + "\n").utf8), completion: .contentProcessed { _ in })
                self.ready = true
            case .failed, .cancelled:
                self.ready = false
                self.conn = nil
                self.queue.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                    guard let self = self, !self.stopped else { return }
                    self.connectIfNeeded()
                }
            default:
                break
            }
        }
        c.start(queue: queue)
        ensurePingTimer()
    }

    private func ensurePingTimer() {
        guard pingTimer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 4.0, repeating: 4.0)
        t.setEventHandler { [weak self] in
            guard let self = self else { return }
            if self.ready, let c = self.conn {
                c.send(content: Data("__PING\n".utf8), completion: .contentProcessed { _ in })
            }
        }
        t.resume()
        pingTimer = t
    }

    func stop() {
        queue.sync {
            stopped = true
            pingTimer?.cancel()
            pingTimer = nil
            ready = false
            conn?.cancel()
            conn = nil
        }
    }

    /// 若常驻连接已就绪则立即写入并返回 true；未就绪返回 false（由调用方走原 HTTP 兜底）并后台触发连接。
    func trySend(_ line: String) -> Bool {
        return queue.sync { () -> Bool in
            if !ready {
                connectIfNeeded()
                return false
            }
            guard let c = conn else {
                connectIfNeeded()
                return false
            }
            guard let data = (line + "\n").data(using: .utf8) else { return false }
            c.send(content: data, completion: .contentProcessed { _ in })
            return true
        }
    }
}

// MARK: - iPhone 硬件型号识别（用于 iPhone 13 自动套用参数）

enum DeviceModelHelper {
    static var machineIdentifier: String {
        var sys = utsname()
        uname(&sys)
        let sz = MemoryLayout.size(ofValue: sys.machine)
        return withUnsafePointer(to: &sys.machine) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: sz) { cstr in
                String(cString: cstr)
            }
        }
    }

    static var isIPad: Bool {
        return machineIdentifier.hasPrefix("iPad")
    }

    static var isIPhone13Family: Bool {
        let m = machineIdentifier
        // iPhone14,5 = iPhone 13；14,2 = 13 Pro；14,3 = 13 Pro Max；14,4 = 13 mini
        return m == "iPhone14,5" || m == "iPhone14,2" || m == "iPhone14,3" || m == "iPhone14,4"
    }

    static var marketingName: String {
        let map: [String: String] = [
            "iPhone14,5": "iPhone 13",
            "iPhone14,2": "iPhone 13 Pro",
            "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,4": "iPhone 13 mini",
            "iPhone14,7": "iPhone 14",
            "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro",
            "iPhone15,3": "iPhone 14 Pro Max",
            "iPhone15,4": "iPhone 15",
            "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro",
            "iPhone16,2": "iPhone 15 Pro Max"
        ]
        let m = machineIdentifier
        if let n = map[m] { return n }
        if m.hasPrefix("iPhone") { return "iPhone（" + m + "）" }
        if m.hasPrefix("iPad") { return "iPad（" + m + "）" }
        return m.isEmpty ? "未知设备" : m
    }
}

extension ClickParamsOnly {
    /// ipad 默认参数方案：与 iphone13 默认完全一致（可单独修改保存覆盖）
    static var iPadDefault: ClickParamsOnly {
        return ClickParamsOnly(
            preAX: 90, preAY: 96, preAIntervalMs: 120, preACount: 35,
            triggerX: 50, triggerY: 58, actionX: 90, actionY: 96,
            globalClickGapSec: 0, intervalSec: 0.2,
            clickIntervalMs: 200, clickTimes: 2, tapTrigger: true,
            trigClickTimes: 4, trigClickIntervalMs: 100, trigGapSec: 0, trigIntervalSec: 0.2
        )
    }

    /// iphone13 默认参数方案：统一识屏间隔 0.2s、触发 4 下×100ms、目标 2 下×200ms、最小间隔均0s
    static var iPhone13Default: ClickParamsOnly {
        return ClickParamsOnly(
            preAX: 85, preAY: 92, preAIntervalMs: 120, preACount: 35,
            triggerX: 50, triggerY: 62, actionX: 85, actionY: 92,
            globalClickGapSec: 0, intervalSec: 0.2,
            clickIntervalMs: 200, clickTimes: 2, tapTrigger: true,
            trigClickTimes: 4, trigClickIntervalMs: 100, trigGapSec: 0, trigIntervalSec: 0.2
        )
    }
}
