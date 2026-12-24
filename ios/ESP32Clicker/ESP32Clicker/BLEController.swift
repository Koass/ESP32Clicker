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
    // Nordic UART Service (NUS) UUID，需与 ESP32 固件保持一致
    let nusServiceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    let rxCharUUID     = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E") // App 写 -> ESP32 收
    let txCharUUID     = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E") // ESP32 发 -> App 收
    let hidServiceUUID = CBUUID(string: "1812")

    static let targetDeviceName = "ESP32-Mouse"
    private let savedPeripheralKey = "lastESP32PeripheralUUID"

    @Published var statusText = "正在初始化蓝牙..."
    @Published var isBluetoothReady = false
    @Published var isScanning = false
    /// 表示 NUS 指令通道已就绪（不代表系统 HID 鼠标配对状态，两者共用一条 BLE 物理链路）
    @Published var isChannelReady = false
    @Published var isAutoClicking = false
    @Published var connectedDeviceName = ""
    @Published var lastReply = "暂无"
    @Published var discoveredDevices: [DiscoveredDevice] = []
    @Published var logs: [LogItem] = []

    private var centralManager: CBCentralManager!
    private var connectedPeripheral: CBPeripheral?
    private var rxCharacteristic: CBCharacteristic?
    private var txCharacteristic: CBCharacteristic?

    private var pendingCommands: [String] = []
    private var awaitingWriteResponse = false
    private var manualDisconnect = false
    private var autoReconnectPeripheral: CBPeripheral?

    private lazy var timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    override init() {
        super.init()
        centralManager = CBCentralManager(delegate: self, queue: DispatchQueue.main, options: nil)
    }

    // MARK: - 扫描与连接

    func startScanning() {
        guard centralManager.state == .poweredOn else {
            appendLog("蓝牙尚未就绪（状态：\(centralManager.state.rawValue)）")
            return
        }
        manualDisconnect = false
        discoveredDevices.removeAll()

        // 1) 查找系统当前已经作为鼠标连接着的设备（即使 ESP32 没在广播也能直接接管 NUS）
        let alreadyConnected = centralManager.retrieveConnectedPeripherals(withServices: [hidServiceUUID])
        for p in alreadyConnected where p.name == Self.targetDeviceName {
            appendLog("发现系统已连接的鼠标设备：\(p.name ?? "")，直接接入控制通道")
            connect(to: p)
            return
        }

        // 2) 尝试找回上次连接过的外设标识符
        if let str = UserDefaults.standard.string(forKey: savedPeripheralKey),
           let uuid = UUID(uuidString: str) {
            let known = centralManager.retrievePeripherals(withIdentifiers: [uuid])
            if let first = known.first {
                appendLog("找回历史设备，正在尝试回连...")
                connect(to: first)
                return
            }
        }

        // 3) 普通扫描（不带服务过滤，因为 128-bit NUS UUID 不在主广播包里，按广播名筛选）
        centralManager.scanForPeripherals(withServices: nil, options: [
            CBCentralManagerScanOptionAllowDuplicatesKey: false
        ])
        isScanning = true
        statusText = "正在搜索 \(Self.targetDeviceName)..."
        appendLog("开始扫描蓝牙设备...")

        // 8 秒后停止扫描，省电
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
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

    func connect(to peripheral: CBPeripheral) {
        stopScan()
        manualDisconnect = false
        autoReconnectPeripheral = peripheral
        statusText = "正在连接 \(peripheral.name ?? "设备")..."
        appendLog("连接设备：\(peripheral.name ?? "未知")")
        centralManager.connect(peripheral, options: nil)
    }

    func disconnect() {
        manualDisconnect = true
        autoReconnectPeripheral = nil
        isAutoClicking = false
        pendingCommands.removeAll()
        if let p = connectedPeripheral, p.state == .connected {
            // 先通知 ESP32 停止连点并松开按键，稍候再断开连接
            send("STOP")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.centralManager.cancelPeripheralConnection(p)
            }
        } else if let p = autoReconnectPeripheral {
            centralManager.cancelPeripheralConnection(p)
        }
        statusText = "已断开连接"
    }

    // MARK: - 指令发送

    func send(_ command: String) {
        pendingCommands.append(command)
        if pendingCommands.count > 500 {
            pendingCommands.removeFirst(pendingCommands.count - 500)
        }
        drainQueue()
    }

    func sendTestPing() {
        send("PING")
    }

    func tap() {
        send("TAP")
    }

    func move(dx: Int, dy: Int) {
        send("MOVE \(dx) \(dy)")
    }

    func startAutoClick(intervalMs: Int, times: Int) {
        isAutoClicking = true
        send("AUTO \(max(30, intervalMs)) \(max(0, times))")
    }

    /// 下发延时连点指令：计时在 ESP32 端执行，发出后立刻切换其他 App 也不受影响
    func startDelayAutoClick(delayMs: Int, intervalMs: Int, times: Int) {
        isAutoClicking = true
        send("DELAY \(max(0, delayMs)) \(max(30, intervalMs)) \(max(0, times))")
    }

    func stopAutoClick() {
        isAutoClicking = false
        // 停止时丢弃队列中还没发出的积压指令，确保 STOP 第一时间送达 ESP32
        pendingCommands.removeAll()
        send("STOP")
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
                guard peripheral.canSendWriteWithoutResponse else {
                    // 底层缓冲区已满，等 peripheralIsReady 回调再续发
                    return
                }
                peripheral.writeValue(data, for: rx, type: .withoutResponse)
                pendingCommands.removeFirst()
                appendLog("→ \(cmd)")
            } else {
                guard !awaitingWriteResponse else { return }
                awaitingWriteResponse = true
                peripheral.writeValue(data, for: rx, type: .withResponse)
                pendingCommands.removeFirst()
                appendLog("→ \(cmd)")
                // .withResponse 类型需要等 didWriteValueFor 回调后再发下一条
                return
            }
        }
    }

    private func appendLog(_ text: String) {
        let item = LogItem(time: timeFormatter.string(from: Date()), text: text)
        logs.insert(item, at: 0)
        if logs.count > 120 {
            logs.removeLast(logs.count - 120)
        }
    }

    private func clearPeripheralState() {
        connectedPeripheral = nil
        rxCharacteristic = nil
        txCharacteristic = nil
        isChannelReady = false
        isAutoClicking = false
        awaitingWriteResponse = false
        pendingCommands.removeAll()
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEController: CBCentralManagerDelegate {
    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:
            isBluetoothReady = true
            statusText = "蓝牙就绪，请连接 ESP32-Mouse"
            appendLog("蓝牙已开启")
            // 若系统蓝牙已经连上了 ESP32 鼠标，直接找回并接入 NUS
            let hidConnected = central.retrieveConnectedPeripherals(withServices: [hidServiceUUID])
            for p in hidConnected where p.name == Self.targetDeviceName {
                appendLog("发现已连接的 ESP32 鼠标，自动接入控制通道")
                connect(to: p)
                break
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
        let advName = advertisementData[CBAdvertisementDataLocalNameKey] as? String
        let name = advName ?? peripheral.name ?? ""
        guard !name.isEmpty else { return }

        let isTarget = (name == Self.targetDeviceName)
        // 目标设备始终显示在列表里；其他有名称的设备也允许手动点选（方便改了固件名的用户）
        let item = DiscoveredDevice(id: peripheral.identifier, peripheral: peripheral,
                                    name: name, rssi: RSSI.intValue, isTargetName: isTarget)
        if let idx = discoveredDevices.firstIndex(where: { $0.id == peripheral.identifier }) {
            discoveredDevices[idx] = item
        } else {
            discoveredDevices.append(item)
            // 目标设备排在最前面
            discoveredDevices.sort { lhs, rhs in
                if lhs.isTargetName != rhs.isTargetName { return lhs.isTargetName }
                return lhs.rssi > rhs.rssi
            }
        }

        // 扫描到名为 ESP32-Mouse 的设备时自动连接（只取信号最强的一台）
        if isTarget && connectedPeripheral == nil && !manualDisconnect {
            if let best = discoveredDevices.filter({ $0.isTargetName }).max(by: { $0.rssi < $1.rssi }) {
                connect(to: best.peripheral)
            }
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedPeripheral = peripheral
        peripheral.delegate = self
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: savedPeripheralKey)
        statusText = "已连接，正在初始化控制通道..."
        appendLog("BLE 链路已连接，发现 NUS 串口服务...")

        // 关键：只发现自定义 NUS 服务，不触碰系统的 0x1812 HID 服务，避免与系统鼠标驱动冲突
        peripheral.discoverServices([nusServiceUUID])
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        clearPeripheralState()
        statusText = "连接失败：\(error?.localizedDescription ?? "未知错误")"
        appendLog("连接失败：\(error?.localizedDescription ?? "未知错误")")
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        appendLog("连接断开\(error != nil ? "（\(error!.localizedDescription)）" : "")")
        clearPeripheralState()
        isScanning = false

        if !manualDisconnect {
            statusText = "连接断开，正在自动重连..."
            // iOS 对未连接的 peripheral 保持 connect 请求会在对方恢复广播时自动连接
            central.connect(peripheral, options: nil)
            autoReconnectPeripheral = peripheral
        } else {
            statusText = "已断开连接"
        }
    }
}

// MARK: - CBPeripheralDelegate

extension BLEController: CBPeripheralDelegate {
    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let error = error {
            statusText = "服务发现失败：\(error.localizedDescription)"
            appendLog("服务发现失败：\(error.localizedDescription)")
            return
        }
        guard let services = peripheral.services else { return }
        if let nus = services.first(where: { $0.uuid == nusServiceUUID }) {
            peripheral.discoverCharacteristics([rxCharUUID, txCharUUID], for: nus)
        } else {
            statusText = "未找到控制服务：请确认 ESP32 烧录了配套固件"
            appendLog("外设服务列表中没有 NUS 服务（\(services.map { $0.uuid.uuidString }.joined(separator: ", "))）")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        if let error = error {
            appendLog("特征发现失败：\(error.localizedDescription)")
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
            connectedDeviceName = peripheral.name ?? Self.targetDeviceName
            statusText = "已连接控制通道，可以发送指令"
            appendLog("NUS 控制通道就绪！现在可以测试点击")
            // 连接成功后发一次 PING 验证双向通讯
            send("PING")
        } else {
            statusText = "串口特征不完整，请检查固件"
            appendLog("特征列表不完整，RX/TX 未全部找到")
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
            if clean.hasPrefix("OK STOP") || clean.hasPrefix("STATE IDLE") {
                isAutoClicking = false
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
