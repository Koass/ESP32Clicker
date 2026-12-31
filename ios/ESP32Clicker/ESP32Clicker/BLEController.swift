import Foundation
import CoreBluetooth

struct DiscoveredDevice: Identifiable {
    let id: UUID
    let peripheral: CBPeripheral
    let name: String
    var rssi: Int
    var isTargetName: Bool
}

struct LogItem: Identifiable {
    let id = UUID()
    let time: String
    let text: String
}

/// ESP32-C3 鼠标遥控器的 BLE 中心控制器。
/// 注意：App 只负责连接 ESP32 的「自定义串口服务 NUS」发送指令；
/// 绝不主动 discover 或订阅 ESP32 的 0x1812 HID 服务 —— HID 鼠标由 iOS 系统蓝牙栈接管。
final class BLEController: NSObject, ObservableObject {
    let nusServiceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    let rxCharUUID     = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // App 写 -> ESP32 收
    let txCharUUID     = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // ESP32 发 -> App 收
    let hidServiceUUID = CBUUID(string: "1812")

    static let targetDeviceName = "ESP32-Mouse"
    static let absMax = 32767
    private let savedPeripheralKey = "lastESP32PeripheralUUID"

    @Published var statusText = "正在初始化蓝牙..."
    @Published var isBluetoothReady = false
    @Published var isScanning = false
    @Published var isChannelReady = false
    @Published var isAutoClicking = false
    @Published var isScheduledWaiting = false
    @Published var connectedDeviceName = ""
    @Published var lastReply = "暂无"
    @Published var lastSentCommand = "尚未发送"
    @Published var pairingErrorHint = false
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var logs: [LogItem] = []

    private var connectWatchdog: DispatchWorkItem?
    private var isProbingChannel = false
    private var sessionFailedPeripherals = Set<UUID>()

    private func isMouseCandidateName(_ name: String) -> Bool {
        return name == Self.targetDeviceName || name.hasPrefix("Mouse-") || name.hasPrefix("ESP32")
    }

    // 时钟同步状态
    @Published var clockSynced = false
    @Published var isSyncingClock = false
    @Published var clockSyncStatus = "尚未对时"
    @Published var clockResidualMs: Int? = nil
    @Published var scheduledTargetEpochMs: Int64 = 0
    // 外部校准时钟（接入后，ESP32 对时会直接对准猫眼校准后的时间）
    var externalClockProvider: (() -> Double)? = nil

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    private var txCharacteristic: CBCharacteristic?

    private var pendingCommands: [String] = []
    private var awaitingWriteResponse = false
    private var manualDisconnect = false
    private var autoReconnectPeripheral: CBPeripheral?

    // 两段式对时（含 RTT 单程延迟补偿）状态
    private var timeSyncStage = 0
    private var lastTimeWriteT0: Double = 0
    private var measuredOneWayMs: Double = 15.0
    private var timeSyncCallbacks: [(Bool) -> Void] = []
    private var timeSyncTimeoutItem: DispatchWorkItem?
    private var pendingAtTargetEpochMs: Int64 = 0

    private lazy var timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: DispatchQueue.main, options: nil)
    }

    private func nowEpochMsDouble() -> Double {
        if let provider = externalClockProvider { return provider() }
        return Date().timeIntervalSince1970 * 1000.0
    }

    // MARK: - 扫描与连接

    func startScanning(resetFailedSet: Bool = true) {
        guard centralManager.state == .poweredOn else {
            appendLog("蓝牙尚未就绪（状态：\(centralManager.state.rawValue)）")
            return
        }
        manualDisconnect = false
        pairingErrorHint = false
        discoveredDevices.removeAll()
        if resetFailedSet { sessionFailedPeripherals.removeAll() }

        // 已经有正在验证/就绪的连接则不重复发起
        if isChannelReady { return }

        let alreadyConnected = centralManager.retrieveConnectedPeripherals(withServices: [hidServiceUUID])
        for p in alreadyConnected where isMouseCandidateName(p.name ?? "") && !sessionFailedPeripherals.contains(p.identifier) {
            appendLog("发现系统已连接的鼠标设备：\(p.name ?? "")，自动接入控制通道")
            beginConnect(to: p, fromAutoScan: true)
            return
        }

        if let str = UserDefaults.standard.string(forKey: savedPeripheralKey),
           let uuid = UUID(uuidString: str),
           !sessionFailedPeripherals.contains(uuid) {
            let known = centralManager.retrievePeripherals(withIdentifiers: [uuid])
            if let first = known.first {
                appendLog("自动回连上次已验证设备...")
                beginConnect(to: first, fromAutoScan: true)
                return
            }
        }

        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        isScanning = true
        statusText = "正在搜索并自动连接鼠标蓝牙..."
        appendLog("开始扫描并自动连接鼠标设备...")

        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            guard let self = self, self.isScanning else { return }
            self.stopScan()
        }
    }

    func stopScan() {
        if centralManager.isScanning {
            centralManager.stopScan()
        }
        isScanning = false
    }

    // 自动补扫：仅在蓝牙已开启、未连接、未在扫描/验证且用户没有手动点过「断开」时启动扫描
    func autoConnectIfIdle() {
        guard centralManager.state == .poweredOn else { return }
        if isChannelReady || isProbingChannel || isScanning || manualDisconnect { return }
        startScanning(resetFailedSet: true)
    }

    func connect(to peripheral: CBPeripheral) {
        sessionFailedPeripherals.remove(peripheral.identifier)
        beginConnect(to: peripheral, fromAutoScan: false)
    }

    // 单 ESP32 限制：本 App 只允许连接一个 ESP32-C3，断开所有除 targetId 以外的已连/正在连鼠标外设
    private func disconnectExtraPeripherals(except targetId: UUID) {
        var candidates: [CBPeripheral] = []
        if let p = connectedPeripheral { candidates.append(p) }
        for svc in [nusServiceUUID, hidServiceUUID] {
            for p in centralManager.retrieveConnectedPeripherals(withServices: [svc]) {
                candidates.append(p)
            }
        }
        var seen = Set<UUID>()
        for p in candidates {
            guard p.identifier != targetId, !seen.contains(p.identifier) else { continue }
            seen.insert(p.identifier)
            guard isMouseCandidateName(p.name ?? "") || p.identifier == connectedPeripheral?.identifier else { continue }
            if p.state == .connected || p.state == .connecting {
                appendLog("单设备限制：本 App 只连一个 ESP32-C3，断开多余的 \(p.name ?? "设备")")
                p.delegate = self
                centralManager.cancelPeripheralConnection(p)
            }
        }
    }

    private func beginConnect(to peripheral: CBPeripheral, fromAutoScan: Bool) {
        if fromAutoScan && sessionFailedPeripherals.contains(peripheral.identifier) { return }
        if centralManager.state != .poweredOn { return }
        connectWatchdog?.cancel()
        stopScan()
        manualDisconnect = false
        // 切换目标前先把目标设为当前唯一目标，再清理并断开其它所有板子
        autoReconnectPeripheral = peripheral
        if let old = connectedPeripheral, old.identifier != peripheral.identifier {
            connectedPeripheral = nil
            isChannelReady = false
            rxCharacteristic = nil
            txCharacteristic = nil
        }
        disconnectExtraPeripherals(except: peripheral.identifier)
        isProbingChannel = true
        statusText = "正在连接 \(peripheral.name ?? "设备")..."
        appendLog("连接设备：\(peripheral.name ?? "未知")（仅保持这一个连接）")
        centralManager.connect(peripheral, options: nil)

        // 25 秒连接/验证看门狗：超时未就绪 NUS 控制通道则清理并继续找真鼠标（防假设备 DoS 卡死）
        let wd = DispatchWorkItem { [weak self] in
            guard let self = self, !self.isChannelReady else { return }
            self.appendLog("连接后 25s 未建立 NUS 控制通道（可能非本固件设备），清理并重新搜索")
            let targetOpt = self.connectedPeripheral ?? self.autoReconnectPeripheral
            if let target = targetOpt {
                self.sessionFailedPeripherals.insert(target.identifier)
                self.centralManager.cancelPeripheralConnection(target)
            }
            self.clearPeripheralState()
            if !self.manualDisconnect {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    guard let self = self, !self.isChannelReady, !self.manualDisconnect else { return }
                    self.startScanning(resetFailedSet: false)
                }
            }
        }
        connectWatchdog = wd
        DispatchQueue.main.asyncAfter(deadline: .now() + 25.0, execute: wd)
    }

    // 候选设备服务/特征发现失败：清理残留 connectedPeripheral 并恢复自动搜索真设备
    private func failProbingCandidate(_ peripheral: CBPeripheral, reason: String) {
        appendLog("候选设备验证失败（\(reason)），已释放并恢复搜索真鼠标")
        sessionFailedPeripherals.insert(peripheral.identifier)
        centralManager.cancelPeripheralConnection(peripheral)
        clearPeripheralState()
        if !manualDisconnect {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self = self, !self.isChannelReady, !self.manualDisconnect else { return }
                self.startScanning(resetFailedSet: false)
            }
        }
    }

    func disconnect() {
        connectWatchdog?.cancel()
        isProbingChannel = false
        manualDisconnect = true
        isAutoClicking = false
        isScheduledWaiting = false
        pendingCommands.removeAll()
        let current = connectedPeripheral ?? autoReconnectPeripheral
        if let p = connectedPeripheral, p.state == .connected {
            send("STOP")
        }
        autoReconnectPeripheral = nil
        // 断开当前目标之外的所有多余连接，再断开当前目标
        disconnectExtraPeripherals(except: current?.identifier ?? UUID())
        if let p = current {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                self?.centralManager.cancelPeripheralConnection(p)
            }
        }
        statusText = "已断开连接"
    }

    // MARK: - 指令发送

    func send(_ command: String) {
        // 统一拦截任何换行/回车/制表/控制字符，杜绝多行命令注入（TAPAT...\nCLEARBONDS）
        let clean = command.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        let hasControl = clean.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        if hasControl {
            appendLog("已拦截含换行/控制字符的非法指令，拒绝发送")
            return
        }
        pendingCommands.append(clean)
        if pendingCommands.count > 500 {
            pendingCommands.removeFirst(pendingCommands.count - 500)
        }
        drainQueue()
    }

    func sendTestPing() { send("PING") }

    func tap() { send("TAP") }
    func move(dx: Int, dy: Int) { send("MOVE \(dx) \(dy)") }
    func moveClick(dx: Int, dy: Int) { send("MOVECLICK \(dx) \(dy)") }

    static func percentToRaw(_ percent: Double) -> Int {
        let p = min(100.0, max(0.0, percent))
        return Int((p / 100.0 * Double(absMax)).rounded())
    }

    func moveAt(xPercent: Double, yPercent: Double) {
        let x = Self.percentToRaw(xPercent)
        let y = Self.percentToRaw(yPercent)
        send("MOVEAT \(x) \(y)")
    }

    func tapAt(xPercent: Double, yPercent: Double) {
        let x = Self.percentToRaw(xPercent)
        let y = Self.percentToRaw(yPercent)
        send("TAPAT \(x) \(y)")
    }

    func startPositionAutoClick(xPercent: Double, yPercent: Double, intervalMs: Int, times: Int) {
        let x = Self.percentToRaw(xPercent)
        let y = Self.percentToRaw(yPercent)
        isAutoClicking = true
        send("AUTOAT \(x) \(y) \(max(30, intervalMs)) \(max(0, times))")
    }

    func startAutoClick(intervalMs: Int, times: Int) {
        isAutoClicking = true
        send("AUTO \(max(30, intervalMs)) \(max(0, times))")
    }

    func startDelayAutoClick(delayMs: Int, intervalMs: Int, times: Int) {
        isAutoClicking = true
        send("DELAY \(max(0, delayMs)) \(max(30, intervalMs)) \(max(0, times))")
    }

    /// 立即执行双坐标交替点击：intervalMs 为相邻两次点击间隔(ms)，rounds 为轮数（1轮=A一次+B一次，0为无限轮）
    func startDualClick(x1Percent: Double, y1Percent: Double, x2Percent: Double, y2Percent: Double, intervalMs: Int, rounds: Int) {
        let x1 = Self.percentToRaw(x1Percent)
        let y1 = Self.percentToRaw(y1Percent)
        let x2 = Self.percentToRaw(x2Percent)
        let y2 = Self.percentToRaw(y2Percent)
        isAutoClicking = true
        send("DUAL \(x1) \(y1) \(x2) \(y2) \(max(80, intervalMs)) \(max(0, rounds))")
    }

    /// 到指定标准时刻准点启动双坐标交替点击（由 ESP32 本地计时执行，App 切后台不影响）
    func startTimeSyncedDualClick(targetEpochMs: Int64, intervalMs: Int, rounds: Int,
                                  x1Percent: Double, y1Percent: Double,
                                  x2Percent: Double, y2Percent: Double,
                                  resyncBefore: Bool) {
        let interval = max(80, intervalMs)
        let rCount = max(0, rounds)
        let x1 = Self.percentToRaw(x1Percent)
        let y1 = Self.percentToRaw(y1Percent)
        let x2 = Self.percentToRaw(x2Percent)
        let y2 = Self.percentToRaw(y2Percent)

        let dispatchATDUAL: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.pendingAtTargetEpochMs = targetEpochMs
            self.send("ATDUAL \(targetEpochMs) \(interval) \(rCount) \(x1) \(y1) \(x2) \(y2)")
        }

        if resyncBefore || !clockSynced {
            self.appendLog("双点定时：正在对时，对时成功后下发准点双坐标指令...")
            syncClockWithDevice { ok in
                if ok {
                    dispatchATDUAL()
                } else {
                    self.appendLog("对时失败，已取消双点定时下发")
                }
            }
        } else {
            dispatchATDUAL()
        }
    }

    /// 先单独点 A aOnlyCount 次，随后进入 A→B 交替循环 abRounds 轮（abRounds=0 表示 AB 阶段无限循环）
    func startABSequence(x1Percent: Double, y1Percent: Double, x2Percent: Double, y2Percent: Double,
                         intervalMs: Int, aOnlyCount: Int, abRounds: Int) {
        let x1 = Self.percentToRaw(x1Percent)
        let y1 = Self.percentToRaw(y1Percent)
        let x2 = Self.percentToRaw(x2Percent)
        let y2 = Self.percentToRaw(y2Percent)
        isAutoClicking = true
        send("ABSEQ \(x1) \(y1) \(x2) \(y2) \(max(80, intervalMs)) \(max(0, aOnlyCount)) \(max(0, abRounds))")
    }

    /// 到指定时刻准点启动「先 A 后 AB」流程（实际传入的 targetEpochMs 已由调用方扣除了提前量）
    func startTimeSyncedABSequence(targetEpochMs: Int64, intervalMs: Int, aOnlyCount: Int, abRounds: Int,
                                   x1Percent: Double, y1Percent: Double,
                                   x2Percent: Double, y2Percent: Double,
                                   resyncBefore: Bool) {
        let interval = max(80, intervalMs)
        let aCount = max(0, aOnlyCount)
        let rCount = max(0, abRounds)
        let x1 = Self.percentToRaw(x1Percent)
        let y1 = Self.percentToRaw(y1Percent)
        let x2 = Self.percentToRaw(x2Percent)
        let y2 = Self.percentToRaw(y2Percent)

        let dispatchCmd: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.pendingAtTargetEpochMs = targetEpochMs
            self.send("ATABSEQ \(targetEpochMs) \(interval) \(aCount) \(rCount) \(x1) \(y1) \(x2) \(y2)")
        }

        if resyncBefore || !clockSynced {
            self.appendLog("正在精确对时，对时后下发提前/定时指令...")
            syncClockWithDevice { ok in
                if ok {
                    dispatchCmd()
                } else {
                    self.appendLog("对时失败，已取消定时下发")
                }
            }
        } else {
            dispatchCmd()
        }
    }

    func stopAutoClick() {
        isAutoClicking = false
        isScheduledWaiting = false
        pendingCommands.removeAll()
        send("STOP")
    }

    // MARK: - 时间同步（对时）与同步时间点击

    func queryClock() {
        send("NOW")
    }

    /// 清除 ESP32 端保存的所有配对密钥并让它重启（解决 Peer removed pairing information）
    func clearPairingAndReset() {
        appendLog("正在下发 CLEARBONDS 清空 ESP32 端配对密钥，设备随后会自动重启...")
        statusText = "已下发清除配对，设备重启后将自动重连..."
        pairingErrorHint = false
        send("CLEARBONDS")
    }

    /// 两段式精确对时：第 1 次测链路 RTT，第 2 次按单程延迟（RTT/2）补偿后写入手机标准 Unix 时间。
    func syncClockWithDevice(completion: ((Bool) -> Void)? = nil) {
        guard isChannelReady else {
            appendLog("对时失败：控制通道未就绪")
            completion?(false)
            return
        }
        if let completion = completion {
            timeSyncCallbacks.append(completion)
        }
        if isSyncingClock { return }

        isSyncingClock = true
        clockSynced = false
        clockSyncStatus = "正在同步手机标准时间..."
        timeSyncStage = 1
        let ms = Int64(nowEpochMsDouble().rounded())
        send("TIME \(ms)")

        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.isSyncingClock else { return }
            self.finishClockSync(success: false)
        }
        timeSyncTimeoutItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: work)
    }

    private func finishClockSync(success: Bool) {
        timeSyncTimeoutItem?.cancel()
        timeSyncTimeoutItem = nil
        isSyncingClock = false
        if !success {
            clockSynced = false
            clockSyncStatus = "对时超时/失败，请检查连接后重试"
            appendLog(clockSyncStatus)
        }
        timeSyncStage = 0
        let callbacks = timeSyncCallbacks
        timeSyncCallbacks.removeAll()
        for cb in callbacks { cb(success) }
    }

    private func handleClockReply(_ clean: String) {
        if clean == "OK TIME synced" {
            if isSyncingClock && timeSyncStage == 1 {
                let rtt = nowEpochMsDouble() - lastTimeWriteT0
                measuredOneWayMs = min(80.0, max(0.0, rtt / 2.0))
                timeSyncStage = 2
                let compensatedMs = Int64((nowEpochMsDouble() + measuredOneWayMs).rounded())
                send("TIME \(compensatedMs)")
            } else if isSyncingClock && timeSyncStage == 2 {
                clockSynced = true
                clockSyncStatus = String(format: "已对时（单程延迟估算 %.1f ms）", measuredOneWayMs)
                send("NOW")
                finishClockSync(success: true)
            }
        } else if clean.hasPrefix("OK NOW ") {
            // 格式：OK NOW <epochMs> <syncedFlag>
            let parts = clean.split(separator: " ")
            if parts.count >= 4, let espMs = Int64(parts[2]) {
                clockSynced = (parts[3] == "1") || clockSynced
                // 补偿回程通知延迟后的残差估算
                let rawDiff = Double(espMs) - nowEpochMsDouble()
                let residual = Int((rawDiff - measuredOneWayMs).rounded())
                clockResidualMs = residual
                clockSyncStatus = String(format: "已对时（残差约 %+d ms，单程 %.1f ms）", residual, measuredOneWayMs)
            }
        }
    }

    /// 同步时间点击：先在 ESP32 上对齐手机标准时间（含单程延迟补偿），再下发 AT 准点执行指令。
    func startTimeSyncedClick(targetEpochMs: Int64, intervalMs: Int, times: Int,
                              usePosition: Bool, xPercent: Double, yPercent: Double,
                              resyncBefore: Bool) {
        let interval = max(30, intervalMs)
        let tCount = max(0, times)
        let xRaw = Self.percentToRaw(xPercent)
        let yRaw = Self.percentToRaw(yPercent)

        let dispatchAT: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.pendingAtTargetEpochMs = targetEpochMs
            if usePosition {
                self.send("AT \(targetEpochMs) \(interval) \(tCount) \(xRaw) \(yRaw)")
            } else {
                self.send("AT \(targetEpochMs) \(interval) \(tCount)")
            }
        }

        if resyncBefore || !clockSynced {
            appendLog("正在执行对时，对时成功后下发定时指令...")
            syncClockWithDevice { ok in
                if ok {
                    dispatchAT()
                } else {
                    self.appendLog("对时失败，已取消定时下发")
                }
            }
        } else {
            dispatchAT()
        }
    }

    // MARK: - 内部队列与收发

    private func noteCommandWritten(_ cmd: String) {
        if cmd.hasPrefix("TIME ") {
            lastTimeWriteT0 = nowEpochMsDouble()
        }
    }

    private func drainQueue() {
        guard let peripheral = connectedPeripheral,
              peripheral.state == .connected,
              let rx = rxCharacteristic else { return }

        while !pendingCommands.isEmpty {
            let cmd = pendingCommands[0]
            let data = Data((cmd + "\n").utf8)

            let useNoResponse = rx.properties.contains(.writeWithoutResponse)
            if useNoResponse {
                guard peripheral.canSendWriteWithoutResponse else { return }
                peripheral.writeValue(data, for: rx, type: .withoutResponse)
                noteCommandWritten(cmd)
                pendingCommands.removeFirst()
                lastSentCommand = cmd
                appendLog("→ \(cmd)")
            } else {
                guard !awaitingWriteResponse else { return }
                awaitingWriteResponse = true
                peripheral.writeValue(data, for: rx, type: .withResponse)
                noteCommandWritten(cmd)
                pendingCommands.removeFirst()
                lastSentCommand = cmd
                appendLog("→ \(cmd)")
                return
            }
        }
    }

    private func appendLog(_ text: String) {
        let item = LogItem(time: timeFormatter.string(from: Date()), text: text)
        logs.insert(item, at: 0)
        if logs.count > 150 {
            logs.removeLast(logs.count - 150)
        }
    }

    private func clearPeripheralState() {
        connectWatchdog?.cancel()
        connectWatchdog = nil
        isProbingChannel = false
        connectedPeripheral = nil
        rxCharacteristic = nil
        txCharacteristic = nil
        isChannelReady = false
        isAutoClicking = false
        isScheduledWaiting = false
        awaitingWriteResponse = false
        pendingCommands.removeAll()
        clockSynced = false
        timeSyncTimeoutItem?.cancel()
        timeSyncTimeoutItem = nil
        isSyncingClock = false
        timeSyncCallbacks.removeAll()
        timeSyncStage = 0
        clockSyncStatus = "尚未对时"
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEController: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            isBluetoothReady = true
            statusText = "蓝牙就绪，自动连接鼠标中..."
            appendLog("蓝牙已开启")
            let hidConnected = central.retrieveConnectedPeripherals(withServices: [hidServiceUUID])
            for p in hidConnected where isMouseCandidateName(p.name ?? "") {
                appendLog("发现已连接的鼠标设备，自动接入控制通道")
                connect(to: p)
                break
            }
            // 冷启动自动开始扫描（此前漏掉 startScanning，状态写自动连接中但实际未扫描）
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                self?.autoConnectIfIdle()
            }
        case .unauthorized:
            isBluetoothReady = false
            statusText = "无蓝牙权限：请到 设置 -> 隐私与安全性 -> 蓝牙 中允许本 App"
        case .poweredOff:
            isBluetoothReady = false
            isChannelReady = false
            isScanning = false
            statusText = "手机蓝牙未开启，请先打开蓝牙"
        case .unsupported:
            statusText = "此设备不支持低功耗蓝牙"
        default:
            statusText = "蓝牙状态：\(central.state.rawValue)"
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let serviceUUIDs = advertisementData[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? []
        let overflowUUIDs = advertisementData[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        let allAdvUUIDs = serviceUUIDs + overflowUUIDs
        let hasHID = allAdvUUIDs.contains(hidServiceUUID)
        let hasNUSAdv = allAdvUUIDs.contains(nusServiceUUID)
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let rawName = advName ?? peripheral.name ?? ""
        guard !rawName.isEmpty || (hasHID && hasNUSAdv) else { return }
        let name = rawName.isEmpty ? "Mouse-未广播名" : rawName

        // 只显示鼠标类候选设备（Mouse- 随机名、ESP32-Mouse、或广播 HID 服务的设备）
        let isMouseName = rawName.hasPrefix("Mouse-") || rawName.hasPrefix("ESP32")
        guard isMouseName || hasHID || hasNUSAdv else { return }

        // 自动连接候选：鼠标名前缀即可候选（NUS 可能在扫描响应；后续 NUS 服务发现 + PONG 回执严格验证真伪）
        let isAutoTarget = isMouseName || (hasHID && hasNUSAdv)
        let item = DiscoveredDevice(id: peripheral.identifier, peripheral: peripheral,
                                    name: name, rssi: RSSI.intValue, isTargetName: isAutoTarget)
        if let idx = discoveredDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            discoveredDevices[idx] = item
        } else {
            discoveredDevices.append(item)
        }
        discoveredDevices.sort { lhs, rhs in
            if lhs.isTargetName != rhs.isTargetName { return lhs.isTargetName }
            return lhs.rssi > rhs.rssi
        }

        // 自动连接信号最好且广播含 HID/NUS 服务的鼠标候选（排除已验证失败的伪冒设备）
        if isAutoTarget && connectedPeripheral == nil && !isProbingChannel && !manualDisconnect && !sessionFailedPeripherals.contains(peripheral.identifier) {
            if let best = discoveredDevices.filter({ $0.isTargetName && !sessionFailedPeripherals.contains($0.id) }).max(by: { $0.rssi < $1.rssi }) {
                beginConnect(to: best.peripheral, fromAutoScan: true)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        // 非当前目标的迟到连接：立即断开，绝不允许 App 同时保持两块板子连接
        if let target = autoReconnectPeripheral, target.identifier != peripheral.identifier {
            appendLog("已拒绝迟到的额外连接（只保留一个 ESP32-C3）：\(peripheral.name ?? "")")
            centralManager.cancelPeripheralConnection(peripheral)
            return
        }
        disconnectExtraPeripherals(except: peripheral.identifier)
        connectedPeripheral = peripheral
        peripheral.delegate = self
        // 注意：此处不保存 savedPeripheralKey！等收到真实固件 PONG 回执验证后再保存 UUID
        statusText = "已连接，正在初始化控制通道..."
        appendLog("BLE 链路已连接，发现 NUS 串口服务...")
        peripheral.discoverServices([nusServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == autoReconnectPeripheral?.identifier || peripheral.identifier == connectedPeripheral?.identifier else { return }
        let wasProbing = isProbingChannel
        clearPeripheralState()
        let desc = error?.localizedDescription ?? "未知错误"
        statusText = "连接失败：\(desc)"
        appendLog("连接失败：\(desc)")
        if desc.lowercased().contains("pairing") || desc.contains("配对") || desc.contains("authentication") {
            pairingErrorHint = true
            UserDefaults.standard.removeObject(forKey: savedPeripheralKey)
            statusText = "蓝牙配对异常：可在系统蓝牙忽略此设备后重连配对"
        }
        if wasProbing && !manualDisconnect {
            sessionFailedPeripherals.insert(peripheral.identifier)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self = self, !self.isChannelReady, !self.manualDisconnect else { return }
                self.startScanning(resetFailedSet: false)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        // 被我们主动清掉的多余/旧板子掉线：只忽略回调，绝不清掉当前唯一目标的状态
        guard peripheral.identifier == connectedPeripheral?.identifier || peripheral.identifier == autoReconnectPeripheral?.identifier else {
            appendLog("多余连接已释放：\(peripheral.name ?? "")（不影响当前板子连接）")
            return
        }
        appendLog("连接断开\(error != nil ? "（\(error!.localizedDescription)）" : "")")
        if let err = error, (err.localizedDescription.lowercased().contains("pairing") || err.localizedDescription.contains("配对")) {
            pairingErrorHint = true
            UserDefaults.standard.removeObject(forKey: savedPeripheralKey)
        }
        let wasProbing = isProbingChannel
        clearPeripheralState()
        isScanning = false

        if !manualDisconnect {
            if wasProbing {
                // 还没通过 NUS 验证就掉线：不盲目回连该 UUID，重新扫描防止假设备循环断连拖死
                sessionFailedPeripherals.insert(peripheral.identifier)
                statusText = "设备未完成控制通道验证，继续搜索鼠标..."
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    guard let self = self, !self.isChannelReady, !self.manualDisconnect else { return }
                    self.startScanning(resetFailedSet: false)
                }
            } else {
                statusText = "连接断开，正在自动重连..."
                beginConnect(to: peripheral, fromAutoScan: false)
            }
        } else {
            statusText = "已断开连接"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEController: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            failProbingCandidate(peripheral, reason: "服务发现失败 \(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        if let nus = services.first(where: { $0.uuid == nusServiceUUID }) {
            peripheral.discoverCharacteristics([rxCharUUID, txCharUUID], for: nus)
        } else {
            failProbingCandidate(peripheral, reason: "无 NUS 服务，非本固件控制口")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            failProbingCandidate(peripheral, reason: "特征发现失败 \(error.localizedDescription)")
            return
        }
        guard let chars = service.characteristics else { return }
        for c in chars {
            if c.uuid == rxCharUUID { rxCharacteristic = c }
            if c.uuid == txCharUUID { txCharacteristic = c }
        }

        if let tx = txCharacteristic {
            peripheral.setNotifyValue(true, for: tx)
        }

        if rxCharacteristic != nil && txCharacteristic != nil {
            isChannelReady = true
            pairingErrorHint = false
            let pname = peripheral.name ?? "鼠标设备"
            connectedDeviceName = pname
            statusText = "已手动连接：" + pname
            appendLog("NUS 控制通道就绪（已连接 \(pname)）！")
            send("PING")
            // 连接就绪后自动对时一次，确保定时点击随时可用
            syncClockWithDevice()
        } else {
            failProbingCandidate(peripheral, reason: "NUS RX/TX 特征不完整")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        if let error = error {
            appendLog("开启通知失败：\(error.localizedDescription)")
        } else if characteristic.isNotifying {
            appendLog("状态通知已开启")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard error == nil, let data = characteristic.value,
              let str = String(data: data, encoding: .utf8) else { return }
        for line in str.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let clean = line.trimmingCharacters(in: .whitespaces)
            if clean.isEmpty { continue }
            lastReply = clean
            appendLog("← \(clean)")
            if clean.hasPrefix("PONG") {
                // 收到真实固件回执：标记通道已验证并保存设备 UUID 供下次自动回连
                UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedPeripheralKey)
            }

            if clean.hasPrefix("ERR") && lastSentCommand.hasPrefix("FASTAT ") {
                let rest = String(lastSentCommand.dropFirst("FASTAT ".count))
                appendLog("当前固件不支持 FASTAT，已自动回退为 TAPAT 补发")
                send("TAPAT " + rest)
            }
            if clean.hasPrefix("OK CLEARBONDS") {
                clockSynced = false
            }
            if clean.hasPrefix("OK TIME") || clean.hasPrefix("OK NOW") {
                handleClockReply(clean)
            } else if clean.hasPrefix("OK AT in ") || clean.hasPrefix("OK ATDUAL in ") || clean.hasPrefix("OK ATABSEQ in ") {
                isScheduledWaiting = true
                isAutoClicking = false
                scheduledTargetEpochMs = pendingAtTargetEpochMs
            } else if clean.hasPrefix("OK AUTO") || clean.hasPrefix("OK DELAY") || clean.hasPrefix("OK AUTOAT") || clean.hasPrefix("OK DUAL") || clean.hasPrefix("OK ABSEQ") || clean.hasPrefix("OK TAPAT") || clean.hasPrefix("OK FASTAT") {
                if clean.hasPrefix("OK TAPAT") {
                    // TAPAT 多次模式时状态栏保持空闲提示即可，完成后 ESP32 会发 STATE IDLE
                } else {
                    isAutoClicking = true
                    isScheduledWaiting = false
                }
            } else if clean.hasPrefix("OK STOP") || clean.hasPrefix("STATE IDLE") || clean.hasPrefix("ERR") {
                isAutoClicking = false
                isScheduledWaiting = false
            }
        }
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        drainQueue()
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        awaitingWriteResponse = false
        if let error = error {
            appendLog("写入失败：\(error.localizedDescription)")
        }
        drainQueue()
    }
}
