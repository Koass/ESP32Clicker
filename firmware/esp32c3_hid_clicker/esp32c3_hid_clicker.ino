/*
 * ESP32-C3 蓝牙鼠标 + BLE 串口遥控接收器 v2
 * 适配库版本：NimBLE-Arduino 2.6.1；开发板核心：esp32:esp32@3.1.3
 *
 * v2 新增功能：
 *   1. 双 HID 鼠标报告：Report ID=1 标准相对鼠标（4字节负载），Report ID=2 绝对坐标鼠标（5字节负载，0~32767 映射全屏比例）。
 *   2. 自定义点击位置：TAPAT（移动到指定绝对坐标并单击）、MOVEAT（只移动光标到绝对坐标）、
 *      POSCLICK / AUTOAT（在绝对坐标处循环连点，每次点击都锁定坐标，不怕光标跑偏）、MOVECLICK（相对移动后单击）。
 *   3. 同步时间点击：TIME 指令对时（内部用 64 位 esp_timer_get_time() 微秒单调时钟保持偏移，零累积漂移）；
 *      AT 指令在指定 epochMs 准点触发连点，支持附带绝对坐标提前定位光标。
 *   4. 非阻塞状态机统一执行点击/松开/坐标稳定等待；按键超时自动松开保护；修复 BLE 分片短包被提前截断执行的问题。
 *
 * 注意：本固件修改了 HID Report Map（新增 Report ID 2）。升级后必须先在 iPhone「设置 → 蓝牙」中
 *       对 ESP32-Mouse 选择「忽略此设备」，然后重新配对，否则 iOS 会沿用旧的报告描述符缓存导致点击异常。
 *
 * 支持指令（以 \n 结尾，不区分大小写）：
 *   PING                                  -> PONG HID-MOUSE READY
 *   TAP                                   -> 当前光标位置单击一次（相对鼠标）
 *   MOVE <dx> <dy>                        -> 相对移动光标（自动分段）
 *   MOVECLICK <dx> <dy>                   -> 相对移动 dx,dy 后单击一次
 *   MOVEAT <x> <y>                        -> 绝对移动光标到 x,y（范围 0~32767，代表全屏 0%~100%）
 *   TAPAT <x> <y>                         -> 绝对移动到 x,y 并单击一次（可选第 3 参数 times 连点次数）
 *   AUTOAT <x> <y> <intervalMs> <times>   -> 在绝对坐标 x,y 处循环连点（times=0 无限）
 *   AUTO <intervalMs> <times>             -> 当前位置连点（times=0 无限）
 *   DELAY <delayMs> <intervalMs> <times>  -> 延时后当前位置连点
 *   TIME <epochMs>                        -> 同步 Unix 时间（毫秒），内部用微秒单调时钟维持
 *   NOW                                   -> 查询 ESP32 当前时钟，回复 OK NOW <epochMs> <syncedFlag>
 *   AT <targetEpochMs> <intervalMs> <times> [absX absY]
 *                                         -> 在目标 Unix 时间(ms)准点开始连点，可选附带绝对坐标
 *   STOP                                  -> 停止所有连点/定时任务并松开鼠标按键
 *   CLEARBONDS                            -> 清空 ESP32 保存的所有配对密钥并重启（修 Peer removed pairing information）
 *   板载 BOOT 键：短按=单击，长按 1.5s=开关连点，长按 5s=清空所有配对密钥并重启
 */

#include <Arduino.h>
#include <NimBLEDevice.h>
#include <NimBLEServer.h>
#include <NimBLEService.h>
#include <NimBLECharacteristic.h>
#include <NimBLEAttValue.h>
#include <NimBLEHIDDevice.h>

#define DEVICE_NAME   "ESP32-Mouse"
// 刷固件时由刷机脚本替换的固定长度随机名槽（10 个字符 + 结尾 NUL），不依赖 NVS，重启保持不变
static char g_bakedBleName[12] = "Mouse-SPK6";
#define BOOT_PIN      9

#define NUS_SERVICE_UUID "6E400001-B5A3-F393-E0A9-E50E24DCCA9E"
#define NUS_RX_UUID      "6E400002-B5A3-F393-E0A9-E50E24DCCA9E"
#define NUS_TX_UUID      "6E400003-B5A3-F393-E0A9-E50E24DCCA9E"

#define ABS_MAX 32767

// 两个独立的 Application Collection：Report ID=1 相对鼠标，Report ID=2 绝对鼠标
uint8_t mouseReportMap[] = {
    // ---- Report ID 1: 标准相对鼠标 ----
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
    0x81, 0x02,       //     Input (Data, Var, Abs)
    0x95, 0x01,       //     Report Count (1)
    0x75, 0x05,       //     Report Size (5)
    0x81, 0x03,       //     Input (Cnst, Var, Abs)
    0x05, 0x01,       //     Usage Page (Generic Desktop)
    0x09, 0x30,       //     Usage (X)
    0x09, 0x31,       //     Usage (Y)
    0x09, 0x38,       //     Usage (Wheel)
    0x15, 0x81,       //     Logical Minimum (-127)
    0x25, 0x7F,       //     Logical Maximum (127)
    0x75, 0x08,       //     Report Size (8)
    0x95, 0x03,       //     Report Count (3)
    0x81, 0x06,       //     Input (Data, Var, Rel)
    0xC0,             //   End Collection
    0xC0,             // End Collection

    // ---- Report ID 2: 绝对坐标鼠标 (X/Y 0~32767 映射屏幕比例) ----
    0x05, 0x01,       // Usage Page (Generic Desktop)
    0x09, 0x02,       // Usage (Mouse)
    0xA1, 0x01,       // Collection (Application)
    0x85, 0x02,       //   Report ID (2)
    0x09, 0x01,       //   Usage (Pointer)
    0xA1, 0x00,       //   Collection (Physical)
    0x05, 0x09,       //     Usage Page (Button)
    0x19, 0x01,       //     Usage Minimum (1)
    0x29, 0x03,       //     Usage Maximum (3)
    0x15, 0x00,       //     Logical Minimum (0)
    0x25, 0x01,       //     Logical Maximum (1)
    0x95, 0x03,       //     Report Count (3)
    0x75, 0x01,       //     Report Size (1)
    0x81, 0x02,       //     Input (Data, Var, Abs) -> 按键
    0x95, 0x01,       //     Report Count (1)
    0x75, 0x05,       //     Report Size (5)
    0x81, 0x03,       //     Input (Cnst, Var, Abs) -> 5bit 填充
    0x05, 0x01,       //     Usage Page (Generic Desktop)
    0x09, 0x30,       //     Usage (X)
    0x09, 0x31,       //     Usage (Y)
    0x15, 0x00,       //     Logical Minimum (0)
    0x26, 0xFF, 0x7F, //     Logical Maximum (32767)
    0x35, 0x00,       //     Physical Minimum (0)
    0x46, 0xFF, 0x7F, //     Physical Maximum (32767)
    0x75, 0x10,       //     Report Size (16)
    0x95, 0x02,       //     Report Count (2) -> X, Y
    0x81, 0x02,       //     Input (Data, Var, Abs) -> 绝对坐标
    0xC0,             //   End Collection
    0xC0              // End Collection
};

// 非阻塞点击状态机相位
enum ClickPhase : uint8_t {
  PH_IDLE = 0,
  PH_WAIT_START,     // 等待启动时刻（或延时结束）
  PH_ABS_SETTLE,     // 已发送绝对移动，等待精确按压时刻
  PH_RELEASE         // 已按下，等待松开
};

struct ClickJob {
  bool active = false;
  ClickPhase phase = PH_IDLE;
  bool useAbsPos = false;       // 是否使用绝对坐标（false 则用相对鼠标在当前光标位置点）
  bool moveEach = false;        // 是否每次后续点击前重新发送绝对坐标锁定光标
  bool needMove = false;        // 下一次按下前是否需要先执行一次绝对移动
  uint16_t absX = 16384;
  uint16_t absY = 16384;
  bool dualMode = false;         // 双坐标交替模式
  bool onSecond = false;         // false 点第 1 坐标，true 点第 2 坐标
  bool stageAOnly = false;       // 是否处于前置“只点 A”阶段（先点 A N 次再 AB 循环）
  int32_t aOnlyLeft = 0;         // 前置阶段剩余点 A 次数
  uint16_t absX2 = 16384;        // 第 2 坐标 X (0~32767)
  uint16_t absY2 = 16384;        // 第 2 坐标 Y (0~32767)
  uint32_t intervalMs = 100;
  uint32_t holdMs = 28;
  int32_t remaining = -1;       // -1 无限
  uint64_t nextActionUs = 0;    // 当前相位截止时刻（本地 esp_timer_get_time 时基）
  uint64_t nextPressUs = 0;     // 下一次按键按下的精确微秒时刻（固定步长推进，零累积漂移）
};

NimBLECharacteristic* g_inputMouse    = nullptr; // Report ID 1
NimBLECharacteristic* g_inputAbsMouse = nullptr; // Report ID 2
NimBLECharacteristic* g_nusTx         = nullptr;

ClickJob g_job;

// 时钟同步：本地 esp_timer_get_time() 对应的真实 Unix 微秒时间 = localUs + g_clockOffsetUs
int64_t  g_clockOffsetUs  = 0;
bool     g_clockSynced    = false;
uint32_t g_lastClockSyncMs = 0;

uint32_t g_lastIntervalMs = 100;
int32_t  g_lastTimes      = 0;

// 跟踪按键按下状态与所属鼠标通道（1=相对, 2=绝对），用于安全松开和超时保护
uint8_t  g_heldChannel  = 0;
uint32_t g_heldSinceMs  = 0;
uint16_t g_absCurX      = 16384;
uint16_t g_absCurY      = 16384;

// 串口 / NUS 行缓冲
String   g_rxBuffer;
// NUS 指令非阻塞队列：onWrite 只入队，实际 handleCommand 在 Arduino loop 中执行，绝不阻塞 NimBLE 主机任务
static String g_cmdRing[16];
static volatile uint8_t g_qW = 0, g_qR = 0;
static portMUX_TYPE g_qMux = portMUX_INITIALIZER_UNLOCKED;
static volatile bool g_lineTooLongFlag = false;
uint32_t g_lastRxByteMs = 0;
String   g_serialLine;

bool     g_btnLastState   = HIGH;
uint32_t g_btnPressStart  = 0;
bool     g_btnLongFired   = false;
bool     g_btnBondsFired  = false;

void notifyText(const String& msg);
void sendRelReport(uint8_t buttons, int8_t dx, int8_t dy, int8_t wheel);
void sendAbsReport(uint8_t buttons, uint16_t x, uint16_t y);
void releaseAllButtons();
void stopJob(bool sendAck);

static inline uint64_t localNowUs() {
  return (uint64_t)esp_timer_get_time();
}
static inline int64_t epochNowUs() {
  return (int64_t)localNowUs() + g_clockOffsetUs;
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

void sendRelReport(uint8_t buttons, int8_t dx, int8_t dy, int8_t wheel) {
  if (g_inputMouse == nullptr) return;
  uint8_t report[4] = { buttons, (uint8_t)dx, (uint8_t)dy, (uint8_t)wheel };
  g_inputMouse->setValue(report, sizeof(report));
  g_inputMouse->notify();
  if (buttons & 0x01) {
    g_heldChannel = 1;
    g_heldSinceMs = millis();
  } else if (g_heldChannel == 1) {
    g_heldChannel = 0;
  }
}

// GATT 载荷不含 Report ID：仅 [buttons, x_lo, x_hi, y_lo, y_hi] 共 5 字节
void sendAbsReport(uint8_t buttons, uint16_t x, uint16_t y) {
  if (g_inputAbsMouse == nullptr) return;
  x = (x > ABS_MAX) ? ABS_MAX : x;
  y = (y > ABS_MAX) ? ABS_MAX : y;
  g_absCurX = x;
  g_absCurY = y;
  uint8_t report[5] = { buttons, (uint8_t)(x & 0xFF), (uint8_t)(x >> 8), (uint8_t)(y & 0xFF), (uint8_t)(y >> 8) };
  g_inputAbsMouse->setValue(report, sizeof(report));
  g_inputAbsMouse->notify();
  if (buttons & 0x01) {
    g_heldChannel = 2;
    g_heldSinceMs = millis();
  } else if (g_heldChannel == 2) {
    g_heldChannel = 0;
  }
}

void releaseAllButtons() {
  // 两路都发一次全松开，彻底杜绝按键卡住
  sendRelReport(0x00, 0, 0, 0);
  sendAbsReport(0x00, g_absCurX, g_absCurY);
  g_heldChannel = 0;
}

void stopJob(bool sendAck) {
  bool wasActive = g_job.active || (g_heldChannel != 0);
  g_job.active = false;
  g_job.phase = PH_IDLE;
  releaseAllButtons();
  if (sendAck || wasActive) {
    notifyText("OK STOP");
  }
}

void startJob(uint64_t delayUs, uint32_t intervalMs, int32_t times, bool useAbs, uint16_t ax, uint16_t ay, bool moveEach) {
  stopJob(false);
  if (intervalMs < 30) intervalMs = 30;
  if (intervalMs > 600000) intervalMs = 600000;
  if (times > 1000000) times = 1000000;
  g_job.active = true;
  g_job.phase = PH_WAIT_START;
  g_job.useAbsPos = useAbs;
  g_job.dualMode = false;
  g_job.onSecond = false;
  g_job.stageAOnly = false;
  g_job.aOnlyLeft = 0;
  g_job.moveEach = moveEach;
  g_job.needMove = false;
  g_job.absX = (ax > ABS_MAX) ? ABS_MAX : ax;
  g_job.absY = (ay > ABS_MAX) ? ABS_MAX : ay;
  g_job.intervalMs = intervalMs;
  g_job.holdMs = (intervalMs / 3 < 28) ? ((intervalMs / 3 < 10) ? 10 : (intervalMs / 3)) : 28;
  g_job.remaining = (times <= 0) ? -1 : times;

  uint64_t nowUs = localNowUs();
  if (useAbs) {
    // 立即预先把光标绝对移动到目标位置（buttons=0），让光标在首次按下前就位
    sendAbsReport(0x00, g_job.absX, g_job.absY);
    // 首次按下至少留出 55ms 稳定时间；AT 定时延时大于 55ms 时严格按 delayUs 到点按下
    uint64_t firstDelayUs = (delayUs > 55000ULL) ? delayUs : 55000ULL;
    g_job.nextPressUs = nowUs + firstDelayUs;
  } else {
    g_job.nextPressUs = nowUs + delayUs;
  }
  g_job.nextActionUs = g_job.nextPressUs;

  g_lastIntervalMs = intervalMs;
  g_lastTimes = times;
}

void startDualJob(uint64_t delayUs, uint32_t intervalMs, int32_t rounds, uint16_t x1, uint16_t y1, uint16_t x2, uint16_t y2) {
  // 双坐标交替：先钳制 rounds 并用 int64 计算 2*rounds，防 int32 溢出变负数导致无限连点
  if (rounds < 0) rounds = 1;
  if (rounds > 1000000) rounds = 1000000;
  int32_t totalTaps = (rounds == 0) ? 0 : (int32_t)((int64_t)rounds * 2LL);
  startJob(delayUs, intervalMs, totalTaps, true, x1, y1, false);
  g_job.dualMode = true;
  g_job.onSecond = false;
  g_job.absX2 = (x2 > ABS_MAX) ? ABS_MAX : x2;
  g_job.absY2 = (y2 > ABS_MAX) ? ABS_MAX : y2;
  // 光标初始预定位到第 1 点（A）
  g_absCurX = (x1 > ABS_MAX) ? ABS_MAX : x1;
  g_absCurY = (y1 > ABS_MAX) ? ABS_MAX : y1;
}

void startABSeqJob(uint64_t delayUs, uint32_t intervalMs, int32_t aOnlyCount, int32_t abRounds, uint16_t x1, uint16_t y1, uint16_t x2, uint16_t y2) {
  // 阶段 1：只点 A，阶段 2：AB 交替；先钳制并用 int64 计算防溢出
  if (aOnlyCount < 0) aOnlyCount = 0;
  if (aOnlyCount > 1000000) aOnlyCount = 1000000;
  if (abRounds < 0) abRounds = 0;
  if (abRounds > 1000000) abRounds = 1000000;
  int32_t abTaps = (abRounds == 0) ? 0 : (int32_t)((int64_t)abRounds * 2LL);
  startJob(delayUs, intervalMs, abTaps, true, x1, y1, false);
  g_job.absX2 = (x2 > ABS_MAX) ? ABS_MAX : x2;
  g_job.absY2 = (y2 > ABS_MAX) ? ABS_MAX : y2;
  g_job.stageAOnly = (aOnlyCount > 0);
  g_job.aOnlyLeft = (aOnlyCount > 0) ? aOnlyCount : 0;
  g_job.dualMode = false;   // 第一阶段始终点 A 坐标
  g_job.onSecond = false;
  g_job.moveEach = true;    // 间隔 >=90ms 时每次点 A 前重新锁定 A 点
  if (!g_job.stageAOnly) {
    // 若 aOnlyCount=0 不经过前置 A 阶段，直接按普通 AB 交替开始（第一下点 A）
    g_job.dualMode = true;
    g_job.onSecond = false;
  }
}

// 简单安全的数值分割解析
static int splitTokens(const String& s, String* out, int maxTokens) {
  int count = 0;
  int i = 0, n = s.length();
  while (i < n) {
    while (i < n && (s[i] == ' ' || s[i] == '\t')) i++;
    if (i >= n) break;
    int start = i;
    while (i < n && s[i] != ' ' && s[i] != '\t') i++;
    if (count < maxTokens) out[count++] = s.substring(start, i);
  }
  return count;
}

void tapRelativeImmediate() {
  stopJob(false);
  sendRelReport(0x01, 0, 0, 0);
  delay(28);
  sendRelReport(0x00, 0, 0, 0);
}

void handleCommand(String cmd) {
  cmd.trim();
  if (cmd.length() == 0) return;
  cmd.toUpperCase();
  Serial.println("[CMD] " + cmd);

  String tk[12];
  int n = splitTokens(cmd, tk, 12);

  if (cmd == "PING") {
    notifyText("PONG HID-MOUSE READY");
  } else if (cmd == "CLEARBONDS") {
    // 清除本机保存的全部蓝牙配对密钥（解决 iPhone 忽略设备/全片刷机后密钥不匹配报 Peer removed pairing information）
    stopJob(false);
    releaseAllButtons();
    int cnt = NimBLEDevice::getNumBonds();
    bool ok = NimBLEDevice::deleteAllBonds();
    notifyText(ok ? ("OK CLEARBONDS cleared " + String(cnt) + " bonds, rebooting") : "ERR clear bonds failed");
    Serial.flush();
    delay(350); // 留出时间把 NUS 通知发给 App
    esp_restart(); // 重启后广播干净状态，NVS 已由协议栈清空
  } else if (cmd.startsWith("ABSEQ ")) {
    // ABSEQ <x1> <y1> <x2> <y2> <intervalMs> <aOnlyCount> <abRounds>
    long ax1=0, ay1=0, ax2=0, ay2=0, intervalMs=200, aOnlyCount=3, abRounds=0;
    if (sscanf(cmd.c_str(), "ABSEQ %ld %ld %ld %ld %ld %ld %ld", &ax1, &ay1, &ax2, &ay2, &intervalMs, &aOnlyCount, &abRounds) == 7) {
      if (abRounds < 0 || aOnlyCount < 0) { notifyText("ERR negative rounds"); return; }
      if (intervalMs < 80) intervalMs = 80;
      uint16_t x1 = (uint16_t)constrain(ax1, 0L, (long)ABS_MAX);
      uint16_t y1 = (uint16_t)constrain(ay1, 0L, (long)ABS_MAX);
      uint16_t x2 = (uint16_t)constrain(ax2, 0L, (long)ABS_MAX);
      uint16_t y2 = (uint16_t)constrain(ay2, 0L, (long)ABS_MAX);
      startABSeqJob(0, (uint32_t)intervalMs, (int32_t)aOnlyCount, (int32_t)abRounds, x1, y1, x2, y2);
      String ack = "OK ABSEQ aOnly=" + String(aOnlyCount) + " rounds=" + String(abRounds);
      notifyText(ack);
    } else {
      notifyText("ERR usage: ABSEQ x1 y1 x2 y2 intervalMs aOnlyCount abRounds");
    }
  } else if (cmd.startsWith("ATABSEQ ")) {
    if (n >= 9) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long aOnlyCount = atol(tk[3].c_str());
      long abRounds = atol(tk[4].c_str());
      if (!g_clockSynced) { notifyText("ERR clock not synced (send TIME first)"); return; }
      if (abRounds < 0 || aOnlyCount < 0) { notifyText("ERR negative rounds"); return; }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = 0;
      int tRc = checkTargetMs(targetMs, nowMs, &diffMs);
      if (tRc == 1) { notifyText("ERR invalid targetMs"); return; }
      if (tRc == 2) { notifyText("ERR target time already passed"); return; }
      if (tRc == 3) { notifyText("ERR target too far (max 7d)"); return; }
      if (intervalMs < 80) intervalMs = 80;
      uint16_t x1 = (uint16_t)constrain(atol(tk[5].c_str()), 0L, (long)ABS_MAX);
      uint16_t y1 = (uint16_t)constrain(atol(tk[6].c_str()), 0L, (long)ABS_MAX);
      uint16_t x2 = (uint16_t)constrain(atol(tk[7].c_str()), 0L, (long)ABS_MAX);
      uint16_t y2 = (uint16_t)constrain(atol(tk[8].c_str()), 0L, (long)ABS_MAX);
      startABSeqJob((uint64_t)diffMs * 1000ULL, (uint32_t)intervalMs, (int32_t)aOnlyCount, (int32_t)abRounds, x1, y1, x2, y2);
      String ack = "OK ATABSEQ in ";
      char dbuf[24]; snprintf(dbuf, sizeof(dbuf), "%lld", (long long)diffMs); ack += dbuf;
      ack += "ms aOnly=" + String(aOnlyCount) + " rounds=" + String(abRounds);
      notifyText(ack);
    } else {
      notifyText("ERR usage: ATABSEQ targetEpochMs intervalMs aOnlyCount abRounds x1 y1 x2 y2");
    }
  } else if (cmd.startsWith("DUAL ")) {
    // DUAL <x1> <y1> <x2> <y2> <intervalMs> <rounds>  (rounds=1 即顺序点 A 再点 B 一次；rounds=0 无限)
    long ax1=0, ay1=0, ax2=0, ay2=0, intervalMs=200, rounds=1;
    if (n >= 7 && sscanf(cmd.c_str(), "DUAL %ld %ld %ld %ld %ld %ld", &ax1, &ay1, &ax2, &ay2, &intervalMs, &rounds) == 6) {
      if (rounds < 0) { notifyText("ERR negative rounds"); return; }
      if (intervalMs < 80) intervalMs = 80; // 光标跨坐标跳跃至少需要一定就位时间
      uint16_t x1 = (uint16_t)constrain(ax1, 0L, (long)ABS_MAX);
      uint16_t y1 = (uint16_t)constrain(ay1, 0L, (long)ABS_MAX);
      uint16_t x2 = (uint16_t)constrain(ax2, 0L, (long)ABS_MAX);
      uint16_t y2 = (uint16_t)constrain(ay2, 0L, (long)ABS_MAX);
      startDualJob(0, (uint32_t)intervalMs, (int32_t)rounds, x1, y1, x2, y2);
      notifyText("OK DUAL started");
    } else {
      notifyText("ERR usage: DUAL x1 y1 x2 y2 intervalMs rounds");
    }
  } else if (cmd.startsWith("ATDUAL ")) {
    if (n >= 8) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long rounds = atol(tk[3].c_str());
      if (!g_clockSynced) { notifyText("ERR clock not synced (send TIME first)"); return; }
      if (rounds < 0) { notifyText("ERR negative rounds"); return; }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = 0;
      int tRc = checkTargetMs(targetMs, nowMs, &diffMs);
      if (tRc == 1) { notifyText("ERR invalid targetMs"); return; }
      if (tRc == 2) { notifyText("ERR target time already passed"); return; }
      if (tRc == 3) { notifyText("ERR target too far (max 7d)"); return; }
      if (intervalMs < 80) intervalMs = 80;
      uint16_t x1 = (uint16_t)constrain(atol(tk[4].c_str()), 0L, (long)ABS_MAX);
      uint16_t y1 = (uint16_t)constrain(atol(tk[5].c_str()), 0L, (long)ABS_MAX);
      uint16_t x2 = (uint16_t)constrain(atol(tk[6].c_str()), 0L, (long)ABS_MAX);
      uint16_t y2 = (uint16_t)constrain(atol(tk[7].c_str()), 0L, (long)ABS_MAX);
      startDualJob((uint64_t)diffMs * 1000ULL, (uint32_t)intervalMs, (int32_t)rounds, x1, y1, x2, y2);
      String ack = "OK ATDUAL in ";
      char dbuf[24]; snprintf(dbuf, sizeof(dbuf), "%lld", (long long)diffMs); ack += dbuf;
      ack += "ms rounds="; ack += String(rounds);
      notifyText(ack);
    } else {
      notifyText("ERR usage: ATDUAL targetEpochMs intervalMs rounds x1 y1 x2 y2");
    }
  } else if (cmd == "STOP") {
    stopJob(true);
  } else if (cmd == "TAP") {
    tapRelativeImmediate();
    notifyText("OK TAP");
  } else if (cmd.startsWith("MOVECLICK")) {
    long dx = 0, dy = 0;
    if (n >= 3 && sscanf(cmd.c_str(), "MOVECLICK %ld %ld", &dx, &dy) == 2) {
      stopJob(false);
      if (dx < -3000) dx = -3000; if (dx > 3000) dx = 3000;
      if (dy < -3000) dy = -3000; if (dy > 3000) dy = 3000;
      while (dx != 0 || dy != 0) {
        int sx = constrain(dx, -127L, 127L);
        int sy = constrain(dy, -127L, 127L);
        sendRelReport(0x00, (int8_t)sx, (int8_t)sy, 0);
        delay(6);
        dx -= sx;
        dy -= sy;
      }
      sendRelReport(0x00, 0, 0, 0);
      delay(35);
      sendRelReport(0x01, 0, 0, 0);
      delay(28);
      sendRelReport(0x00, 0, 0, 0);
      notifyText("OK MOVECLICK");
    } else {
      notifyText("ERR usage: MOVECLICK dx dy");
    }
  } else if (cmd.startsWith("MOVEAT")) {
    long ax = 0, ay = 0;
    if (n >= 3 && sscanf(cmd.c_str(), "MOVEAT %ld %ld", &ax, &ay) == 2) {
      stopJob(false);
      ax = constrain(ax, 0L, (long)ABS_MAX);
      ay = constrain(ay, 0L, (long)ABS_MAX);
      sendAbsReport(0x00, (uint16_t)ax, (uint16_t)ay);
      notifyText("OK MOVEAT");
    } else {
      notifyText("ERR usage: MOVEAT x y (0~32767)");
    }
  } else if (cmd.startsWith("FASTAT")) {
    long ax = 0, ay = 0, times = 1, intervalMs = 120;
    if (n >= 3 && sscanf(cmd.c_str(), "FASTAT %ld %ld", &ax, &ay) == 2) {
      if (n >= 4) times = atol(tk[3].c_str());
      if (n >= 5) intervalMs = atol(tk[4].c_str());
      times = constrain(times, 1L, 100000L); // 下限 1：0 或负数不会变无限连点
      ax = constrain(ax, 0L, (long)ABS_MAX);
      ay = constrain(ay, 0L, (long)ABS_MAX);
      startJob(0, (uint32_t)intervalMs, (int32_t)times, true, (uint16_t)ax, (uint16_t)ay, (times > 1));
      uint64_t tNow = localNowUs();
      g_job.nextPressUs = tNow + 10000ULL;
      g_job.nextActionUs = g_job.nextPressUs;
      notifyText("OK FASTAT");
    } else {
      notifyText("ERR usage: FASTAT x y [times] [intervalMs]");
    }
  } else if (cmd.startsWith("TAPAT")) {
    long ax = 0, ay = 0, times = 1, intervalMs = 120;
    if (n >= 3 && sscanf(cmd.c_str(), "TAPAT %ld %ld", &ax, &ay) == 2) {
      if (n >= 4) times = atol(tk[3].c_str());
      if (n >= 5) intervalMs = atol(tk[4].c_str());
      times = constrain(times, 1L, 100000L); // 下限 1：防 times=0/负数无限点击
      ax = constrain(ax, 0L, (long)ABS_MAX);
      ay = constrain(ay, 0L, (long)ABS_MAX);
      startJob(0, (uint32_t)intervalMs, (int32_t)times, true, (uint16_t)ax, (uint16_t)ay, (times > 1));
      notifyText("OK TAPAT");
    } else {
      notifyText("ERR usage: TAPAT x y [times] [intervalMs]");
    }
  } else if (cmd.startsWith("AUTOAT")) {
    long ax = 0, ay = 0, intervalMs = 100, times = 0;
    if (n >= 5 && sscanf(cmd.c_str(), "AUTOAT %ld %ld %ld %ld", &ax, &ay, &intervalMs, &times) == 4) {
      if (times < 0) { notifyText("ERR negative times"); return; }
      times = constrain(times, 0L, 100000L); // AUTOAT 明确支持 0=无限，但拒绝负数静默变无限
      ax = constrain(ax, 0L, (long)ABS_MAX);
      ay = constrain(ay, 0L, (long)ABS_MAX);
      startJob(0, (uint32_t)intervalMs, (int32_t)times, true, (uint16_t)ax, (uint16_t)ay, true);
      notifyText("OK AUTOAT");
    } else {
      notifyText("ERR usage: AUTOAT x y intervalMs times");
    }
  } else if (cmd.startsWith("MOVE ")) {
    int dx = 0, dy = 0;
    if (sscanf(cmd.c_str(), "MOVE %d %d", &dx, &dy) == 2) {
      // 安全加固：与 MOVECLICK 对齐钳制 ±3000，防超大位移阻塞蓝牙主机任务数小时
      if (dx > 3000) dx = 3000; if (dx < -3000) dx = -3000;
      if (dy > 3000) dy = 3000; if (dy < -3000) dy = -3000;
      stopJob(false);
      while (dx != 0 || dy != 0) {
        int stepX = constrain(dx, -127, 127);
        int stepY = constrain(dy, -127, 127);
        sendRelReport(0x00, (int8_t)stepX, (int8_t)stepY, 0);
        delay(8);
        dx -= stepX;
        dy -= stepY;
      }
      sendRelReport(0x00, 0, 0, 0);
      notifyText("OK MOVE");
    } else {
      notifyText("ERR usage: MOVE dx dy");
    }
  } else if (cmd.startsWith("AUTO ")) {
    long interval = 100, times = 0;
    if (sscanf(cmd.c_str(), "AUTO %ld %ld", &interval, &times) >= 1) {
      if (times < 0) { notifyText("ERR negative times"); return; }
      startJob(0, (uint32_t)interval, (int32_t)times, false, 0, 0, false);
      notifyText("OK AUTO started");
    } else {
      notifyText("ERR usage: AUTO intervalMs times");
    }
  } else if (cmd.startsWith("DELAY ")) {
    long delayMs = 0, interval = 100, times = 0;
    if (sscanf(cmd.c_str(), "DELAY %ld %ld %ld", &delayMs, &interval, &times) == 3) {
      times = constrain(times, 1L, 100000L); // DELAY 下限 1，不做无限连点
      if (delayMs > 600000) delayMs = 600000;
      uint64_t dUs = (delayMs > 0) ? ((uint64_t)delayMs * 1000ULL) : 0ULL;
      startJob(dUs, (uint32_t)interval, (int32_t)times, false, 0, 0, false);
      String ack = "OK DELAY ";
      ack += String(delayMs);
      ack += "ms -> ";
      ack += String(interval);
      ack += "ms x ";
      ack += String(times);
      notifyText(ack);
    } else {
      notifyText("ERR usage: DELAY delayMs intervalMs times");
    }
  } else if (cmd.startsWith("TIME ")) {
    if (n >= 2) {
      int64_t epochMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      if (epochMs > 1600000000000LL && epochMs < 4102444800000LL) {
        // 先停掉依赖旧时钟偏移的任务？不停止（指令本身应在对时后下发）
        g_clockOffsetUs = (epochMs * 1000LL) - (int64_t)localNowUs();
        g_clockSynced = true;
        g_lastClockSyncMs = millis();
        notifyText("OK TIME synced");
      } else {
        notifyText("ERR invalid epochMs");
      }
    } else {
      notifyText("ERR usage: TIME epochMs");
    }
  } else if (cmd == "NOW") {
    String s = "OK NOW ";
    char numBuf[24]; snprintf(numBuf, sizeof(numBuf), "%lld", (long long)(epochNowUs() / 1000LL)); s += numBuf;
    s += " ";
    s += (g_clockSynced ? "1" : "0");
    notifyText(s);
  } else if (cmd.startsWith("AT ")) {
    if (n >= 4) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long times = atol(tk[3].c_str());
      if (!g_clockSynced) {
        notifyText("ERR clock not synced (send TIME first)");
        return;
      }
      if (times < 0) { notifyText("ERR negative times"); return; }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = 0;
      int tRc = checkTargetMs(targetMs, nowMs, &diffMs);
      if (tRc == 1) { notifyText("ERR invalid targetMs"); return; }
      if (tRc == 2) { notifyText("ERR target time already passed"); return; }
      if (tRc == 3) { notifyText("ERR target too far (max 7d)"); return; }
      if (intervalMs < 30) intervalMs = 30;
      bool hasPos = false;
      uint16_t ax = 0, ay = 0;
      if (n >= 6) {
        long tx = atol(tk[4].c_str());
        long ty = atol(tk[5].c_str());
        ax = (uint16_t)constrain(tx, 0L, (long)ABS_MAX);
        ay = (uint16_t)constrain(ty, 0L, (long)ABS_MAX);
        hasPos = true;
      }
      startJob((uint64_t)diffMs * 1000ULL, (uint32_t)intervalMs, (int32_t)times, hasPos, ax, ay, false);
      String ack = "OK AT in ";
      char diffBuf[24]; snprintf(diffBuf, sizeof(diffBuf), "%lld", (long long)diffMs); ack += diffBuf;
      ack += "ms x ";
      ack += String(times);
      notifyText(ack);
    } else {
      notifyText("ERR usage: AT targetEpochMs intervalMs times [x y]");
    }
  } else {
    notifyText("ERR unknown cmd");
  }
}

void updateClickJob() {
  // 按键超时安全保护：任何按键按下超过 5 秒强制松开，防止丢包导致屏幕卡死
  if (g_heldChannel != 0 && (millis() - g_heldSinceMs > 5000)) {
    releaseAllButtons();
  }
  if (!g_job.active) return;
  uint64_t nowUs = localNowUs();

  switch (g_job.phase) {
    case PH_WAIT_START: {
      uint16_t tx = (g_job.dualMode && g_job.onSecond) ? g_job.absX2 : g_job.absX;
      uint16_t ty = (g_job.dualMode && g_job.onSecond) ? g_job.absY2 : g_job.absY;
      if (g_job.needMove) {
        // 预留 55ms 移动+就位窗口（A/B 坐标切换必须提前移动光标，到位后再按）
        uint64_t leadUs = g_job.dualMode ? 55000ULL : 50000ULL;
        uint64_t moveAtUs = (g_job.nextPressUs > leadUs) ? (g_job.nextPressUs - leadUs) : nowUs;
        if ((int64_t)(nowUs - moveAtUs) < 0) return;
        sendAbsReport(0x00, tx, ty);
        uint64_t remainToPressUs = (g_job.nextPressUs > nowUs) ? (g_job.nextPressUs - nowUs) : 0;
        g_job.phase = PH_ABS_SETTLE;
        g_job.nextActionUs = nowUs + remainToPressUs;
      } else {
        if ((int64_t)(nowUs - g_job.nextPressUs) < 0) return;
        if (g_job.useAbsPos) sendAbsReport(0x01, tx, ty);
        else sendRelReport(0x01, 0, 0, 0);
        g_job.phase = PH_RELEASE;
        g_job.nextActionUs = nowUs + (uint64_t)g_job.holdMs * 1000ULL;
      }
      break;
    }

    case PH_ABS_SETTLE: {
      uint16_t tx = (g_job.dualMode && g_job.onSecond) ? g_job.absX2 : g_job.absX;
      uint16_t ty = (g_job.dualMode && g_job.onSecond) ? g_job.absY2 : g_job.absY;
      if ((int64_t)(nowUs - g_job.nextActionUs) < 0) return;
      sendAbsReport(0x01, tx, ty);
      g_job.phase = PH_RELEASE;
      g_job.nextActionUs = nowUs + (uint64_t)g_job.holdMs * 1000ULL;
      break;
    }

    case PH_RELEASE: {
      uint16_t rx = (g_job.dualMode && g_job.onSecond) ? g_job.absX2 : g_job.absX;
      uint16_t ry = (g_job.dualMode && g_job.onSecond) ? g_job.absY2 : g_job.absY;
      if ((int64_t)(nowUs - g_job.nextActionUs) < 0) return;
      // 在原按下坐标松开按键（先松再切换下一点坐标标志）
      if (g_job.useAbsPos) sendAbsReport(0x00, rx, ry);
      else sendRelReport(0x00, 0, 0, 0);

      if (g_job.stageAOnly) {
        // 前置“只点 A”阶段（剩余次数记在 aOnlyLeft，不动 AB 阶段的 remaining）
        if (g_job.aOnlyLeft > 0) g_job.aOnlyLeft--;
        uint64_t intervalUs = (uint64_t)g_job.intervalMs * 1000ULL;
        g_job.nextPressUs += intervalUs;
        if (g_job.aOnlyLeft > 0) {
          // 继续只点 A
          g_job.dualMode = false;
          g_job.onSecond = false;
          g_job.needMove = (g_job.intervalMs >= 90);
        } else {
          // 前置 A 点完 -> 紧接着点 B，随后 A↔B 交替（total 次数仍用 remaining 计数）
          g_job.stageAOnly = false;
          g_job.dualMode = true;
          g_job.onSecond = true; // 下一次点 B
          g_job.needMove = true;
          if ((int64_t)(g_job.nextPressUs - nowUs) < 55000LL) {
            g_job.nextPressUs = nowUs + 55000ULL;
          }
        }
        if ((int64_t)(nowUs - g_job.nextPressUs) > 5000LL) {
          g_job.nextPressUs = nowUs + 2000ULL;
        }
        g_job.phase = PH_WAIT_START;
        g_job.nextActionUs = g_job.nextPressUs;
        break;
      }

      if (g_job.remaining > 0) {
        g_job.remaining--;
        if (g_job.remaining == 0) {
          g_job.active = false;
          g_job.phase = PH_IDLE;
          g_heldChannel = 0;
          notifyText("STATE IDLE finished");
          return;
        }
      }

      uint64_t intervalUs = (uint64_t)g_job.intervalMs * 1000ULL;
      g_job.nextPressUs += intervalUs;
      if (g_job.dualMode) {
        // 交替下一点，且每次切换坐标前都必须重新移动光标就位
        g_job.onSecond = !g_job.onSecond;
        g_job.needMove = true;
      } else {
        g_job.needMove = (g_job.useAbsPos && g_job.moveEach && g_job.intervalMs >= 90);
      }
      // 双点模式保证每次移动后至少留出 50ms 稳定时间
      uint64_t minNextGapUs = (g_job.dualMode && g_job.needMove) ? 55000ULL : 2000ULL;
      if ((int64_t)(g_job.nextPressUs - nowUs) < (int64_t)minNextGapUs) {
        g_job.nextPressUs = nowUs + minNextGapUs;
      }
      g_job.phase = PH_WAIT_START;
      g_job.nextActionUs = g_job.nextPressUs;
      break;
    }

    default:
      g_job.active = false;
      break;
  }
}

void handleBootButton() {
  bool state = digitalRead(BOOT_PIN);
  uint32_t now = millis();

  if (g_btnLastState == HIGH && state == LOW) {
    g_btnPressStart = now;
    g_btnLongFired = false;
    g_btnBondsFired = false;
  } else if (state == LOW && !g_btnBondsFired && (now - g_btnPressStart >= 5000)) {
    // 长按 BOOT 满 5 秒：清空全部蓝牙配对记录并重启（手机端请先忽略此设备）
    g_btnBondsFired = true;
    Serial.println("[BT] 长按 5 秒：清空全部配对密钥并重启");
    releaseAllButtons();
    NimBLEDevice::deleteAllBonds();
    delay(200);
    esp_restart();
  } else if (state == LOW && !g_btnLongFired && (now - g_btnPressStart >= 1500)) {
    g_btnLongFired = true;
    if (g_job.active) {
      stopJob(true);
    } else {
      startJob(0, g_lastIntervalMs, g_lastTimes, false, 0, 0, false);
      notifyText("OK AUTO (BOOT key)");
    }
  } else if (g_btnLastState == LOW && state == HIGH) {
    if (!g_btnLongFired && (now - g_btnPressStart < 1500)) {
      tapRelativeImmediate();
    }
  }
  g_btnLastState = state;
}

class ServerCallbacks : public NimBLEServerCallbacks {
  void onAuthenticationComplete(NimBLEConnInfo& connInfo) override {
    if (!connInfo.isEncrypted()) {
      Serial.println("[BT] 认证未完成加密，清理该设备残留配对记录");
      NimBLEDevice::deleteBond(connInfo.getAddress());
      return;
    }
    // 限制 bond 表最多 4 台且绝不删当前连接设备，防陌生人占满配对表挤掉手机
    int nb = NimBLEDevice::getNumBonds();
    if (nb > 4) {
      NimBLEAddress curId = connInfo.getIdAddress();
      NimBLEAddress curAddr = connInfo.getAddress();
      for (int i = nb - 1; i >= 0 && NimBLEDevice::getNumBonds() > 4; i--) {
        NimBLEAddress a = NimBLEDevice::getBondedAddress(i);
        if (a != curId && a != curAddr) {
          NimBLEDevice::deleteBond(a);
        }
      }
    }
    Serial.println("[BT] 加密配对认证成功（已限制配对表容量）");
  }

  void onConnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo) override {
    // 单机独占模式：同一时间只允许 1 台设备（如一台手机或一台 iPad）连接，先到先得。
    // 已有连接时第 2 台立即拒绝断开，防止两台手机/iPad 同时连接抢光标和互相 STOP。
    if (pServer->getConnectedCount() > 1) {
      Serial.println("[BLE] 已有设备独占连接中，拒绝第 2 台设备接入");
      pServer->disconnect(connInfo);
      return;
    }
    Serial.println("[BLE] 第 1 台设备已连接：立即停广播进入独占模式");
    NimBLEDevice::stopAdvertising();
  }

  void onDisconnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo, int reason) override {
    Serial.printf("[BLE] 断开连接，剩余连接数: %d\n", pServer->getConnectedCount());
    if (pServer->getConnectedCount() == 0) {
      stopJob(false);
      taskENTER_CRITICAL(&g_qMux);
      g_rxBuffer = "";
      g_qW = 0; g_qR = 0;
      taskEXIT_CRITICAL(&g_qMux);
      // 全部断开后才恢复广播，允许另一台设备自动接入
      NimBLEDevice::startAdvertising();
    }
  }
};

class RxCallbacks : public NimBLECharacteristicCallbacks {
  void onWrite(NimBLECharacteristic* pCharacteristic, NimBLEConnInfo& connInfo) override {
    // 免 PIN 的 Just Works 配对同样生成加密链路：兜底要求已加密且已绑定即可
    if (!connInfo.isEncrypted() || !connInfo.isBonded()) {
      return;
    }
    NimBLEAttValue val = pCharacteristic->getValue();
    if (val.length() == 0 || val.length() > 512) return;
    String text((const char*)val.data(), (unsigned int)val.length());

    // 只拆行入队，绝不在 NimBLE 回调里执行 handleCommand（CLEARBONDS/MOVE 不再卡死蓝牙任务）
    taskENTER_CRITICAL(&g_qMux);
    g_rxBuffer += text;
    g_lastRxByteMs = millis();

    int idx;
    while ((idx = g_rxBuffer.indexOf('\n')) != -1 || (idx = g_rxBuffer.indexOf('\r')) != -1) {
      String line = g_rxBuffer.substring(0, idx);
      g_rxBuffer = g_rxBuffer.substring(idx + 1);
      line.trim();
      if (line.length() > 0) {
        uint8_t nw = (uint8_t)((g_qW + 1) % 16);
        if (nw != g_qR) {
          g_cmdRing[g_qW] = line;
          g_qW = nw;
        }
      }
    }
    if (g_rxBuffer.length() > 200) {
      g_rxBuffer = "";
      g_lineTooLongFlag = true;
    }
    taskEXIT_CRITICAL(&g_qMux);
  }
};

// 从队列取一条指令（在 loop 中调用）
bool popNusCommand(String& outLine) {
  bool got = false;
  taskENTER_CRITICAL(&g_qMux);
  if (g_qR != g_qW) {
    outLine = g_cmdRing[g_qR];
    g_qR = (uint8_t)((g_qR + 1) % 16);
    got = true;
  }
  taskEXIT_CRITICAL(&g_qMux);
  return got;
}

// 公共目标时间校验：返回 0 成功，1 非法时间戳，2 已过期，3 超过最大 7 天（防 uint64 溢出）
int checkTargetMs(int64_t targetMs, int64_t nowMs, int64_t* outDiff) {
  if (targetMs < 1600000000000LL || targetMs > 4102444800000LL) return 1;
  int64_t d = targetMs - nowMs;
  if (d < -2000) return 2;
  if (d < 0) d = 0;
  if (d > 604800000LL) return 3;
  *outDiff = d;
  return 0;
}

void setup() {
  Serial.begin(115200);
  delay(200);
  pinMode(BOOT_PIN, INPUT_PULLUP);

  Serial.println("=== ESP32-C3 HID Clicker v2.6.7 启动（广播名溢出修复版+单机独占） ===");

  // 若镜像已被刷机脚本写入随机名则用随机名，否则回退默认名
  String baked = String(g_bakedBleName);
  if (baked.length() > 0) {
    NimBLEDevice::init(g_bakedBleName);
  } else {
    NimBLEDevice::init(DEVICE_NAME);
  }
  // 免 PIN 配对（Just Works 绑定 + SC 加密），不弹密码输入框，自动配对自动连接
  NimBLEDevice::setSecurityAuth(true, false, true);
  NimBLEDevice::setSecurityIOCap(BLE_HS_IO_NO_INPUT_OUTPUT);

  NimBLEServer* pServer = NimBLEDevice::createServer();
  pServer->setCallbacks(new ServerCallbacks(), true);

  NimBLEHIDDevice* hid = new NimBLEHIDDevice(pServer);
  hid->setHidInfo(0x00, 0x02);
  hid->setManufacturer("Espressif");
  hid->setPnp(0x02, 0xE502, 0xA111, 0x0200);
  hid->setBatteryLevel(100);
  hid->setReportMap(mouseReportMap, sizeof(mouseReportMap));
  g_inputMouse    = hid->getInputReport(1); // 相对鼠标：4 字节负载
  g_inputAbsMouse = hid->getInputReport(2); // 绝对鼠标：5 字节负载

  NimBLEService* nusService = pServer->createService(NUS_SERVICE_UUID);
  // NUS RX：要求加密链路（免 PIN 配对一次后即加密，无需 PIN 也无需 MITM）；TX：加密回执
  NimBLECharacteristic* nusRx = nusService->createCharacteristic(
      NUS_RX_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR | NIMBLE_PROPERTY::WRITE_ENC);
  nusRx->setCallbacks(new RxCallbacks());
  g_nusTx = nusService->createCharacteristic(NUS_TX_UUID, NIMBLE_PROPERTY::NOTIFY | NIMBLE_PROPERTY::READ_ENC);

  pServer->start();

  auto pAdv = NimBLEDevice::getAdvertising();
  // 广播分包修复（v2.6.7）：此前把 HID(4B)+NUS 128bit(19B)+外观(4B)+Flags(3B)+名字(12B)=42B 塞进 31B 主广播，
  // 导致 setName 因超长静默失败，广播里完全没有名字 -> iOS 显示为无名「配件」，App 扫描因读不到名字过滤丢弃！
  // 现在主包只放 Flags(3B)+HID(4B)+鼠标外观(4B)+完整名字(12B)=23B（稳定完整广播名）；
  // 128-bit NUS 服务 UUID(19B) 单独放进扫描响应包（不超过 31B）。
  pAdv->enableScanResponse(true);
  NimBLEAdvertisementData advData;
  advData.setFlags(BLE_HS_ADV_F_DISC_GEN | BLE_HS_ADV_F_BREDR_UNSUP);
  advData.addServiceUUID(hid->getHidService()->getUUID());
  advData.setAppearance(HID_MOUSE);
  advData.setName(g_bakedBleName);
  bool advSetOk = pAdv->setAdvertisementData(advData);

  NimBLEAdvertisementData scanData;
  scanData.addServiceUUID(nusService->getUUID());
  bool scanSetOk = pAdv->setScanResponseData(scanData);
  pAdv->start();

  g_rxBuffer.reserve(256);
  Serial.printf("广播已开启：固定蓝牙名 %s（主包 %uB ok=%d，扫描响应 %uB ok=%d）\n", g_bakedBleName, (unsigned)advData.getPayload().size(), advSetOk ? 1 : 0, (unsigned)scanData.getPayload().size(), scanSetOk ? 1 : 0);
  Serial.println("新功能指令：ABSEQ / ATABSEQ / DUAL / ATDUAL / TAPAT / TIME / NOW / AT / CLEARBONDS");
}

void loop() {
  updateClickJob();
  handleBootButton();

  // 非阻塞消费 NUS 队列：每次循环最多执行 1 条指令，保证定时点击状态机高频运行
  String nusCmd = "";
  if (popNusCommand(nusCmd)) {
    handleCommand(nusCmd);
  }

  // 处理无换行符外部工具残余缓冲（加锁保护）
  String timeoutLine = "";
  bool lineTooLong = false;
  taskENTER_CRITICAL(&g_qMux);
  if (g_lineTooLongFlag) { g_lineTooLongFlag = false; lineTooLong = true; }
  if (g_rxBuffer.length() > 0 && (millis() - g_lastRxByteMs > 150)) {
    timeoutLine = g_rxBuffer;
    g_rxBuffer = "";
    timeoutLine.trim();
  }
  taskEXIT_CRITICAL(&g_qMux);
  if (lineTooLong) notifyText("ERR line too long");
  if (timeoutLine.length() > 0) handleCommand(timeoutLine);

  while (Serial.available()) {
    char c = (char)Serial.read();
    if (c == '\n' || c == '\r') {
      if (g_serialLine.length() > 0) {
        handleCommand(g_serialLine);
        g_serialLine = "";
      }
    } else {
      g_serialLine += c;
      if (g_serialLine.length() > 150) g_serialLine = "";
    }
  }

  delay(1);
}
