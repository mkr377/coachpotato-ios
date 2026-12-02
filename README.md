# Coachpotato iOS / iPadOS (Universal)

原生 SwiftUI 客户端（零第三方依赖），同时适配 **iPhone (iOS 18.1)** 和 **iPad (iPadOS 26.5)**。

## 已内置能力
- **20 条已验证片源**：内置 `爱看·采集` + 19 条 HTTP 采集源（与桌面端、安卓端一致）。
- **在线播放多线程加速**：内置 `127.0.0.1` 本地代理，6 并发向前预读 16 片、纯内存滑动缓存（最多 24 片），切集/退出立刻释放，绕开采集站单连接限速。
- **离线下载 + 边下边播 + 断点续传**：HLS 8 并发分片缓存 + AES-128 解密，2 集并行队列，下载中即可点「边下边播」，完成后自动合并为 `.ts` 且可在系统「文件」App 中查看。
- **原生手势播放器**：中间双击播放/暂停、水平拖动调进度、左侧上下拖亮度、右侧上下拖音量、倍速、选集、换线路、全屏切换。
- **空格兼容搜索 & 首集测速**：带/不带空格自动归一化合并检索，自动测速首集。
- **收藏 / 观看历史 / WebDAV 同步**。

## 云端免费打包 `.ipa`（不需要 Mac）
1. 在 GitHub 上新建一个仓库（公开或私有均可），把 `coachpotato-ios` 文件夹里的全部内容推送到仓库根目录（包含 `.github/workflows/build-ios.yml`）。
2. 打开仓库的 **Actions** 页面，运行 **Build Coachpotato iOS IPA**（push 后会自动触发，也可手动点 Run workflow）。
3. 约 2 分钟后，在构建结果的 **Artifacts** 里下载 `Coachpotato-iOS-Universal.zip`，解压得到 `Coachpotato-iOS-Universal.ipa`。

## 通过 SideStore 安装到 iPhone & iPad
1. 把 `Coachpotato-iOS-Universal.ipa` 发到手机 / iPad（微信文件传输助手 / AirDrop / iCloud 云盘）。
2. 打开 **SideStore** → 左上角 `+` → 选择 `Coachpotato-iOS-Universal.ipa` 即可自动签名安装。
3. **自动续签（完全免费）**：在 iOS「快捷指令 → 自动化」中新建一条定时触发（例如每 3 天连 Wi-Fi 时），依次添加：连接 StosVPN/本地回环 VPN → SideStore「Refresh All Apps」→ 断开 VPN。
