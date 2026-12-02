# DashCast 协议 v1

两段链路，同一套帧格式：

- **回环链路**（扩展 → 主 App）：`ws://127.0.0.1:8791/relay`，扩展为客户端。
- **LAN 链路**（主 App → 浏览器）：`ws://<ip>:8790/ws`，浏览器为客户端。

端口在 App 首页可改，扩展通过 App Group 共享的配置读取（`group.com.dashcast.config`，键 `relayPort`）。

## 1. WebSocket

- 文本帧：UTF-8 JSON，单条消息 ≤ 64 KiB。
- 二进制帧：媒体帧（见 §4），单帧 ≤ 8 MiB。
- 服务器每 5 s 发 text `{"type":"ping","t":<ms>}`；客户端必须 15 s 内回 `{"type":"pong","t":<回显>}`，否则断开。
- 浏览器端 `close(code, reason)`；服务端先发 Close(0x8) 再 cancel。

## 2. 握手（服务器 → 客户端，连接建立后立即发送）

```json
{"type":"hello","v":1,"name":"DashCast","screen":{"w":390,"h":844,"scale":3},"fps":60,
 "codec":["h264"],"audio":{"codec":"pcm-s16le","rate":48000,"channels":1},"features":["webrtc-stats","quality"]}
```

客户端回：

```json
{"type":"ready","codec":"h264","audio":true,"maxFrameBytes":4194304}
```

服务端随后回 `{"type":"status","level":"info","text":"等待首帧","code":"waiting"}`。

## 3. 控制消息（JSON）

服务器 → 客户端：

| type | 字段 | 说明 |
|---|---|---|
| `config` | `codec:"h264"`, `sps`, `pps`, `avcC`（均 base64） | 编码参数变化时发送，客户端据此 `VideoDecoder.configure` |
| `format` | `w`,`h`,`fps`,`codec`,`bitrate` | 画面参数变化（分辨率切换/旋转/质量档位） |
| `status` | `level`(`info`/`warn`/`error`), `text`, `code` | 状态与告警，`code`: `waiting`/`live`/`stalled`/`reconnecting`/`ended`/`error` |
| `end` | `reason` | 广播结束（扩展断开 / 用户停止） |
| `pong` | `t` | 回 ping |
| `stats` | `fps`,`kbps`,`rttMs`,`dropped` | 可选，1 Hz |

客户端 → 服务器：

| type | 字段 | 说明 |
|---|---|---|
| `ping` / `pong` | `t` | 心跳 |
| `keyframe` | — | 请求关键帧 |
| `quality` | `maxKbps`,`maxFps` | 建议编码档位（服务端可忽略但应回 `status`） |
| `error` | `text` | 客户端解码错误，服务端记日志并请求关键帧 |

## 4. 媒体帧（二进制）

固定 15 字节头，网络字节序：

```
0       1       2       3                                       15
+-------+-------+-------+---------------------------------------+
| 0xD1  | type  | flags | seq(BE32) pts(BE32) len(BE32)         |
+-------+-------+-------+---------------------------------------+
| payload ...                                                   |
```

- `type`: 1=video, 2=audio, 3=text(JSON，仅回环链路)。
- 偏移：`seq` 在第 3..7 字节，`pts` 在 7..11，`len` 在 11..15，payload 从第 15 字节开始。
- `flags`: bit0=关键帧，bit1=配置内联（payload 前 4 字节为 AVCC 长度，随后 SPS/PPS 见 §5），bit2=预留（1=HEVC）。
- `len`: payload 字节数，必须等于实际剩余长度，否则整帧丢弃并记日志。
- `seq`: 每类媒体独立自增，用于丢帧统计与重排检测（不重排，仅告警）。

### 视频 payload

AVCC：`[u32 len][NAL]...`，不含 4 字节起始码。关键帧首 NAL 必须是 IDR（5），且先发 `config`。

### 音频 payload

`pcm-s16le`，48 kHz 单声道，每帧 20 ms（1920 字节）。播放端用 AudioContext + 200 ms 抖动缓冲。

## 5. AVCC 记录（config 消息里的 `avcC`）

标准 avcC：`1, profile, compat, level, 0xFF, 0xE1, [len_hi,len_lo], SPS..., 1, [len_hi,len_lo], PPS...`。
`WebCodecs` 用 `description: avcC`；MSE 路径用 fMP4（`avc1` codec string + `avcC` box）。

## 6. mDNS

服务类型 `_dashcast._tcp`，实例名 `DashCast-<device name>`。TXT：`v=1`、`n=<显示名>`、`p=<ws 端口>`、`res=<w>x<h>`、`a=<audio 0|1>`。
Node 工具只解析 `v`/`p`/`n`；找不到时回退到手工 URL。

## 7. 错误与降级

- 扩展断开：服务端广播 `end` 后关闭客户端，UI 显示“投屏已结束”。
- 浏览器无 WebCodecs：页面自动切 MSE；两者都无则显示“浏览器不支持”，并给出 Node 预览入口。
- 解码卡顿：客户端 3 s 内未收到可解码帧 → 发 `keyframe`，并显示 `stalled`。
- 无音频权限/无音频流：`hello.audio` 为 null，页面静默不播音频。
