#!/usr/bin/env node
// DashCast receiver companion CLI (zero dependencies, Node >= 18).
import { fileURLToPath } from "node:url";
import path from "node:path";
import fs from "node:fs";
import http from "node:http";
import net from "node:net";
import { spawn } from "node:child_process";
import os from "node:os";
import { browse, formatService } from "./mdns.mjs";

const VERSION = "1.0.0";
const HERE = path.dirname(fileURLToPath(import.meta.url));
const DEFAULT_RECEIVER_DIR = path.resolve(HERE, "../../App/Receiver");

const MIME = new Map([
  [".html", "text/html; charset=utf-8"],
  [".js", "application/javascript; charset=utf-8"],
  [".mjs", "application/javascript; charset=utf-8"],
  [".css", "text/css; charset=utf-8"],
  [".json", "application/json; charset=utf-8"],
  [".png", "image/png"],
  [".jpg", "image/jpeg"],
  [".svg", "image/svg+xml"],
  [".ico", "image/x-icon"],
  [".woff2", "font/woff2"],
  [".wasm", "application/wasm"],
  [".txt", "text/plain; charset=utf-8"],
]);

export function mimeFor(file) {
  return MIME.get(path.extname(file).toLowerCase()) || "application/octet-stream";
}

/**
 * Resolve a URL path inside root, refusing traversal and absolute escapes.
 * Returns an absolute path or null.
 */
export function resolveStatic(root, urlPath) {
  let p = decodeURIComponent((urlPath || "/").split("?")[0]);
  if (p.endsWith("/")) p += "index.html";
  const abs = path.resolve(root, "." + path.posix.normalize("/" + p));
  const rel = path.relative(root, abs);
  if (rel.startsWith("..") || path.isAbsolute(rel)) return null;
  return abs;
}

export function createStaticServer({ root, port = 8800, host = "0.0.0.0", log = () => {} }) {
  const server = http.createServer((req, res) => {
    if (req.method !== "GET" && req.method !== "HEAD") {
      res.writeHead(405, { Allow: "GET, HEAD", "Content-Type": "text/plain; charset=utf-8" });
      res.end("method not allowed\n");
      return;
    }
    const abs = resolveStatic(root, req.url);
    if (!abs) {
      res.writeHead(403, { "Content-Type": "text/plain; charset=utf-8" });
      res.end("forbidden\n");
      return;
    }
    fs.stat(abs, (err, st) => {
      if (err || !st.isFile()) {
        res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
        res.end("not found\n");
        return;
      }
      res.writeHead(200, {
        "Content-Type": mimeFor(abs),
        "Content-Length": st.size,
        "Cache-Control": "no-store",
      });
      if (req.method === "HEAD") return res.end();
      const stream = fs.createReadStream(abs);
      stream.on("error", () => res.destroy());
      stream.pipe(res);
      log(`GET ${req.url} -> 200 ${st.size}B`);
    });
  });
  return {
    server,
    listen: () =>
      new Promise((resolve, reject) => {
        server.once("error", reject);
        server.listen(port, host, () => resolve(server.address()));
      }),
    close: () => new Promise((r) => server.close(() => r())),
  };
}

function lanAddresses() {
  const out = [];
  for (const [name, addrs] of Object.entries(os.networkInterfaces())) {
    for (const a of addrs || []) {
      if (a.family === "IPv4" && !a.internal) out.push({ name, address: a.address });
    }
  }
  return out;
}

function openBrowser(url) {
  const platform = process.platform;
  let cmd;
  let args;
  if (platform === "win32") {
    cmd = "cmd";
    args = ["/c", "start", "", url];
  } else if (platform === "darwin") {
    cmd = "open";
    args = [url];
  } else {
    cmd = "xdg-open";
    args = [url];
  }
  try {
    const child = spawn(cmd, args, { detached: true, stdio: "ignore" });
    child.unref();
    return true;
  } catch {
    return false;
  }
}

function probe(hostPort, timeoutMs = 3000) {
  return new Promise((resolve) => {
    const [host, portStr] = hostPort.split(":");
    const port = Number(portStr);
    if (!host || !Number.isFinite(port)) {
      resolve({ ok: false, error: "用法：probe <host:port>" });
      return;
    }
    const sock = net.connect({ host, port, timeout: timeoutMs });
    let buf = "";
    let done = false;
    const finish = (res) => {
      if (done) return;
      done = true;
      sock.destroy();
      resolve(res);
    };
    sock.setTimeout(timeoutMs);
    sock.on("connect", () => sock.write("GET / HTTP/1.1\r\nHost: " + host + "\r\nConnection: close\r\n\r\n"));
    sock.on("data", (d) => {
      buf += d.toString("utf8");
      if (buf.includes("\r\n\r\n") || buf.length > 8192) finish(parseHead(buf));
    });
    sock.on("timeout", () => finish({ ok: false, error: "连接超时" }));
    sock.on("error", (e) => finish({ ok: false, error: e.code || e.message }));
    sock.on("close", () => {
      if (!done) finish(parseHead(buf));
    });
  });
}

function parseHead(text) {
  const head = text.split("\r\n\r\n")[0];
  const lines = head.split("\r\n").filter(Boolean);
  if (!lines.length) return { ok: false, error: "无响应" };
  const status = lines[0];
  const headers = {};
  for (const line of lines.slice(1)) {
    const i = line.indexOf(":");
    if (i > 0) headers[line.slice(0, i).toLowerCase()] = line.slice(i + 1).trim();
  }
  const code = Number((status.split(" ")[1] || "0"));
  return { ok: code > 0 && code < 500, status, code, headers };
}

function pad(s, n) {
  s = String(s);
  // Count CJK chars as two columns for a stable table.
  let width = 0;
  for (const ch of s) width += ch.charCodeAt(0) > 0x2e80 ? 2 : 1;
  return s + " ".repeat(Math.max(0, n - width));
}

function printTable(rows) {
  const cols = [
    ["名称", 22],
    ["地址", 22],
    ["分辨率", 12],
    ["音频", 5],
  ];
  console.log(cols.map(([t, w]) => pad(t, w)).join(" "));
  for (const r of rows) {
    console.log([pad(r.name, 22), pad(r.address || r.host || "", 22), pad(r.res, 12), pad(r.audio, 5)].join(" "));
  }
}

async function cmdList(opts) {
  const found = await browse({ timeout: opts.timeout * 1000 });
  const rows = found.map(formatService).filter((s) => s.address);
  if (!rows.length) {
    console.log("未发现 DashCast 设备。");
    console.log("- 确认 iPhone 与电脑在同一 Wi-Fi，且 App 正在投屏（页面会广播 _dashcast._tcp）");
    console.log("- Windows 首次运行会弹防火墙授权，请允许 Node 接收 UDP 5353");
    console.log("- 也可直接打开设备上显示的 http://<ip>:8790/");
    return 0;
  }
  printTable(rows);
  return 0;
}

async function cmdOpen(opts) {
  const found = (await browse({ timeout: opts.timeout * 1000 })).map(formatService).filter((s) => s.address);
  if (!found.length) {
    console.error("未发现设备，可先用 `dashcast list` 排查，或手工打开 http://<ip>:8790/");
    return 1;
  }
  const pick = opts.name ? found.find((s) => s.name.includes(opts.name)) : found[0];
  if (!pick) {
    console.error("没有名称匹配的设备：" + opts.name);
    return 1;
  }
  console.log("打开 " + pick.url);
  if (!openBrowser(pick.url)) console.log("自动打开失败，请手工访问：" + pick.url);
  return 0;
}

async function cmdServe(opts) {
  const root = path.resolve(opts.dir);
  if (!fs.existsSync(path.join(root, "index.html"))) {
    console.error("目录里没有 index.html：" + root);
    return 1;
  }
  const srv = createStaticServer({ root, port: opts.port, log: (m) => opts.verbose && console.log(m) });
  const addr = await srv.listen();
  console.log(`接收端预览：http://127.0.0.1:${addr.port}/`);
  for (const iface of lanAddresses()) console.log(`  LAN: http://${iface.address}:${addr.port}/ (${iface.name})`);
  console.log("注意：这里只提供页面，真正的视频流由 iPhone 上的 DashCast 提供。");
  await new Promise(() => {});
}

async function cmdProbe(opts) {
  const res = await probe(opts.target);
  if (!res.ok) {
    console.error("探测失败：" + res.error);
    return 1;
  }
  console.log(res.status);
  for (const [k, v] of Object.entries(res.headers)) console.log(`  ${k}: ${v}`);
  return 0;
}

function help() {
  console.log(`DashCast 接收端工具 v${VERSION}

用法：
  dashcast list   [--timeout 3]                 发现局域网内的 DashCast 设备
  dashcast open   [--name <子串>] [--timeout 3]  发现并打开设备的接收页
  dashcast serve  [--port 8800] [--dir <目录>]   本机静态预览 App/Receiver 页面
  dashcast probe  <host:port>                    检查设备 HTTP 是否存活
  dashcast --help | --version

说明：页面本身由 iPhone 提供；serve 只用于没有设备时调试页面。`);
}

export async function main(argv) {
  const [cmd, ...rest] = argv;
  const opts = { timeout: 3, port: 8800, dir: DEFAULT_RECEIVER_DIR, verbose: false };
  for (let i = 0; i < rest.length; i++) {
    const a = rest[i];
    if (a === "--timeout") opts.timeout = Number(rest[++i]) || 3;
    else if (a === "--port") opts.port = Number(rest[++i]) || 8800;
    else if (a === "--dir") opts.dir = rest[++i];
    else if (a === "--name") opts.name = rest[++i];
    else if (a === "--verbose" || a === "-v") opts.verbose = true;
    else if (!opts.target) opts.target = a;
  }
  switch (cmd) {
    case "list":
      return cmdList(opts);
    case "open":
      return cmdOpen(opts);
    case "serve":
      return cmdServe(opts);
    case "probe":
      return cmdProbe(opts);
    case "--version":
    case "-v":
      console.log(VERSION);
      return 0;
    case undefined:
    case "--help":
    case "-h":
    case "help":
      help();
      return 0;
    default:
      console.error("未知命令：" + cmd);
      help();
      return 2;
  }
}

const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (isMain) {
  main(process.argv.slice(2)).then(
    (code) => process.exit(code),
    (err) => {
      console.error("失败：" + (err && err.message ? err.message : err));
      process.exit(1);
    },
  );
}