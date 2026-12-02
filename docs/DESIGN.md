# DashCast 设计（v1）

不依赖 CarPlay 的 iOS 无线投屏。iPhone 用 ReplayKit 广播扩展抓屏 → VideoToolbox 硬编 H.264 →
本地回环推给主 App → 主 App 用 WebSocket 扇出给浏览器接收端（WebCodecs 解码 + PCM 音频播放）。
另有 Node 侧接收端工具（mDNS 发现 + 本机预览/状态面板），以及 CI 打的无签名 IPA。

## 组件

| 组件 | 目录 | 进程 | 职责 |
|---|---|---|---|
| 主 App | `App/` | App 进程 | 首页（开始/停止、状态、二维码、日志）、LAN HTTP+WS 服务器、回环中继服务、mDNS 广播、ReplayKit 拉起 |
| 广播扩展 | `BroadcastExtension/` | 独立扩展进程 | ReplayKit 采样（视频 + App 音频 + 麦克风）→ VideoToolbox H.264 → 回环 WS 推给主 App |
| 共享核心 | `Sources/DashCastCore/` | 两边 | 帧格式、WebSocket 分帧、H.264 参数集/AVCC、mDNS 记录、日志 |
| 浏览器接收端 | `App/Receiver/`（资源） | 浏览器 | WebCodecs 主路径 + MSE 兼容回退、PCM 音频、全屏、状态与重连 |
| Node 接收端 | `tools/receiver-node/` | Node ≥18 | mDNS 发现、本机静态页预览、CLI 列表/打开、状态面板（无原生依赖） |
| CI | `.github/workflows/` | GitHub | 无签名 IPA（app + appex 完整打包） |

## 数据流

```
ReplayKit (extension) --H.264 AVCC + PCM--> 127.0.0.1:8791 (RelayServer, app)
      --> WebSocket ws://<lan-ip>:8790/ws (LAN clients)
      --> Browser: WebCodecs VideoDecoder + AudioContext(48k mono PCM s16le)
```

- 扩展只做“采样 → 编码 → 回环推送”，不做扇出，避免 50 MB 扩展内存上限拖垮多客户端。
- 主 App 常驻（广播期间带 `RPBroadcast` 运行，可被系统挂起时由扩展继续编码；App 恢复后回环重连）。
- 浏览器页面由主 App 的 HTTP 服务器提供，接收端不依赖公网；Node 工具仅用于发现与本机预览。

## 关键约束（必须如实告知用户）

1. 只能投“屏幕画面 + App 音频/麦克风”，系统级音频（其它 App 的音乐）第三方无法采集。
2. 输入回传不可行：ReplayKit 只读屏幕，无法向源 iPhone 注入触摸；接收端为观看 + 画质控制。
3. 扩展与 App 均无法在锁屏后无限续航：广播期间由 ReplayKit 的后台通道保活，App 被挂起时画面仍由扩展推送（App 恢复后接管）。
4. iOS 15+（与主 App 部署目标一致），无 CarPlay/iAP2/MFi 依赖。

## 协议

见 `PROTOCOL.md`。两端必须逐字节一致；帧格式与消息用 `Sources/DashCastCore/Protocol.swift` 单一实现，测试在 `Tests/`。
