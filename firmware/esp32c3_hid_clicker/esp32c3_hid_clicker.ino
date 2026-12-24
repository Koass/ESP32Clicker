/*
 * ESP32-C3 蓝牙鼠标 + BLE 串口遥控接收器
 * 适配库版本：NimBLE-Arduino 2.6.1（Arduino IDE 库管理器搜索 NimBLE-Arduino，选择 2.6.1 安装）
 * 开发板选择：ESP32C3 Dev Module（ESP32 Arduino Core 2.0.14+ 或 3.x 均可）
 *
 * 原理：
 *   1) ESP32 作为标准 BLE HID 鼠标（服务 0x1812）被 iOS 系统蓝牙配对连接 -> 系统接管指针点击。
 *   2) 同时开放自定义串口服务 NUS（服务 6E400001...），iOS App（IPA）作为中心设备写入文本指令。
 *   3) 连点循环、延时计时全部在 ESP32 内部非阻塞执行：App 发出指令后即使切后台/退 App 也不影响点击！
 *
 * 无需 App 也能测试：
 *   - 板载 BOOT 键（GPIO9，按下为低电平）：短按 = 左键单击；长按 1.5 秒 = 开关自动连点。
 *   - USB 串口（波特率 115200）：直接输入指令发送，如 TAP、MOVE 0 20、AUTO 100 0、STOP。
 *
 * 支持指令（以换行符 \n 结尾，不区分大小写）：
 *   PING                          -> 测试通讯，回复 PONG
 *   TAP                           -> 单击一次左键
 *   MOVE <dx> <dy>                -> 相对移动光标（范围 -127~127，超出会自动分段执行）
 *   AUTO <间隔ms> <次数>          -> 立即开始连点；次数填 0 表示无限循环，直到收到 STOP
 *   DELAY <延时ms> <间隔ms> <次数> -> 延时后开始连点（延时期间可切换到其他 App）
 *   STOP                          -> 立即停止连点并松开鼠标按键
 */

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <NimBLEServer.h>
#include <NimBLEService.h>
#include <NimBLECharacteristic.h>
#include <NimBLEAttValue.h>
#include <NimBLEHIDDevice.h>

#define DEVICE_NAME   "ESP32-Mouse"
#define BOOT_PIN      9

// Nordic UART Service (NUS) UUID —— 供 iOS App 收发指令使用
#define NUS_SERVICE_UUID "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define NUS_RX_UUID      "6E400002-B5A3-F393-E0A9-E50E24DCCA9E" // 手机写入 -> ESP32 接收
#define NUS_TX_UUID      "6E400003-B5A3-F393-E0A9-E50E24DCCA9E" // ESP32 通知 -> 手机接收

// 标准鼠标报告描述符：Report ID = 1，3 键 + 5bit 填充 + X(int8) + Y(int8) + 滚轮(int8)
// 注意：通过 GATT 发送的特征值只包含 4 字节负载 [buttons, dx, dy, wheel]，
// 不包含 Report ID！Report ID 已由 0x2908 描述符声明（NimBLEHIDDevice 自动处理）。
uint8_t mouseReportMap[] = {
    0x05, 0x01,       // Usage Page (Generic Desktop)
    0x09, 0x02,       // Usage (Mouse)
    0xA1, 0x01,       // Collection (Application)
    0x85, 0x01,       //   Report ID (1)
    0x09, 0x01,       //   Usage (Pointer)
    0xA1, 0x00,       //   Collection (Physical)
    0x05, 0x09,       //     Usage Page (Button)
    0x19, 0x01,       //     Usage Minimum (1)
    0x29, 0x03,       //     Usage Maximum (3)
    0x15, 0x00,       //     Logical Minimum (0)
    0x25, 0x01,       //     Logical Maximum (1)
    0x95, 0x03,       //     Report Count (3)
    0x75, 0x01,       //     Report Size (1)
    0x81, 0x02,       //     Input (Data, Var, Abs) -> 3 个按键位
    0x95, 0x01,       //     Report Count (1)
    0x75, 0x05,       //     Report Size (5)
    0x81, 0x03,       //     Input (Cnst, Var, Abs) -> 5 位填充
    0x05, 0x01,       //     Usage Page (Generic Desktop)
    0x09, 0x30,       //     Usage (X)
    0x09, 0x31,       //     Usage (Y)
    0x09, 0x38,       //     Usage (Wheel)
    0x15, 0x81,       //     Logical Minimum (-127)
    0x25, 0x7F,       //     Logical Maximum (127)
    0x75, 0x08,       //     Report Size (8)
    0x95, 0x03,       //     Report Count (3) -> X, Y, Wheel
    0x81, 0x06,       //     Input (Data, Var, Rel) -> 相对位移
    0xC0,             //   End Collection
    0xC0              // End Collection
};

struct ClickJob {
  bool active = false;
  bool pressed = false;
  uint32_t nextActionMs = 0;   // 下一个动作时间点（millis）
  uint32_t intervalMs = 100;   // 两次点击的间隔
  uint32_t holdMs = 30;        // 按下保持时长
  int32_t remaining = 0;       // 剩余次数，-1 表示无限
};

NimBLECharacteristic* g_inputMouse = nullptr;
NimBLECharacteristic* g_nusTx      = nullptr;
ClickJob g_job;

uint32_t g_lastIntervalMs = 100;
int32_t  g_lastTimes      = 0;
String   g_rxBuffer;

// 物理按键状态
bool     g_btnLastState   = HIGH;
uint32_t g_btnPressStart  = 0;
bool     g_btnLongFired   = false;

// 串口行缓冲
String   g_serialLine;

// 函数前置声明（避免 .ino 自动原型生成对自定义结构体的干扰）
void notifyText(const String& msg);
void sendMouseReport(uint8_t buttons, int8_t dx, int8_t dy, int8_t wheel);
void tapOnce();
void stopJob(bool sendAck);
void startJob(uint32_t delayMs, uint32_t intervalMs, int32_t times);
void handleCommand(String cmd);
void updateClickJob();
void handleBootButton();

static inline bool timeReached(uint32_t now, uint32_t target) {
  return (int32_t)(now - target) >= 0;
}

void notifyText(const String& msg) {
  String logLine = "[ESP32] ";
  logLine += msg;
  Serial.println(logLine);
  if (g_nusTx != nullptr) {
    String out = msg + "\n";
    g_nusTx->setValue((const uint8_t*)out.c_str(), out.length());
    g_nusTx->notify();
  }
}

// HID GATT 报告：payload 只有 4 字节 [buttons, dx, dy, wheel]，首字节不要加 Report ID
void sendMouseReport(uint8_t buttons, int8_t dx, int8_t dy, int8_t wheel) {
  if (g_inputMouse == nullptr) return;
  uint8_t report[4] = { buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)wheel };
  g_inputMouse->setValue(report, sizeof(report));
  g_inputMouse->notify();
}

void tapOnce() {
  sendMouseReport(0x01, 0, 0, 0);
  delay(28); // 阻塞极短时间保证按下状态被主机识别
  sendMouseReport(0x00, 0, 0, 0);
}

void stopJob(bool sendAck) {
  bool wasActive = g_job.active || g_job.pressed;
  if (g_job.pressed) {
    sendMouseReport(0x00, 0, 0, 0); // 关键：停止时若处于按下状态必须补发松开，防止鼠标卡住
  }
  g_job.active = false;
  g_job.pressed = false;
  g_job.remaining = 0;
  if (sendAck || wasActive) {
    notifyText("OK STOP");
  }
}

void startJob(uint32_t delayMs, uint32_t intervalMs, int32_t times) {
  stopJob(false);
  if (intervalMs < 30) intervalMs = 30; // 下限保护，防止过快点不动或丢包
  g_job.active = true;
  g_job.pressed = false;
  g_job.intervalMs = intervalMs;
  g_job.holdMs = (intervalMs / 3 < 40) ? (intervalMs / 3) : 40;
  if (g_job.holdMs < 10) g_job.holdMs = 10;
  g_job.remaining = (times <= 0) ? -1 : times;
  g_job.nextActionMs = millis() + delayMs;

  g_lastIntervalMs = intervalMs;
  g_lastTimes = times;

  if (delayMs > 0) {
    String ack = "OK DELAY ";
    ack += String(delayMs);
    ack += "ms -> ";
    ack += String(intervalMs);
    ack += "ms x ";
    ack += String(times);
    notifyText(ack);
  } else {
    notifyText("OK AUTO started");
  }
}

void handleCommand(String cmd) {
  cmd.trim();
  if (cmd.length() == 0) return;
  cmd.toUpperCase();
  Serial.println("[CMD] " + cmd);

  if (cmd == "PING") {
    notifyText("PONG HID-MOUSE READY");
  } else if (cmd == "STOP") {
    stopJob(true);
  } else if (cmd == "TAP") {
    stopJob(false);
    tapOnce();
    notifyText("OK TAP");
  } else if (cmd.startsWith("MOVE ")) {
    int dx = 0, dy = 0;
    if (sscanf(cmd.c_str(), "MOVE %d %d", &dx, &dy) == 2) {
      stopJob(false);
      // 大于 127 的位移自动分段发送
      while (dx != 0 || dy != 0) {
        int stepX = constrain(dx, -127, 127);
        int stepY = constrain(dy, -127, 127);
        sendMouseReport(0x00, (int8_t)stepX, (int8_t)stepY, 0);
        delay(8);
        dx -= stepX;
        dy -= stepY;
      }
      sendMouseReport(0x00, 0, 0, 0);
      notifyText("OK MOVE");
    } else {
      notifyText("ERR usage: MOVE dx dy");
    }
  } else if (cmd.startsWith("AUTO ")) {
    long interval = 100;
    long times = 0;
    if (sscanf(cmd.c_str(), "AUTO %ld %ld", &interval, &times) >= 1) {
      startJob(0, (uint32_t)interval, (int32_t)times);
    } else {
      notifyText("ERR usage: AUTO intervalMs times");
    }
  } else if (cmd.startsWith("DELAY ")) {
    long delayMs = 0, interval = 100, times = 0;
    if (sscanf(cmd.c_str(), "DELAY %ld %ld %ld", &delayMs, &interval, &times) == 3) {
      uint32_t safeDelay = (delayMs > 0) ? (uint32_t)delayMs : 0; // NimBLE 头文件会 #undef max，这里用三元表达式
      startJob(safeDelay, (uint32_t)interval, (int32_t)times);
    } else {
      notifyText("ERR usage: DELAY delayMs intervalMs times");
    }
  } else {
    notifyText("ERR unknown cmd");
  }
}

void updateClickJob() {
  if (!g_job.active) return;
  uint32_t now = millis();
  if (!timeReached(now, g_job.nextActionMs)) return;

  if (!g_job.pressed) {
    // 执行按下
    sendMouseReport(0x01, 0, 0, 0);
    g_job.pressed = true;
    g_job.nextActionMs = now + g_job.holdMs;
  } else {
    // 执行松开
    sendMouseReport(0x00, 0, 0, 0);
    g_job.pressed = false;
    if (g_job.remaining > 0) {
      g_job.remaining--;
      if (g_job.remaining == 0) {
        g_job.active = false;
        notifyText("STATE IDLE finished");
        return;
      }
    }
    uint32_t gap = (g_job.intervalMs > g_job.holdMs) ? (g_job.intervalMs - g_job.holdMs) : 10;
    g_job.nextActionMs = now + gap;
  }
}

void handleBootButton() {
  bool state = digitalRead(BOOT_PIN); // 按下为 LOW
  uint32_t now = millis();

  if (g_btnLastState == HIGH && state == LOW) {
    g_btnPressStart = now;
    g_btnLongFired = false;
  } else if (state == LOW && !g_btnLongFired && (now - g_btnPressStart >= 1500)) {
    g_btnLongFired = true;
    if (g_job.active) {
      stopJob(true);
    } else {
      startJob(0, g_lastIntervalMs, g_lastTimes);
    }
  } else if (g_btnLastState == LOW && state == HIGH) {
    if (!g_btnLongFired && (now - g_btnPressStart < 1500)) {
      tapOnce();
      notifyText("OK TAP (BOOT key)");
    }
  }
  g_btnLastState = state;
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onConnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo) override {
    Serial.println("[BLE] 有设备连接");
    // 保持广播，使手机即使已被系统作为鼠标连接，App 仍能发现并连接 NUS 通道；
    // 同时支持第二台手机作为遥控器接入（双机模式）。
    if (pServer->getConnectedCount() < 3) {
      NimBLEDevice::startAdvertising();
    }
  }

  void onDisconnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo, int reason) override {
    Serial.printf("[BLE] 断开连接，剩余连接数: %d\n", pServer->getConnectedCount());
    if (pServer->getConnectedCount() == 0) {
      stopJob(false); // 没有连接时安全停止连点并松开按键
      g_rxBuffer = "";
      NimBLEDevice::startAdvertising();
    }
  }
};

class RxCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* pCharacteristic, NimBLEConnInfo& connInfo) override {
    NimBLEAttValue val = pCharacteristic->getValue();
    if (val.length() == 0) return;
    String text((const char*)val.data(), (unsigned int)val.length());
    g_rxBuffer += text;

    int idx;
    while ((idx = g_rxBuffer.indexOf('\n')) != -1 || (idx = g_rxBuffer.indexOf('\r')) != -1) {
      String line = g_rxBuffer.substring(0, idx);
      g_rxBuffer = g_rxBuffer.substring(idx + 1);
      handleCommand(line);
    }
    // 未带换行符的短指令（长度 < 64 字节）立即作为完整指令执行，方便 nRF Connect 等工具调试
    if (g_rxBuffer.length() > 0 && g_rxBuffer.length() < 64 && val.length() < 20) {
      String line = g_rxBuffer;
      g_rxBuffer = "";
      handleCommand(line);
    } else if (g_rxBuffer.length() >= 128) {
      String line = g_rxBuffer;
      g_rxBuffer = "";
      handleCommand(line);
    }
  }
};

void setup() {
  Serial.begin(115200);
  delay(200);
  pinMode(BOOT_PIN, INPUT_PULLUP);

  Serial.println("=== ESP32-C3 HID Clicker 启动 ===");

  NimBLEDevice::init(DEVICE_NAME);
  // bonding=true 绑定配对（重连不用重配），mitm=false 免输密码，sc=true LE Secure Connections
  NimBLEDevice::setSecurityAuth(true, false, true);
  // IO 能力与密钥分发默认即为 NO_INPUT_OUTPUT / ENC，NimBLE 2.6 自动持久化到 NVS

  NimBLEServer* pServer = NimBLEDevice::createServer();
  pServer->setCallbacks(new ServerCallbacks(), true);

  // 1) 构建 HID 鼠标服务（系统级鼠标，由 iOS 蓝牙栈直接接管）
  NimBLEHIDDevice* hid = new NimBLEHIDDevice(pServer);
  hid->setHidInfo(0x00, 0x02); // country=0, flags=0x02 (Normally Connectable)
  hid->setManufacturer("Espressif");
  hid->setPnp(0x02, 0xE502, 0xA111, 0x0100);
  hid->setBatteryLevel(100);
  hid->setReportMap(mouseReportMap, sizeof(mouseReportMap));
  g_inputMouse = hid->getInputReport(1); // Report ID = 1，自带加密属性触发系统配对

  // 2) 构建自定义串口服务 NUS（不加密！避免 App 连接触发配对弹窗）
  NimBLEService* nusService = pServer->createService(NUS_SERVICE_UUID);
  NimBLECharacteristic* nusRx = nusService->createCharacteristic(
      NUS_RX_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  nusRx->setCallbacks(new RxCallbacks()); // NimBLECharacteristic::setCallbacks 只需 1 个参数

  g_nusTx = nusService->createCharacteristic(NUS_TX_UUID, NIMBLE_PROPERTY::NOTIFY);

  // NimBLE 2.6 由 server->start() 统一启动所有服务（不再需要 hid->startServices()）
  pServer->start();

  // 3) 广播配置：主广播包约 24 字节（Flags + Appearance + 0x1812 + 设备名），符合 31 字节限制
  auto pAdv = NimBLEDevice::getAdvertising();
  pAdv->addServiceUUID(hid->getHidService()->getUUID());
  pAdv->setAppearance(HID_MOUSE); // 0x03C2 鼠标外观图标
  pAdv->setName(DEVICE_NAME);
  pAdv->start();

  Serial.println("广播已开启：设备名 ESP32-Mouse");
  Serial.println("可直接在串口输入指令测试：TAP / MOVE 10 0 / AUTO 100 0 / DELAY 3000 100 20 / STOP");
}

void loop() {
  updateClickJob();
  handleBootButton();

  // 同时支持 USB 串口输入指令（方便接电脑调试）
  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\n' || c == '\r') {
      if (g_serialLine.length() > 0) {
        handleCommand(g_serialLine);
        g_serialLine = "";
      }
    } else {
      g_serialLine += c;
      if (g_serialLine.length() > 120) g_serialLine = "";
    }
  }

  delay(2); // 小延时降低空转功耗，2ms 粒度不影响 30ms 以上的点击间隔
}
