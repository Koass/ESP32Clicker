import SwiftUI

struct ContentView: View {
    @EnvironmentObject var ble: BLEController

    @State private var intervalMs: Double = 100
    @State private var infiniteLoop: Bool = true
    @State private var repeatTimes: Int = 100
    @State private var delaySeconds: Double = 5

    var body: some View {
        NavigationView {
            Form {
                connectionSection
                manualControlSection
                autoClickSection
                logSection
            }
            .navigationTitle("蓝牙鼠标遥控器")
        }
        .navigationViewStyle(StackNavigationViewStyle())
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
                Button("断开连接") {
                    ble.disconnect()
                }
                .foregroundColor(.red)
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
                                Text(dev.name)
                                    .foregroundColor(.primary)
                                if dev.isTargetName {
                                    Text("目标鼠标设备")
                                        .font(.caption)
                                        .foregroundColor(.blue)
                                }
                            }
                            Spacer()
                            Text("\(dev.rssi) dBm")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
            }
        }

        Section(header: Text("重要：iOS 鼠标配对状态")) {
            VStack(alignment: .leading, spacing: 6) {
                Text("鼠标点击功能需要 iOS 系统把 ESP32 识别为蓝牙鼠标：")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Text("1. 前往 iPhone「设置 → 蓝牙」，找到 ESP32-Mouse 点击「配对」（只需第一次）。")
                Text("2. 若被控端是本台 iPhone，还需打开「设置 → 辅助功能 → 触控 → 辅助触控」，屏幕才会显示圆形光标。")
                    .foregroundColor(.secondary)
            }
            .font(.footnote)
        }
    }

    // MARK: - 手动控制

    @ViewBuilder
    private var manualControlSection: some View {
        Section(header: Text("手动测试与光标微调")) {
            HStack(spacing: 12) {
                Button("单击一次") {
                    ble.tap()
                }
                .buttonStyle(.borderedProminent)

                Button("通讯测试 PING") {
                    ble.sendTestPing()
                }
                .buttonStyle(.bordered)
            }
            .disabled(!ble.isChannelReady)

            VStack(spacing: 8) {
                HStack {
                    Spacer()
                    Button("↑ 上移") { ble.move(dx: 0, dy: -25) }
                        .frame(minWidth: 72)
                    Spacer()
                }
                HStack(spacing: 20) {
                    Spacer()
                    Button("← 左") { ble.move(dx: -25, dy: 0) }
                        .frame(minWidth: 64)
                    Button("右 →") { ble.move(dx: 25, dy: 0) }
                        .frame(minWidth: 64)
                    Spacer()
                }
                HStack {
                    Spacer()
                    Button("↓ 下移") { ble.move(dx: 0, dy: 25) }
                        .frame(minWidth: 72)
                    Spacer()
                }
            }
            .buttonStyle(.bordered)
            .disabled(!ble.isChannelReady)
        }
    }

    // MARK: - 自动连点

    @ViewBuilder
    private var autoClickSection: some View {
        Section(header: Text("自动连点（指令下发后由 ESP32 独立执行）")) {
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
            .background(ble.isAutoClicking ? Color.red : Color.gray)
            .cornerRadius(8)
            .listRowInsets(EdgeInsets(top: 8, leading: 12, bottom: 8, trailing: 12))
        }

        Section(header: Text("单台 iPhone 使用步骤")) {
            Text("1. 本 App 连上 ESP32-Mouse 控制通道（上方绿灯）。\n2. 确认 iPhone 系统蓝牙也已配对 ESP32-Mouse，并开启了辅助触控光标。\n3. 用上面的方向微调把圆形光标对准要点的按钮。\n4. 点「延时 5 秒后开始」→ 立刻按 Home 条切到目标 App → 手指离开屏幕等光标自己点！")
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
