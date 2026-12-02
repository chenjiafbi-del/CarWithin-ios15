import assert from "node:assert/strict";
import path from "node:path";
import test from "node:test";

import { collectServices, encodeQuery, parseMessage } from "../mdns.mjs";
import { mimeFor, resolveStatic } from "../dashcast.mjs";

test("encodeQuery 生成 PTR 查询报文", () => {
  const packet = encodeQuery("_dashcast._tcp.local");
  assert.equal(packet.readUInt16BE(0), 0, "id");
  assert.equal(packet.readUInt16BE(4), 1, "QDCOUNT");
  assert.equal(packet.readUInt16BE(6), 0, "ANCOUNT");
  assert.ok(packet.includes(Buffer.from("_dashcast")), "包含服务类型");
  assert.equal(packet.readUInt16BE(packet.length - 4), 12, "QTYPE 为 PTR");
  assert.equal(packet.readUInt16BE(packet.length - 2), 1, "QCLASS IN");
});

test("parseMessage 解析查询并得到空服务列表", () => {
  const parsed = parseMessage(encodeQuery("_dashcast._tcp.local"));
  assert.deepEqual(parsed.answers, []);
  assert.deepEqual(parsed.additionals, []);
  assert.deepEqual(collectServices([parsed]), []);
});

test("parseMessage 对残缺报文不抛异常", () => {
  const parsed = parseMessage(Buffer.from([0, 1, 2]));
  assert.deepEqual(parsed, { answers: [], additionals: [] });
});

test("mimeFor 覆盖接收页资源", () => {
  assert.equal(mimeFor("app.js"), "application/javascript; charset=utf-8");
  assert.equal(mimeFor("styles.css"), "text/css; charset=utf-8");
  assert.equal(mimeFor("index.html"), "text/html; charset=utf-8");
  assert.equal(mimeFor("a.unknown"), "application/octet-stream");
});

test("resolveStatic 解析资源并阻止目录穿越", () => {
  const root = path.join(path.sep, "tmp", "dashcast-root");
  const base = path.resolve(root);
  assert.equal(resolveStatic(root, "/app.js"), path.join(base, "app.js"));
  assert.equal(resolveStatic(root, "/"), path.join(base, "index.html"));
  // 穿越路径被 posix normalize 收敛回根目录内，绝不越界
  const escaped = resolveStatic(root, "/../etc/passwd");
  assert.equal(escaped, path.join(base, "etc", "passwd"));
  assert.ok(!path.relative(base, escaped).startsWith(".."));
  const encoded = resolveStatic(root, "/%2e%2e/secret");
  assert.equal(encoded, path.join(base, "secret"));
  assert.ok(!path.relative(base, encoded).startsWith(".."));
});