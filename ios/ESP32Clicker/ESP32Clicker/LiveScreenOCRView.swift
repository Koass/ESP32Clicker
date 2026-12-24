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

struct SavedTextItem: Identifiable, Codable {
    let id: UUID
    var title: String
    var text: String
}

final class LiveOCRSyncHub: ObservableObject {
    static let shared = LiveOCRSyncHub()

    @Published var config: LiveOCRConfig {
        didSet { persistConfig() }
    }
    @Published var savedItems: [SavedTextItem] = []
    @Published var statusObj = LiveOCRStatus()
    @Published var bridgeOnline: Bool = false
    @Published var syncNote: String = "开启实时屏幕直播后，配置会自动同步给后台扩展"
    @Published var manualSyncResult: String = ""

    private let cfgKey = "liveOCRUserConfigSavedV1"
    private let itemsKey = "liveOCRSavedTextItemsV1"
    private var timer: Timer?
    private var busy = false
    private var pushingManual = false

    private init() {
        if let data = UserDefaults.standard.data(forKey: cfgKey),
           let saved = try? JSONDecoder().decode(LiveOCRConfig.self, from: data) {
            self.config = saved
        } else {
            self.config = LiveOCRConfig()
        }
        loadItems()
        // 常驻前台定时同步：切换本 App 内部标签页也不会中断参数同步
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            self?.tick()
        }
        if let t = timer {
            RunLoop.main.add(t, forMode: .common)
        }
    }

    private func persistConfig() {
        if let data = try? JSONEncoder().encode(config) {
            UserDefaults.standard.set(data, forKey: cfgKey)
        }
    }

    private func persistItems() {
        if let data = try? JSONEncoder().encode(savedItems) {
            UserDefaults.standard.set(data, forKey: itemsKey)
        }
    }

    private func loadItems() {
        if let data = UserDefaults.standard.data(forKey: itemsKey),
           let arr = try? JSONDecoder().decode([SavedTextItem].self, from: data) {
            savedItems = arr
        }
    }

    private func tick() {
        if busy || pushingManual { return }
        pushConfig(manual: false)
    }

    func pushNow() {
        if pushingManual { return }
        pushingManual = true
        pushConfig(manual: true)
    }

    private func pushConfig(manual: Bool) {
        busy = true
        guard let cfgData = try? JSONEncoder().encode(config) else {
            busy = false; pushingManual = false
            return
        }
        LoopbackHTTPClient.request(method: "POST", body: cfgData) { [weak self] resp in
            guard let self = self else { return }
            if resp != nil {
                self.bridgeOnline = true
                LoopbackHTTPClient.request(method: "GET") { stData in
                    self.busy = false
                    self.pushingManual = false
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.bridgeOnline = true
                        self.syncNote = "实时扩展在线：配置已自动同步"
                        if manual {
                            let stateText = st.autoClickEffective == true ? "已开启" : "未开启"
                            self.manualSyncResult = "同步成功！扩展当前生效的自动点击：\(stateText)"
                        }
                    } else if manual {
                        self.manualSyncResult = "配置已发送给扩展"
                    }
                }
            } else {
                self.busy = false
                self.pushingManual = false
                self.bridgeOnline = false
                self.syncNote = "等待扩展运行：请先点蓝色按钮开启屏幕直播"
                if manual {
                    self.manualSyncResult = "同步失败：扩展尚未运行（请先开启屏幕直播后等 3 秒再同步）"
                }
            }
        }
    }

    func testAction(_ action: String) {
        guard let body = try? JSONEncoder().encode(LiveTestRequest(action: action)) else { return }
        manualSyncResult = "已发送测试指令，正在刷新扩展状态..."
        LoopbackHTTPClient.request(method: "POST", path: "/test", body: body) { [weak self] resp in
            guard let self = self else { return }
            if resp != nil {
                LoopbackHTTPClient.request(method: "GET") { stData in
                    if let d = stData, let st = try? JSONDecoder().decode(LiveOCRStatus.self, from: d) {
                        self.statusObj = st
                        self.manualSyncResult = "测试已执行，请查看下方扩展状态与指令"
                    } else {
                        self.manualSyncResult = "测试请求已执行"
                    }
                }
            } else {
                self.manualSyncResult = "测试失败：扩展未在线（请先开启屏幕直播并等 3 秒）"
            }
        }
    }

    func saveCurrentText() {
        let trimmed = config.keywordsText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        let preview = String(trimmed.replacingOccurrences(of: "\n", with: " ").prefix(20))
        savedItems.insert(SavedTextItem(id: UUID(), title: preview, text: trimmed), at: 0)
        if savedItems.count > 50 { savedItems.removeLast() }
        persistItems()
    }

    func saveRecognizedText() {
        let joined = statusObj.lastRecognized.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if joined.isEmpty { return }
        let first = String(statusObj.lastRecognized.first?.prefix(12) ?? "识别文字")
        savedItems.insert(SavedTextItem(id: UUID(), title: "识别：" + first, text: joined), at: 0)
        if savedItems.count > 50 { savedItems.removeLast() }
        persistItems()
    }

    func deleteItem(_ item: SavedTextItem) {
        savedItems.removeAll { $0.id == item.id }
        persistItems()
    }

    func loadItem(_ item: SavedTextItem) {
        config.keywordsText = item.text
        pushNow()
    }

    func copyToClipboard(_ text: String) {
        UIPasteboard.general.string = text
        manualSyncResult = "已复制到剪贴板"
    }

    func hideKeyboard() {
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }
}

struct LiveScreenOCRView: View {
    @ObservedObject private var hub = LiveOCRSyncHub.shared
    @State private var showSaved = true

    private var configBinding: Binding<LiveOCRConfig> {
        Binding(get: { hub.config }, set: { hub.config = $0 })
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
                        Circle().fill(hub.bridgeOnline ? Color.green : Color.orange).frame(width: 8, height: 8)
                        Text(hub.syncNote).font(.caption2).foregroundColor(.secondary)
                    }
                    Text("停止：下拉控制中心长按录屏图标 → 停止。测试时请把「设置→显示与亮度→自动锁定」先设为永不，防止屏幕熄屏锁屏。").font(.caption2).foregroundColor(.secondary)
                }

                Section(header: Text("2. 关键词、间隔与文字保存（自动保存输入）")) {
                    HStack {
                        Text("目标关键词（已自动保存，关闭重开不丢）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Button("收起键盘") { hub.hideKeyboard() }.font(.caption)
                    }
                    TextEditor(text: $hub.config.keywordsText).frame(minHeight: 70, maxHeight: 100)
                    Toggle("识别到后自动点击（关闭则只识别不点击）", isOn: Binding(
                        get: { hub.config.autoClick },
                        set: { newVal in
                            hub.config.autoClick = newVal
                            hub.pushNow() // 拨动开关立即同步给扩展，防止切走后不同步
                        }
                    )).font(.subheadline)

                    VStack(spacing: 8) {
                        HStack {
                            Text("两次自动点击间隔 \(String(format: "%.1f", hub.config.globalClickGapSec ?? 3.0))s").font(.subheadline)
                            Slider(value: Binding(get: { hub.config.globalClickGapSec ?? 3.0 }, set: { hub.config.globalClickGapSec = $0 }), in: 0.5...20, step: 0.5)
                        }
                        HStack {
                            Text("抓屏识别间隔 \(String(format: "%.1f", hub.config.intervalSec))s").font(.subheadline)
                            Slider(value: Binding(get: { hub.config.intervalSec }, set: { hub.config.intervalSec = $0 }), in: 0.5...3.0, step: 0.1)
                        }
                        HStack {
                            Text("同词冷却 \(Int(hub.config.cooldownSec))s").font(.subheadline)
                            Slider(value: Binding(get: { hub.config.cooldownSec }, set: { hub.config.cooldownSec = $0 }), in: 1...15, step: 1)
                        }
                        HStack {
                            Text("单下间隔 \(hub.config.clickIntervalMs)ms").font(.subheadline)
                            Slider(value: Binding(get: { Double(hub.config.clickIntervalMs) }, set: { hub.config.clickIntervalMs = Int($0) }), in: 50...1000, step: 50)
                        }
                    }

                    Stepper("每次命中点 \(hub.config.clickTimes) 下", value: Binding(get: { hub.config.clickTimes }, set: { hub.config.clickTimes = $0 }), in: 1...10).font(.subheadline)
                    HStack(spacing: 10) {
                        Button("立即保存并同步配置") { hub.pushNow() }
                            .buttonStyle(.borderedProminent).font(.caption)
                        Button("保存当前文字") { hub.saveCurrentText() }
                            .buttonStyle(.bordered).font(.caption)
                    }

                    Text(hub.manualSyncResult.isEmpty ? "提示：切去目标 App 前，建议点一次「立即保存并同步配置」，确认下方第 4 区显示自动点击已开启。" : hub.manualSyncResult)
                        .font(.caption).foregroundColor(hub.manualSyncResult.contains("失败") ? .red : .blue)
                }

                Section {
                    DisclosureGroup("文字收藏夹（已存 \(hub.savedItems.count) 条：关键词模板 / 识别文字）", isExpanded: $showSaved) {
                        HStack {
                            Button("把当前识别文字存进收藏") { hub.saveRecognizedText() }
                                .font(.caption)
                                .disabled(hub.statusObj.lastRecognized.isEmpty)
                            Spacer()
                        }
                        if hub.savedItems.isEmpty {
                            Text("暂无保存的文字：点上方「保存当前文字」或「把当前识别文字存进收藏」即可保存。")
                                .font(.caption2).foregroundColor(.secondary)
                        }
                        ForEach(hub.savedItems) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title).font(.subheadline).lineLimit(1)
                                HStack(spacing: 12) {
                                    Button("载入并同步") { hub.loadItem(item) }.font(.caption)
                                    Button("复制文字") { hub.copyToClipboard(item.text) }.font(.caption)
                                    Button("删除") { hub.deleteItem(item) }.font(.caption).foregroundColor(.red)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                Section(header: Text("3. 扩展实时状态（确认生效再切走）")) {
                    Text(hub.statusObj.autoClickEffective == true ? "扩展当前自动点击：已开启（识别命中会点击）" : "扩展当前自动点击：未开启（命中文字不会点击！请开上方开关并点立即同步）")
                        .font(.subheadline)
                        .foregroundColor(hub.statusObj.autoClickEffective == true ? .green : .orange)

                    Text("扩展蓝牙：" + (hub.statusObj.bleDetail ?? (hub.statusObj.bleReady ? "已就绪" : "尚未连接")))
                        .font(.caption).foregroundColor(hub.statusObj.bleReady ? .green : .secondary)

                    Text("抓屏心跳：" + (hub.statusObj.lastFrameAgeSec.map { String(format: "%.1f 秒前收到屏幕画面（后台抓屏正常）", $0) } ?? "尚未收到画面"))
                        .font(.caption2).foregroundColor((hub.statusObj.lastFrameAgeSec ?? 99) < 5 ? .green : .orange)
                    Text("扩展当前关键词：" + (hub.statusObj.keywordsEffective?.replacingOccurrences(of: "\n", with: " / ") ?? "尚未同步"))
                        .font(.caption2).foregroundColor(.secondary)
                    HStack(spacing: 8) {
                        Button("重连鼠标") { hub.testAction("ble_reconnect") }.font(.caption2).buttonStyle(.bordered)
                        Button("测试发PING") { hub.testAction("ping") }.font(.caption2).buttonStyle(.bordered)
                        Button("测试点击屏幕中心") { hub.testAction("tap_center") }.font(.caption2).buttonStyle(.bordered)
                    }
                    Text("最后下发给 ESP32 的指令：" + (hub.statusObj.lastSentCmd ?? "尚未下发"))
                        .font(.caption2).foregroundColor(hub.statusObj.lastSentCmd?.contains("已写入蓝牙") == true ? .blue : .secondary)

                    Text(hub.statusObj.lastHit).font(.subheadline)
                    Text(hub.statusObj.lastAction).font(.caption).foregroundColor(.blue)
                    Text("最近识别：" + (hub.statusObj.lastRecognized.isEmpty ? "暂无" : hub.statusObj.lastRecognized.prefix(10).joined(separator: " ｜ ")))
                        .font(.caption2).foregroundColor(.secondary)
                }
            }
            .navigationTitle("实时找字点击")
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("完成（收起键盘）") { hub.hideKeyboard() }
                }
            }
            .onAppear { hub.pushNow() }
        }
        .navigationViewStyle(StackNavigationViewStyle())
    }
}
