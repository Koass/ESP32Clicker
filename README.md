# ESP32Clicker：ESP32-C3 模拟蓝牙鼠标 + iOS IPA 遥控器

## 一、这是什么

这是一个**合规、稳定**的「iPhone 屏幕自动点击 / 遥控点击」方案：

```
iPhone 上安装的 IPA（本工程）── 普通 BLE 串口指令(NUS) ──► ESP32-C3
                                                              │（自己模拟成蓝牙鼠标 HID 0x1812）
                                                              ▼
                                                     iOS 系统蓝牙栈 → 屏幕圆点光标点击
```

- **ESP32-C3** 模拟标准蓝牙鼠标（BLE HID over GATT），在 iPhone 的「设置 → 蓝牙」里配对后，**由 iOS 系统直接接管**当成真实鼠标使用，与 App 沙盒无关。
- **IPA（本工程）** 只做普通蓝牙中心设备（`CBCentralManager`）连接 ESP32 的自定义串口服务（NUS），给 ESP32 发文字指令（比如“5 秒后开始、每 100ms 点一次、无限循环”）。
- **连点循环和延时计时都在 ESP32 芯片内部跑**：App 发出指令后立刻切到游戏/抢票 App，哪怕 App 退到后台也不会中断点击。

> 为什么不直接用一个 iOS App 自己模拟鼠标？
> Apple DTS 工程师在 Apple 官方开发者论坛明确答复（帖子 858265）：**iOS 应用不被允许通过 `CBPeripheralManager` 发布 HOGP（HID）服务**，`0x2908`（Report Reference）也不在 `CBMutableDescriptor` 官方支持的描述符列表内。所以“ESP32 硬件当鼠标 + iOS App 只发指令”是唯一稳定且官方允许的做法。

---

## 二、为什么不能直接给你一个现成的 `.ipa` 文件？

`.ipa` 里的可执行程序是苹果 arm64 机器码，**必须使用 macOS 上的 Xcode + iOS SDK 编译**，并用苹果证书签名才能安装到非越狱 iPhone。在 Windows 电脑上无法原生编译出可安装的 IPA。

本工程已经把**完整 iOS Xcode 工程**（零第三方依赖，不用装 CocoaPods/XcodeGen）和 **GitHub Actions 云端自动打包脚本**全部写好。按下面任一方法即可免费拿到 `.ipa` 并装进手机。

---

## 三、获取 IPA 并安装到 iPhone（Windows 用户专属流程）

### 第 1 步：用 GitHub Actions 在云端 Mac 免费打包 IPA（无需买 Mac）

1. 注册/登录 [github.com](https://github.com)，新建一个仓库（Public 私有都可以，名字随便，如 `ESP32Clicker`）。
2. 把本压缩包解压后的**所有内容**上传到仓库根目录。
   - 上传后仓库根目录必须直接包含 `.github`、`ios` 和 `README.md`（注意不要多套一层 `ESP32Clicker` 文件夹！）。
   - 注意 `.github` 在 Windows 资源管理器里可能是半透明隐藏文件夹，上传时**千万别漏掉**（漏掉就不会有自动打包按钮）。
3. 进入仓库网页顶部的 **Actions** 标签页（首次使用若提示启用 Actions，点同意启用）。
4. 左侧选择工作流 **`Build iOS IPA (ESP32Clicker)`** → 右侧点击 **`Run workflow`** 下拉按钮 → 再点绿色 **`Run workflow`** 确认。
5. 等待约 **2~4 分钟**变绿勾后，点进这次运行记录，拉到页面最下方 **Artifacts**，下载 **`ESP32Clicker-IPA`**。
6. 下载得到一个 `ESP32Clicker-IPA.zip`，**先解压它**，里面才是真正的安装包：**`ESP32Clicker-unsigned.ipa`**（未签名 IPA）。

### 第 2 步：把 `ESP32Clicker-unsigned.ipa` 安装进 iPhone（三选一）

#### 方式 A：巨魔商店（TrollStore）用户 —— 最简单、永久有效
- 直接把 `ESP32Clicker-unsigned.ipa` 用微信/QQ/邮件/AirDrop 发到 iPhone，选择「用其他应用打开 → **TrollStore**」→ 点击 **Install** 即可。
- TrollStore 无视签名，**不需要 Apple ID、永不过期**。

#### 方式 B：普通 iPhone（未装巨魔）—— 用 Windows 上的「爱思助手」免费 Apple ID 签名
1. Windows 电脑下载安装官方 **爱思助手（i4.cn）**，用数据线连接 iPhone 并信任电脑。
2. 爱思助手顶部点 **工具箱 → IPA签名**。
3. 点 **添加 IPA 文件**，选中刚才解压出的 `ESP32Clicker-unsigned.ipa`。
4. 勾选左侧的 IPA，右侧勾选 **使用 Apple ID 签名**，填入你的 Apple ID 账号和密码（如开启双重认证，按提示输入验证码或专用密码），点击 **签名**。
5. 签名成功后，点 **「打开已签名 IPA 位置」** 找到签好名的 `.ipa` 文件。
6. 回到爱思助手首页 **我的设备 → 应用游戏 → 导入安装**，选中签好名的 IPA 安装到手机。
7. **装好后在 iPhone 上操作**：进入「设置 → 通用 → VPN与设备管理（描述文件与设备管理）」→ 点你的 Apple ID → **信任**。打开 App 时弹窗询问蓝牙权限点「允许」。
8. **有效期提醒**：免费 Apple ID 签名有效期为 **7 天**，到期 App 打不开时重新按上面步骤签一次装一次即可（数据会保留）；付费开发者账号（¥688/年）签名为 **1 年**。也可改用 **SideStore / AltStore** 安装此 IPA，它们支持连 Wi-Fi 自动续签 7 天证书。

#### 方式 C：有 Mac 电脑（或租云 Mac）—— Xcode 直装
1. 双击打开 `ios/ESP32Clicker/ESP32Clicker.xcodeproj`。
2. 选中项目根节点 → Target `ESP32Clicker` → **Signing & Capabilities** → 勾选 `Automatically manage signing` → `Team` 选择你自己的 Apple ID（个人免费 Team 即可）。
3. 用数据线连接 iPhone（iOS 16+ 需在「设置 → 隐私与安全性」开启**开发者模式**），顶部选中你的 iPhone，按 **▶︎ Run** 直接运行到手机上。
4. 若需要 IPA 文件分发：菜单 **Product → Archive → Distribute App → Custom → Development/Ad Hoc** 按向导导出。

---

## 四、ESP32-C3 固件烧录与蓝牙配对

### 1. 烧录固件
- ESP32-C3 开发板（推荐带 USB-C 直连原生 USB 的 ESP32-C3 SuperMini / DevKitM-1，20~35 元）。
- 安装 Arduino IDE 2.x，添加 ESP32 开发板支持包（`esp32 by Espressif`）。
- 在 Arduino IDE **库管理器**中搜索 **`NimBLE-Arduino`**，选择版本 **`2.6.1`** 安装（本固件按 2.6.1 的头文件接口编写）。
- 开发板选择：**`ESP32C3 Dev Module`**，如果插上不识别串口可按住 **BOOT** 键插线进入下载模式，或开启 Tools → USB CDC On Boot = Enabled。
- 固件源码已包含在 `firmware/esp32c3_hid_clicker/esp32c3_hid_clicker.ino`。直接用 Arduino IDE 打开该 `.ino` 文件（文件夹名 `esp32c3_hid_clicker` 与文件名一致，符合 Arduino 规范），编译上传即可。
- 也可通过 USB 串口（波特率 `115200`）直接输入 `TAP`、`AUTO 100 0`、`STOP` 测试鼠标功能；板载 **BOOT 键（GPIO9）** 短按单击、长按 1.5 秒开关连点。

### 2. iPhone 蓝牙鼠标配对（只需一次）
1. iPhone 进入「设置 → 蓝牙」，在下方找到 **`ESP32-Mouse`**，点击它并点 **「配对」**。
   - 如果之前连过又改了固件导致配对失败：点设备右侧 ⓘ → **忽略此设备**，然后重新配对。
2. 确认被控的是哪台 iPhone：
   - **被控的就是装 App 的这台 iPhone（单机模式）**：还需打开「设置 → 辅助功能 → 触控 → **辅助触控**」。屏幕出现圆形指针后即可点屏幕上的任何位置。建议到「触控 → 辅助触控 → 指针样式」把指针颜色调显眼，指针自动隐藏时间调大（看不见圆点时，用 App 里的方向键动一下就会重新出现）。
   - **被控的是另一台 iPhone / iPad（双机模式）**：鼠标配对在被控手机 B 上完成；控制端手机 A 只要装 IPA 并连上 ESP32 的 NUS 控制通道就能远程指挥它点手机 B（ESP32 支持多连接）。

### 3. IPA 与 ESP32 的通讯协议（自定义 NUS 串口服务）
App 和固件之间使用标准 Nordic UART Service：

| 角色 | UUID | 属性 |
| --- | --- | --- |
| NUS 服务 | `6E400001-B5A3-F393-E0A9-E50E24DCCA9E` | Service |
| RX（手机写入指令） | `6E400002-B5A3-F393-E0A9-E50E24DCCA9E` | Write / Write Without Response |
| TX（ESP32 回执通知） | `6E400003-B5A3-F393-E0A9-E50E24DCCA9E` | Notify |

App 发送的指令为 UTF-8 文本并以 `\n` 结尾：

| 指令 | 作用 |
| --- | --- |
| `PING` | 测试控制通道是否畅通，回复 `PONG ...` |
| `TAP` | 单击一次左键 |
| `MOVE dx dy` | 相对移动光标，例如 `MOVE 20 -10` |
| `AUTO 间隔ms 次数` | 立即开始连点，`次数` 为 `0` 表示无限循环，如 `AUTO 100 0` |
| `DELAY 延时ms 间隔ms 次数` | 延时后自动开始连点（计时在 ESP32 内部执行），如 `DELAY 5000 100 0` |
| `STOP` | 立即停止连点并松开鼠标按键 |

> 注意：App 代码里刻意**只连接 NUS 串口服务**，不会去读写鼠标的 `1812 / 2A4D` 特征，防止和 iOS 系统自己的鼠标驱动抢通道。如果你使用第三方串口 App（如 LightBlue）测试，也请注意这一点。

---

## 五、项目目录结构

```
ESP32Clicker/
├── README.md                                     # 本文档
├── .github/workflows/build-ipa.yml               # GitHub Actions 云端 Mac 自动打包 IPA 脚本
├── firmware/esp32c3_hid_clicker/
│   └── esp32c3_hid_clicker.ino                   # ESP32-C3 固件（NimBLE-Arduino 2.6.1，HID 鼠标 + NUS 指令）
└── ios/ESP32Clicker/
    ├── ESP32Clicker.xcodeproj/                   # 完整 Xcode 工程（已配好 Scheme，无需生成工具）
    │   ├── project.pbxproj
    │   └── xcshareddata/xcschemes/ESP32Clicker.xcscheme
    └── ESP32Clicker/
        ├── ESP32ClickerApp.swift                 # App 入口
        ├── BLEController.swift                   # CoreBluetooth 中心模式 + NUS 指令收发队列
        ├── ContentView.swift                     # 中文控制界面（连接、单击、方向微调、连点、日志）
        └── Info.plist                            # 蓝牙权限说明与后台蓝牙模式声明
```


---

## 附：ESP32-C3 真机刷机验证记录（重要避坑）

- 部分 ESP32-C3 开发板（如使用博雅 Boya `0x68` Flash 芯片的板子）搭配 Arduino ESP32 3.1.3 预编译 bootloader 时，即使分区表 MD5 正确、写入哈希校验通过，也会循环报错：
  `E (15) boot: No bootable app partitions in the partition table`
- 根因：预编译 bootloader 内部识别的 Flash 容量/分区边界与 `0x10000` 处应用分区大小不匹配（bootloader 默认日志级别不打印完整分区表 INFO 列表，掩盖了真实原因）。
- 解决方案（已在真机验证通过）：使用 ESP-IDF v5.3.2 显式配置 `CONFIG_ESPTOOLPY_FLASHSIZE_4MB=y`（DIO / 80MHz）重新编译干净 bootloader，配合单一 `factory` 分区表（`factory` 位于 `0x10000`，大小 `2MB`），应用固件 `.ino.bin` 编译参数用 `esp32:esp32:esp32c3:CDCOnBoot=cdc`（USB CDC 开启，方便串口测试）。
- 工作流 `.github/workflows/debug-bootloader.yml` 已改为直接生成上述干净可用的 4MB `bootloader`（artifact `bootloader-4mb-clean`）。合并后用 `esptool write-flash 0x0` 一次刷入即可。


---

## v2 新功能：自定义点击位置 + 同步时间点击

### 1. 自定义点击位置
- **绝对坐标模式（Report ID=2 绝对鼠标）**：以屏幕宽高百分比（0%~100%）表示目标点。支持「只移动光标到此」（方便观察圆形光标落点校准）、「在此位置单击」、`AUTOAT` 锁定坐标连点。
- **坐标收藏预设**：App 内可将常用按钮的 X/Y 比例保存为命名预设，一键载入或直接点击。
- **备用相对位移点击（`MOVECLICK dx dy`）**：兼容所有 iOS 版本，先用方向微调/目测位移量再移动点击。
- ⚠️ **升级此固件后必须在 iPhone「设置 → 蓝牙」中对 `ESP32-Mouse` 选择「忽略此设备」后重新配对**，否则 iOS 会沿用旧 Report Map 缓存导致坐标点击不响应（iOS 实测部分版本绝对坐标仅支持应用内点击，系统手势仍建议用相对鼠标/手动触控）。

### 2. 同步时间点击
- **两段式精确对时（`TIME` + RTT 补偿）**：App 先测 BLE 链路往返延迟 RTT，按单程延迟（RTT/2）补偿后把 iPhone 标准 Unix 时间下发给 ESP32。ESP32 使用 64 位 `esp_timer_get_time()` 微秒单调时钟维持偏移（零漂移），`NOW` 指令可随时校验时钟残差。
- **微秒级准点触发（`AT`）**：`AT <目标epochMs> <间隔ms> <次数> [x y]` 下发后由 ESP32 本地独立计时，App 退后台或锁屏不影响；每次按压时间戳按固定间隔步长累加，消除循环累积误差（实测定时 1500ms 触发误差约 1.5ms）。可附带绝对坐标让 ESP32 提前把光标就位到目标按钮上。
- App 界面提供毫秒级实时时钟显示、目标时分秒/毫秒微调、整点/下一整分快捷预设、「下发前重新对时」开关以及实时倒计时提示。

### 固件构建说明（v2）
- `.github/workflows/build-firmware.yml` 编译 `.ino`（`CDCOnBoot=cdc`）后，不再使用 Arduino 预编译 bootloader/OTA 分区表，而是固定合并 `firmware/prebuilt/` 下已验证的 4MB 干净 bootloader（`0x0`）与 factory 单分区表（`0x8000`），应用位于 `0x10000`，生成 `esp32c3_clicker_merged_0x0.bin` 单文件合并镜像。


---

## 新增：双坐标点击（v2.2）

支持两个屏幕位置 A、B 交替/顺序点击（A → B → A → B…），常用于“先点购买、再点确认/提交”这类两步联动或抢购场景。

### 固件指令
- `DUAL <x1> <y1> <x2> <y2> <intervalMs> <rounds>`：立即双坐标交替点击。坐标 `0~32767`（屏幕比例），间隔最小 `80ms`（留足光标跨点移动与稳定时间）；`rounds` 为轮数（1 轮 = A、B 各一下；`rounds=1` 即“按顺序先点 A 再点 B”；`rounds=0` 无限轮直到 `STOP`）。
- `ATDUAL <targetEpochMs> <intervalMs> <rounds> <x1> <y1> <x2> <y2>`：先 `TIME` 对时，指定 Unix 毫秒时间到点准点启动双坐标交替点击。
- 每次从 A 切到 B 时，状态机在精确按压时刻前 **55ms** 发送单独移动帧让光标就位，按下帧保持坐标，原坐标处松开后才切换下一点标志；计时使用 `esp_timer_get_time()` 固定步长推进，实测 3 轮共 6 下点击误差在 2ms 内。

### App 界面
- 「双坐标点击」分区支持手动输入 A/B 百分比、一键取「上方坐标」或「OCR 识别选中的文字」填入 A/B，「A↔B 交换」，以及「试试点 A / 试试点 B」。
- 执行模式支持「按顺序点一轮（先 A 后 B）」、设定轮数/无限轮交替连点、「延时 N 秒后启动」（ESP32 本地计时）以及按「同步时间」设定时刻准点启动（`ATDUAL`）。

### 刷机提示（保留配对记录）
日常升级固件只需重写应用分区 `0x10000`（`esptool write-flash 0x10000 esp32c3_hid_clicker.ino.bin`），**不要全片擦除或全量刷合并镜像**，避免覆盖 `0x9000` 的 NVS 配对密钥导致重新配对冲突。

