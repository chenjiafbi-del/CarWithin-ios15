# @dashcast/receiver

DashCast 的配套 Node 工具（零依赖，Node ≥ 20）。用途：

- `list`：在局域网里用 mDNS 找正在广播的 DashCast；
- `serve`：把 `App/Receiver/` 静态页起在电脑上，方便调试；
- `probe`：探测某个 DashCast 的 `/health` 与 `/ws` 是否可达。

## 用法

```bash
node dashcast.mjs list
node dashcast.mjs serve --root ../../App/Receiver --port 8790
node dashcast.mjs probe 192.168.1.23:8790
```

`serve` 会在启动时打印本机可访问的地址；`--root` 默认取仓库里的 `App/Receiver`。
拿到地址后手机开广播、电脑浏览器打开该地址即可（自签 HTTPS 场景请用 `--port` 换成 HTTP）。

## 导出

`dashcast.mjs` 导出 `mimeFor`/`resolveStatic`/`createStaticServer`/`main`；
`mdns.mjs` 导出 DNS 报文编解码与浏览（`browse`、`collectServices`、`encodeQuery`、`parseMessage`）。

## 测试

```bash
node --test test/
```