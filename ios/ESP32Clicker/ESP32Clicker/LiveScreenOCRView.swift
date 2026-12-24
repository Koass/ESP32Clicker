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

struct LiveScreenOCRView: View {
    @EnvironmentObject var ble: BLEController

    @State private var keywordsText: String = "领取\n立即购买\n确定"
    @State private var autoClick: Bool = false
    @State private var intervalSec: Double = 1.0
    @State private var cooldownSec: Double = 4.0
    @State private var clickTimes: Int = 1
    @State private var clickIntervalMs: Double = 150
    @State private var globalClickGapSec: Double = 3.0

    @State private var statusObj = LiveOCRStatus()
    @State private var bridgeOnline: Bool = false
    @State private var syncNote: String = "开启上方系统屏幕直播后，本页会自动把参数同步给扩展"
    @State private var timer: Timer? = nil
    @State private var busy = false

    private func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    private func currentConfig() -> LiveOCRConfig {
        LiveOCRConfig(keywordsText: keywordsText, autoClick: autoClick,
                      intervalSec: intervalSec, cooldownSec: cooldownSec,
                      clickTimes: clickTimes, clickIntervalMs: Int(clickIntervalMs), peripheralName: "ESP32-Mouse",
                      globalClickGapSec: globalClickGapSec)
    }

    private func syncRound() {
        if busy { return }
        busy = true
        guard let cfgData = try? JSONEncoder().encode(currentConfig()) else { busy = false; return }
        LoopbackHTTPClient.request(method: "POST", body: cfgData) { resp in
            if resp != nil {
                self.bridgeOnline = true
                LoopbackHTTPClient.request(method: "GET") { stData in
                    self.busy = false
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.bridgeOnline = true
                        self.syncNote = "实时扩展在线：参数已自动同步（每 1.5 秒刷新回传）"
                    }
                }
            } else {
                self.bridgeOnline = false
                self.busy = false
                self.syncNote = "等待实时屏幕扩展运行：点上方蓝色按钮开始直播后回到本页即可自动同步"
            }
        }
    }

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("1. 实时获取屏幕（后台抓屏授权）")) {
                    HStack(spacing: 14) {
                        SystemBroadcastPickerBox()
                            .frame(width: 60, height: 60)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("点左边蓝色按钮 → 弹窗点「开始直播」").font(.subheadline).fontWeight(.medium)
                            Text("开始后可切到任何 App，扩展在后台实时抓屏。").font(.caption).foregroundColor(.secondary)
                        }
                    }
                    HStack {
                        Circle().fill(bridgeOnline ? Color.green : Color.orange).frame(width: 8, height: 8)
                        Text(syncNote).font(.caption2).foregroundColor(.secondary)
                    }
                    Text("停止方法：下拉控制中心长按「屏幕录制」图标 → 停止。").font(.caption2).foregroundColor(.secondary)
                }

                Section(header: Text("2. 识别什么字、怎么点")) {
                    HStack {
                        Text("目标关键词（每行一个）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("收起键盘") { hideKeyboard() }.font(.caption)
                    }
                    TextEditor(text: $keywordsText).frame(minHeight: 70, maxHeight: 100)
                    Toggle("识别到后自动点击（先关掉测试识别准度）", isOn: $autoClick).font(.subheadline)
                    VStack(spacing: 8) {
                        HStack {
                            Text("两次自动点击间隔 \(String(format: "%.1f", globalClickGapSec))s").font(.subheadline)
                            Slider(value: $globalClickGapSec, in: 0.5...20, step: 0.5)
                        }
                        HStack {
                            Text("抓屏识别间隔 \(String(format: "%.1f", intervalSec))s").font(.subheadline)
                            Slider(value: $intervalSec, in: 0.5...3.0, step: 0.1)
                        }
                        HStack {
                            Text("同词冷却 \(Int(cooldownSec))s").font(.subheadline)
                            Slider(value: $cooldownSec, in: 1...15, step: 1)
                        }
                        HStack {
                            Text("单下间隔 \(Int(clickIntervalMs))ms").font(.subheadline)
                            Slider(value: $clickIntervalMs, in: 50...1000, step: 50)
                        }
                    }
                    Stepper("每次命中点 \(clickTimes) 下", value: $clickTimes, in: 1...10).font(.subheadline)
                    Text("改完参数无需点按钮，只要扩展在跑且本页打开就会自动同步；切到其他 App 后按最后同步的参数继续运行。")
                        .font(.caption2).foregroundColor(.secondary)
                }

                Section(header: Text("3. 扩展实时回传结果")) {
                    HStack {
                        Circle().fill(statusObj.bleReady ? Color.green : Color.gray).frame(width: 8, height: 8)
                        Text(statusObj.bleReady ? "扩展已连上 ESP32 点击通道" : "扩展蓝牙通道未就绪（请确认已配对 ESP32-Mouse）")
                            .font(.caption)
                    }
                    Text("累计识别 \(statusObj.ocrFrames) 帧").font(.caption).foregroundColor(.secondary)
                    Text(statusObj.lastHit).font(.subheadline)
                    Text(statusObj.lastAction).font(.caption).foregroundColor(.blue)
                    Text("最近识别：" + (statusObj.lastRecognized.isEmpty ? "暂无" : statusObj.lastRecognized.prefix(10).joined(separator: " ｜ ")))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .navigationTitle("实时找字点击")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成（收起键盘）") { hideKeyboard() }
                }
            }
            .onAppear {
                syncRound()
                timer?.invalidate()
                timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { _ in
                    self.syncRound()
                }
                if let t = timer {
                    RunLoop.main.add(t, forMode: .common)
                }
            }
            .onDisappear {
                timer?.invalidate()
                timer = nil
            }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
