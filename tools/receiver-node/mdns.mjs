// Pure-node mDNS (DNS-SD) browse for DashCast. No dependencies, no native code.
// Parses PTR/SRV/TXT/A/AAAA from 224.0.0.251:5353 responses.

import dgram from "node:dgram";

export const MDNS_ADDR = "224.0.0.251";
export const MDNS_PORT = 5353;
export const SERVICE = "_dashcast._tcp.local";

const TYPE_PTR = 12;
const TYPE_TXT = 16;
const TYPE_SRV = 33;
const TYPE_A = 1;
const TYPE_AAAA = 28;

function encodeName(name) {
  const parts = name.split(".").filter(Boolean);
  const chunks = [];
  for (const p of parts) {
    const b = Buffer.from(p, "utf8");
    chunks.push(Buffer.from([b.length]), b);
  }
  chunks.push(Buffer.from([0]));
  return Buffer.concat(chunks);
}

/** RFC 1035 question for a name, type 12 (PTR), class IN. */
export function encodeQuery(name, type = TYPE_PTR) {
  const header = Buffer.alloc(12);
  header.writeUInt16BE(0, 0); // id
  header.writeUInt16BE(0, 2); // flags: standard query
  header.writeUInt16BE(1, 4); // qdcount
  const q = Buffer.alloc(4);
  q.writeUInt16BE(type, 0);
  q.writeUInt16BE(1, 2); // class IN
  return Buffer.concat([header, encodeName(name), q]);
}

function readName(buf, offset) {
  const labels = [];
  let off = offset;
  let guard = 0;
  let jumped = false;
  let end = offset;
  while (off < buf.length) {
    if (++guard > 64) break;
    const len = buf[off];
    if (len === 0) {
      if (!jumped) end = off + 1;
      break;
    }
    if ((len & 0xc0) === 0xc0) {
      const ptr = ((len & 0x3f) << 8) | buf[off + 1];
      if (!jumped) end = off + 2;
      jumped = true;
      off = ptr;
      continue;
    }
    labels.push(buf.subarray(off + 1, off + 1 + len).toString("utf8"));
    off += 1 + len;
    if (!jumped) end = off;
  }
  return { name: labels.join("."), next: end };
}

/** Parse a DNS message into resource records. Never throws on malformed input. */
export function parseMessage(buf) {
  const out = { answers: [], additionals: [] };
  if (!Buffer.isBuffer(buf) || buf.length < 12) return out;
  const qd = buf.readUInt16BE(4);
  const an = buf.readUInt16BE(6);
  const ar = buf.readUInt16BE(8);
  let off = 12;
  for (let i = 0; i < qd; i++) {
    const n = readName(buf, off);
    off = n.next + 4;
  }
  const total = an + ar;
  for (let i = 0; i < total; i++) {
    if (off >= buf.length) break;
    const n = readName(buf, off);
    off = n.next;
    if (off + 10 > buf.length) break;
    const type = buf.readUInt16BE(off);
    const ttl = buf.readUInt32BE(off + 4);
    const rdlen = buf.readUInt16BE(off + 8);
    off += 10;
    const rdata = buf.subarray(off, off + rdlen);
    off += rdlen;
    const rr = { name: n.name, type, ttl };
    try {
      if (type === TYPE_PTR) rr.target = readName(buf, off - rdlen).name;
      else if (type === TYPE_SRV) {
        rr.priority = rdata.readUInt16BE(0);
        rr.weight = rdata.readUInt16BE(2);
        rr.port = rdata.readUInt16BE(4);
        rr.target = readName(buf, off - rdlen + 6).name;
      } else if (type === TYPE_TXT) {
        const txt = {};
        let p = 0;
        while (p < rdata.length) {
          const l = rdata[p++];
          const s = rdata.subarray(p, p + l).toString("utf8");
          p += l;
          const eq = s.indexOf("=");
          if (eq > 0) txt[s.slice(0, eq)] = s.slice(eq + 1);
        }
        rr.txt = txt;
      } else if (type === TYPE_A && rdata.length === 4) {
        rr.address = Array.from(rdata).join(".");
      } else if (type === TYPE_AAAA && rdata.length === 16) {
        const seg = [];
        for (let k = 0; k < 16; k += 2) seg.push(rdata.readUInt16BE(k).toString(16));
        rr.address = seg.join(":");
      }
    } catch {
      continue;
    }
    (i < an ? out.answers : out.additionals).push(rr);
  }
  return out;
}

/** Fold parsed records into service objects: {name, host, address, port, txt}. */
export function collectServices(messages) {
  const instances = new Map(); // instance -> record set
  for (const msg of messages) {
    for (const rr of msg.answers.concat(msg.additionals)) {
      if (rr.type === TYPE_PTR && rr.name.toLowerCase() === SERVICE) {
        const key = rr.target;
        if (!instances.has(key)) instances.set(key, { name: key, txt: {} });
      }
      const lower = (rr.name || "").toLowerCase();
      if (rr.type === TYPE_SRV) {
        const inst = instances.get(lower) || { name: lower, txt: {} };
        inst.host = rr.target;
        inst.port = rr.port;
        instances.set(lower, inst);
      }
      if (rr.type === TYPE_TXT) {
        if (!instances.has(lower)) instances.set(lower, { name: lower, txt: {} });
        Object.assign(instances.get(lower).txt, rr.txt);
      }
      if (rr.type === TYPE_A || rr.type === TYPE_AAAA) {
        const host = lower;
        for (const inst of instances.values()) {
          if (inst.host && inst.host.toLowerCase() === host && !inst.address) inst.address = rr.address;
        }
      }
    }
  }
  return Array.from(instances.values()).filter((s) => s.port);
}

/**
 * Browse for `_dashcast._tcp` services.
 * Resolves after `timeout` ms with whatever was discovered (possibly []).
 */
export function browse({ timeout = 3000, onService = null } = {}) {
  return new Promise((resolve) => {
    const messages = [];
    const socket = dgram.createSocket({ type: "udp4", reuseAddr: true });
    let done = false;
    const finish = () => {
      if (done) return;
      done = true;
      try {
        socket.close();
      } catch {}
      resolve(collectServices(messages));
    };
    const timer = setTimeout(finish, timeout);
    socket.on("error", () => {
      clearTimeout(timer);
      finish();
    });
    socket.on("message", (buf) => {
      const msg = parseMessage(buf);
      messages.push(msg);
      if (onService) for (const s of collectServices([msg])) onService(s);
    });
    socket.bind(0, () => {
      const query = encodeQuery(SERVICE);
      socket.send(query, MDNS_PORT, MDNS_ADDR, () => {});
      // A single multicast query is often lost on Wi-Fi; retry twice.
      setTimeout(() => {
        if (!done) socket.send(encodeQuery(SERVICE), MDNS_PORT, MDNS_ADDR, () => {});
      }, 700);
      setTimeout(() => {
        if (!done) socket.send(encodeQuery(SERVICE), MDNS_PORT, MDNS_ADDR, () => {});
      }, 1500);
    });
  });
}

export function formatService(s) {
  const name = s.txt && s.txt.n ? s.txt.n : s.name.replace(/\.[^.]+\._tcp\.local\.?$/i, "");
  const res = s.txt && s.txt.res ? s.txt.res : "?";
  const audio = s.txt && s.txt.a === "1" ? "yes" : "no";
  return { name, url: `http://${s.address || s.host}:${s.port}/`, port: s.port, res, audio, address: s.address };
}
