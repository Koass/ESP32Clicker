import SwiftUI

struct PositionPreset: Identifiable, Codable {
    let id: UUID
    var name: String
    var x: Double
    var y: Double
}

struct ContentView: View {
    @EnvironmentObject var ble: BLEController
    @StateObject private var ocrVM = OCRViewModel()
    @State private var showImagePicker = false
    @State private var ocrDelaySec: Int = 5

    @State private var intervalMs: Double = 100
    @State private var infiniteLoop: Bool = true
    @State private var repeatTimes: Int = 100
    @State private var delaySeconds: Double = 5

    // 双坐标点击
    @State private var dualX1: String = "50"
    @State private var dualY1: String = "35"
    @State private var dualX2: String = "50"
    @State private var dualY2: String = "65"
    @State private var dualIntervalMs: Double = 200
    @State private var dualRounds: Int = 5
    @State private var dualInfinite: Bool = false
    @State private var dualDelaySec: Int = 5
    @State private var showDualTimeAlert = false

    // 自定义点击位置
    @State private var posX: String = "50"
    @State private var posY: String = "50"
    @State private var posSliderX: Double = 50.0
    @State private var posSliderY: Double = 50.0
    @State private var posIntervalMs: Double = 100
    @State private var posInfinite: Bool = false
    @State private var posTimes: Int = 10
    @State private var relDxText: String = "0"
    @State private var relDyText: String = "0"
    @State private var presetName: String = ""
    @State private var presets: [PositionPreset] = []

    // 同步时间点击
    @State private var targetHour: String = "20"
    @State private var targetMin: String = "00"
    @State private var targetSec: String = "00"
    @State private var targetMsOffset: String = "0"
    @State private var ifPassedTomorrow: Bool = true
    @State private var syncIntervalMs: Double = 100
    @State private var syncInfinite: Bool = false
    @State private var syncTimes: Int = 20
    @State private var syncUsePosition: Bool = true
    @State private var resyncBeforeStart: Bool = true

    private let presetsKey = "savedPositionPresetsV2"

    private static let msClockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    private var xSliderBinding: Binding<Double> {
        Binding(
            get: { Double(posX) ?? posSliderX },
            set: { posX = String(format: "%.1f", $0); posSliderX = $0 }
        )
    }

    private var ySliderBinding: Binding<Double> {
        Binding(
            get: { Double(posY) ?? posSliderY },
            set: { posY = String(format: "%.1f", $0); posSliderY = $0 }
        )
    }

    var body: some View {
        NavigationView {
            Form {
                connectionSection
                positionClickSection
                dualClickSection
                ocrInputSection
                ocrResultSection
                timeSyncSection
                manualControlSection
                autoClickSection
                logSection
            }
            .navigationTitle("蓝牙鼠标遥控器")
            .onAppear { loadPresets() }
            .alert("目标时间无效", isPresented: $showDualTimeAlert) {
                Button("好", role: .cancel) {}
            } message: {
                Text("请先在下方「同步时间点击」区域填写正确的目标时分秒（或开启“若已过自动顺延到明天”）。")
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }

    // MARK: - 工具方法（非 View）

    private func currentPosPercents() -> (Double, Double) {
        let x = min(100.0, max(0.0, Double(posX) ?? posSliderX))
        let y = min(100.0, max(0.0, Double(posY) ?? posSliderY))
        return (x, y)
    }

    private func computeTargetEpochMs() -> Int64? {
        guard let h = Int(targetHour), (0...23).contains(h),
              let m = Int(targetMin), (0...59).contains(m),
              let s = Int(targetSec), (0...59).contains(s) else { return nil }
        let msOff = Int(targetMsOffset) ?? 0
        var comps = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        comps.hour = h
        comps.minute = m
        comps.second = s
        guard let baseDate = Calendar.current.date(from: comps) else { return nil }
        var ts = baseDate.timeIntervalSince1970 + Double(msOff) / 1000.0
        let nowTs = Date().timeIntervalSince1970
        if ts * 1000 <= nowTs * 1000 - 50 {
            if ifPassedTomorrow {
                ts += 24 * 3600
            } else {
                return nil
            }
        }
        return Int64((ts * 1000.0).rounded())
    }

    private func setTargetDateComponents(_ date: Date) {
        let comps = Calendar.current.dateComponents([.hour, .minute, .second, .nanosecond], from: date)
        targetHour = String(format: "%02d", comps.hour ?? 0)
        targetMin = String(format: "%02d", comps.minute ?? 0)
        targetSec = String(format: "%02d", comps.second ?? 0)
        let ns = comps.nanosecond ?? 0
        let ms = Int(round(Double(ns) / 1_000_000.0)) % 1000
        targetMsOffset = String(ms)
    }

    private func savePresets() {
        if let data = try? JSONEncoder().encode(presets) {
            UserDefaults.standard.set(data, forKey: presetsKey)
        }
    }

    private func loadPresets() {
        if let data = UserDefaults.standard.data(forKey: presetsKey),
           let decoded = try? JSONDecoder().decode([PositionPreset].self, from: data) {
            presets = decoded
        }
    }

    private func applyPreset(_ p: PositionPreset) {
        let xs = String(format: "%.2f", p.x)
        let ys = String(format: "%.2f", p.y)
        posX = xs
        posY = ys
        posSliderX = p.x
        posSliderY = p.y
    }

    // MARK: - 连接区域

    @ViewBuilder
    private var connectionSection: some View {
        Section(header: Text("设备连接（控制通道）")) {
            HStack(spacing: 10) {
                Circle()
                    .fill(ble.isChannelReady ? Color.green : Color.orange)
                    .frame(width: 10, height: 10)
                Text(ble.statusText)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if ble.isChannelReady {
                HStack {
                    Text("设备")
                    Spacer()
                    Text(ble.connectedDeviceName).foregroundColor(.secondary)
                }
                HStack {
                    Text("最近回执")
                    Spacer()
                    Text(ble.lastReply)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                HStack {
                    Button("断开连接") { ble.disconnect() }
                        .foregroundColor(.red)
                    Spacer()
                    Button("重置蓝牙配对") { ble.clearPairingAndReset() }
                        .font(.footnote)
                }
            } else {
                Button(ble.isScanning ? "正在扫描（点击停止）" : "扫描并自动连接 ESP32-Mouse") {
                    if ble.isScanning {
                        ble.stopScan()
                    } else {
                        ble.startScanning()
                    }
                }
                .disabled(!ble.isBluetoothReady)
            }

            if !ble.discoveredDevices.isEmpty {
                ForEach(ble.discoveredDevices) { dev in
                    Button(action: {
                        ble.connect(to: dev.peripheral)
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.name).foregroundColor(.primary)
                                if dev.isTargetName {
                                    Text("目标鼠标设备").font(.caption).foregroundColor(.blue)
                                }
                            }
                            Spacer()
                            Text("\(dev.rssi) dBm").font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
        }

        if ble.pairingErrorHint {
            Section(header: Text("配对信息冲突（Peer removed pairing information）")) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("原因：手机或 ESP32 其中一方还留着旧的蓝牙密钥，两边对不上。请按下面顺序做：")
                        .font(.caption)
                    Text("① 去 iPhone「设置 → 蓝牙」，对 ESP32-Mouse 点「忽略此设备」，并把蓝牙开关关掉再打开一次。")
                        .font(.caption)
                    Text("② 如果下方按钮可点击，先点它清空 ESP32 端残留密钥（ESP32 会自动重启）。")
                        .font(.caption)
                    Text("③ 回到「设置 → 蓝牙」重新点击 ESP32-Mouse 配对，配对成功后再回 App 点扫描连接。")
                        .font(.caption)
                }
                Button("清除 ESP32 端配对记录并重启") {
                    ble.clearPairingAndReset()
                }
                .disabled(!ble.isChannelReady)
                .foregroundColor(.red)
                if !ble.isChannelReady {
                    Text("控制通道未连接时无法远程清除，也可在电脑上重刷固件或给 ESP32 断电重插，或先用其他设备 nRF Connect 发送 CLEARBONDS 指令。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
        }

        Section(header: Text("重要：升级固件后必须重新配对一次")) {
            VStack(alignment: .leading, spacing: 6) {
                Text("1. 新固件新增了绝对坐标鼠标通道。请前往 iPhone「设置 → 蓝牙」，在 ESP32-Mouse 右侧点 ⓘ 选择「忽略此设备」，然后重新配对。")
                Text("2. 被控 iPhone 还需打开「设置 → 辅助功能 → 触控 → 辅助触控」，屏幕才会显示圆形光标。")
                    .foregroundColor(.secondary)
                Text("3. 坐标以屏幕宽高的百分比（0%~100%）表示：左上角是 (0%, 0%)，正中间是 (50%, 50%)，右下角是 (100%, 100%)。")
                    .foregroundColor(.secondary)
            }
            .font(.footnote)
        }
    }

    // MARK: - 自定义点击位置

    @ViewBuilder
    private var positionClickSection: some View {
        Section(header: Text("自定义点击位置（绝对坐标）")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("X 横坐标：").font(.subheadline)
                    TextField("0~100", text: $posX)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 75)
                    Text("%")
                    Spacer()
                    Text("Y 纵坐标：").font(.subheadline)
                    TextField("0~100", text: $posY)
                        .keyboardType(.decimalPad)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 75)
                    Text("%")
                }

                HStack {
                    Text("X 拖动").font(.caption).foregroundColor(.secondary)
                    Slider(value: xSliderBinding, in: 0...100, step: 0.1)
                }
                HStack {
                    Text("Y 拖动").font(.caption).foregroundColor(.secondary)
                    Slider(value: ySliderBinding, in: 0...100, step: 0.1)
                }
            }

            HStack(spacing: 10) {
                Button("只移动光标到此") {
                    let (x, y) = currentPosPercents()
                    ble.moveAt(xPercent: x, yPercent: y)
                }
                .buttonStyle(.bordered)
                .font(.footnote)

                Button("在此位置单击") {
                    let (x, y) = currentPosPercents()
                    ble.tapAt(xPercent: x, yPercent: y)
                }
                .buttonStyle(.borderedProminent)
                .font(.footnote)
            }
            .disabled(!ble.isChannelReady)

            Divider()

            VStack(alignment: .leading) {
                Text("此位置连点间隔：\(Int(posIntervalMs)) ms").font(.subheadline)
                Slider(value: $posIntervalMs, in: 30...1000, step: 10)
            }
            Toggle("无限循环直到手动停止", isOn: $posInfinite)
            if !posInfinite {
                Stepper("连点次数：\(posTimes) 次", value: $posTimes, in: 1...10000, step: 5)
            }

            HStack {
                Button("在设定位置开始连点") {
                    let (x, y) = currentPosPercents()
                    ble.startPositionAutoClick(xPercent: x, yPercent: y,
                                               intervalMs: Int(posIntervalMs),
                                               times: posInfinite ? 0 : posTimes)
                }
                .buttonStyle(.borderedProminent)
                Spacer()
                Button("停止") { ble.stopAutoClick() }
                    .buttonStyle(.bordered)
                    .tint(.red)
            }
            .disabled(!ble.isChannelReady)

            Text("提示：每次用绝对坐标点击都会把指针锁定在设定的 X/Y 比例上，不怕光标中途跑偏。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }

        Section(header: Text("坐标收藏预设（常用按钮位置）")) {
            HStack {
                TextField("备注名，如：购买按钮/同意弹窗", text: $presetName)
                    .font(.subheadline)
                Button("保存当前坐标") {
                    let (x, y) = currentPosPercents()
                    let name = presetName.isEmpty ? String(format: "点位 (%.1f%%,%.1f%%)", x, y) : presetName
                    presets.append(PositionPreset(id: UUID(), name: name, x: x, y: y))
                    presetName = ""
                    savePresets()
                }
                .font(.footnote)
            }

            if presets.isEmpty {
                Text("暂无收藏坐标").font(.caption).foregroundColor(.secondary)
            } else {
                ForEach(presets) { p in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(p.name).font(.subheadline)
                            Text(String(format: "X %.2f%%，Y %.2f%%", p.x, p.y))
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("载入") { applyPreset(p) }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        Button("点此") {
                            ble.tapAt(xPercent: p.x, yPercent: p.y)
                        }
                        .font(.caption)
                        .buttonStyle(.borderedProminent)
                        .disabled(!ble.isChannelReady)
                        Button("删") {
                            if let idx = presets.firstIndex(where: { $0.id == p.id }) {
                                presets.remove(at: idx)
                                savePresets()
                            }
                        }
                        .font(.caption)
                        .foregroundColor(.red)
                    }
                }
            }
        }

        Section(header: Text("备用方案：相对位移后点击（兼容所有 iOS 版本）")) {
            Text("若你的 iOS 版本对绝对坐标点击不响应，可先用方向键或目测计算相对位移（单位像素，向右/向下为正）：")
                .font(.caption)
                .foregroundColor(.secondary)
            HStack {
                Text("dx")
                TextField("dx", text: $relDxText)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Text("dy")
                TextField("dy", text: $relDyText)
                    .keyboardType(.numbersAndPunctuation)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 70)
                Spacer()
                Button("移动并点击") {
                    let dx = Int(relDxText) ?? 0
                    let dy = Int(relDyText) ?? 0
                    ble.moveClick(dx: dx, dy: dy)
                }
                .buttonStyle(.bordered)
            }
            .disabled(!ble.isChannelReady)
        }
    }

    // MARK: - 同步时间点击

    @ViewBuilder
    private var timeSyncSection: some View {
        Section(header: Text("同步时间点击（对时后由 ESP32 微秒级准点执行）")) {
            TimelineView(.periodic(from: Date(), by: 0.05)) { context in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("手机当前时间：").font(.subheadline)
                        Text(formatTimeWithMs(context.date))
                            .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    }
                    if ble.isScheduledWaiting && ble.scheduledTargetEpochMs > 0 {
                        let targetSec = Double(ble.scheduledTargetEpochMs) / 1000.0
                        let remain = targetSec - context.date.timeIntervalSince1970
                        Text(remain > 0 ? String(format: "距离设定点击时刻还有：%.2f 秒", remain) : "正在触发点击...")
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
            }

            HStack {
                Circle()
                    .fill(ble.clockSynced ? Color.green : Color.gray)
                    .frame(width: 8, height: 8)
                Text(ble.clockSyncStatus)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button(ble.isSyncingClock ? "对时中..." : "立即对时") {
                    ble.syncClockWithDevice()
                }
                .font(.caption)
                .disabled(!ble.isChannelReady || ble.isSyncingClock)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("目标触发时间（24 小时制，毫秒可微调）：").font(.subheadline)
                HStack(spacing: 6) {
                    TextField("时", text: $targetHour)
                        .keyboardType(.numberPad).multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder).frame(width: 52)
                    Text(":")
                    TextField("分", text: $targetMin)
                        .keyboardType(.numberPad).multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder).frame(width: 52)
                    Text(":")
                    TextField("秒", text: $targetSec)
                        .keyboardType(.numberPad).multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder).frame(width: 52)
                    Text("+")
                    TextField("毫秒", text: $targetMsOffset)
                        .keyboardType(.numberPad).multilineTextAlignment(.center)
                        .textFieldStyle(.roundedBorder).frame(width: 64)
                    Text("ms").font(.caption).foregroundColor(.secondary)
                }

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        Button("现在 +10 秒") {
                            setTargetDateComponents(Date().addingTimeInterval(10))
                            ifPassedTomorrow = false
                        }
                        .font(.caption).buttonStyle(.bordered)

                        Button("下一整分 00 秒") {
                            let now = Date()
                            let cal = Calendar.current
                            let nextMin = cal.date(byAdding: .minute, value: 1, to: now)!
                            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute], from: nextMin)
                            let d = cal.date(from: comps) ?? nextMin
                            setTargetDateComponents(d)
                            targetMsOffset = "0"
                            ifPassedTomorrow = true
                        }
                        .font(.caption).buttonStyle(.bordered)

                        Button("今晚 20:00") {
                            targetHour = "20"; targetMin = "00"; targetSec = "00"; targetMsOffset = "0"
                            ifPassedTomorrow = true
                        }
                        .font(.caption).buttonStyle(.bordered)

                        Button("今晚 21:00") {
                            targetHour = "21"; targetMin = "00"; targetSec = "00"; targetMsOffset = "0"
                            ifPassedTomorrow = true
                        }
                        .font(.caption).buttonStyle(.bordered)
                    }
                }
            }

            Toggle("若今天该时刻已过，自动顺延到明天", isOn: $ifPassedTomorrow)

            Divider()

            Toggle("在自定义坐标位置点击（开启后自动把光标移到上方 X/Y 坐标）", isOn: $syncUsePosition)
            if syncUsePosition {
                Text("将使用上方「自定义点击位置」中填写的 X = \(posX)%、Y = \(posY)% 作为点击坐标。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            VStack(alignment: .leading) {
                Text("触发后的连点间隔：\(Int(syncIntervalMs)) ms").font(.subheadline)
                Slider(value: $syncIntervalMs, in: 30...1000, step: 10)
            }

            Toggle("到点后无限连点直到手动停止", isOn: $syncInfinite)
            if !syncInfinite {
                Stepper("到点后点击次数：\(syncTimes) 次", value: $syncTimes, in: 1...10000, step: 5)
            }

            Toggle("下发前重新与手机精确对时（推荐，误差更小）", isOn: $resyncBeforeStart)

            Button(action: {
                if let targetMs = computeTargetEpochMs() {
                    let (x, y) = currentPosPercents()
                    ble.startTimeSyncedClick(
                        targetEpochMs: targetMs,
                        intervalMs: Int(syncIntervalMs),
                        times: syncInfinite ? 0 : syncTimes,
                        usePosition: syncUsePosition,
                        xPercent: x, yPercent: y,
                        resyncBefore: resyncBeforeStart
                    )
                } else {
                    ble.sendTestPing()
                }
            }) {
                HStack {
                    Spacer()
                    Text("设定同步时间点击").fontWeight(.semibold)
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ble.isChannelReady)

            HStack {
                Spacer()
                Button("取消定时 / 停止点击") { ble.stopAutoClick() }
                    .foregroundColor(.red)
                    .font(.subheadline)
                Spacer()
            }

            if computeTargetEpochMs() == nil {
                Text("注意：目标时间已过或未填写完整（可开启上方「顺延到明天」）。")
                    .font(.caption2)
                    .foregroundColor(.red)
            } else {
                Text("设定后 ESP32 自己用微秒硬件时钟倒计时执行，你可以立刻切换到其他 App 或锁屏等待，到点自动点击！")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    private func formatTimeWithMs(_ date: Date) -> String {
        return ContentView.msClockFormatter.string(from: date)
    }

    // MARK: - 双坐标点击

    private func dualPoints() -> (Double, Double, Double, Double) {
        let x1 = min(100.0, max(0.0, Double(dualX1) ?? 50.0))
        let y1 = min(100.0, max(0.0, Double(dualY1) ?? 35.0))
        let x2 = min(100.0, max(0.0, Double(dualX2) ?? 50.0))
        let y2 = min(100.0, max(0.0, Double(dualY2) ?? 65.0))
        return (x1, y1, x2, y2)
    }

    private func fillDualAFromOCR() {
        guard let item = ocrVM.selectedItem else { return }
        let p = ocrVM.finalPercents(for: item)
        dualX1 = String(format: "%.2f", p.0)
        dualY1 = String(format: "%.2f", p.1)
    }

    private func fillDualBFromOCR() {
        guard let item = ocrVM.selectedItem else { return }
        let p = ocrVM.finalPercents(for: item)
        dualX2 = String(format: "%.2f", p.0)
        dualY2 = String(format: "%.2f", p.1)
    }

    @ViewBuilder
    private var dualClickSection: some View {
        Section(header: Text("双坐标点击（A、B 两个位置交替点击）")) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text("A 点：X").font(.subheadline)
                    TextField("0~100", text: $dualX1)
                        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 60)
                    Text("% Y").font(.subheadline)
                    TextField("0~100", text: $dualY1)
                        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 60)
                    Text("%")
                }
                HStack(spacing: 8) {
                    Button("用上方坐标填 A") {
                        dualX1 = posX; dualY1 = posY
                    }.font(.caption2).buttonStyle(.bordered)
                    Button("用 OCR 选中文字填 A") {
                        fillDualAFromOCR()
                    }.font(.caption2).buttonStyle(.bordered)
                    .disabled(ocrVM.selectedItem == nil)
                }

                HStack(spacing: 6) {
                    Text("B 点：X").font(.subheadline)
                    TextField("0~100", text: $dualX2)
                        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 60)
                    Text("% Y").font(.subheadline)
                    TextField("0~100", text: $dualY2)
                        .keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(width: 60)
                    Text("%")
                }
                HStack(spacing: 8) {
                    Button("用上方坐标填 B") {
                        dualX2 = posX; dualY2 = posY
                    }.font(.caption2).buttonStyle(.bordered)
                    Button("用 OCR 选中文字填 B") {
                        fillDualBFromOCR()
                    }.font(.caption2).buttonStyle(.bordered)
                    .disabled(ocrVM.selectedItem == nil)
                }

                HStack {
                    Button("A ↔ B 交换") {
                        let tx = dualX1, ty = dualY1
                        dualX1 = dualX2; dualY1 = dualY2
                        dualX2 = tx; dualY2 = ty
                    }.font(.caption).buttonStyle(.bordered)

                    Button("试试点 A") {
                        let p = dualPoints(); ble.tapAt(xPercent: p.0, yPercent: p.1)
                    }.font(.caption).buttonStyle(.bordered)
                    .disabled(!ble.isChannelReady)

                    Button("试试点 B") {
                        let p = dualPoints(); ble.tapAt(xPercent: p.2, yPercent: p.3)
                    }.font(.caption).buttonStyle(.bordered)
                    .disabled(!ble.isChannelReady)
                }
            }
            Text("小技巧：先用上方 OCR 识别找到“购买”按钮选中点「填 A」，再找“确认/提交”按钮选中点「填 B」，即可自动顺序完成两步操作。")
                .font(.caption2)
                .foregroundColor(.secondary)
        }

        Section(header: Text("双坐标执行模式")) {
            VStack(alignment: .leading) {
                Text("每次点击间隔：\(Int(dualIntervalMs)) ms（A↔B 切换需要光标移动时间，最小 80ms）")
                    .font(.subheadline)
                Slider(value: $dualIntervalMs, in: 80...2000, step: 10)
            }

            Toggle("无限轮循环直到手动停止", isOn: $dualInfinite)
            if !dualInfinite {
                Stepper("循环轮数：\(dualRounds) 轮（1轮=点A+点B）", value: $dualRounds, in: 1...5000, step: 1)
            }

            HStack(spacing: 8) {
                Button("按顺序点一轮（先 A 后 B）") {
                    let p = dualPoints()
                    ble.startDualClick(x1Percent: p.0, y1Percent: p.1, x2Percent: p.2, y2Percent: p.3,
                                       intervalMs: Int(dualIntervalMs), rounds: 1)
                }
                .buttonStyle(.bordered)
                .font(.footnote)

                Button("开始双坐标连点") {
                    let p = dualPoints()
                    ble.startDualClick(x1Percent: p.0, y1Percent: p.1, x2Percent: p.2, y2Percent: p.3,
                                       intervalMs: Int(dualIntervalMs), rounds: dualInfinite ? 0 : dualRounds)
                }
                .buttonStyle(.borderedProminent)
                .font(.footnote)
            }
            .disabled(!ble.isChannelReady)

            Divider()

            Stepper("延时 \(dualDelaySec) 秒后启动双坐标", value: $dualDelaySec, in: 1...120, step: 1)
            Button("设定延时启动（点完去切目标 App）") {
                let p = dualPoints()
                let targetMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) + Int64(dualDelaySec * 1000)
                ble.startTimeSyncedDualClick(targetEpochMs: targetMs,
                                             intervalMs: Int(dualIntervalMs), rounds: dualInfinite ? 0 : dualRounds,
                                             x1Percent: p.0, y1Percent: p.1, x2Percent: p.2, y2Percent: p.3,
                                             resyncBefore: false)
            }
            .buttonStyle(.bordered)
            .disabled(!ble.isChannelReady)

            Button("按下方「同步时间」目标时刻准点启动双坐标") {
                if let targetMs = computeTargetEpochMs() {
                    let p = dualPoints()
                    ble.startTimeSyncedDualClick(targetEpochMs: targetMs,
                                                 intervalMs: Int(dualIntervalMs), rounds: dualInfinite ? 0 : dualRounds,
                                                 x1Percent: p.0, y1Percent: p.1, x2Percent: p.2, y2Percent: p.3,
                                                 resyncBefore: resyncBeforeStart)
                } else {
                    showDualTimeAlert = true
                }
            }
            .buttonStyle(.borderedProminent)
            .font(.footnote)
            .disabled(!ble.isChannelReady)

            HStack {
                Spacer()
                Button("停止双坐标 / 停止所有连点") { ble.stopAutoClick() }
                    .foregroundColor(.red)
                Spacer()
            }
        }
    }

    // MARK: - OCR 文字识别点击

    private func applyOCRToTimeSyncCoords() {
        guard let item = ocrVM.selectedItem else { return }
        let (x, y) = ocrVM.finalPercents(for: item)
        posX = String(format: "%.2f", x)
        posY = String(format: "%.2f", y)
        posSliderX = x
        posSliderY = y
        syncUsePosition = true
    }

    @ViewBuilder
    private var ocrInputSection: some View {
        Section(header: Text("OCR 文字识别点击（识别屏幕上的字再点）")) {
            VStack(alignment: .leading, spacing: 6) {
                Text("1. 在目标 App 界面按「电源键 + 音量上键」截全屏图（不要裁剪）。")
                Text("2. 截屏左下角缩略图 → 点「完成」→「拷贝并删除」可直接粘贴；或点「存储图像」存到相册后从相册选。")
                Text("3. 识别出文字后点列表里的字，或输入关键词自动匹配，然后点击。")
            }
            .font(.caption)
            .foregroundColor(.secondary)

            HStack(spacing: 10) {
                Button("粘贴剪贴板截图识别") {
                    ocrVM.pasteFromClipboard()
                }
                .buttonStyle(.borderedProminent)
                .font(.footnote)

                Button("从相册选截图") {
                    showImagePicker = true
                }
                .buttonStyle(.bordered)
                .font(.footnote)
            }
            .sheet(isPresented: $showImagePicker) {
                ImagePickerSheet(onPick: { img in
                    ocrVM.recognize(image: img)
                }, onDismiss: {
                    showImagePicker = false
                })
            }

            HStack {
                if ocrVM.isProcessing {
                    ProgressView()
                        .padding(.trailing, 4)
                }
                Text(ocrVM.statusText)
                    .font(.caption)
                    .foregroundColor(ocrVM.isProcessing ? .blue : .secondary)
            }

            if let img = ocrVM.sourceImage {
                HStack {
                    Spacer()
                    Image(uiImage: img)
                        .resizable()
                        .scaledToFit()
                        .frame(maxHeight: 150)
                        .cornerRadius(8)
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gray.opacity(0.4)))
                    Spacer()
                }
            }

            TextField("输入要找的文字关键词（如：领取、购买、确定、登录）", text: $ocrVM.keyword)
                .font(.subheadline)
                .textFieldStyle(.roundedBorder)

            if !ble.isChannelReady {
                Text("提示：当前可正常做 OCR 文字识别预览；如需点击屏幕，请先在上方连接 ESP32-Mouse 控制通道。")
                    .font(.caption2)
                    .foregroundColor(.orange)
            }
        }
    }

    @ViewBuilder
    private var ocrResultSection: some View {
        Section(header: Text("识别结果与点击操作")) {
            if let selected = ocrVM.selectedItem {
                let fp = ocrVM.finalPercents(for: selected)
                VStack(alignment: .leading, spacing: 4) {
                    Text("选中文字：「\(selected.text)」")
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text(String(format: "文字位置：X %.2f%%，Y %.2f%%（微调后 X %.2f%%，Y %.2f%%）",
                                selected.xPercent, selected.yPercent, fp.0, fp.1))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                HStack {
                    Text("位置微调（%）：").font(.caption)
                    Button("X-1") { ocrVM.fineOffsetX -= 1 }
                        .font(.caption2).buttonStyle(.bordered)
                    Button("X+1") { ocrVM.fineOffsetX += 1 }
                        .font(.caption2).buttonStyle(.bordered)
                    Button("Y-1") { ocrVM.fineOffsetY -= 1 }
                        .font(.caption2).buttonStyle(.bordered)
                    Button("Y+1") { ocrVM.fineOffsetY += 1 }
                        .font(.caption2).buttonStyle(.bordered)
                    Button("清零") { ocrVM.fineOffsetX = 0; ocrVM.fineOffsetY = 0 }
                        .font(.caption2).buttonStyle(.bordered)
                }

                HStack(spacing: 8) {
                    Button("移动光标到该文字") {
                        let (x, y) = ocrVM.finalPercents(for: selected)
                        ble.moveAt(xPercent: x, yPercent: y)
                    }
                    .buttonStyle(.bordered)
                    .font(.footnote)

                    Button("立即点击该文字") {
                        let (x, y) = ocrVM.finalPercents(for: selected)
                        ble.tapAt(xPercent: x, yPercent: y)
                    }
                    .buttonStyle(.borderedProminent)
                    .font(.footnote)
                }
                .disabled(!ble.isChannelReady)

                Divider()

                Stepper("延时 \(ocrDelaySec) 秒后点击该文字", value: $ocrDelaySec, in: 1...120, step: 1)
                Button("设定延时点击（点完去切目标 App）") {
                    let (x, y) = ocrVM.finalPercents(for: selected)
                    let targetMs = Int64((Date().timeIntervalSince1970 * 1000.0).rounded()) + Int64(ocrDelaySec * 1000)
                    ble.startTimeSyncedClick(targetEpochMs: targetMs,
                                             intervalMs: 200, times: 1,
                                             usePosition: true,
                                             xPercent: x, yPercent: y,
                                             resyncBefore: false)
                }
                .buttonStyle(.bordered)
                .disabled(!ble.isChannelReady)

                Button("把该文字坐标填入定时/坐标输入框") {
                    applyOCRToTimeSyncCoords()
                }
                .font(.footnote)
                Text("填入后可在上方「自定义点击位置」或「同步时间点击」里按固定时刻到点点击这段文字的位置。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } else {
                Text(ocrVM.items.isEmpty ? "暂无识别结果，请先粘贴或选一张截图" : "没有包含该关键词的文字，可修改关键词或点右侧「清除筛选」")
                    .font(.caption)
                    .foregroundColor(.secondary)
                if !ocrVM.keyword.isEmpty {
                    Button("清除关键词筛选") { ocrVM.keyword = "" }
                        .font(.caption)
                }
            }

            if !ocrVM.filteredItems.isEmpty {
                Text("候选文字列表（\(ocrVM.filteredItems.count) 项，点击选中）：")
                    .font(.caption)
                    .foregroundColor(.secondary)
                ForEach(Array(ocrVM.filteredItems.prefix(80))) { item in
                    Button(action: {
                        ocrVM.selectedID = item.id
                    }) {
                        HStack {
                            Text(item.text)
                                .font(.subheadline)
                                .foregroundColor((ocrVM.selectedItem?.id == item.id) ? Color.blue : Color.primary)
                                .lineLimit(1)
                            Spacer()
                            Text(String(format: "%.1f%%, %.1f%%", item.xPercent, item.yPercent))
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }
    }

    // MARK: - 手动控制

    @ViewBuilder
    private var manualControlSection: some View {
        Section(header: Text("手动测试与光标微调")) {
            HStack(spacing: 12) {
                Button("单击一次") { ble.tap() }
                    .buttonStyle(.borderedProminent)
                Button("通讯测试 PING") { ble.sendTestPing() }
                    .buttonStyle(.bordered)
            }
            .disabled(!ble.isChannelReady)

            VStack(spacing: 8) {
                HStack {
                    Spacer()
                    Button("↑ 上移") { ble.move(dx: 0, dy: -25) }.frame(minWidth: 72)
                    Spacer()
                }
                HStack(spacing: 20) {
                    Spacer()
                    Button("← 左") { ble.move(dx: -25, dy: 0) }.frame(minWidth: 64)
                    Button("右 →") { ble.move(dx: 25, dy: 0) }.frame(minWidth: 64)
                    Spacer()
                }
                HStack {
                    Spacer()
                    Button("↓ 下移") { ble.move(dx: 0, dy: 25) }.frame(minWidth: 72)
                    Spacer()
                }
            }
            .buttonStyle(.bordered)
            .disabled(!ble.isChannelReady)
        }
    }

    // MARK: - 普通连点

    @ViewBuilder
    private var autoClickSection: some View {
        Section(header: Text("普通自动连点（当前光标位置）")) {
            VStack(alignment: .leading) {
                Text("点击间隔：\(Int(intervalMs)) ms（约每秒 \(String(format: "%.1f", 1000.0 / intervalMs)) 次）")
                    .font(.subheadline)
                Slider(value: $intervalMs, in: 30...1000, step: 10)
            }

            Toggle("无限循环直到手动停止", isOn: $infiniteLoop)
            if !infiniteLoop {
                Stepper("点击次数：\(repeatTimes) 次", value: $repeatTimes, in: 1...10000, step: 10)
            }

            VStack(alignment: .leading) {
                Text("启动延时：\(Int(delaySeconds)) 秒（留给你切到目标 App）")
                    .font(.subheadline)
                Slider(value: $delaySeconds, in: 0...60, step: 1)
            }

            Button(action: {
                ble.startAutoClick(intervalMs: Int(intervalMs),
                                   times: infiniteLoop ? 0 : repeatTimes)
            }) {
                HStack {
                    Spacer()
                    Text("立即开始连点").fontWeight(.medium)
                    Spacer()
                }
            }
            .disabled(!ble.isChannelReady)

            Button(action: {
                ble.startDelayAutoClick(delayMs: Int(delaySeconds * 1000),
                                        intervalMs: Int(intervalMs),
                                        times: infiniteLoop ? 0 : repeatTimes)
            }) {
                HStack {
                    Spacer()
                    Text("延时 \(Int(delaySeconds)) 秒后开始（现在去切 App）")
                        .fontWeight(.medium)
                    Spacer()
                }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!ble.isChannelReady)

            Button(action: {
                ble.stopAutoClick()
            }) {
                HStack {
                    Spacer()
                    Text("停止连点")
                        .fontWeight(.bold)
                        .foregroundColor(.white)
                    Spacer()
                }
                .padding(.vertical, 4)
            }
            .background(ble.isAutoClicking || ble.isScheduledWaiting ? Color.red : Color.gray)
            .cornerRadius(8)
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }

        Section(header: Text("单台 iPhone 使用步骤")) {
            Text("1. 本 App 连上 ESP32-Mouse 控制通道（上方绿灯）。\n2. 确认 iPhone 系统蓝牙已配对 ESP32-Mouse（升级固件后需忽略此设备重新配对一次），并开启了辅助触控。\n3. 使用上方「自定义点击位置」的「只移动光标到此」观察圆形光标是否落在目标按钮上，微调百分比。\n4. 点「在此位置单击」测试；或用「同步时间点击」设定到点自动抢点。")
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }

    // MARK: - 日志

    @ViewBuilder
    private var logSection: some View {
        Section(header: Text("通讯日志（最新在上）")) {
            if ble.logs.isEmpty {
                Text("暂无记录").foregroundColor(.secondary).font(.footnote)
            }
            ForEach(Array(ble.logs.prefix(40))) { item in
                HStack(alignment: .top, spacing: 8) {
                    Text(item.time)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundColor(.secondary)
                    Text(item.text)
                        .font(.system(size: 12, design: .monospaced))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}
