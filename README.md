# ESP32Clicker — ESP32-C3 模拟蓝牙鼠标 + iOS 自动点击助手

[![GitHub](https://img.shields.io/badge/GitHub-Koass%2FESP32Clicker-blue)](https://github.com/Koass/ESP32Clicker)

用 **ESP32-C3** 模拟蓝牙 HID 鼠标控制 iPhone 点击，**iOS App（含屏幕识别扩展）** 作为蓝牙遥控器下发指令。支持自定义时间定时、猫眼网络时间校准、先单A再实时找字、多触发词/多目标词组合、参数与文字分开保存/读取，以及刷固件时随机固定蓝牙名。

---

## 目录
- [一、工作原理与架构](#一工作原理与架构)
- [二、当前版本核心特性](#二当前版本核心特性)
- [三、iOS App 首页说明](#三ios-app-首页说明)
- [四、ESP32 固件指令与定时机制](#四esp32-固件指令与定时机制)
- [五、蓝牙名字：只在刷固件时随机、重启不变](#五蓝牙名字只在刷固件时随机重启不变)
- [六、固件刷写与分区说明](#六固件刷写与分区说明)
- [七、IPA 云端打包与自签安装](#七ipa-云端打包与自签安装)
- [八、项目目录结构](#八项目目录结构)
- [九、常见问题与注意事项](#九常见问题与注意事项)

---

## 一、工作原理与架构

```text
iPhone 屏幕画面 ──► ReplayKit 扩展（ScreenOCRExtension）
                     │  只做抓屏 + Vision OCR 文字识别（零蓝牙权限）
                     │  命中后通过本机回环 127.0.0.1:18766 把点击指令发给主 App
                     ▼
             iOS 主 App（ESP32Clicker）
               │  • 唯一 BLE 控制通道（CBCentralManager，只连 NUS 串口服务）
               │  • 静音循环播放 + audio / bluetooth-central 后台保活
               │  • 定时任务提前对时并预装给 ESP32
               ▼  蓝牙 NUS 写指令（RX Characteristic）
         ESP32-C3 固件（v2.6）
               │  • NimBLE HID Mouse：Report ID 1 相对鼠标 / Report ID 2 绝对坐标鼠标
               │  • NUS 控制通道（RX 收指令 / TX 发回执）
               │  • 本地微秒级定时状态机：AT 任务到点本地直接按下
               ▼
         iOS 系统蓝牙 HID 驱动（辅助触控鼠标点击）
```

关键设计原则：
1. **蓝牙通道唯一**：只有主 App 连接 BLE NUS 串口服务，扩展端绝不碰 CoreBluetooth（避免 iOS 扩展后台蓝牙限制与双通道冲突）。
2. **App 只订阅 NUS**：App 不 discover/subscribe `0x1812` HID 服务，HID 鼠标完全交给 iOS 系统接管，互不抢占。
3. **HID Report Map 修改需重配对**：固件包含相对/绝对两个 Report（ID 1 / ID 2），如改动过 Report Map，需在 iPhone「设置 → 蓝牙」中「忽略此设备」后重新配对。

---

## 二、当前版本核心特性

- **固件版本 v2.6**：
  - 蓝牙名在**刷固件那一刻随机生成并烘焙进固件镜像**，之后无论断电重启多少次名字都保持不变，直到下次重新刷固件才换新的随机名。
  - 支持相对/绝对移动、定坐标连点、双坐标交替（DUAL）、先 A 后 AB（ABSEQ）及其 ESP32 本地定时版本（ATDUAL / ATABSEQ / AT）。
  - 5 秒按键超时自动松开保护；`CLEARBONDS` 与板载 BOOT 键长按 5 秒清空配对。
- **iOS App 蓝牙全自动连接**：
  - 蓝牙就绪后自动连接已配对的鼠标 HID 设备；记住历史外设 UUID 自动回连；扫描时自动连接信号最强的鼠标候选设备（`Mouse-` / `ESP32` 名称）。
  - 意外断线自动重连；App 内没有任何改名功能，不改变板子名字。
- **网络时间校对（猫眼官方服务器）**：
  - 使用猫眼官方演出接口（`https://yanchu.maoyan.com/myshow/ajax/performances/rob/main` 等）返回的毫秒级 `serverTime`。
  - 一次采样 6 次，自动选取往返延迟（RTT）最低样本计算偏移并做回程延迟补偿；用 iPhone 单调时钟（`systemUptime`）做锚点，避免系统时间跳动影响倒计时。
  - 显示「校对成功！时间偏差：本机比猫眼慢/快 X ms…」或失败原因；偏移自动记忆，重开 App 沿用。
- **到点零延迟预装**：定时单A（或「先A后实时」的第一步单A）提前通过 `TIME` 对准猫眼时间、再通过 `AT` 指令预装进 ESP32 本地定时器。到点由板子自己按下，不经过手机 OCR、回环网络或临时蓝牙发送。
- **文字与参数独立保存 / 读取**：
  - 保存文字只保存触发词和目标词；保存参数只保存坐标、间隔、次数等数值参数。
  - 两者都有独立的「读取」按钮和历史方案列表（可随时读取某一条记录）。

---

## 三、iOS App 首页说明

App 只保留两个标签页：**首页**、**设备日志**。首页从上到下共 5 区：

### 1. 定时开始与时间校对（最上方）
- **时钟与倒计时**：显示当前时间（已校准时标注「猫眼校准」）和距目标剩余秒数，50ms 刷新。
- **目标时间输入**：时 / 分 / 秒 + 毫秒偏移；快捷按钮 `10秒后`、`30秒后`、`下一个整点倒计时`（勾选「点倒计时按钮后自动执行」时按下即开始）。
- **提前量 ms**：可填正数提前触发（支持 -5000 ~ 60000 ms）。
- **执行模式**（分段选择，定时开始和立即开始共用）：
  - `先A后实时`：到点先按设定次数/间隔点单A，点完自动进入实时找字（需开屏幕抓屏）。
  - `只点单A`：纯单A连点，直接走蓝牙发给 ESP32，**不需要开抓屏**。次数填 `0` 表示一直循环点直到按「停止」，填具体次数则点完自停。
  - `只实时找字`：跳过单A，到点直接实时识别找字（需开屏幕抓屏）。
- **按钮**：`定时开始`（按上方目标时刻）、`立即开始`、`停止`，以及 **`猫眼时间校对`** 按钮和偏差结果显示。

### 2. 连接与抓屏准备（自动连接）
- 鼠标蓝牙连接状态圆点与当前连接设备名（例如 `已连接：Mouse-FGUU`）、`自动连接 / 断开` 按钮。
- **蓝色抓屏按钮**：`RPSystemBroadcastPickerView`，点击开启系统屏幕直播给扩展做 OCR（纯单A模式无需开启）。
- **后台保活开关**：默认开启，循环播放静音音频并配合后台模式保持切到目标 App 后仍能点击。

### 3. 触发词与目标词（支持一次填多个）
- **一次可填多个词**：用英文逗号 `,`、中文逗号 `，`、顿号 `、`、分号、斜杠 `/` 或空格分隔；下方实时显示「已识别 N 个：…」确认拆分。
- **识别规则**：
  - 屏幕上出现**任意一个触发词** → 不点目标坐标（默认去点触发坐标做刷新；取消勾选下方开关则只等不点）。
  - **所有触发词都消失**，且识别到**任意一个目标词** → 点击目标词坐标。
  - 目标词框留空时：只要所有触发词消失就直接点目标坐标。
- **按钮与历史**：`保存文字`、`读取文字`；下方「已保存的文字组合」列表可逐条 `读取 / 复制 / 删除`。

### 4. 点击参数（每一行一个参数）
共 12 行，每行一个独立输入框：

| 行 | 参数名 | 默认值 | 说明 |
|---|---|---|---|
| 1 | 单A 坐标 X | 85 % | 单A点击横坐标百分比 |
| 2 | 单A 坐标 Y | 92 % | 单A点击纵坐标百分比 |
| 3 | 单A 点击间隔 | 120 ms | 单A相邻两次点击间隔 |
| 4 | 单A 次数(0无限) | 35 次 | 纯单A模式填 0 表示无限循环 |
| 5 | 触发词坐标 X | 50 % | 触发词命中时的刷新坐标 X |
| 6 | 触发词坐标 Y | **62 %** | 触发词命中时的刷新坐标 Y |
| 7 | 目标词坐标 X | 85 % | 目标词命中时点击的 X |
| 8 | 目标词坐标 Y | 92 % | 目标词命中时点击的 Y |
| 9 | 两次点击最小间隔 | 0 s | 实时找字任意两次点击的最小间隔（0 不限制） |
| 10 | 抓屏识别间隔 | 0.5 s | OCR 识别节流间隔（最小支持 0.2 s） |
| 11 | 每次命中单下间隔 | 200 ms | 一次命中连点时相邻两下的间隔 |
| 12 | 每次命中连点数 | 2 下 | 每次命中目标连续点击几下 |

- **保存/读取按钮**：`保存参数`、`读取参数`、`恢复默认`；下方「已保存的参数方案」列表支持单独「读取此方案」或删除。
- 同词冷却固定为 0 秒（同词不冷却）。

### 5. 停止与状态
- 红色大按钮 `停止全部`（同时停止 ESP32 任务、取消预装定时器、关闭实时点击）。
- 显示最近同步结果、**蓝牙回执**（例如预装成功的 `OK AT in ...`）、扩展识别状态与最近下发的蓝牙指令。

---

## 四、ESP32 固件指令与定时机制

所有指令通过 NUS RX 发送，以 `\n` 结尾：

| 指令 | 参数与说明 |
|---|---|
| `PING` | 测试链路，回复 `PONG HID-MOUSE READY` |
| `TAP` | 当前光标位置单击一次 |
| `MOVE dx dy` | 相对移动光标 |
| `MOVEAT x y` | 绝对移动到坐标（0~32767） |
| `TAPAT x y [times] [intervalMs]` | 绝对移动到坐标并点击（先预定位稳定再按） |
| `AUTO intervalMs times` | 当前位置循环连点，`times=0` 无限 |
| `AUTOAT x y intervalMs times` | 固定绝对坐标循环连点，每次锁定坐标，`times=0` 无限 |
| `DELAY delayMs intervalMs times` | 延时后当前位置连点 |
| `DUAL interval rounds x1 y1 x2 y2` | 双坐标交替点击 |
| `ATDUAL targetMs interval rounds x1 y1 x2 y2` | 到指定时刻开始双坐标交替点击 |
| `ABSEQ x1 y1 x2 y2 interval aOnly abRounds` | 先单独点 A `aOnly` 次，再 A→B 交替 |
| `ATABSEQ targetMs interval aOnly abRounds x1 y1 x2 y2` | 定时先 A 后 AB |
| `TIME epochMs` | 同步 Unix 毫秒时间到 ESP32 微秒时钟（`esp_timer_get_time()` 保持，零累积漂移） |
| `NOW` | 查询 ESP32 当前时钟与同步状态 |
| `AT targetMs interval times [x y]` | **ESP32 本地准点定时任务**：收到时立即预定位光标到 `(x,y)`，到目标毫秒本地微秒计时器直接按下（不经蓝牙延迟） |
| `STOP` | 停止当前连点/定时任务并松开按键 |
| `CLEARBONDS` | 清空 ESP32 端所有蓝牙配对密钥并重启（需手机「忽略此设备」后重配） |

板载 **BOOT 键**：短按单击；长按约 1.5 秒开关连点；长按 5 秒清空配对并重启。

### 为什么定时点击准
App 定时流程（剩余时间 > 1.8 秒时）：
1. 通过两段式 `TIME` 同步（含 RTT 单程延迟补偿）把 ESP32 时钟直接对齐到**猫眼校准后的时间轴**。
2. 下发 `AT targetMaoyanMs interval count xRaw yRaw` 预装任务到 ESP32。固件 `startJob` 立即把光标移到目标坐标并启动本地微秒计时状态机（`PH_WAIT_START` 严格等到 `nextPressUs` 按下）。
3. 若属「先A后实时」，扩展通过 `externalPreATiming` 获知单A已由 ESP32 接管，不重复发单A；倒计时与单A执行期间扩展**不跑 OCR**（省 CPU、不抢鼠标），单A结束后第一帧屏幕画面立即进入 OCR 实时识别。

---

## 五、蓝牙名字：只在刷固件时随机、重启不变

v2.6 固件里定义了固定 10 字符的占位符 `Mouse-S101`（数组长度 12，含结尾 NUL）。**刷机脚本在电脑上把这个占位符替换成新生成的 `Mouse-XXXX`（恰好 10 个 ASCII 字符），并重算镜像的 XOR 校验和与 SHA-256 哈希后再写入 `0x10000`**。

这样做的好处：
- 名字固化在程序代码/数据段里，**不依赖 ESP32 NVS、不依赖 RTC 内存**，所以断电重启永远不会变。
- 只有重新执行刷机才会生成新的随机名。
- 不会向 NVS 写入任何键值，不碰蓝牙配对密钥。

### 用脚本重刷并换一个新的固定随机名
仓库内 `tools/flash_random_name.py` 提供了自动化实现：

```bash
# 准备环境：pip install esptool
# 在同目录放好 esp32c3_hid_clicker_template.bin（即 v2.6 模板 app bin，内含 Mouse-S101 占位符）
python tools/flash_random_name.py COM3
```

脚本执行后会打印 `本次刷入的随机蓝牙名为：Mouse-XXXX`，之后板子重启也一直叫这个名字。

---

## 六、固件刷写与分区说明

### 当前分区表（4MB Flash，factory 模式，无 OTA 双分区）
| 分区 | 偏移 | 大小 | 用途 |
|---|---|---|---|
| `nvs` | `0x9000` | `0x5000` (20KB) | 蓝牙配对密钥等 |
| `factory` | `0x10000` | `0x200000` (2MB) | 主应用程序 |
| `spiffs` | `0x210000` | `0x1d0000` | 文件系统（预留） |
| `coredump` | `0x3e0000` | `0x10000` | 崩溃转储 |

> 重要：必须使用仓库 `firmware/prebuilt/bootloader.bin`（IDF v5.3.2 编译的 **4MB / DIO / 80MHz** bootloader）。Arduino 默认预编译 bootloader 常按 2MB Flash 配置，会导致 `factory@0x10000` 越界无法启动。

### 日常升级固件（保留蓝牙配对记录）
**只写 `0x10000` 应用区，绝不清 `0x9000` NVS**：

```bash
esptool --chip esp32c3 --port COM3 --baud 460800 \
  write-flash --flash-mode dio --flash-freq 80m --flash-size 4MB \
  0x10000 esp32c3_hid_clicker.ino.bin
```

如果是首次烧板子或整包刷机，使用合并包 `esp32c3_clicker_full_0x0.bin` 写到 `0x0`（整包刷写可能覆盖配对信息，手机需忽略旧设备后重新配对）。

### 云端编译固件
GitHub Actions 工作流 `.github/workflows/build-firmware.yml`：
- 环境：`ubuntu-latest` + `arduino-cli` + `esp32:esp32@3.1.3` + `NimBLE-Arduino@2.6.1`，`--fqbn esp32:esp32:esp32c3:CDCOnBoot=cdc`。
- 自动用 `firmware/prebuilt/` 下验证过的 bootloader 与分区表合并出 `0x0` 整包并上传 artifact `ESP32C3-Firmware-Bin`。

---

## 七、IPA 云端打包与自签安装

### GitHub Actions 云端打包（无需 Mac）
工作流 `.github/workflows/build-ipa.yml`（手动 `workflow_dispatch` 触发）：
- 矩阵并行 `macos-15-intel` 与 `macos-15`（任一个完成即可下载；另一个排队较久可忽略或取消）。
- 使用 `xcodebuild` 编译 `Release-iphoneos`、关闭代码签名，打包为未签名 `ESP32Clicker-unsigned.ipa`，同时包含主 App 与扩展 `.appex`。

### 自签安装步骤（推荐 Sideloadly）
1. 安装并打开 **Sideloadly**，连接 iPhone，拖入 `ESP32Clicker-unsigned.ipa`，填入自己的 Apple ID。
2. 确保同时签名内嵌扩展 `PlugIns/ScreenOCRExtension.appex`（默认随主包一起签）。
3. 安装后，到 iPhone **设置 → 通用 → VPN与设备管理** 里信任该证书。
4. iOS 16 及以上还需打开 **设置 → 隐私与安全性 → 开发者模式**。
5. 免费 Apple ID 签名有效期 **7 天**，到期前重新签一次覆盖安装即可（数据与保存的参数/文字会保留）。

### 首次使用准备
1. **开启辅助触控**：iPhone **设置 → 辅助功能 → 触控 → 辅助触控**，打开开关（HID 鼠标点击依赖它）。
2. **系统蓝牙配对鼠标**：在 iPhone **设置 → 蓝牙** 找到固件随机名（如 `Mouse-FGUU`）完成配对；若报 `Peer removed pairing information`，点「忽略此设备」后重开蓝牙重连，或长按板子 BOOT 键 5 秒清配对重配。
3. **防锁屏**：测试/挂机时将 iPhone「设置 → 显示与亮度 → 自动锁定」设为「永不」。
4. **开启抓屏**：若要使用「先A后实时」或「只实时找字」，先在 App 首页点蓝色抓屏按钮启动系统屏幕直播。

---

## 八、项目目录结构

```text
.
├── .github/workflows/
│   ├── build-firmware.yml            # ESP32-C3 固件云端编译
│   ├── build-ipa.yml                 # iOS IPA 云端编译
│   └── debug-bootloader.yml          # Bootloader 诊断工作流
├── firmware/
│   ├── esp32c3_hid_clicker/
│   │   └── esp32c3_hid_clicker.ino   # ESP32-C3 NimBLE HID 鼠标 + NUS 控制固件（v2.6）
│   └── prebuilt/
│       ├── bootloader.bin           # 验证过的 4MB DIO 80MHz bootloader
│       └── partitions.bin           # factory 分区表（factory@0x10000）
├── ios/ESP32Clicker/
│   ├── ESP32Clicker/
│   │   ├── ESP32ClickerApp.swift     # App 入口
│   │   ├── ContentView.swift         # 首页（5 区）与设备日志页
│   │   ├── BLEController.swift       # BLE NUS 控制器、队列发送、两段式对时与自动连接
│   │   ├── LiveOCRShared.swift       # 配置/状态模型、回环 HTTP 服务与客户端、参数/文字结构体
│   │   ├── LiveScreenOCRView.swift   # LiveOCRSyncHub（保活、同步、猫眼校时、ESP32 预装调度）
│   │   ├── Info.plist               # 主 App 权限与 audio / bluetooth-central 后台模式
│   │   └── Assets.xcassets/          # App 图标
│   ├── ScreenOCRExtension/
│   │   ├── SampleHandler.swift       # 抓屏 + Vision OCR + 触发词/目标词逻辑（零蓝牙）
│   │   └── Info.plist               # 扩展 Info.plist
│   └── ESP32Clicker.xcodeproj/       # Xcode 工程
└── tools/
    └── flash_random_name.py          # 刷固件时写入随机蓝牙名并重算校验/哈希的脚本
```

---

## 九、常见问题与注意事项

1. **鼠标能连上控制通道但点击不动屏幕**
   - 检查 iPhone「辅助触控」是否打开；检查系统蓝牙里是否已配对鼠标 HID（控制通道 NUS 与鼠标 HID 是两条逻辑通道）。
2. **实时找字到点不点或没反应**
   - 确认已点首页蓝色抓屏按钮开启系统屏幕直播，且状态区扩展心跳正常（`心跳` 在几秒内）。
   - 确认主 App 没有被彻底划掉后台（回环指令 `127.0.0.1:18766` 依赖主 App 存活），后台保活开关保持开启。
   - 「先A后实时」默认单A 35 次 × 120ms ≈ 4.2 秒，点完这 35 次 A 才进入实时找字；想更早进入实时找字可调小「单A次数」或「单A点击间隔」。
3. **配对报错 `Peer removed pairing information`**
   - 原因是手机或板子一方清过密钥而另一方还留着旧密钥。处理：iPhone 蓝牙忽略该设备 → 开关一次手机蓝牙 → 重新配对；或在 App 设备日志页点「重置蓝牙配对」/长按 BOOT 键 5 秒。
4. **升级固件后配对异常**
   - 只用 `0x10000` 单区升级通常保留配对；如果刷过整包（`0x0`）或改过 Report Map，请手机「忽略此设备」后重新配对。
5. **Cookie / 签名过期导致 GitHub 推送或打包失败**
   - `gh` 登录令牌过期可用 `gh auth refresh` 刷新，或配置有效 PAT（`repo`、`workflow` 权限）后重跑 Actions。
