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
#include <Preferences.h>
#include "esp_partition.h"
#include "esp_flash.h"
#include <NimBLEDevice.h>
#include <NimBLEServer.h>
#include <NimBLEService.h>
#include <NimBLECharacteristic.h>
#include <NimBLEAttValue.h>
#include <NimBLEHIDDevice.h>

#define DEVICE_NAME   "ESP32-Mouse"
static String g_deviceName = String(DEVICE_NAME);
static bool g_randBootFlag = false;
#define NAME_CFG_MAGIC 0x4D4E3234UL
RTC_DATA_ATTR static uint32_t g_nameCfgMagic = 0;
RTC_DATA_ATTR static char g_rtcName[24] = {0};
RTC_DATA_ATTR static uint8_t g_rtcRandBoot = 0;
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
  // 双坐标交替：每轮 = A 点一下 + B 点一下，共 2*rounds 次点击；rounds<=0 为无限轮
  startJob(delayUs, intervalMs, (rounds <= 0) ? 0 : (rounds * 2), true, x1, y1, false);
  g_job.dualMode = true;
  g_job.onSecond = false;
  g_job.absX2 = (x2 > ABS_MAX) ? ABS_MAX : x2;
  g_job.absY2 = (y2 > ABS_MAX) ? ABS_MAX : y2;
  // 光标初始预定位到第 1 点（A）
  g_absCurX = (x1 > ABS_MAX) ? ABS_MAX : x1;
  g_absCurY = (y1 > ABS_MAX) ? ABS_MAX : y1;
}

void startABSeqJob(uint64_t delayUs, uint32_t intervalMs, int32_t aOnlyCount, int32_t abRounds, uint16_t x1, uint16_t y1, uint16_t x2, uint16_t y2) {
  // 阶段 1：只点 A（useAbsPos=true, dualMode=false），阶段 2：切到 AB 交替
  startJob(delayUs, intervalMs, (abRounds <= 0) ? 0 : (abRounds * 2), true, x1, y1, false);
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

// 生成随机蓝牙名：Mouse- 加 4 位随机字母数字（不含易混淆的 O/0/I/1）
String makeRandomMouseName() {
  const char* chars = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
  size_t n = strlen(chars);
  String out = "Mouse-";
  for (int i = 0; i < 4; i++) {
    out += chars[esp_random() % n];
  }
  return out;
}

// 名字配置存到闲置的 coredump 分区首扇区（完全不占用/不碰已接近满的 NVS，断电重启也保留）
struct NameFlashCfg {
  uint32_t magic;
  uint32_t crc;
  uint8_t randBoot;
  char name[19];
  uint8_t reserved[6];
};
#define NAME_FLASH_MAGIC 0x4D4E3246UL

static uint32_t nameCfgCrcBytes(const uint8_t* b, size_t startIdx, size_t totalLen) {
  uint32_t h = 2166136261u;
  for (size_t i = startIdx; i < totalLen; i++) {
    h ^= b[i];
    h *= 16777619u;
  }
  return h;
}

static bool readNameFlashRaw(uint8_t* out, size_t outSize) {
  const esp_partition_t* part = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_ANY, "spiffs");
  if (!part || outSize < sizeof(NameFlashCfg)) { Serial.println("[NAMECFG] part null or size err"); return false; }
  size_t off = part->size - 4096; // 使用 spiffs 末尾扇区，避开任何启动初始化
  NameFlashCfg c;
  memset(&c, 0, sizeof(c));
  esp_err_t rerr = esp_flash_read(esp_flash_default_chip, &c, 0x1F0000, sizeof(c));
  uint8_t rawbuf[8]; memset(rawbuf, 0, 8);
  esp_flash_read(esp_flash_default_chip, rawbuf, part->address + off, 8);
  Serial.printf("[NAMECFG] READ part=%p addr=0x%X size=0x%X off=0x%X phys=0x%X raw8=%02X%02X%02X%02X %02X%02X%02X%02X\n", part, (unsigned)part->address, (unsigned)part->size, (unsigned)off, (unsigned)(part->address + off), rawbuf[0],rawbuf[1],rawbuf[2],rawbuf[3],rawbuf[4],rawbuf[5],rawbuf[6],rawbuf[7]);
  if (rerr != ESP_OK) { Serial.printf("[NAMECFG] read err %d\n", (int)rerr); return false; }
  if (c.magic != NAME_FLASH_MAGIC) { Serial.printf("[NAMECFG] magic mismatch %08X size=%u\n", (unsigned)c.magic, (unsigned)sizeof(NameFlashCfg)); return false; }
  uint32_t want = nameCfgCrcBytes(reinterpret_cast<const uint8_t*>(&c), 8, sizeof(NameFlashCfg));
  if (c.crc != want) { Serial.printf("[NAMECFG] crc mismatch got %08X want %08X\n", (unsigned)c.crc, (unsigned)want); return false; }
  memcpy(out, &c, sizeof(c));
  return true;
}

static void writeNameFlashCfg(const String& name, bool randBoot) {
  const esp_partition_t* part = esp_partition_find_first(ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_ANY, "spiffs");
  if (!part) return;
  size_t off = part->size - 4096;
  NameFlashCfg c;
  memset(&c, 0, sizeof(c));
  c.magic = NAME_FLASH_MAGIC;
  c.randBoot = randBoot ? 1 : 0;
  strncpy(c.name, name.c_str(), sizeof(c.name) - 1);
  c.name[sizeof(c.name) - 1] = '\0';
  c.crc = nameCfgCrcBytes(reinterpret_cast<const uint8_t*>(&c), 8, sizeof(NameFlashCfg));
  uint32_t physCap = 0;
  esp_flash_get_physical_size(esp_flash_default_chip, &physCap);
  Serial.printf("[NAMECFG] chip physCap=0x%X size_field=0x%X\n", (unsigned)physCap, (unsigned)esp_flash_default_chip->chip_size);
  uint32_t testAddrs[3] = {0x1F0000, 0x280000, 0x380000};
  for (int ti = 0; ti < 3; ti++) {
    uint32_t ta = testAddrs[ti];
    esp_err_t e1 = esp_flash_erase_region(esp_flash_default_chip, ta, 4096);
    esp_err_t e2 = esp_flash_write(esp_flash_default_chip, &c, ta, sizeof(c));
    uint8_t chk[8] = {0};
    esp_err_t e3 = esp_flash_read(esp_flash_default_chip, chk, ta, 8);
    Serial.printf("[NAMECFG] ADDR 0x%X e=%d/%d/%d read=%02X %02X %02X %02X\n", (unsigned)ta, (int)e1, (int)e2, (int)e3, chk[0], chk[1], chk[2], chk[3]);
  }
  // 若 0x1F0000 可写可用，把正式配置也写到 0x1F0000
  esp_flash_erase_region(esp_flash_default_chip, 0x1F0000, 4096);
  esp_flash_write(esp_flash_default_chip, &c, 0x1F0000, sizeof(c));
}

// 应用并保存蓝牙名（广播名 UTF-8 长度限制在 18 字节内，确保 31 字节广播包不溢出，且不会截断半个汉字）
bool applyDeviceName(const String& rawName, bool persist, bool reply) {
  String clean = rawName;
  clean.trim();
  String filtered = "";
  for (size_t i = 0; i < clean.length(); i++) {
    uint8_t b = (uint8_t)clean[i];
    if (b >= 32 && b != '\n' && b != '\r') filtered += (char)b;
  }
  clean = filtered;

  int blen = clean.length();
  int cut = 0, i = 0;
  while (i < blen) {
    uint8_t b = (uint8_t)clean[i];
    int cb = 1;
    if ((b & 0x80) == 0) cb = 1;
    else if ((b & 0xE0) == 0xC0) cb = 2;
    else if ((b & 0xF0) == 0xE0) cb = 3;
    else if ((b & 0xF8) == 0xF0) cb = 4;
    if (cut + cb > 18) break;
    cut += cb;
    i += cb;
  }
  clean = clean.substring(0, cut);
  if (clean.length() == 0) {
    if (reply) notifyText("ERR empty name");
    return false;
  }

  g_deviceName = clean;
  strncpy(g_rtcName, g_deviceName.c_str(), sizeof(g_rtcName) - 1);
  g_rtcName[sizeof(g_rtcName) - 1] = '\0';
  g_nameCfgMagic = NAME_CFG_MAGIC;
  if (persist) {
    writeNameFlashCfg(g_deviceName, g_randBootFlag);
  }

  if (reply) notifyText("OK NAME " + g_deviceName);

  // 更新 GAP 设备名与广播名，不断开当前 NUS 连接
  NimBLEDevice::setDeviceName(g_deviceName.c_str());
  NimBLEAdvertising* pAdv = NimBLEDevice::getAdvertising();
  if (pAdv != nullptr) {
    bool wasAdv = pAdv->isAdvertising();
    pAdv->stop();
    pAdv->setName(g_deviceName.c_str());
    if (wasAdv) pAdv->start();
  }
  Serial.println("[BT] 蓝牙名已更新为: " + g_deviceName);
  return true;
}

void handleCommand(String rawLine) {
  rawLine.trim();
  if (rawLine.length() == 0) return;

  // 保留原始大小写处理名字相关指令
  if (rawLine.length() > 5 && rawLine.substring(0, 5).equalsIgnoreCase("NAME ")) {
    applyDeviceName(rawLine.substring(5), true, true);
    return;
  }
  if (rawLine.equalsIgnoreCase("RANDNAME")) {
    applyDeviceName(makeRandomMouseName(), true, true);
    return;
  }
  if (rawLine.length() >= 8 && rawLine.substring(0, 8).equalsIgnoreCase("RANDBOOT")) {
    String arg = rawLine.substring(8);
    arg.trim();
    bool on = (arg == "1" || arg.equalsIgnoreCase("ON") || arg.equalsIgnoreCase("true"));
    g_randBootFlag = on;
    g_rtcRandBoot = on ? 1 : 0;
    g_nameCfgMagic = NAME_CFG_MAGIC;
    writeNameFlashCfg(g_deviceName, g_randBootFlag);
    notifyText(String("OK RANDBOOT ") + (on ? "1" : "0"));
    return;
  }
  if (rawLine.equalsIgnoreCase("RESTART")) {
    notifyText("OK RESTART rebooting");
    Serial.flush();
    delay(200);
    esp_restart();
    return;
  }
  if (rawLine.equalsIgnoreCase("GETNAME")) {
    notifyText("OK NAME " + g_deviceName);
    notifyText(String("OK RANDBOOT ") + (g_randBootFlag ? "1" : "0"));
    NameFlashCfg fc;
    bool okf = readNameFlashRaw(reinterpret_cast<uint8_t*>(&fc), sizeof(fc));
    notifyText(String("OK FLASHCHK ") + (okf ? "OK " : "BAD ") + (okf ? String(fc.name) : String("none")));
    return;
  }

  String cmd = rawLine;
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
    // ATABSEQ <targetEpochMs> <intervalMs> <aOnlyCount> <abRounds> <x1> <y1> <x2> <y2>
    if (n >= 9) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long aOnlyCount = atol(tk[3].c_str());
      long abRounds = atol(tk[4].c_str());
      if (!g_clockSynced) { notifyText("ERR clock not synced (send TIME first)"); return; }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = targetMs - nowMs;
      if (diffMs < -2000) { notifyText("ERR target time already passed"); return; }
      if (diffMs < 0) diffMs = 0;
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
    // ATDUAL <targetEpochMs> <intervalMs> <rounds> <x1> <y1> <x2> <y2>
    if (n >= 8) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long rounds = atol(tk[3].c_str());
      if (!g_clockSynced) { notifyText("ERR clock not synced (send TIME first)"); return; }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = targetMs - nowMs;
      if (diffMs < -2000) { notifyText("ERR target time already passed"); return; }
      if (diffMs < 0) diffMs = 0;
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
  } else if (cmd.startsWith("TAPAT")) {
    long ax = 0, ay = 0, times = 1, intervalMs = 120;
    if (n >= 3 && sscanf(cmd.c_str(), "TAPAT %ld %ld", &ax, &ay) == 2) {
      if (n >= 4) times = atol(tk[3].c_str());
      if (n >= 5) intervalMs = atol(tk[4].c_str());
      ax = constrain(ax, 0L, (long)ABS_MAX);
      ay = constrain(ay, 0L, (long)ABS_MAX);
      // 1 次或多次点击都交给非阻塞状态机：先预定位 -> 稳定 55ms -> 按下 -> 松开
      startJob(0, (uint32_t)intervalMs, (int32_t)times, true, (uint16_t)ax, (uint16_t)ay, (times > 1));
      notifyText("OK TAPAT");
    } else {
      notifyText("ERR usage: TAPAT x y [times] [intervalMs]");
    }
  } else if (cmd.startsWith("AUTOAT")) {
    long ax = 0, ay = 0, intervalMs = 100, times = 0;
    if (n >= 5 && sscanf(cmd.c_str(), "AUTOAT %ld %ld %ld %ld", &ax, &ay, &intervalMs, &times) == 4) {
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
      startJob(0, (uint32_t)interval, (int32_t)times, false, 0, 0, false);
      notifyText("OK AUTO started");
    } else {
      notifyText("ERR usage: AUTO intervalMs times");
    }
  } else if (cmd.startsWith("DELAY ")) {
    long delayMs = 0, interval = 100, times = 0;
    if (sscanf(cmd.c_str(), "DELAY %ld %ld %ld", &delayMs, &interval, &times) == 3) {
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
    // AT <targetEpochMs> <intervalMs> <times> [absX absY]
    if (n >= 4) {
      int64_t targetMs = (int64_t)strtoll(tk[1].c_str(), nullptr, 10);
      long intervalMs = atol(tk[2].c_str());
      long times = atol(tk[3].c_str());
      if (!g_clockSynced) {
        notifyText("ERR clock not synced (send TIME first)");
        return;
      }
      int64_t nowMs = (int64_t)(epochNowUs() / 1000LL);
      int64_t diffMs = targetMs - nowMs;
      if (diffMs < -2000) {
        notifyText("ERR target time already passed");
        return;
      }
      if (diffMs < 0) diffMs = 0;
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
      // AT 连点开启后每次循环锁定绝对坐标（moveBeforeEach = true），短间隔下由首次提前就位保证首轮精度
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
    // 若配对/链路加密认证后仍未加密成功，说明双方密钥记录不一致：清掉这个设备的残留密钥，下次重连走干净配对
    if (!connInfo.isEncrypted()) {
      Serial.println("[BT] 认证未完成加密，自动清理该设备的残留配对记录");
      NimBLEDevice::deleteBond(connInfo.getAddress());
    } else {
      Serial.println("[BT] 配对/加密认证成功");
    }
  }

  void onConnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo) override {
    Serial.println("[BLE] 有设备连接");
    if (pServer->getConnectedCount() < 3) {
      NimBLEDevice::startAdvertising();
    }
  }

  void onDisconnect(NimBLEServer* pServer, NimBLEConnInfo& connInfo, int reason) override {
    Serial.printf("[BLE] 断开连接，剩余连接数: %d\n", pServer->getConnectedCount());
    if (pServer->getConnectedCount() == 0) {
      stopJob(false);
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
    g_lastRxByteMs = millis();

    int idx;
    while ((idx = g_rxBuffer.indexOf('\n')) != -1 || (idx = g_rxBuffer.indexOf('\r')) != -1) {
      String line = g_rxBuffer.substring(0, idx);
      g_rxBuffer = g_rxBuffer.substring(idx + 1);
      line.trim();
      if (line.length() > 0) handleCommand(line);
    }
    if (g_rxBuffer.length() > 200) {
      g_rxBuffer = "";
    }
  }
};

void setup() {
  Serial.begin(115200);
  delay(200);
  pinMode(BOOT_PIN, INPUT_PULLUP);

  Serial.println("=== ESP32-C3 HID Clicker v2.4 启动（支持随机蓝牙名） ===");

  {
    String savedName = "";
    bool randBoot = false;
    NameFlashCfg fc;
    if (readNameFlashRaw(reinterpret_cast<uint8_t*>(&fc), sizeof(fc))) {
      randBoot = (fc.randBoot != 0);
      savedName = String(fc.name);
    } else {
      Preferences prefs;
      if (prefs.begin("btname", true)) {
        randBoot = prefs.getBool("randBoot", false);
        savedName = prefs.getString("custom", "");
        prefs.end();
      }
    }
    g_randBootFlag = randBoot;
    if (randBoot) {
      g_deviceName = makeRandomMouseName();
    } else if (savedName.length() > 0 && savedName.length() <= 18) {
      g_deviceName = savedName;
    } else {
      g_deviceName = String(DEVICE_NAME);
    }
    Serial.printf("[NAMECFG] loaded randBoot=%d name=%s\n", randBoot ? 1 : 0, g_deviceName.c_str());
    writeNameFlashCfg(g_deviceName, g_randBootFlag);
  }

  NimBLEDevice::init(g_deviceName.c_str());
  NimBLEDevice::setSecurityAuth(true, false, true);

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
  NimBLECharacteristic* nusRx = nusService->createCharacteristic(
      NUS_RX_UUID, NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR);
  nusRx->setCallbacks(new RxCallbacks());
  g_nusTx = nusService->createCharacteristic(NUS_TX_UUID, NIMBLE_PROPERTY::NOTIFY);

  pServer->start();

  auto pAdv = NimBLEDevice::getAdvertising();
  pAdv->addServiceUUID(hid->getHidService()->getUUID());
  pAdv->setAppearance(HID_MOUSE);
  pAdv->setName(g_deviceName.c_str());
  pAdv->start();

  Serial.println("广播已开启：设备名 " + g_deviceName);
  Serial.println("新功能指令：ABSEQ / ATABSEQ / DUAL / ATDUAL / TAPAT / TIME / NOW / AT / CLEARBONDS");
}

void loop() {
  updateClickJob();
  handleBootButton();

  // 兼容不带换行符的外部调试工具（如 nRF Connect）：字节停止到达 150ms 后把残余缓冲作为一条指令处理
  if (g_rxBuffer.length() > 0 && (millis() - g_lastRxByteMs > 150)) {
    String line = g_rxBuffer;
    g_rxBuffer = "";
    line.trim();
    if (line.length() > 0) handleCommand(line);
  }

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

  delay(1); // 1ms 轮询粒度，配合 64 位微秒时间戳保证准点触发误差在毫秒级内
}
