# 用 GitHub Actions 在云端 Mac 免费打包 IPA 详细教程（纯小白 / Windows 专用）

> 适用对象：没有 Mac 电脑、没有 Apple 付费开发者账号，只想把 `ESP32Clicker` 编译成一个能装进 iPhone 的 `.ipa` 文件的 Windows 用户。
> 全程免费，不需要在自己电脑上安装 Xcode 或 Git（网页拖拽上传即可）。

---

## 〇、开始前先看懂整体流程

```
你的 Windows 电脑                    GitHub 云端                      你的 iPhone
───────────────                    ─────────────                    ──────────
① 上传源码到仓库    ──►   ② 点 Run workflow 触发   ──►   ③ 下载并解压 IPA   ──►  ⑤ 签名/巨魔安装
                           GitHub 的 Mac 云主机自动
                           用 Xcode 编译出 IPA
```

**整个过程大约需要 10~15 分钟**，其中你动手点鼠标的时间不到 5 分钟，剩下的是云端 Mac 自动编译的时间（约 2~4 分钟）。

**开始前准备**：
1. 一个能正常打开 `github.com` 的网络环境（如果网页打不开或极慢，可尝试切换手机热点或网络加速器）。
2. 把之前给你的 `ESP32Clicker-IPA-Project.zip` **完整解压**到一个好找的位置，例如 `D:\ESP32Clicker`（路径尽量不要有中文和特殊符号）。
   解压后打开这个文件夹，你应该能看到 4 样东西：
   - `.github`（文件夹，可能是半透明隐藏的，点资源管理器顶部「查看 → 显示 → 隐藏的项目」就能看到它）
   - `firmware`（文件夹，里面是 ESP32 固件）
   - `ios`（文件夹，里面是 iPhone App 源码）
   - `README.md`（文档）

---

## 第一步：注册并验证 GitHub 账号（已有账号可跳过）

1. 浏览器打开 **https://github.com**，点右上角 **Sign up**。
2. 按提示依次输入：
   - **Email**：你的常用邮箱（建议 QQ/163/Gmail 等常用邮箱）。
   - **Password**：密码（至少 15 位或 8 位含数字字母，按页面提示来）。
   - **Username**：你的用户名（只能用英文小写字母、数字、横杠，例如 `koasz2026`）。**记住这个用户名，后面拼网址要用**。
3. 完成人机拼图验证，点 **Create account**。
4. 邮箱里会收到一封 GitHub 邮件，里面有一个 **8 位数字验证码**，填回网页完成注册。
5. **务必确认邮箱已验证**：登录后点右上角头像 → **Settings** → 左侧 **Emails**，确认你的邮箱显示 `Verified`。
   > 为什么重要？GitHub 官方规定：未完成邮箱验证的账号无法运行 GitHub Actions 自动任务。

---

## 第二步：新建一个空仓库（放代码的地方）

1. 登录 GitHub，打开新建仓库页面：**https://github.com/new**
   （或者点网页右上角 `+` 号 → **New repository**）。
2. 填写页面内容：
   - **Repository name（仓库名称）**：填 `ESP32Clicker`。
   - **Description（描述）**：留空。
   - **Public / Private 二选一（重要！省钱关键）**：
     - 强烈建议选 **`Public`（公开）**：GitHub 规定**公开仓库使用 GitHub Actions 完全免费，不限运行分钟数**，随便打包多少次都不要钱！源码里没有你的账号密码，公开没有任何风险。
     - 如果你非常介意代码公开选了 **`Private`（私有）**：免费账号每月私有仓库有 2000 分钟额度，但 **macOS 机器按 10 倍系数扣费**（编译 3 分钟扣 30 分钟额度），算下来一个月免费额度只能打包约 6~7 次，超了要付费。
   - 页面下方三个复选框 **（Add a README file / Add .gitignore / Choose a license）全部不要勾选**，保持纯净空仓库。
3. 点最下方绿色按钮 **Create repository**。
4. 创建成功后页面地址形如：`https://github.com/你的用户名/ESP32Clicker`。**把这个网址记下来**。

---

## 第三步：把项目源码上传到 GitHub（纯网页拖拽，不用装 Git）

### 推荐方法：网页直接拖拽上传（全程 2 分钟）

1. 在刚建好的空仓库网页中间区域，找到蓝色文字链接 **`uploading an existing file`**，点它。
   - 也可以直接在浏览器地址栏输入下面这个网址直达上传页（把用户名换成你自己的）：
     `https://github.com/你的用户名/ESP32Clicker/upload/main`
2. 打开 Windows 文件资源管理器，进入你刚才解压出来的项目文件夹（打开后能直接看到 `.github`、`ios` 等文件的那一层）。
3. **全选里面的 4 项内容**（`.github` 文件夹、`firmware` 文件夹、`ios` 文件夹、`README.md` 文件，按 `Ctrl + A` 全选即可），然后用鼠标**整体拖进网页的虚线方框里**（也可以点方框里的 `choose your files` 手动多选文件，但拖文件夹更不容易漏文件）。
   - ⚠️ **大坑警告**：不要只拖最外层的 `ESP32Clicker` 大文件夹进去！那样传上去会变成 `ESP32Clicker/ios/...` 多套一层目录，Actions 会因为找不到路径而报错。我们要的是**直接选中里面那 4 个东西**拖进去。
4. 把文件拖进去后，网页会自动上传这 9 个小文件（总共才几十 KB，几秒就传完），稍等片刻，直到下方文件列表不再转圈、能看到所有文件名列出来为止。
5. 拉到页面最下方 `Commit changes`（提交更改）区域：
   - 上面的标题输入框保持默认（`Upload files`）不用改。
   - 直接点击右下角绿色按钮 **Commit changes...**，如果弹出确认小窗口再点一次绿色 **Commit changes**。

### 备选方法：用 Git 命令上传（懂一点电脑操作的用户）

如果网页拖拽不顺手，可以在 Windows 安装 Git（https://git-scm.com/download/win，下载后一路 Next 安装）。装好后打开解压出来的项目文件夹，在资源管理器顶部地址栏输入 `cmd` 按回车，把下面命令里的 `你的用户名` 替换掉后逐行粘贴执行：

```bash
git init
git add .
git commit -m "Add ESP32Clicker source"
git branch -M main
git remote add origin https://github.com/你的用户名/ESP32Clicker.git
git push -u origin main
```

第一次执行 `git push` 时会弹出 GitHub 登录窗口，在浏览器弹窗里点 **Authorize GitCredentialManager** 授权即可自动完成上传。

### 上传完必查（花 20 秒确认，避免后面白等）

回到仓库主页（地址 `https://github.com/你的用户名/ESP32Clicker`）刷新一下，**必须直接看到**这 4 个条目在同一层级：
- 📁 `.github`
- 📁 `firmware`
- 📁 `ios`
- 📄 `README.md`

再点进 `.github` → `workflows`，确认里面有 **`build-ipa.yml`** 这个文件。
> 如果你看到仓库第一层只有一个 `ESP32Clicker` 文件夹，点进去才看到 `.github`，说明多套了一层！把仓库删掉重建（或删除该文件夹）后，按上面方法重新拖里面的 4 项上传即可。

---

## 第四步：手动运行 GitHub Actions 云端打包

> 为什么要手动点？我写的自动脚本同时支持「手动点按钮」和「后续修改 iOS 代码时自动触发」，但 GitHub 安全机制规定**第一次上传 Workflow 脚本的那次提交不会自动触发任务**，所以我们第一次手动点一下按钮，最稳妥。

1. 在仓库主页点顶部的 **`Actions`** 标签页。
2. 如果是第一次进入，可能会看到一个蓝色或黄色提示框，点绿色按钮 **I understand my workflows, go ahead and enable them**（启用工作流）。
3. 看页面**左侧栏（Workflows）**：找到并点击 **`Build iOS IPA (ESP32Clicker)`**。
   - 如果左侧暂时没有这个名称，刷新一下网页就有了（刚上传完有几秒缓存延迟）。
4. 点进 `Build iOS IPA (ESP32Clicker)` 后，看页面**右侧靠上的位置**（在 "This workflow has a workflow_dispatch event trigger." 提示下方），会有一个 **`Run workflow`** 按钮（带下拉小箭头 ▾）。
5. 点 **`Run workflow`**，会弹出一个小下拉框：
   - **Use workflow from**：保持 `Branch: main`（如果你的分支叫 master 就选 master）。
   - 点右侧绿色按钮 **`Run workflow`** 确认。
6. 等待 **3~10 秒**，刷新一下页面（或等它自动刷新），下方列表里就会出现一条新的任务记录（左侧是黄色转圈圆点，代表正在排队/编译中）。
7. 点这条刚出现的任务标题，再点中间列表里的 **`build-ipa`**，就能看到实时滚动的编译日志！你可以看到下面几个步骤依次打绿勾：
   - ✅ `检出代码`（拉取源码）
   - ✅ `检查 Xcode 环境`（启动云端 macOS 自带的 Xcode）
   - ✅ `编译未签名 iOS App（Release / iphoneos arm64）`（核心编译，耗时约 1~2 分钟）
   - ✅ `打包 Payload 生成未签名 IPA`（打成 .ipa 文件）
   - ✅ `上传 IPA 构建产物`
8. 整个流程大约 **2~4 分钟**。当页面顶部左侧的转圈变成 **绿色对勾 ✅**，显示 **Success** 时，说明 IPA 已经编译成功！

> 💡 **小技巧**：以后你想改代码重新打包，改完提交到 GitHub 后会自动触发编译（前提是提交里有 `ios/` 或 `.github/` 目录的变化）；随时也可以再来这个页面手动点一次 **`Run workflow`** 立即打包。

---

## 第五步：下载 IPA 并正确解压（这一步 90% 新手会搞错）

1. 在刚才显示绿色对勾的运行详情页面，把网页**拉到最底部**，找到 **`Artifacts`**（构建产物）区域。
2. 点击里面的 **`ESP32Clicker-IPA`** 下载文件。
3. 浏览器下载下来的是一个压缩包：**`ESP32Clicker-IPA.zip`**。
4. **关键注意**：这个 `ESP32Clicker-IPA.zip` 是 GitHub 自动帮我们套的一层外壳压缩包，**它本身不是 IPA，不能直接导入爱思助手或巨魔商店！**
5. 在 Windows 里右键这个 `ESP32Clicker-IPA.zip` → **全部解压缩(T)...** → 点「提取」。
6. 解压后得到的那个文件才是我们要的东西：**`ESP32Clicker-unsigned.ipa`**（`unsigned` 意思是「未签名」，接下来给手机装它时再签名）。

---

## 第六步：把 IPA 安装到 iPhone

拿到 `ESP32Clicker-unsigned.ipa` 后，根据你的手机情况二选一：

### A. 你的 iPhone 装了「巨魔商店」（TrollStore）
- 把 `ESP32Clicker-unsigned.ipa` 发到 iPhone（微信文件传输助手、AirDrop、邮件附件均可），在 iPhone 上打开它 → 分享/用其他应用打开 → 选 **TrollStore** → 点 **Install**。
- 无需签名，永久有效。

### B. 普通 iPhone（用 Windows 版「爱思助手」+ 你自己的 Apple ID 免费签名）
1. 电脑安装官方爱思助手（https://www.i4.cn），数据线连接 iPhone 并信任。
2. 爱思顶部点 **工具箱 → IPA签名** → **添加 IPA 文件**，选择 **`ESP32Clicker-unsigned.ipa`**（确认后缀是 `.ipa`）。
3. 左侧勾选这个 IPA，右侧勾选 **使用 Apple ID 签名**：
   - 填入 Apple ID 邮箱和密码。
   - **如果一直提示登录失败或密码错误（最常见坑）**：去苹果官网 https://appleid.apple.com 登录你的 Apple ID → 在「安全」区域找到 **App 专用密码** → 生成一个密码（形如 `abcd-efgh-ijkl-mnop` 的 16 位密码），**在爱思助手里填这个 App 专用密码**代替原密码，成功率 99%。
4. 点 **签名**，等进度条走完显示「签名成功」。
5. 点击 **打开已签名IPA位置** 找到生成的新 `.ipa` 文件，回到爱思首页 **我的设备 → 应用游戏 → 导入安装** 把它装进手机。
6. 装完后在 iPhone 上进入 **设置 → 通用 → VPN与设备管理（描述文件与设备管理）** → 点你的 Apple ID → 点 **信任**。
7. 打开桌面上的 `ESP32Clicker`（白底默认图标，因为没放自定义图标）→ 弹窗提示蓝牙权限时选择 **允许**。
8. 免费 Apple ID 签名的 App **7 天后到期**（到期只是打不开，重新在爱思上签一次装一次就能继续用，已保存的设置不丢）。也可以用 SideStore 在手机上自动续签。

---

## 常见问题与报错排查

| 现象 / 报错 | 原因与解决办法 |
| --- | --- |
| 左侧没有 `Build iOS IPA` 工作流，或报错 `Workflow not found` | 检查仓库里 `.github/workflows/build-ipa.yml` 是否存在；文件夹层级是否多套了一层 `ESP32Clicker`。改好后回到 Actions 页面刷新。 |
| 点了 Actions 提示需要先启用 / 按钮点不了 | 检查 GitHub 账号邮箱是否已在 Settings → Emails 里验证（Verified）。 |
| 运行后第一步 `xcodebuild` 报 `scheme not found` 或找不到路径 | 99% 是仓库目录多套了一层文件夹，正确路径应为 `ios/ESP32Clicker/ESP32Clicker.xcodeproj`（从仓库根目录算起）。 |
| 运行失败显示 `The operation was canceled` 或排队不动 | GitHub 免费 macOS 机器高峰期偶尔排队较久，过 5 分钟再看或重新点 `Run workflow` 即可。 |
| 编译报错（红色 Failed） | 点进红色失败的步骤展开日志，把最后 20 行红色 `error:` 开头的文字复制发给 AI 助手即可帮你定位修复。 |
| 下载的 `ESP32Clicker-IPA.zip` 导入爱思提示不是有效 IPA | 没有解压！先把下载的 zip 解压，取里面的 `ESP32Clicker-unsigned.ipa` 去爱思签名。 |
| 手机上 App 提示「不受信任的开发者」 | 去 设置 → 通用 → VPN与设备管理 里找到对应证书点信任。 |
| 打开 App 搜不到 `ESP32-Mouse` | 先确认 ESP32 已通电并在广播；先在 iPhone「设置 → 蓝牙」里配对连接一次 `ESP32-Mouse` 试试；再检查 App 的蓝牙权限是否已允许。 |
