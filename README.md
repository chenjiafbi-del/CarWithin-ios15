# DashCast

把 iPhone / iPad 的画面投到**同一局域网内的任何浏览器**，不依赖 CarPlay、不需要越狱、不用装接收端 App。
接收端可以是车机仪表里内置的浏览器、平板、电视盒子或电脑：打开网页就能看。

```
iPhone (ReplayKit 广播扩展)
   │  H.264 视频 + 48 kHz PCM 音频
   ▼
DashCast.app  ←── 回环 WebSocket ──  Broadcast Extension (127.0.0.1:8791)
   │  局域网 WebSocket  +  静态接收页  (0.0.0.0:8790)
   ▼
浏览器（dashboard / 车机仪表 / 平板）：WebCodecs 硬解 + MSE 兜底 + WebAudio
```

## 为什么不用 CarPlay

CarPlay 需要 MFi 认证与苹果的私有会话链路，iOS 15 上本机回连（`0x4301` 之后的 7000 端口 TCP 连接）
根本不会发生——认证、识别、能力通告全部通过，但没有会话消费者。DashCast 走的是公开的
ReplayKit 广播扩展 + 标准 WebSocket/H.264，因此：

- iOS 15 也能用（本项目 CI 的部署下限即为 iOS 15.0）；
- 不需要 USB、不需要车机支持 CarPlay；
- 接收端只要有合法 HTTPS 页面即可，局域网内任意设备都能当屏幕。

## 能力与边界

| 能力 | 说明 |
| --- | --- |
| 屏幕画面 | ReplayKit 捕获整屏（含其他 App），H.264 硬件编码 |
| 锁屏 / 后台继续 | App 侧开启后台保活；扩展由系统托管。锁屏后**可能被系统停掉**，属 iOS 限制 |
| 音频 | 仅能采集系统播放声音在扩展内的混合输出与麦克风；第三方扩展拿不到其他 App 的音频轨道，故默认关闭，可在设置里开麦克风 |
| 编码参数 | 720p/1080p、30/60 FPS、码率 2–20 Mbps，可运行时切换 |
| 发现 | 局域网 mDNS `_dashcast._tcp`，也可直接输 `http://<IP>:8790/` |
| 多接收端 | 最多 8 个浏览器同时看，各自独立背压 |

## 构建

CI 直接产出未签名 IPA（`macos-15-intel` + `xcodebuild`）：

```bash
python3 tools/generate_project.py     # 由 App/ BroadcastExtension/ Sources/ 生成 DashCast.xcodeproj
open DashCast.xcodeproj               # 有开发者证书时直接 Run，需把 App Group 改成自己的
```

工程由脚本生成，**不要手改 `.xcodeproj`**：改完源码重新跑脚本即可。签名、App Group
（默认 `group.com.dashcast.app`）都在 `tools/generate_project.py` 与 `*/Info.plist`、`*.entitlements` 里。

- 免签 IPA 仅能在已越狱/自签环境安装；真机请用自签工具配合自己的 Team 重签，并同步修改 App Group。
- 扩展依赖 App Group 向 App 传设置；未签名重签时若 App Group 缺失，扩展会用默认参数继续工作。

## 使用

1. 手机与接收设备连同一 Wi-Fi。
2. 打开 DashCast，点 **开始投屏**，记下页面上的地址（或直接扫二维码）。
3. 在车机/平板浏览器打开该地址；HTTPS 证书为自签，浏览器需要点一次「继续访问」。
4. 下拉控制中心，长按「屏幕录制」→ 选 **DashCast** → 开始广播。

停止：App 内「停止投屏」，或在控制中心停止录屏。

## 目录

```
App/                 主 App：局域网服务器、发现、UI、局域网 mDNS
BroadcastExtension/  ReplayKit 扩展：采集 → 编码 → 回环 WebSocket
Sources/DashCastCore 双端共享：协议（15 字节帧头）、WebSocket、HTTP、DNSSD、设置
App/Receiver/        浏览器接收页（纯静态；app.js 由 tools/build-receiver.js 从 parts/ 合成）
tools/               工程生成脚本、接收页合成脚本、Node 接收端诊断工具
docs/                PROTOCOL.md 等
```

## 协议

见 `docs/PROTOCOL.md`；帧头固定 15 字节：

```
0        1      2       3                                15
+--------+------+-------+----------------------------------+
| 0xD1   | kind | flags | seq(BE32) pts(BE32) len(BE32)    |  payload…
+--------+------+-------+----------------------------------+
```

`flags&1` 关键帧、`flags&2` 内联 avcC、`flags&4` HEVC。kind：1 视频、2 音频、3 文本。

## 已知限制

- 需要 iOS 15 及以上；WebCodecs 在 iOS 16.4+ 的 Safari 上才可用，更旧的浏览器走 MSE 或失败提示。
- 自签 HTTPS 证书在部分车机浏览器上会被直接拒绝——此时改用局域网 HTTP 端口或把接收页放到自己的 HTTPS 站点。
- 屏幕旋转、分辨率变化会触发重新配置，接收端会短暂黑屏。