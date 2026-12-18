// catvod 兼容层（FongMi QuickJS 爬虫）：在糖果 goja 模块运行时内提供
// Spider 基类与宿主门面，并把爬虫五入口适配成糖果标准模块函数。
// 本文件由 Go 核心内嵌，加载 catvod-js 模块时拼在爬虫代码之前。
// 范围：net/local/js/dialog 新版面、req/fetch/sniff 等旧版全局、
// .wv.js 的 host.* 面（cache/cookies/fetch/log/sniff/page 真做；
// dialog/toast/window 无 UI 按文档取消语义安全降级；player.open
// 接入 resolveMedia，wvplayer 降级为 parse 网页嗅探）、加密工具、
// htmlQuery、page/link。WebSocket 真接宿主（net.ws/connect）；WASM 明确抛错。

function __cvStr(value) {
  return value === undefined || value === null ? "" : String(value);
}
function __cvObj(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value);
}
function __cvBytes(value) {
  if (value instanceof Uint8Array) return value;
  if (value instanceof ArrayBuffer) return new Uint8Array(value);
  if (Array.isArray(value)) return new Uint8Array(value);
  return host.utf8Encode(__cvStr(value));
}
function __cvHex(bytes) {
  return host.hexEncode(bytes);
}
function __cvIsHex(text) {
  return typeof text === "string" && text.length > 0 && text.length % 2 === 0 &&
    /^[0-9a-fA-F]+$/.test(text);
}
// playerContent 的 drm clearkey -> 16 字节内容密钥（cencKey）。
// 形态容忍：{type:"clearkey",key:JWK JSON 文本/对象}、
// {key:"<hex>"}、{key:"<base64url>"}、drm 直接是文本。
// 取不出返回 null（不阻断播放，宿主按无密钥直连降级）。
function __cvClearkeyBytes(drm) {
  try {
    let raw = drm;
    if (typeof raw === "string") {
      const text = raw.trim();
      if (!text) return null;
      try { raw = JSON.parse(text); } catch (_) { raw = {key: text}; }
    }
    if (!__cvObj(raw)) return null;
    let key = raw.key;
    if (typeof key === "string" && key.trim().startsWith("{")) {
      try { key = JSON.parse(key); } catch (_) {}
    }
    let encoded = "";
    if (__cvObj(key) && Array.isArray(key.keys) && key.keys.length > 0) {
      encoded = __cvStr(key.keys[0] && key.keys[0].k).trim();
    } else if (typeof key === "string") {
      encoded = key.trim();
    }
    if (!encoded) return null;
    if (__cvIsHex(encoded) && encoded.length === 32) {
      return host.hexDecode(encoded);
    }
    // base64url -> 标准 base64 再解（host.base64Decode 只认标准字母表）。
    let normalized = encoded.replace(/-/g, "+").replace(/_/g, "/");
    while (normalized.length % 4 !== 0) normalized += "=";
    const bytes = host.base64Decode(normalized);
    return bytes && bytes.length === 16 ? bytes : null;
  } catch (_) {
    return null;
  }
}
// 糖果内部宿主原语：host.* 兼容面会覆盖 host.fetch/host.log 等同名成员，
// 先留存原实现供 shim 内部使用（同步 fetch 供 sniff/page 真做）。
const __cvHostFetch = host.fetch;
const __cvHostLog = host.log;
function __cvLog() {
  if (!__cvHostLog) return;
  try {
    __cvHostLog(Array.prototype.map.call(arguments, function (v) {
      if (typeof v === "string") return v;
      try { return JSON.stringify(v); } catch (_) { return String(v); }
    }).join(" "));
  } catch (_) {}
}

// ---- Web 标准面补齐（goja 缺失部分）----
if (typeof globalThis.TextEncoder === "undefined") {
  globalThis.TextEncoder = class {
    encode(text) { return host.utf8Encode(__cvStr(text)); }
  };
}
if (typeof globalThis.TextDecoder === "undefined") {
  globalThis.TextDecoder = class {
    constructor(label) { this.encoding = __cvStr(label || "utf-8").toLowerCase(); }
    decode(data) {
      const bytes = __cvBytes(data === undefined ? new Uint8Array(0) : data);
      return host.decodeText ? host.decodeText(bytes, this.encoding)
        : host.utf8Decode(bytes);
    }
  };
}
if (typeof globalThis.atob === "undefined") {
  globalThis.atob = function (text) { return host.utf8Decode(host.base64Decode(__cvStr(text))); };
  globalThis.btoa = function (text) { return host.base64Encode(host.utf8Encode(__cvStr(text))); };
}
if (typeof globalThis.structuredClone === "undefined") {
  globalThis.structuredClone = function (value) {
    return value === undefined ? undefined : JSON.parse(JSON.stringify(value));
  };
}
if (typeof globalThis.AbortController === "undefined") {
  globalThis.AbortController = class {
    constructor() {
      this.signal = {aborted: false, addEventListener() {}, removeEventListener() {}};
    }
    abort() { this.signal.aborted = true; }
  };
}
if (typeof globalThis.URLSearchParams === "undefined") {
  globalThis.URLSearchParams = class {
    constructor(init) {
      this.pairs = [];
      if (typeof init === "string") {
        for (const part of init.replace(/^\?/, "").split("&")) {
          if (!part) continue;
          const at = part.indexOf("=");
          const key = at < 0 ? part : part.slice(0, at);
          const value = at < 0 ? "" : part.slice(at + 1);
          this.pairs.push([decodeURIComponent(key.replace(/\+/g, " ")),
            decodeURIComponent(value.replace(/\+/g, " "))]);
        }
      } else if (init && typeof init === "object") {
        for (const key of Object.keys(init)) this.pairs.push([key, __cvStr(init[key])]);
      }
    }
    get(key) { const hit = this.pairs.find((p) => p[0] === key); return hit ? hit[1] : null; }
    set(key, value) { this.delete(key); this.pairs.push([key, __cvStr(value)]); }
    append(key, value) { this.pairs.push([key, __cvStr(value)]); }
    delete(key) { this.pairs = this.pairs.filter((p) => p[0] !== key); }
    has(key) { return this.pairs.some((p) => p[0] === key); }
    toString() {
      return this.pairs.map((p) => encodeURIComponent(p[0]) + "=" + encodeURIComponent(p[1])).join("&");
    }
  };
}
if (typeof globalThis.URL === "undefined") {
  globalThis.URL = class {
    constructor(url, base) {
      const href = base ? host.resolveUrl(__cvStr(base), __cvStr(url)) : __cvStr(url);
      const parsed = host.parseUrl(href);
      this.href = parsed.href;
      this.protocol = parsed.scheme ? parsed.scheme + ":" : "";
      this.host = parsed.host;
      this.hostname = parsed.hostname;
      this.port = parsed.port;
      this.pathname = parsed.path;
      this.search = parsed.query ? "?" + parsed.query : "";
      this.hash = parsed.fragment ? "#" + parsed.fragment : "";
      this.origin = parsed.scheme && parsed.host ? parsed.scheme + "://" + parsed.host : "null";
      this.searchParams = new URLSearchParams(parsed.query || "");
    }
    toString() { return this.href; }
  };
}
if (typeof globalThis.setTimeout === "undefined" && host.__setTimer) {
  globalThis.setTimeout = function (callback, delay) {
    const args = Array.prototype.slice.call(arguments, 2);
    return host.__setTimer(Math.max(0, Number(delay) || 0), false, function () {
      if (typeof callback === "function") callback.apply(undefined, args);
    });
  };
  globalThis.setInterval = function (callback, delay) {
    const args = Array.prototype.slice.call(arguments, 2);
    return host.__setTimer(Math.max(1, Number(delay) || 0), true, function () {
      if (typeof callback === "function") callback.apply(undefined, args);
    });
  };
  globalThis.clearTimeout = function (id) { host.__clearTimer(id); };
  globalThis.clearInterval = function (id) { host.__clearTimer(id); };
}
if (typeof globalThis.crypto === "undefined") {
  globalThis.crypto = {
    getRandomValues(array) {
      const bytes = host.randomBytes(array.byteLength);
      new Uint8Array(array.buffer, array.byteOffset, array.byteLength).set(bytes);
      return array;
    },
    randomUUID() {
      const bytes = host.randomBytes(16);
      bytes[6] = (bytes[6] & 0x0f) | 0x40;
      bytes[8] = (bytes[8] & 0x3f) | 0x80;
      const hex = __cvHex(bytes);
      return hex.slice(0, 8) + "-" + hex.slice(8, 12) + "-" + hex.slice(12, 16) +
        "-" + hex.slice(16, 20) + "-" + hex.slice(20);
    },
  };
}
if (typeof globalThis.console === "undefined" || !globalThis.console.log) {
  const write = function () {
    host.log(Array.prototype.map.call(arguments, function (v) {
      return typeof v === "string" ? v : JSON.stringify(v);
    }).join(" "));
  };
  globalThis.console = {log: write, info: write, warn: write, error: write, debug: write};
}

// ---- 加密与工具（catvod 导出面）----
function __cvKeyBytes(value, lengths) {
  if (value instanceof Uint8Array || value instanceof ArrayBuffer || Array.isArray(value)) {
    return __cvBytes(value);
  }
  const text = __cvStr(value);
  if (__cvIsHex(text) && lengths.includes(text.length / 2)) return host.hexDecode(text);
  return host.utf8Encode(text);
}
function aesX(mode, encrypt, input, inBase64, key, iv, outBase64) {
  const name = __cvStr(mode).toUpperCase();
  const keyBytes = __cvKeyBytes(key, [16, 24, 32]);
  let data;
  if (input instanceof Uint8Array || input instanceof ArrayBuffer || Array.isArray(input)) {
    data = __cvBytes(input);
  } else if (inBase64) {
    data = host.base64Decode(__cvStr(input));
  } else if (!encrypt && __cvIsHex(__cvStr(input))) {
    data = host.hexDecode(__cvStr(input));
  } else {
    data = host.utf8Encode(__cvStr(input));
  }
  let result;
  if (name.includes("GCM")) {
    const nonce = __cvKeyBytes(iv, [12, 16]);
    result = encrypt
      ? host.aesGcmSeal(keyBytes, nonce, data, new Uint8Array(0))
      : host.aesGcmOpen(keyBytes, nonce, data, new Uint8Array(0));
  } else if (name.includes("CBC")) {
    const vector = __cvKeyBytes(iv, [16]);
    if (encrypt) {
      const pad = 16 - (data.length % 16);
      const padded = new Uint8Array(data.length + pad);
      padded.set(data);
      padded.fill(pad, data.length);
      result = host.aesCbcEncrypt(keyBytes, vector, padded);
    } else {
      const plain = host.aesCbcDecrypt(keyBytes, vector, data);
      const pad = plain.length ? plain[plain.length - 1] : 0;
      result = pad > 0 && pad <= 16 && pad <= plain.length
        ? plain.slice(0, plain.length - pad) : plain;
    }
  } else {
    throw new Error("aesX 暂不支持模式 " + mode);
  }
  return outBase64 ? host.base64Encode(result) : __cvHex(result);
}
function sha256X(text) { return __cvHex(host.sha256(host.utf8Encode(__cvStr(text)))); }
function md5X(text) { return __cvHex(host.md5(host.utf8Encode(__cvStr(text)))); }
function randomX(length) {
  const size = Math.max(1, Math.min(1024, Number(length) || 16));
  return __cvHex(host.randomBytes(Math.ceil(size / 2))).slice(0, size);
}
function page(list, pg, size) {
  const items = Array.isArray(list) ? list : [];
  const pageSize = Math.max(1, Number(size) || 20);
  const current = Math.max(1, parseInt(pg, 10) || 1);
  const pageCount = Math.max(1, Math.ceil(items.length / pageSize));
  return {
    list: items.slice((current - 1) * pageSize, current * pageSize),
    page: current,
    pagecount: pageCount,
    limit: pageSize,
    total: items.length,
  };
}
function link(name, extra) {
  return Object.assign({vod_id: __cvStr(name), vod_name: __cvStr(name)}, extra || {});
}


// ---- CryptoJS 兼容面（assets://js/lib/crypto-js.js 的等价全局）----
// 旧式爬虫 import 该库后用全局 CryptoJS；只实现社区高频面：
// enc.Utf8/Hex/Base64/Latin1、MD5/SHA256/SHA512、Hmac*、AES(CBC/ECB)。
function __cvWordArray(bytes) {
  const data = bytes instanceof Uint8Array ? bytes : __cvBytes(bytes);
  return {
    _bytes: data,
    sigBytes: data.length,
    toString(encoder) {
      if (encoder && encoder.stringify) return encoder.stringify(this);
      return __cvHex(data);
    },
  };
}
function __cvWordBytes(value) {
  if (value && value._bytes instanceof Uint8Array) return value._bytes;
  return host.utf8Encode(__cvStr(value));
}
const __cvEnc = {
  Utf8: {
    parse(text) { return __cvWordArray(host.utf8Encode(__cvStr(text))); },
    stringify(word) { return host.utf8Decode(__cvWordBytes(word)); },
  },
  Hex: {
    parse(text) { return __cvWordArray(host.hexDecode(__cvStr(text))); },
    stringify(word) { return __cvHex(__cvWordBytes(word)); },
  },
  Base64: {
    parse(text) { return __cvWordArray(host.base64Decode(__cvStr(text))); },
    stringify(word) { return host.base64Encode(__cvWordBytes(word)); },
  },
  Latin1: {
    parse(text) {
      const out = new Uint8Array(__cvStr(text).length);
      for (let i = 0; i < out.length; i++) out[i] = __cvStr(text).charCodeAt(i) & 0xff;
      return __cvWordArray(out);
    },
    stringify(word) {
      return Array.from(__cvWordBytes(word), (b) => String.fromCharCode(b)).join("");
    },
  },
};
function __cvHmac(hash, message, key) {
  const block = 64;
  let keyBytes = __cvWordBytes(key);
  if (keyBytes.length > block) keyBytes = hash(keyBytes);
  const inner = new Uint8Array(block);
  const outer = new Uint8Array(block);
  for (let i = 0; i < block; i++) {
    const b = i < keyBytes.length ? keyBytes[i] : 0;
    inner[i] = b ^ 0x36;
    outer[i] = b ^ 0x5c;
  }
  const msg = __cvWordBytes(message);
  const innerAll = new Uint8Array(block + msg.length);
  innerAll.set(inner); innerAll.set(msg, block);
  const digest = hash(innerAll);
  const outerAll = new Uint8Array(block + digest.length);
  outerAll.set(outer); outerAll.set(digest, block);
  return __cvWordArray(hash(outerAll));
}
function __cvAesBlock(encrypt, keyBytes, blockBytes) {
  const zero = new Uint8Array(16);
  return encrypt
    ? host.aesCbcEncrypt(keyBytes, zero, blockBytes)
    : host.aesCbcDecrypt(keyBytes, zero, blockBytes);
}
function __cvAesCrypt(encrypt, message, key, cfg) {
  const options = __cvObj(cfg) ? cfg : {};
  const modeName = __cvStr(options.mode && options.mode._name || "CBC").toUpperCase();
  const padName = __cvStr(options.padding && options.padding._name || "Pkcs7");
  let keyBytes;
  let ivBytes = options.iv ? __cvWordBytes(options.iv) : null;
  let data = __cvWordBytes(message);
  if (typeof key === "string" && !ivBytes) {
    // 口令模式：OpenSSL EVP_BytesToKey(MD5) + Salted__ 格式。
    let salt;
    if (encrypt) {
      salt = host.randomBytes(8);
    } else {
      if (__cvStr(host.utf8Decode(data.slice(0, 8))) !== "Salted__") {
        throw new Error("CryptoJS AES 口令解密缺少 Salted__ 头");
      }
      salt = data.slice(8, 16);
      data = data.slice(16);
    }
    const pass = host.utf8Encode(key);
    let derived = new Uint8Array(0);
    let prev = new Uint8Array(0);
    while (derived.length < 48) {
      const chunk = new Uint8Array(prev.length + pass.length + salt.length);
      chunk.set(prev); chunk.set(pass, prev.length);
      chunk.set(salt, prev.length + pass.length);
      prev = host.md5(chunk);
      const grown = new Uint8Array(derived.length + prev.length);
      grown.set(derived); grown.set(prev, derived.length);
      derived = grown;
    }
    keyBytes = derived.slice(0, 32);
    ivBytes = derived.slice(32, 48);
    const result = __cvAesRaw(encrypt, data, keyBytes, ivBytes, modeName, padName);
    if (!encrypt) return __cvWordArray(result);
    const out = new Uint8Array(16 + result.length);
    out.set(host.utf8Encode("Salted__")); out.set(salt, 8); out.set(result, 16);
    return {ciphertext: __cvWordArray(result),
      toString() { return host.base64Encode(out); }};
  }
  keyBytes = __cvWordBytes(key);
  const result = __cvAesRaw(encrypt, data, keyBytes,
    ivBytes || new Uint8Array(16), modeName, padName);
  if (!encrypt) return __cvWordArray(result);
  return {ciphertext: __cvWordArray(result),
    toString(encoder) {
      return encoder && encoder.stringify
        ? encoder.stringify(__cvWordArray(result)) : host.base64Encode(result);
    }};
}
function __cvAesRaw(encrypt, data, keyBytes, ivBytes, modeName, padName) {
  let input = data;
  if (encrypt && padName !== "NoPadding") {
    const pad = 16 - (input.length % 16);
    const padded = new Uint8Array(input.length + (padName === "ZeroPadding" && pad === 16 ? 0 : pad));
    padded.set(input);
    if (padName !== "ZeroPadding") padded.fill(pad, input.length);
    input = padded;
  }
  let result;
  if (modeName === "ECB") {
    result = new Uint8Array(input.length);
    for (let at = 0; at + 16 <= input.length; at += 16) {
      result.set(__cvAesBlock(encrypt, keyBytes, input.slice(at, at + 16)), at);
    }
    if (input.length % 16) result.set(input.slice(input.length - input.length % 16),
      input.length - input.length % 16);
  } else if (encrypt) {
    result = host.aesCbcEncrypt(keyBytes, ivBytes, input);
  } else {
    result = host.aesCbcDecrypt(keyBytes, ivBytes, input);
  }
  if (!encrypt && padName === "Pkcs7" && result.length) {
    const pad = result[result.length - 1];
    if (pad > 0 && pad <= 16 && pad <= result.length) {
      result = result.slice(0, result.length - pad);
    }
  } else if (!encrypt && padName === "ZeroPadding") {
    let end = result.length;
    while (end > 0 && result[end - 1] === 0) end--;
    result = result.slice(0, end);
  }
  return result;
}
if (typeof globalThis.CryptoJS === "undefined") {
  globalThis.CryptoJS = {
    enc: __cvEnc,
    lib: {WordArray: {create(bytes) { return __cvWordArray(bytes); }}},
    mode: {CBC: {_name: "CBC"}, ECB: {_name: "ECB"}},
    pad: {Pkcs7: {_name: "Pkcs7"}, ZeroPadding: {_name: "ZeroPadding"},
      NoPadding: {_name: "NoPadding"}},
    MD5(value) { return __cvWordArray(host.md5(__cvWordBytes(value))); },
    SHA256(value) { return __cvWordArray(host.sha256(__cvWordBytes(value))); },
    SHA512(value) { return __cvWordArray(host.sha512(__cvWordBytes(value))); },
    HmacMD5(message, key) { return __cvHmac(host.md5, message, key); },
    HmacSHA256(message, key) { return __cvHmac(host.sha256, message, key); },
    AES: {
      encrypt(message, key, cfg) { return __cvAesCrypt(true, message, key, cfg); },
      decrypt(message, key, cfg) {
        const data = typeof message === "string"
          ? __cvWordArray(host.base64Decode(message)) : message;
        return __cvAesCrypt(false, data, key, cfg);
      },
    },
  };
}

// ---- htmlQuery（host.parseHtml 树上的选择器子集）----
function __cvParseSelector(selector) {
  return __cvStr(selector).split(",").map(function (group) {
    const steps = [];
    let combinator = "descendant";
    for (const token of group.trim().split(/\s+/)) {
      if (!token) continue;
      if (token === ">") { combinator = "child"; continue; }
      const parts = token.split(">");
      parts.forEach(function (part, index) {
        if (!part) return;
        steps.push({combinator: index === 0 ? combinator : "child", simple: __cvParseSimple(part)});
        combinator = "descendant";
      });
    }
    return steps;
  }).filter((steps) => steps.length > 0);
}
function __cvParseSimple(text) {
  const simple = {tag: "", id: "", classes: [], attrs: [], nthChild: 0,
    lastChild: false, nthOfType: 0, contains: null, not: null};
  const pattern = /(^[a-zA-Z][\w-]*|^\*)|(\.[\w-]+)|(#[\w-]+)|(\[[^\]]+\])|(:nth-child\(\d+\))|(:first-child)|(:last-child)|(:nth-of-type\(\d+\))|(:contains\([^)]*\))|(:not\([^)]+\))/g;
  let match;
  let consumed = "";
  while ((match = pattern.exec(text)) !== null) {
    consumed += match[0];
    if (match[1]) simple.tag = match[1] === "*" ? "" : match[1].toLowerCase();
    else if (match[2]) simple.classes.push(match[2].slice(1).toLowerCase());
    else if (match[3]) simple.id = match[3].slice(1);
    else if (match[4]) {
      const inner = match[4].slice(1, -1).trim();
      const parsed = inner.match(/^([\w-]+)\s*(?:([*^$~|]?=)\s*(.*))?$/);
      if (!parsed) throw new Error("htmlQuery 不支持的选择器：" + text);
      simple.attrs.push([parsed[1].toLowerCase(),
        parsed[2] ? parsed[3].trim().replace(/^["']|["']$/g, "") : null,
        parsed[2] || ""]);
    } else if (match[5]) {
      simple.nthChild = Number(match[5].match(/\d+/)[0]);
    } else if (match[6]) simple.nthChild = 1;
    else if (match[7]) simple.lastChild = true;
    else if (match[8]) simple.nthOfType = Number(match[8].match(/\d+/)[0]);
    else if (match[9]) {
      simple.contains = match[9].slice(":contains(".length, -1)
        .trim().replace(/^["']|["']$/g, "");
    } else if (match[10]) {
      simple.not = __cvParseSimple(match[10].slice(":not(".length, -1).trim());
    }
  }
  if (consumed !== text) throw new Error("htmlQuery 不支持的选择器：" + text);
  return simple;
}
function __cvMatchSimple(node, simple, siblingIndex, siblingCount, typeIndex) {
  if (!node.tag) return false;
  if (simple.tag && node.tag.toLowerCase() !== simple.tag) return false;
  const attrs = node.attrs || {};
  if (simple.id && attrs.id !== simple.id) return false;
  if (simple.classes.length) {
    const owned = __cvStr(attrs.class).toLowerCase().split(/\s+/);
    for (const name of simple.classes) if (!owned.includes(name)) return false;
  }
  for (const [name, value, op] of simple.attrs) {
    if (!(name in attrs)) return false;
    if (value === null) continue;
    const owned = attrs[name];
    if (op === "*=") { if (!owned.includes(value)) return false; }
    else if (op === "^=") { if (!owned.startsWith(value)) return false; }
    else if (op === "$=") { if (!owned.endsWith(value)) return false; }
    else if (op === "~=") { if (!owned.split(/\s+/).includes(value)) return false; }
    else if (op === "|=") { if (owned !== value && !owned.startsWith(value + "-")) return false; }
    else if (owned !== value) return false;
  }
  if (simple.nthChild && siblingIndex !== simple.nthChild) return false;
  if (simple.lastChild && siblingCount && siblingIndex !== siblingCount) return false;
  if (simple.nthOfType && typeIndex !== simple.nthOfType) return false;
  if (simple.contains !== null && !__cvNodeText(node).includes(simple.contains)) return false;
  if (simple.not && __cvMatchSimple(node, simple.not, siblingIndex, siblingCount, typeIndex)) {
    return false;
  }
  return true;
}
function __cvChildEntries(node) {
  const children = node.children || [];
  const elementCount = children.filter((child) => child.tag).length;
  const typeCounts = {};
  let elementIndex = 0;
  return children.map(function (child) {
    const tag = __cvStr(child.tag).toLowerCase();
    if (child.tag) {
      elementIndex++;
      typeCounts[tag] = (typeCounts[tag] || 0) + 1;
    }
    return {node: child, index: elementIndex, count: elementCount,
      typeIndex: typeCounts[tag] || 0};
  });
}
function __cvQueryAll(root, selector, includeRoot) {
  const groups = __cvParseSelector(selector);
  const found = [];
  const seen = new Set();
  for (const steps of groups) {
    let current = [{node: root, index: 1, count: 1, typeIndex: 1}];
    steps.forEach(function (step, stepIndex) {
      const next = [];
      const nextSeen = new Set();
      for (const entry of current) {
        const pool = [];
        if (step.combinator === "child") {
          pool.push.apply(pool, __cvChildEntries(entry.node));
        } else {
          if (stepIndex === 0 && includeRoot) pool.push(entry);
          const walk = function (node) {
            for (const child of __cvChildEntries(node)) {
              pool.push(child);
              walk(child.node);
            }
          };
          walk(entry.node);
        }
        for (const candidate of pool) {
          if (nextSeen.has(candidate.node)) continue;
          if (__cvMatchSimple(candidate.node, step.simple, candidate.index,
              candidate.count, candidate.typeIndex)) {
            nextSeen.add(candidate.node);
            next.push(candidate);
          }
        }
      }
      current = next;
    });
    for (const entry of current) {
      if (!seen.has(entry.node)) { seen.add(entry.node); found.push(entry.node); }
    }
  }
  return found;
}
function __cvNodeText(node) {
  if (node.text !== undefined && !node.tag) return node.text;
  return (node.children || []).map(__cvNodeText).join("");
}
function htmlQuery(source, plan) {
  if (!__cvObj(plan) || !__cvObj(plan.queries)) throw new Error("htmlQuery 需要 plan.queries");
  const root = host.parseHtml(__cvStr(source));
  const result = {};
  for (const name of Object.keys(plan.queries)) {
    const query = plan.queries[name] || {};
    const maxRows = Math.max(1, Math.min(1024, Number(query.maxRows) || 1024));
    const rows = __cvQueryAll(root, query.selector, true).slice(0, maxRows);
    result[name] = rows.map(function (row) {
      const record = {};
      for (const field of Object.keys(query.fields || {})) {
        const spec = query.fields[field] || {};
        const nodes = spec.selector ? __cvQueryAll(row, spec.selector, false) : [row];
        const read = function (node) {
          if (!node) return null;
          if (spec.attribute) {
            const attrs = node.attrs || {};
            return spec.attribute in attrs ? attrs[spec.attribute] : null;
          }
          return __cvNodeText(node);
        };
        record[field] = spec.all ? nodes.map(read) : read(nodes[0] || null);
      }
      return record;
    });
  }
  return result;
}

// ---- DOM 门面（res.doc / DOMParser / document 共用）----
// 当前页面状态：routes 导航、host.page.open、host.window.show(url)
// 更新它，document/location/cookie 默认域都以它为准。无 WebView，
// 页面是静态解析树，不执行页面脚本（明确降级）。
const __cvCurrentPage = {url: "", title: "", html: "", root: null, doc: null};
let __cvLastUrl = "";
function __cvResolveUrl(value, base) {
  const raw = __cvStr(value).trim();
  if (!raw) return "";
  if (/^(https?:|data:|blob:|pics:|novel:|mp3:)/i.test(raw)) return raw;
  const from = __cvStr(base || __cvCurrentPage.url || __cvLastUrl);
  if (raw.startsWith("//")) {
    const scheme = from.match(/^(https?):/i);
    return (scheme ? scheme[1] : "https") + ":" + raw;
  }
  if (!from) return raw;
  try { return host.resolveUrl(from, raw); } catch (_) { return raw; }
}
function __cvEscapeHtml(text) {
  return __cvStr(text).replace(/&/g, "&amp;").replace(/</g, "&lt;")
    .replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}
function __cvSerializeNode(node) {
  if (!node.tag) return __cvEscapeHtml(node.text || "");
  const attrs = Object.keys(node.attrs || {}).map(function (key) {
    return " " + key + "=\"" + __cvEscapeHtml(node.attrs[key]) + "\"";
  }).join("");
  const inner = (node.children || []).map(__cvSerializeNode).join("");
  return "<" + node.tag + attrs + ">" + inner + "</" + node.tag + ">";
}
function __cvWrapNode(node, context) {
  if (!node) return null;
  if (!node.tag) {
    return {nodeType: 3, textContent: node.text || "", nodeValue: node.text || ""};
  }
  const attrs = node.attrs || {};
  const element = {
    nodeType: 1,
    tagName: __cvStr(node.tag).toUpperCase(),
    nodeName: __cvStr(node.tag).toUpperCase(),
    id: attrs.id || "",
    className: attrs.class || "",
    dataset: {},
    getAttribute(name) {
      const key = __cvStr(name).toLowerCase();
      return key in attrs ? attrs[key] : null;
    },
    hasAttribute(name) { return __cvStr(name).toLowerCase() in attrs; },
    setAttribute(name, value) {
      node.attrs = node.attrs || {};
      node.attrs[__cvStr(name).toLowerCase()] = __cvStr(value);
    },
    removeAttribute(name) {
      if (node.attrs) delete node.attrs[__cvStr(name).toLowerCase()];
    },
    querySelector(selector) {
      const found = __cvQueryAll(node, selector, false);
      return found.length ? __cvWrapNode(found[0], context) : null;
    },
    querySelectorAll(selector) {
      return __cvQueryAll(node, selector, false)
        .map((found) => __cvWrapNode(found, context));
    },
    getElementsByTagName(tag) {
      return this.querySelectorAll(tag === "*" ? "*" : __cvStr(tag));
    },
    getElementsByClassName(name) {
      return this.querySelectorAll("." + __cvStr(name).trim().split(/\s+/).join("."));
    },
    matches(selector) {
      const parent = context.parents.get(node);
      let index = 1, count = 1, typeIndex = 1;
      if (parent) {
        const entry = __cvChildEntries(parent).find((item) => item.node === node);
        if (entry) { index = entry.index; count = entry.count; typeIndex = entry.typeIndex; }
      }
      return __cvParseSelector(selector).some((steps) =>
        steps.length === 1 &&
        __cvMatchSimple(node, steps[0].simple, index, count, typeIndex));
    },
    closest(selector) {
      let current = node;
      while (current && current.tag) {
        const wrapped = __cvWrapNode(current, context);
        if (wrapped.matches(selector)) return wrapped;
        current = context.parents.get(current);
      }
      return null;
    },
  };
  for (const key of Object.keys(attrs)) {
    if (key.startsWith("data-")) {
      const name = key.slice(5).replace(/-(\w)/g, (_, c) => c.toUpperCase());
      element.dataset[name] = attrs[key];
    }
  }
  Object.defineProperties(element, {
    textContent: {get() { return __cvNodeText(node); }},
    innerText: {get() { return __cvNodeText(node).replace(/\s+/g, " ").trim(); }},
    innerHTML: {get() {
      return (node.children || []).map(__cvSerializeNode).join("");
    }},
    outerHTML: {get() { return __cvSerializeNode(node); }},
    href: {get() {
      return attrs.href ? __cvResolveUrl(attrs.href, context.baseUrl) : "";
    }},
    src: {get() {
      return attrs.src ? __cvResolveUrl(attrs.src, context.baseUrl) : "";
    }},
    children: {get() {
      return (node.children || []).filter((child) => child.tag)
        .map((child) => __cvWrapNode(child, context));
    }},
    childNodes: {get() {
      return (node.children || []).map((child) => __cvWrapNode(child, context));
    }},
    parentElement: {get() {
      const parent = context.parents.get(node);
      return parent && parent.tag ? __cvWrapNode(parent, context) : null;
    }},
    firstElementChild: {get() {
      const found = (node.children || []).find((child) => child.tag);
      return found ? __cvWrapNode(found, context) : null;
    }},
    nextElementSibling: {get() {
      const parent = context.parents.get(node);
      if (!parent) return null;
      const siblings = (parent.children || []).filter((child) => child.tag);
      const at = siblings.indexOf(node);
      return at >= 0 && siblings[at + 1]
        ? __cvWrapNode(siblings[at + 1], context) : null;
    }},
    previousElementSibling: {get() {
      const parent = context.parents.get(node);
      if (!parent) return null;
      const siblings = (parent.children || []).filter((child) => child.tag);
      const at = siblings.indexOf(node);
      return at > 0 ? __cvWrapNode(siblings[at - 1], context) : null;
    }},
  });
  return element;
}
function __cvWrapDocument(root, baseUrl) {
  const parents = new Map();
  const walk = function (node) {
    for (const child of node.children || []) {
      parents.set(child, node);
      walk(child);
    }
  };
  if (root) walk(root);
  const context = {baseUrl: __cvStr(baseUrl), parents};
  const findTag = function (tag) {
    if (!root) return null;
    const found = __cvQueryAll(root, tag, true);
    return found.length ? __cvWrapNode(found[0], context) : null;
  };
  const doc = {
    nodeType: 9,
    URL: context.baseUrl,
    baseURI: context.baseUrl,
    location: {href: context.baseUrl},
    querySelector(selector) {
      if (!root) return null;
      const found = __cvQueryAll(root, selector, true);
      return found.length ? __cvWrapNode(found[0], context) : null;
    },
    querySelectorAll(selector) {
      if (!root) return [];
      return __cvQueryAll(root, selector, true)
        .map((found) => __cvWrapNode(found, context));
    },
    getElementById(id) { return this.querySelector("#" + __cvStr(id)); },
    getElementsByTagName(tag) { return this.querySelectorAll(tag); },
    getElementsByClassName(name) {
      return this.querySelectorAll("." + __cvStr(name).trim().split(/\s+/).join("."));
    },
    fixUrl(value) { return __cvResolveUrl(value, context.baseUrl); },
    createElement(tag) {
      return __cvWrapNode({tag: __cvStr(tag).toLowerCase(), attrs: {}, children: []}, context);
    },
  };
  Object.defineProperties(doc, {
    documentElement: {get() { return findTag("html"); }},
    body: {get() { return findTag("body"); }},
    head: {get() { return findTag("head"); }},
    title: {get() {
      const title = findTag("title");
      return title ? title.textContent.trim() : "";
    }},
    cookie: {
      get() { return context.baseUrl ? __cvCookieJar().header(context.baseUrl) : ""; },
      set(value) {
        if (context.baseUrl) __cvCookieJar().store(context.baseUrl, [__cvStr(value)]);
      },
    },
  });
  return doc;
}
function __cvParseDocument(html, baseUrl) {
  try {
    return __cvWrapDocument(host.parseHtml(__cvStr(html)), baseUrl);
  } catch (_) {
    return null;
  }
}
function __cvSetCurrentPage(url, html) {
  __cvCurrentPage.url = __cvStr(url);
  if (html !== undefined) {
    __cvCurrentPage.html = __cvStr(html);
    __cvCurrentPage.root = null;
    try { __cvCurrentPage.root = host.parseHtml(__cvCurrentPage.html); } catch (_) {}
    __cvCurrentPage.doc = __cvCurrentPage.root
      ? __cvWrapDocument(__cvCurrentPage.root, __cvCurrentPage.url) : null;
    __cvCurrentPage.title = __cvCurrentPage.doc ? __cvCurrentPage.doc.title : "";
  }
  if (__cvCurrentPage.url) __cvLastUrl = __cvCurrentPage.url;
}
if (typeof globalThis.DOMParser === "undefined") {
  globalThis.DOMParser = class {
    parseFromString(html, type) {
      return __cvParseDocument(html, __cvCurrentPage.url) ||
        __cvWrapDocument({tag: "html", attrs: {}, children: []}, __cvCurrentPage.url);
    }
  };
}

// ---- net / local 门面 ----
const __cvUserAgent =
  "Mozilla/5.0 (Linux; Android 13) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0 Mobile Safari/537.36";
const __cvSharedJar = {map: null, snapshot: null, persistFailed: false};
function __cvCookieJar() {
  // host -> Map(name -> value)，持久化到 local；每次操作前比对快照，
  // 其他实例（并发 VM）写入/删除后本实例能看到最新 jar。
  const reload = function () {
    if (__cvSharedJar.persistFailed && __cvSharedJar.map) return;
    let saved = null;
    try { saved = __cvMakeLocal().get("__cookies"); } catch (_) {}
    const snapshot = JSON.stringify(saved && typeof saved === "object" ? saved : {});
    if (__cvSharedJar.map && __cvSharedJar.snapshot === snapshot) return;
    __cvSharedJar.snapshot = snapshot;
    __cvSharedJar.map = new Map();
    if (saved && typeof saved === "object") {
      for (const hostName of Object.keys(saved)) {
        __cvSharedJar.map.set(hostName.toLowerCase(),
          new Map(Object.entries(saved[hostName] || {})));
      }
    }
  };
  const persist = function () {
    const out = {};
    for (const [hostName, owned] of __cvSharedJar.map.entries()) {
      if (owned.size > 0) out[hostName] = Object.fromEntries(owned);
    }
    try {
      __cvMakeLocal().set("__cookies", out);
      __cvSharedJar.snapshot = JSON.stringify(out);
      __cvSharedJar.persistFailed = false;
    } catch (_) {
      __cvSharedJar.persistFailed = true; // 内存 jar 继续可用，不被旧快照覆盖
    }
  };
  const hostOf = function (url) {
    try { return host.parseUrl(__cvStr(url)).hostname.toLowerCase(); }
    catch (_) { return ""; }
  };
  const defaultUrl = function () {
    return __cvCurrentPage.url || __cvLastUrl || "";
  };
  return {
    header(url) {
      reload();
      const hostName = hostOf(url || defaultUrl());
      if (!hostName) return "";
      // 精确域优先，父域 cookie（Domain=.example.com 存为 example.com）也带上。
      const pairs = new Map();
      for (const [domain, owned] of __cvSharedJar.map.entries()) {
        if (hostName === domain || hostName.endsWith("." + domain)) {
          for (const [name, value] of owned.entries()) pairs.set(name, value);
        }
      }
      return Array.from(pairs.entries()).map(([k, v]) => k + "=" + v).join("; ");
    },
    store(url, setCookieValues) {
      reload();
      let changed = false;
      for (const line of setCookieValues || []) {
        const text = __cvStr(line);
        const pair = text.split(";")[0];
        const at = pair.indexOf("=");
        if (at <= 0) continue;
        const name = pair.slice(0, at).trim();
        const value = pair.slice(at + 1).trim();
        const domainMatch = text.match(/;\s*domain=\.?([^;\s]+)/i);
        const hostName = domainMatch
          ? domainMatch[1].toLowerCase() : hostOf(url || defaultUrl());
        if (!hostName) continue;
        if (!__cvSharedJar.map.has(hostName)) {
          __cvSharedJar.map.set(hostName, new Map());
        }
        const owned = __cvSharedJar.map.get(hostName);
        if (/;\s*max-age=0(\s|;|$)/i.test(text) || value === "") owned.delete(name);
        else owned.set(name, value);
        changed = true;
      }
      if (changed) persist();
      return changed;
    },
    get(url) { return this.header(url); },
    set(url, cookie) {
      // host.cookies.set(cookie) 省略 URL 时用当前页面/最近请求域。
      if (cookie === undefined) return this.store(defaultUrl(), [url]);
      return this.store(url, [cookie]);
    },
    remove(url, name) {
      reload();
      let targets = [];
      let cookieName = name;
      if (name === undefined) {
        if (/^https?:\/\//i.test(__cvStr(url))) {
          targets = [hostOf(url)]; // remove(url)：清该域全部
          cookieName = null;
        } else {
          cookieName = __cvStr(url); // remove(name)：当前域，无当前域则全部域
          const current = hostOf(defaultUrl());
          targets = current ? [current] : Array.from(__cvSharedJar.map.keys());
        }
      } else {
        targets = [hostOf(url)];
      }
      let removed = false;
      for (const hostName of targets) {
        const owned = __cvSharedJar.map.get(hostName);
        if (!owned) continue;
        if (cookieName === null) {
          removed = owned.size > 0 || removed;
          owned.clear();
        } else {
          removed = owned.delete(cookieName) || removed;
        }
      }
      if (removed) persist();
      return removed;
    },
    clear(url) {
      reload();
      if (url) return this.remove(url);
      const had = __cvSharedJar.map.size > 0;
      __cvSharedJar.map.clear();
      if (had) persist();
      return had;
    },
  };
}
function __cvFormEncode(data) {
  const pairs = [];
  for (const key of Object.keys(data || {})) {
    const value = data[key];
    if (value === null || value === undefined) continue;
    for (const item of (Array.isArray(value) ? value : [value])) {
      if (item === null || item === undefined) continue;
      pairs.push(encodeURIComponent(key) + "=" + encodeURIComponent(__cvStr(item)));
    }
  }
  return pairs.join("&");
}
function __cvMultipart(data) {
  const boundary = "----candy" + __cvHex(host.randomBytes(8));
  let body = "";
  for (const key of Object.keys(data || {})) {
    body += "--" + boundary + "\r\nContent-Disposition: form-data; name=\"" + key +
      "\"\r\n\r\n" + __cvStr(data[key]) + "\r\n";
  }
  body += "--" + boundary + "--\r\n";
  return {body, contentType: "multipart/form-data; boundary=" + boundary};
}
function __cvNormalizeHeaders(input) {
  const headers = {};
  if (!input) return headers;
  if (Array.isArray(input)) {
    for (const pair of input) {
      if (Array.isArray(pair) && pair.length >= 2) headers[__cvStr(pair[0])] = __cvStr(pair[1]);
    }
    return headers;
  }
  if (typeof input.forEach === "function" && !__cvObj(input)) {
    input.forEach(function (value, key) { headers[__cvStr(key)] = __cvStr(value); });
    return headers;
  }
  if (typeof input === "object") {
    if (input.__cvHeaders && typeof input.__cvHeaders === "object") {
      return __cvNormalizeHeaders(input.__cvHeaders);
    }
    for (const key of Object.keys(input)) headers[key] = __cvStr(input[key]);
  }
  return headers;
}

// ---- WebSocket（net.ws 单次 / net.connect 持续，与 Python/Rhino 同口径）----
// options 容错：headers/header、params、timeout/callTimeout(毫秒)、
// data/body/message/send 初始消息（对象转 JSON、数组多条）、
// heartbeat/pingInterval(毫秒或 {interval,message})、pingMessage、
// reconnect(bool 或 {delay,maxDelay,maxAttempts})、protocols/protocol。
// 事件 {type:open|message|close|error|retry, content, code, reason,
// error, attempt}；message.content 文本 string、二进制 Uint8Array。
const __cvWsSockets = new Set();
function __cvWsInitial(value) {
  if (value === undefined || value === null) return [];
  const items = Array.isArray(value) ? value : [value];
  return items.map(function (item) {
    if (typeof item === "string") return {text: item};
    if (item instanceof Uint8Array || item instanceof ArrayBuffer ||
        (ArrayBuffer.isView && ArrayBuffer.isView(item))) {
      return {base64: host.base64Encode(__cvBytes(item))};
    }
    return {text: JSON.stringify(item)};
  });
}
function __cvWsOptions(url, options, jar) {
  const opts = __cvObj(options) ? options : {};
  let target = __cvResolveUrl(__cvStr(url));
  const params = __cvObj(opts.params) ? opts.params
    : (__cvObj(opts.query) ? opts.query : null);
  if (params) {
    const query = __cvFormEncode(params);
    if (query) target += (target.includes("?") ? "&" : "?") + query;
  }
  const headers = __cvNormalizeHeaders(opts.headers || opts.header);
  const hasHeader = function (name) {
    return Object.keys(headers).some((k) => k.toLowerCase() === name);
  };
  if (!hasHeader("user-agent")) headers["User-Agent"] = __cvUserAgent;
  const cookie = jar.header(target.replace(/^ws/, "http"));
  if (cookie && !hasHeader("cookie")) headers["Cookie"] = cookie;
  let heartbeatMs = 0;
  let heartbeatMessage = __cvStr(opts.pingMessage || "");
  const heartbeat = opts.heartbeat !== undefined ? opts.heartbeat
    : opts.pingInterval;
  if (typeof heartbeat === "number") heartbeatMs = heartbeat;
  else if (__cvObj(heartbeat)) {
    heartbeatMs = Number(heartbeat.interval || heartbeat.ms) || 0;
    heartbeatMessage = __cvStr(heartbeat.message || heartbeat.data ||
      heartbeatMessage);
  } else if (heartbeat === false) heartbeatMs = -1;
  let reconnect = false;
  let reconnectDelayMs = 0;
  let reconnectMaxDelayMs = 0;
  let reconnectMaxAttempts = 0;
  if (opts.reconnect === true) {
    reconnect = true;
    reconnectDelayMs = Number(opts.reconnectDelayMs ||
      opts.reconnectDelay) || 0;
    reconnectMaxDelayMs = Number(opts.reconnectMaxDelayMs) || 0;
    reconnectMaxAttempts = Number(opts.reconnectMaxAttempts) || 0;
  }
  else if (__cvObj(opts.reconnect)) {
    reconnect = opts.reconnect.enabled !== false;
    reconnectDelayMs = Number(opts.reconnect.delay ||
      opts.reconnect.delayMs || opts.reconnect.interval) || 0;
    reconnectMaxDelayMs = Number(opts.reconnect.maxDelay ||
      opts.reconnect.maxDelayMs) || 0;
    reconnectMaxAttempts = Number(opts.reconnect.maxAttempts ||
      opts.reconnect.attempts) || 0;
  }
  const protocols = Array.isArray(opts.protocols) ? opts.protocols.map(__cvStr)
    : (opts.protocol || opts.subprotocol
      ? [__cvStr(opts.protocol || opts.subprotocol)] : []);
  const initial = __cvWsInitial(opts.data !== undefined ? opts.data
    : opts.body !== undefined ? opts.body
    : opts.message !== undefined ? opts.message : opts.send);
  return {target, normalized: {
    headers,
    timeoutMs: Number(opts.callTimeout || opts.timeout) || 0,
    heartbeatMs, heartbeatMessage, reconnect, reconnectDelayMs,
    reconnectMaxDelayMs, reconnectMaxAttempts, protocols, initial,
  }};
}
function __cvWsConnect(url, options, jar, listener) {
  if (typeof host.__wsConnect !== "function") {
    throw new Error("catvod 兼容层暂不支持 WebSocket");
  }
  const prepared = __cvWsOptions(url, options, jar);
  const socket = {
    id: 0, readyState: 0,
    get isOpen() { return socket.readyState === 1; },
    send(data) {
      if (typeof data === "string") return host.__wsSend(socket.id, data, "");
      if (data instanceof Uint8Array || data instanceof ArrayBuffer ||
          (ArrayBuffer.isView && ArrayBuffer.isView(data))) {
        return host.__wsSend(socket.id, "",
          host.base64Encode(__cvBytes(data)));
      }
      return host.__wsSend(socket.id, JSON.stringify(data), "");
    },
    close() {
      socket.readyState = 3;
      __cvWsSockets.delete(socket);
      host.__wsClose(socket.id);
    },
    cancel() { socket.close(); },
  };
  socket.id = host.__wsConnect(prepared.target,
    JSON.stringify(prepared.normalized), function (raw) {
      const event = {type: raw.type, code: raw.code, reason: raw.reason,
        error: raw.error, attempt: raw.attempt, delayMs: raw.delayMs};
      if (raw.type === "open") socket.readyState = 1;
      if (raw.type === "message") {
        event.content = raw.binary
          ? host.base64Decode(raw.contentBase64 || "") : raw.content;
        event.data = event.content;
      }
      if (raw.type === "close") {
        socket.readyState = 3;
        __cvWsSockets.delete(socket);
      }
      if (typeof listener === "function") listener(socket, event);
    });
  __cvWsSockets.add(socket);
  return socket;
}
function __cvWsCloseAll() {
  for (const socket of Array.from(__cvWsSockets)) socket.close();
}

function __cvMakeNet(jar, isSession) {
  const cache = new Map();
  const netSockets = new Set();
  const net = {
    getUserAgent() { return __cvUserAgent; },
    sleep(ms) {
      return new Promise(function (resolve) { setTimeout(resolve, Math.max(0, Number(ms) || 0)); });
    },
    getCookie(url) { return jar.get(url); },
    setCookie(url, cookie) { return jar.set(url, cookie); },
    removeCookie(url, name) { return jar.remove(url, name); },
    clearCookies(url) { return jar.clear(url); },
    session() { return __cvMakeNet(__cvCookieJar(), true); },
    fetch(url, options) { return __cvFetch(url, options); },
    get(url, options) { return net.req(url, Object.assign({}, options || {}, {method: "GET"})); },
    post(url, body, options) {
      const opts = Object.assign({}, options || {}, {method: "POST"});
      if (body !== undefined) opts.body = body;
      return net.req(url, opts);
    },
    req(url, options) {
      const opts = __cvObj(options) ? options : {};
      // req({url, method, headers, body}) 对象形态与 req(url, options) 等价。
      if (__cvObj(url) && url.url) return net.req(url.url, url);
      let target = __cvResolveUrl(__cvStr(url));
      const params = __cvObj(opts.params) ? opts.params
        : (__cvObj(opts.query) ? opts.query : null);
      if (params) {
        const query = __cvFormEncode(params);
        if (query) target += (target.includes("?") ? "&" : "?") + query;
      }
      const headers = __cvNormalizeHeaders(opts.headers || opts.header);
      const hasHeader = function (name) {
        return Object.keys(headers).some((k) => k.toLowerCase() === name);
      };
      if (!hasHeader("user-agent")) headers["User-Agent"] = __cvUserAgent;
      let body = opts.body !== undefined ? opts.body : opts.data;
      let postType = __cvStr(opts.postType || "").toLowerCase();
      if (body === undefined && __cvObj(opts.form)) {
        body = opts.form;
        postType = postType || "form";
      }
      if (body === undefined && opts.json !== undefined) body = opts.json;
      if (body !== undefined && body !== null &&
          typeof body !== "string" && typeof body !== "object") {
        body = __cvStr(body);
      }
      if (body !== undefined && body !== null && typeof body === "object" &&
          !(body instanceof Uint8Array) && !(body instanceof ArrayBuffer)) {
        if (postType === "form") {
          body = __cvFormEncode(body);
          if (!hasHeader("content-type")) headers["Content-Type"] = "application/x-www-form-urlencoded";
        } else if (postType === "form-data") {
          const packed = __cvMultipart(body);
          body = packed.body;
          if (!hasHeader("content-type")) headers["Content-Type"] = packed.contentType;
        } else {
          body = JSON.stringify(body);
          if (!hasHeader("content-type")) headers["Content-Type"] = "application/json; charset=utf-8";
        }
      }
      {
        // 协议头对齐 FongMi（与 Python 侧同口径）：共享 jar 的
        // Cookie 缺省不带，cookie:true 才带入，免得历次响应攒的
        // Cookie 污染签名请求；net.session() 隔离会话自动带。
        // opts.cookie 为字符串时按显式 Cookie 头发送。
        if (!hasHeader("cookie")) {
          if (typeof opts.cookie === "string" && opts.cookie) {
            headers["Cookie"] = opts.cookie;
          } else if (isSession || opts.cookie === true) {
            const owned = jar.header(target);
            if (owned) headers["Cookie"] = owned;
          }
        }
      }
      const request = {
        method: __cvStr(opts.method || (body !== undefined && body !== null ? "POST" : "GET")),
        url: target,
        headers,
        body: body === undefined || body === null ? undefined
          : (typeof body === "string" || body instanceof Uint8Array || body instanceof ArrayBuffer
            ? body : __cvStr(body)),
        binary: true,
        timeoutMs: Number(opts.callTimeout || opts.timeout) || 0,
        followRedirects: opts.redirect !== false && opts.redirect !== 0,
        noRedirect: opts.redirect === false || opts.redirect === 0,
        anyStatus: true,
      };
      __cvLastUrl = target;
      return new Promise(function (resolve) {
        host.__asyncFetch(request, function (response) {
          const responseHeaders = {};
          for (const key of Object.keys(response.headers || {})) {
            const values = response.headers[key] || [];
            responseHeaders[key.toLowerCase()] = values.join(", ");
            if (key.toLowerCase() === "set-cookie") {
              jar.store(response.url || target, values);
            }
          }
          const bytes = response.body instanceof Uint8Array
            ? response.body : host.utf8Encode(__cvStr(response.body));
          const mode = Number(opts.buffer) || 0;
          let content;
          if (mode === 1) content = Array.from(bytes).map((b) => b > 127 ? b - 256 : b);
          else if (mode === 2) content = host.base64Encode(bytes);
          else if (mode === 3) content = bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
          else {
            const charset = __cvStr(opts.charset || "").toLowerCase() ||
              ((responseHeaders["content-type"] || "").match(/charset=([\w-]+)/i) || [])[1] || "";
            content = charset && host.decodeText
              ? host.decodeText(bytes, charset) : host.utf8Decode(bytes);
          }
          const finalUrl = response.url || target;
          __cvLastUrl = finalUrl;
          resolve({
            code: response.status,
            status: response.status,
            ok: response.status >= 200 && response.status < 300 && !response.error,
            content,
            body: content,
            headers: responseHeaders,
            header: responseHeaders,
            url: finalUrl,
            contentType: responseHeaders["content-type"] || "",
            error: response.error || undefined,
            text() {
              return Promise.resolve(typeof content === "string"
                ? content : host.utf8Decode(__cvBytes(content)));
            },
            json() {
              return this.text().then((text) => JSON.parse(text));
            },
          });
        });
      });
    },
    async json(url, options) {
      const response = await net.req(url, options);
      if (response.error) throw new Error(response.error);
      if (response.code < 200 || response.code >= 300) throw new Error("HTTP " + response.code);
      return JSON.parse(typeof response.content === "string"
        ? response.content : host.utf8Decode(__cvBytes(response.content)));
    },
    async batch(requests, limit) {
      const list = Array.isArray(requests) ? requests : [];
      return __cvLimit(list, limit, function (item) {
        return net.req(item.url, item.options || item);
      });
    },
    async map(items, mapper, limit) {
      const list = Array.isArray(items) ? items : [];
      return __cvLimit(list, limit, function (item, index) { return mapper(item, index); });
    },
    async cached(key, options, producer) {
      const opts = __cvObj(options) ? options : {};
      const hit = cache.get(key);
      if (hit && hit.expires > Date.now()) return hit.value;
      const value = await producer();
      cache.set(key, {value, expires: Date.now() + (Number(opts.ttl) || 60000)});
      return value;
    },
    peek(key) {
      const hit = cache.get(key);
      return hit && hit.expires > Date.now() ? hit.value : null;
    },
    async refresh(key, options, producer) {
      const opts = __cvObj(options) ? options : {};
      const value = await producer();
      cache.set(key, {value, expires: Date.now() + (Number(opts.ttl) || 60000)});
      return value;
    },
    clearCache(key) {
      if (key === undefined) cache.clear();
      else cache.delete(key);
    },
    async download(url, options) {
      // 降级：拉回内容返回，不落盘（爬虫多用它取文本/图片字节）。
      const response = await net.req(url, Object.assign({}, options || {}, {buffer: 2}));
      if (response.error) throw new Error(response.error);
      return response;
    },
    async openStream(url, options) {
      // 缓冲实现：整段拉回后分块读（非真流式，语义兼容）。
      const response = await net.req(url, Object.assign({}, options || {}, {buffer: 3}));
      if (response.error) throw new Error(response.error);
      const bytes = new Uint8Array(response.content);
      let offset = 0;
      return {
        code: response.code, headers: response.headers,
        contentType: response.contentType,
        async read(size) {
          if (offset >= bytes.length) return null;
          const n = Math.max(1, Math.min(1048576, Number(size) || 65536));
          const chunk = bytes.slice(offset, offset + n);
          offset += chunk.length;
          return chunk.buffer.slice(chunk.byteOffset, chunk.byteOffset + chunk.byteLength);
        },
        close() { offset = bytes.length; },
      };
    },
    async stream(source, options) {
      // net.stream(url) -> {code,contentType,stream,headers} 供 proxy 回传；
      // net.stream(asyncGenerator) -> 收集为字节数组的 stream 标记。
      if (typeof source === "string") {
        const reader = await net.openStream(source, options);
        const chunks = [];
        let chunk;
        while ((chunk = await reader.read()) !== null) chunks.push(new Uint8Array(chunk));
        const total = chunks.reduce((n, c) => n + c.length, 0);
        const bytes = new Uint8Array(total);
        let at = 0;
        for (const c of chunks) { bytes.set(c, at); at += c.length; }
        return {code: reader.code, contentType: reader.contentType,
          headers: reader.headers, stream: bytes};
      }
      const chunks = [];
      for await (const part of source) chunks.push(new Uint8Array(part));
      const total = chunks.reduce((n, c) => n + c.length, 0);
      const bytes = new Uint8Array(total);
      let at = 0;
      for (const c of chunks) { bytes.set(c, at); at += c.length; }
      return {code: 200, contentType: "application/octet-stream", headers: {}, stream: bytes};
    },
    close() {
      for (const socket of Array.from(netSockets)) socket.close();
    },
    connect(url, options, listener) {
      const socket = __cvWsConnect(url, options, jar, listener);
      netSockets.add(socket);
      const close = socket.close;
      socket.close = function () { netSockets.delete(socket); close(); };
      return socket;
    },
    ws(url, options) {
      // 单次交换：握手成功 code=101，发初始消息，首个完整消息后关闭。
      const opts = __cvObj(options) ? options : {};
      const timeoutMs = Number(opts.callTimeout || opts.timeout) || 15000;
      return new Promise(function (resolve) {
        let settled = false;
        const finish = function (value) {
          if (!settled) { settled = true; resolve(value); }
        };
        const timer = setTimeout(function () {
          socket.close();
          finish({code: 0, content: "", headers: {}, url: __cvStr(url),
            error: "WebSocket 超时"});
        }, timeoutMs);
        const socket = net.connect(url,
          Object.assign({}, opts, {reconnect: false}),
          function (sock, event) {
            if (event.type === "message") {
              clearTimeout(timer);
              sock.close();
              let content = event.content;
              const mode = Number(opts.buffer) || 0;
              if (mode === 3 && typeof content === "string") {
                const bytes = host.utf8Encode(content);
                content = bytes.buffer.slice(bytes.byteOffset,
                  bytes.byteOffset + bytes.byteLength);
              } else if (mode === 1) {
                content = Array.from(__cvBytes(content))
                  .map((b) => b > 127 ? b - 256 : b);
              } else if (mode === 2) {
                content = host.base64Encode(__cvBytes(content));
              }
              finish({code: 101, content, headers: {},
                url: __cvStr(url)});
            } else if (event.type === "error") {
              clearTimeout(timer);
              sock.close();
              finish({code: event.code || 0, content: "", headers: {},
                url: __cvStr(url), error: event.error || "WebSocket 失败"});
            } else if (event.type === "close") {
              clearTimeout(timer);
              finish({code: event.code || 0, content: "", headers: {},
                url: __cvStr(url),
                error: "WebSocket 已关闭" +
                  (event.reason ? "：" + event.reason : "")});
            }
          });
      });
    },
  };
  return net;
}
async function __cvLimit(list, limit, worker) {
  const width = Math.max(1, Math.min(8, Number(limit) || 4));
  const results = new Array(list.length);
  let next = 0;
  async function run() {
    while (next < list.length) {
      const index = next++;
      results[index] = await worker(list[index], index);
    }
  }
  await Promise.all(Array.from({length: Math.min(width, list.length)}, run));
  return results;
}
function __cvMakeLocal() {
  const prefix = "catvod:";
  const local = {
    get(key) {
      const raw = host.cacheGet(prefix + __cvStr(key));
      if (raw === null || raw === undefined) return null;
      try { return JSON.parse(raw); } catch (_) { return raw; }
    },
    set(key, value) {
      host.cacheSet(prefix + __cvStr(key),
        JSON.stringify(value === undefined ? null : value), 0);
    },
    delete(key) { host.cacheSet(prefix + __cvStr(key), null, 0); },
    remove(key) { local.delete(key); },
    has(key) {
      if (host.__cacheKeys) return host.__cacheKeys(prefix).includes(__cvStr(key));
      return host.cacheGet(prefix + __cvStr(key)) !== null &&
        host.cacheGet(prefix + __cvStr(key)) !== undefined;
    },
    keys() {
      if (!host.__cacheKeys) return [];
      // 内部键（cookie jar、host.cache）不冒充爬虫 local 键。
      return host.__cacheKeys(prefix).filter((key) =>
        key !== "__cookies" && !key.startsWith("wvhost:"));
    },
    clear() {
      for (const key of local.keys()) local.delete(key);
    },
  };
  return local;
}

// ---- host.* 兼容面（.wv.js）与 catvod dialog/js 面 ----
// 能真做的真做：cache（持久化，强于文档的进程内存）、cookies（与
// net.req 同一 jar）、fetch（res.doc/json/text/headers.get）、log、
// sniff（静态抓页提取媒体直链，含 iframe 一层）、page（静态当前页）。
// 无 UI 降级：dialog 按文档取消语义同步返回、toast 只记日志、
// window 只维护可见状态与当前页地址（不渲染、不人工登录）。
// player.open 记录待播并回规范化结果，resolveMedia 会接住它。
const __cvSharedNet = __cvMakeNet(__cvCookieJar());
const __cvSharedLocal = __cvMakeLocal();
const __cvCacheMemory = new Map();
const __cvHostCache = {
  get(key, fallback) {
    const name = __cvStr(key);
    if (__cvCacheMemory.has(name)) return __cvCacheMemory.get(name);
    if (__cvHostCache.has(name)) return __cvSharedLocal.get("wvhost:" + name);
    return fallback !== undefined ? fallback : null;
  },
  set(key, value) {
    const name = __cvStr(key);
    __cvCacheMemory.set(name, value);
    try {
      __cvSharedLocal.set("wvhost:" + name, value === undefined ? null : value);
    } catch (_) {
      // 不可 JSON 序列化/超限：保留内存值，本实例内仍可读。
    }
    return true;
  },
  remove(key) {
    const name = __cvStr(key);
    const existed = __cvHostCache.has(name);
    __cvCacheMemory.delete(name);
    try { __cvSharedLocal.delete("wvhost:" + name); } catch (_) {}
    return existed;
  },
  clear() {
    __cvCacheMemory.clear();
    if (host.__cacheDeletePrefix) host.__cacheDeletePrefix("catvod:wvhost:");
    else for (const key of __cvHostCache.keys()) __cvHostCache.remove(key);
  },
  has(key) {
    const name = __cvStr(key);
    if (__cvCacheMemory.has(name)) return true;
    return host.__cacheKeys
      ? host.__cacheKeys("catvod:wvhost:").includes(name)
      : __cvSharedLocal.get("wvhost:" + name) !== null;
  },
  keys() {
    const names = new Set(__cvCacheMemory.keys());
    if (host.__cacheKeys) {
      for (const key of host.__cacheKeys("catvod:wvhost:")) names.add(key);
    }
    return Array.from(names);
  },
};
function __cvToastShow(message, duration) {
  __cvLog("[toast" + (duration ? ":" + __cvStr(duration) : "") + "] " +
    __cvStr(message));
}
const __cvToast = function (message, duration) { __cvToastShow(message, duration); };
__cvToast.show = __cvToastShow;
const __cvDialog = Object.assign(function (options, callback) {
  // 新版 this.dialog(options, callback)：无 UI 按取消返回 null。
  __cvLog("[dialog 降级：无交互界面]", options || "");
  return Promise.resolve(null);
}, {
  // catvod 新版面：无交互界面，Promise<null> 让爬虫走默认分支。
  show(options) {
    __cvLog("[dialog.show 降级：无交互界面]", options || "");
    return Promise.resolve(null);
  },
  // .wv.js 面：同步取消语义（await 同样可用）。
  password(title, message) {
    __cvLog("[dialog.password 降级：按取消返回空串]", title || "", message || "");
    return "";
  },
  input(title, message, defaultValue) {
    __cvLog("[dialog.input 降级：按取消返回空串]", title || "", message || "");
    return "";
  },
  confirm(title, message) {
    __cvLog("[dialog.confirm 降级：按取消返回 false]", title || "", message || "");
    return false;
  },
  alert(title, message) {
    __cvLog("[dialog.alert 降级：仅记日志]", title || "", message || "");
  },
  select(title, message, options) {
    __cvLog("[dialog.select 降级：按取消返回 -1]", title || "", message || "");
    return -1;
  },
  custom(title, message, defaultValue, confirmText, cancelText, leftButton, isPassword) {
    __cvLog("[dialog.custom 降级：按取消返回空 button/input]", title || "", message || "");
    return {button: "", input: ""};
  },
  toast(message, duration) { __cvToastShow(message, duration); },
});
const __cvWindowState = {visible: false};
const __cvHostWindow = {
  show(url) {
    __cvWindowState.visible = true;
    if (url) {
      __cvSetCurrentPage(__cvResolveUrl(__cvStr(url)));
      __cvLog("[window.show 降级：无 WebView，仅记录当前页]", __cvCurrentPage.url);
    }
    return true;
  },
  hide() { __cvWindowState.visible = false; return true; },
  close() { __cvWindowState.visible = false; return true; },
  visible() { return __cvWindowState.visible; },
  isVisible() { return __cvWindowState.visible; },
};
const __cvHostCookies = {
  get(url) { return __cvCookieJar().get(url); },
  set(url, cookie) { return __cvCookieJar().set(url, cookie); },
  remove(url, name) { return __cvCookieJar().remove(url, name); },
  clear(url) { return __cvCookieJar().clear(url); },
};
if (typeof globalThis.Headers === "undefined") {
  globalThis.Headers = class {
    constructor(init) { this.__cvHeaders = __cvNormalizeHeaders(init); }
    get(name) {
      const key = Object.keys(this.__cvHeaders)
        .find((item) => item.toLowerCase() === __cvStr(name).toLowerCase());
      return key ? this.__cvHeaders[key] : null;
    }
    set(name, value) { this.__cvHeaders[__cvStr(name)] = __cvStr(value); }
    append(name, value) {
      const old = this.get(name);
      this.set(name, old ? old + ", " + __cvStr(value) : __cvStr(value));
    }
    has(name) { return this.get(name) !== null; }
    delete(name) {
      for (const key of Object.keys(this.__cvHeaders)) {
        if (key.toLowerCase() === __cvStr(name).toLowerCase()) {
          delete this.__cvHeaders[key];
        }
      }
    }
    forEach(callback) {
      for (const key of Object.keys(this.__cvHeaders)) {
        callback(this.__cvHeaders[key], key.toLowerCase(), this);
      }
    }
  };
}
async function __cvFetch(url, options) {
  const opts = __cvObj(options) ? options : {};
  // fetch(Request 形态) / fetch({url,...}) 容错。
  let target = url;
  let merged = opts;
  if (__cvObj(url) && url.url) {
    target = url.url;
    merged = Object.assign({}, url, opts);
  }
  const response = await __cvSharedNet.req(__cvStr(target), merged);
  const text = typeof response.content === "string"
    ? response.content : host.utf8Decode(__cvBytes(response.content));
  const responseHeaders = response.headers || {};
  return {
    status: response.code,
    ok: response.ok,
    url: response.url,
    body: text,
    content: text,
    error: response.error || "",
    headers: {
      get(name) {
        const value = responseHeaders[__cvStr(name).toLowerCase()];
        return value === undefined ? null : value;
      },
      has(name) { return __cvStr(name).toLowerCase() in responseHeaders; },
      forEach(callback) {
        for (const key of Object.keys(responseHeaders)) {
          callback(responseHeaders[key], key, this);
        }
      },
    },
    doc: __cvParseDocument(text, response.url),
    text() { return Promise.resolve(text); },
    json() { return Promise.resolve().then(() => JSON.parse(text)); },
    arrayBuffer() {
      const bytes = host.utf8Encode(text);
      return Promise.resolve(bytes.buffer.slice(
        bytes.byteOffset, bytes.byteOffset + bytes.byteLength));
    },
  };
}
function __cvMediaCandidates(html, pageUrl, pattern) {
  const text = __cvStr(html)
    .replace(/\\\//g, "/").replace(/&amp;/g, "&").replace(/\\u0026/g, "&");
  const found = [];
  const seen = new Set();
  const push = function (raw) {
    const cleaned = __cvStr(raw).replace(/["'<>\\]+$/g, "").trim();
    if (!cleaned) return;
    const absolute = __cvResolveUrl(cleaned, pageUrl);
    if (!/^https?:\/\//i.test(absolute) || seen.has(absolute)) return;
    seen.add(absolute);
    found.push(absolute);
  };
  for (const match of text.matchAll(/https?:\/\/[^\s"'<>\\]+/g)) push(match[0]);
  for (const match of text.matchAll(/(?:src|href|url|file)\s*[:=]\s*["']([^"']+)["']/gi)) {
    push(match[1]);
  }
  let matcher = null;
  if (pattern) {
    try { matcher = new RegExp(__cvStr(pattern), "i"); } catch (_) {}
  }
  const isMedia = function (candidate) {
    let path = candidate;
    try { path = host.parseUrl(candidate).path; } catch (_) {}
    if (/\.(ts|jpg|jpeg|png|gif|webp|svg|ico|css|js|json|woff2?|ttf)(\?|$)/i.test(path)) {
      return false;
    }
    if (matcher) return matcher.test(candidate);
    return /\.(m3u8|mp4|mkv|flv|mov|webm|m4v|avi|mpd)(\?|$)/i.test(path) ||
      /manifest/i.test(candidate);
  };
  const rank = function (candidate) {
    if (/\.m3u8(\?|$)/i.test(candidate)) return 0;
    if (/\.mpd(\?|$)/i.test(candidate)) return 1;
    if (/\.mp4(\?|$)/i.test(candidate)) return 2;
    return 3;
  };
  return found.filter(isMedia).sort((a, b) => rank(a) - rank(b));
}
function __cvSniffPage(url, headers, pattern, timeoutMs, depth) {
  const jar = __cvCookieJar();
  const requestHeaders = __cvNormalizeHeaders(headers);
  const hasHeader = (name) =>
    Object.keys(requestHeaders).some((key) => key.toLowerCase() === name);
  if (!hasHeader("user-agent")) requestHeaders["User-Agent"] = __cvUserAgent;
  const owned = jar.header(url);
  if (owned && !hasHeader("cookie")) requestHeaders["Cookie"] = owned;
  let response;
  try {
    response = __cvHostFetch({
      method: "GET", url, headers: requestHeaders, binary: false,
      timeoutMs: timeoutMs || 15000, followRedirects: true, anyStatus: true,
    });
  } catch (error) {
    __cvLog("[sniff 抓页失败]", url, String(error && error.message || error));
    return null;
  }
  const finalUrl = response.url || url;
  __cvLastUrl = finalUrl;
  const responseHeaders = response.headers || {};
  for (const key of Object.keys(responseHeaders)) {
    if (key.toLowerCase() === "set-cookie") {
      jar.store(finalUrl, responseHeaders[key] || []);
    }
  }
  const html = __cvStr(response.body);
  const candidates = __cvMediaCandidates(html, finalUrl, pattern);
  if (candidates.length > 0) return candidates[0];
  if (depth < 1) {
    const frames = [];
    for (const match of html.matchAll(/<(?:iframe|frame)\b[^>]*\bsrc\s*=\s*["']([^"']+)["']/gi)) {
      frames.push(__cvResolveUrl(match[1], finalUrl));
      if (frames.length >= 3) break;
    }
    for (const frame of frames) {
      const found = __cvSniffPage(frame, headers, pattern, timeoutMs, depth + 1);
      if (found) return found;
    }
  }
  return null;
}
function __cvSniff(url, keyword, pattern, timeout, headers) {
  // 形态：sniff(url, '', pattern, seconds, headers) / sniff(url, pattern)
  // / sniff({url, pattern, headers, timeout})。同步返回（await 亦可），
  // 静态抓页提取，不执行页面 JS；找不到返回 null 让爬虫走 wvplayer。
  let target = url;
  let matchPattern = pattern;
  let requestHeaders = headers;
  let timeoutMs = Number(timeout) > 0 ? Number(timeout) * 1000 : 15000;
  if (__cvObj(url)) {
    target = url.url || url.href || "";
    matchPattern = url.pattern || url.keyword || url.match || "";
    requestHeaders = url.headers || url.header || {};
    if (Number(url.timeout) > 0) {
      timeoutMs = Number(url.timeout) > 300
        ? Number(url.timeout) : Number(url.timeout) * 1000;
    }
  } else if (pattern === undefined && typeof keyword === "string" && keyword) {
    matchPattern = keyword;
  }
  target = __cvResolveUrl(__cvStr(target));
  if (!/^https?:\/\//i.test(target)) return null;
  const direct = __cvMediaCandidates(target, target, matchPattern);
  if (direct.length > 0 && direct[0] === target) {
    return {parse: 0, url: target, header: __cvNormalizeHeaders(requestHeaders)};
  }
  const found = __cvSniffPage(target, requestHeaders, matchPattern,
    Math.min(timeoutMs, 30000), 0);
  if (!found) return null;
  return {parse: 0, url: found, header: __cvNormalizeHeaders(requestHeaders)};
}
function __cvPageSnapshot() {
  return {
    url: __cvCurrentPage.url,
    href: __cvCurrentPage.url,
    title: __cvCurrentPage.title,
    html: __cvCurrentPage.html,
    content: __cvCurrentPage.html,
    doc: __cvCurrentPage.doc,
  };
}
const __cvHostPage = function () { return __cvPageSnapshot(); };
Object.defineProperties(__cvHostPage, {
  url: {get() { return __cvCurrentPage.url; }},
  href: {get() { return __cvCurrentPage.url; }},
  title: {get() { return __cvCurrentPage.title; }},
  html: {get() { return __cvCurrentPage.html; }},
  content: {get() { return __cvCurrentPage.html; }},
  doc: {get() { return __cvCurrentPage.doc; }},
});
__cvHostPage.open = async function (url, options) {
  const target = __cvResolveUrl(__cvStr(url));
  const response = await __cvSharedNet.req(target, options || {});
  const html = typeof response.content === "string"
    ? response.content : host.utf8Decode(__cvBytes(response.content));
  __cvSetCurrentPage(response.url || target, html);
  return __cvPageSnapshot();
};
__cvHostPage.load = __cvHostPage.open;
__cvHostPage.goto = __cvHostPage.open;
__cvHostPage.reload = function () {
  return __cvCurrentPage.url
    ? __cvHostPage.open(__cvCurrentPage.url) : Promise.resolve(__cvPageSnapshot());
};
__cvHostPage.set = function (url, html) {
  __cvSetCurrentPage(__cvResolveUrl(__cvStr(url)), html || "");
  return __cvPageSnapshot();
};
let __cvPendingPlayer = null;
function __cvNormalizePlayerOptions(options) {
  if (typeof options === "string") return {parse: 0, url: options};
  const opts = __cvObj(options) ? options : {};
  const normalized = Object.assign({}, opts);
  normalized.url = __cvStr(opts.url || opts.src || opts.link || "");
  if (opts.type === "wvplayer" && normalized.parse === undefined) {
    normalized.parse = 1; // 无 WebView 播放器：降级 parse 网页嗅探
  }
  if (normalized.parse === undefined) normalized.parse = 0;
  if (!normalized.header && opts.headers) normalized.header = opts.headers;
  return normalized;
}
const __cvHostPlayer = {
  open(options) {
    const normalized = __cvNormalizePlayerOptions(options);
    __cvPendingPlayer = normalized;
    __cvLog("[player.open] 已记录待播（resolveMedia 接住）", normalized.url);
    return normalized;
  },
};
const __cvJs = {
  eval(code) { return Promise.resolve((0, eval)(__cvStr(code))); },
  run(code) { return __cvJs.eval(code); },
  exec(code) { return __cvJs.eval(code); },
  async load(url, options) {
    const response = await __cvFetch(url, options);
    if (response.error) throw new Error(response.error);
    return (0, eval)(response.body);
  },
};
// 把兼容面挂到宿主对象本身：爬虫裸用 host.* 即此对象；内部原语
// （cacheGet/utf8Encode/__asyncFetch 等）保留不动。
host.cache = __cvHostCache;
host.dialog = __cvDialog;
host.toast = __cvToast;
host.cookies = __cvHostCookies;
host.window = __cvHostWindow;
host.player = __cvHostPlayer;
host.sniff = __cvSniff;
host.page = __cvHostPage;
host.fetch = function (url, options) {
  // 糖果内部同步形态 host.fetch({url,...}) 保留；.wv.js 形态
  // host.fetch(url, options) 走异步真请求。
  if (__cvObj(url) && url.url && options === undefined &&
      (url.binary !== undefined || url.anyStatus !== undefined ||
       url.timeoutMs !== undefined || url.noRedirect !== undefined)) {
    return __cvHostFetch(url);
  }
  return __cvFetch(url, options);
};
host.log = function () { __cvLog.apply(undefined, arguments); };


// ---- 本地代理（proxyUrl/getProxyUrl/js2Proxy + proxy 分发）----
// 宿主 __proxyPort 懒启动 127.0.0.1 随机端口服务，请求分发回
// 爬虫 proxy/proxy2/localProxy（与 Python getProxyUrl 同口径）。
function __cvProxyPort() {
  if (typeof host.__proxyPort !== "function") {
    throw new Error("catvod 兼容层暂不支持本机代理");
  }
  return host.__proxyPort();
}
function __cvProxyUrl(params, local) {
  const merged = {};
  if (__cvObj(params)) {
    for (const key of Object.keys(params)) {
      const value = params[key];
      if (value !== undefined && value !== null) merged[key] = __cvStr(value);
    }
  } else if (params !== undefined && params !== null &&
      typeof params !== "boolean") {
    merged.url = __cvStr(params);
  }
  if (merged.do === undefined) merged.do = "js";
  const siteKey = typeof __cvSiteKey === "string" ? __cvSiteKey : "";
  if (merged.siteKey === undefined && siteKey) merged.siteKey = siteKey;
  let base = "http://127.0.0.1:" + __cvProxyPort() + "/proxy";
  if (local === false && typeof host.__proxyBase === "function") {
    const lan = host.__proxyBase(false);
    if (lan && lan.base) {
      base = lan.base;
      if (lan.token) merged.__cvToken = lan.token;
    }
  }
  const query = Object.keys(merged).map(function (key) {
    return encodeURIComponent(key) + "=" + encodeURIComponent(merged[key]);
  }).join("&");
  return base + "?" + query;
}
// 旧 js2Proxy 形态容错：js2Proxy(params) / js2Proxy(url) /
// js2Proxy(local, siteKey, key, value, ...) / js2Proxy(siteKey, k, v...)。
function __cvJs2Proxy() {
  const args = Array.prototype.slice.call(arguments);
  if (args.length === 0) return __cvProxyUrl();
  if (__cvObj(args[0])) return __cvProxyUrl(args[0]);
  let index = 0;
  let local = true;
  if (typeof args[0] === "boolean") { local = args[0]; index = 1; }
  // siteKey 位置参数不进 params（宿主按本站注入），其后键值成对。
  if (typeof args[index] === "string" && args.length - index > 1 &&
      (args.length - index) % 2 === 1) {
    index++;
  }
  const rest = args.slice(index);
  if (rest.length === 1) return __cvProxyUrl(rest[0], local);
  const params = {};
  for (let i = 0; i + 1 < rest.length; i += 2) {
    params[__cvStr(rest[i])] = rest[i + 1];
  }
  return __cvProxyUrl(params, local);
}
function __cvDanmakuUrl(id) {
  return __cvProxyUrl({type: "danmu", id: __cvStr(id)});
}
// proxy 返回归一化：新数组 [status,mime,body,headers]、旧五格
// （第五格 base64 旗标）、Res 对象 {code,type,content,header}、
// net.stream 的 {code,contentType,stream,headers}、裸 string/bytes。
// body 统一成 body（文本）或 bodyBase64（二进制），供宿主写回。
async function __cvNormalizeProxy(result) {
  let status = 200;
  let mime = "application/octet-stream";
  let body = result;
  let headers = {};
  let base64Flag = false;
  if (Array.isArray(result)) {
    if (result.length > 0 && result[0] !== undefined) status = Number(result[0]) || 200;
    if (result.length > 1 && result[1]) mime = __cvStr(result[1]);
    body = result.length > 2 ? result[2] : "";
    if (result.length > 3 && __cvObj(result[3])) headers = result[3];
    base64Flag = result.length > 4 && !!result[4];
  } else if (__cvObj(result) && (result.stream !== undefined ||
      result.content !== undefined || result.body !== undefined ||
      result.data !== undefined || result.code !== undefined ||
      result.status !== undefined)) {
    status = Number(result.code !== undefined ? result.code : result.status) || 200;
    mime = __cvStr(result.contentType || result.type || result.mime || mime);
    body = result.stream !== undefined ? result.stream
      : result.content !== undefined ? result.content
      : result.body !== undefined ? result.body : result.data;
    headers = result.headers || result.header || {};
    base64Flag = !!result.base64;
  }
  if (body !== null && typeof body === "object" &&
      typeof body.read === "function") {
    // net.openStream reader：整段读回（缓冲语义，同 net.stream）。
    const chunks = [];
    let chunk;
    while ((chunk = await body.read()) !== null && chunk !== undefined) {
      chunks.push(new Uint8Array(chunk));
    }
    if (typeof body.close === "function") body.close();
    const total = chunks.reduce((n, c) => n + c.length, 0);
    const bytes = new Uint8Array(total);
    let at = 0;
    for (const c of chunks) { bytes.set(c, at); at += c.length; }
    body = bytes;
  }
  const outHeaders = {};
  if (__cvObj(headers)) {
    for (const key of Object.keys(headers)) {
      const value = headers[key];
      outHeaders[key] = Array.isArray(value)
        ? value.map(__cvStr) : [__cvStr(value)];
    }
  }
  const out = {status, mime, body: "", bodyBase64: "", headers: outHeaders};
  if (body === undefined || body === null) return out;
  if (typeof body === "string") {
    if (base64Flag) out.bodyBase64 = body.replace(/\s+/g, "");
    else out.body = body;
    return out;
  }
  let bytes;
  if (body instanceof Uint8Array) bytes = body;
  else if (body instanceof ArrayBuffer) bytes = new Uint8Array(body);
  else if (ArrayBuffer.isView && ArrayBuffer.isView(body)) {
    bytes = new Uint8Array(body.buffer, body.byteOffset, body.byteLength);
  } else if (Array.isArray(body)) {
    bytes = new Uint8Array(body.map((v) => Number(v) & 255));
  } else if (__cvObj(body) && typeof body._hex === "string") {
    bytes = host.hexDecode(body._hex);
  } else {
    out.body = __cvStr(body);
    return out;
  }
  out.bodyBase64 = host.base64Encode(bytes);
  return out;
}

// ---- Spider 基类 ----
class Spider {
  constructor() {
    this.net = __cvMakeNet(__cvCookieJar());
    this.local = __cvMakeLocal();
    this.dialog = __cvDialog;
    this.js = __cvJs;
    this.host = host;
    this.cache = __cvHostCache;
    this.cookies = __cvHostCookies;
    this.toast = __cvToast;
    this.fetch = __cvFetch;
    this.sniff = __cvSniff;
    this.siteKey = typeof __cvSiteKey === "string" ? __cvSiteKey : "";
  }
  init(extend) {}
  homeContent(filter) { return {class: []}; }
  homeVideoContent() { return {list: []}; }
  categoryContent(tid, pg, filter, extend) { return {list: [], page: 1, pagecount: 1}; }
  detailContent(ids) { return {list: []}; }
  searchContent(key, quick, pg) { return {list: [], page: 1, pagecount: 1}; }
  playerContent(flag, id, vipFlags) { return {parse: 0, url: ""}; }
  action(value) { return {}; }
  liveContent(url) { return ""; }
  proxy(params) { return [404, "text/plain", ""]; }
  danmaku(id, emit) { return function () {}; }
  manualVideoCheck() { return false; }
  isVideoFormat(url) {
    return /\.(m3u8|mp4|flv|mkv|avi|mov|ts|mpd|webm)(\?|#|$)/i.test(__cvStr(url));
  }
  destroy() {}
  proxyUrl(params, local) { return __cvProxyUrl(params, local); }
  getProxyUrl(params, local) { return __cvProxyUrl(params, local); }
  getProxy(local) { return __cvProxyUrl(null, local !== false); }
  js2Proxy() { return __cvJs2Proxy.apply(undefined, arguments); }
  danmakuUrl(id) { return __cvDanmakuUrl(id); }
  getDanmakuUrl(id) { return __cvDanmakuUrl(id); }
  getPort() { return __cvProxyPort(); }
}

const __catvod = {
  Spider,
  aesX,
  sha256X,
  md5X,
  randomX,
  htmlQuery,
  page,
  link,
  net: __cvSharedNet,
  local: __cvSharedLocal,
  dialog: __cvDialog,
  js: __cvJs,
  host,
  cache: __cvHostCache,
  cookies: __cvHostCookies,
  toast: __cvToast,
  fetch: __cvFetch,
  sniff: __cvSniff,
  proxyUrl: __cvProxyUrl,
  getProxyUrl(params, local) { return __cvProxyUrl(params, local); },
  getProxy(local) { return __cvProxyUrl(null, local !== false); },
  js2Proxy: __cvJs2Proxy,
  danmakuUrl: __cvDanmakuUrl,
  getDanmakuUrl: __cvDanmakuUrl,
  getPort: __cvProxyPort,
  joinUrl(parent, child) { return __cvResolveUrl(__cvStr(child), __cvStr(parent)); },
};

// 默认 import 形态容错：import catvod from "catvod" 后既可 new catvod()
// 也可 catvod.Spider / catvod.net。
Spider.Spider = Spider;
Spider.net = __cvSharedNet;
Spider.local = __cvSharedLocal;
Spider.dialog = __cvDialog;
Spider.js = __cvJs;
Spider.host = host;

// 旧式全局（FongMi QuickJS / .wv.js WebView 注入面）：req/local/fetch/
// sniff/host/net/dialog/js 与工具函数。只补缺失，不覆盖爬虫自有定义
// （爬虫在内层作用域声明同名 const/var 时自然遮蔽全局属性）。
const __cvGlobals = {
  req: __cvSharedNet.req,
  local: __cvSharedLocal,
  net: __cvSharedNet,
  dialog: __cvDialog,
  js: __cvJs,
  host,
  fetch: __cvFetch,
  sniff: __cvSniff,
  aesX,
  sha256X,
  md5X,
  randomX,
  htmlQuery,
  page,
  link,
  getProxyUrl(params, local) { return __cvProxyUrl(params, local); },
  js2Proxy: __cvJs2Proxy,
  getPort: __cvProxyPort,
  getDanmakuUrl: __cvDanmakuUrl,
  getCookie(url) { return __cvCookieJar().get(url); },
  setCookie(url, cookie) { return __cvCookieJar().set(url, cookie); },
  sleep(ms) { return __cvSharedNet.sleep(ms); },
  ws(url, options) { return __cvSharedNet.ws(url, options); },
  connect(url, options, listener) {
    return __cvSharedNet.connect(url, options, listener);
  },
};
for (const name of Object.keys(__cvGlobals)) {
  if (typeof globalThis[name] === "undefined") globalThis[name] = __cvGlobals[name];
}
if (typeof globalThis.navigator === "undefined") {
  globalThis.navigator = {userAgent: __cvUserAgent, language: "zh-CN"};
}
if (typeof globalThis.location === "undefined") {
  const location = {
    assign(url) { return __cvHostPage.open(url); },
    replace(url) { return __cvHostPage.open(url); },
    reload() { return __cvHostPage.reload(); },
    toString() { return __cvCurrentPage.url; },
  };
  Object.defineProperties(location, {
    href: {
      get() { return __cvCurrentPage.url; },
      set(url) { __cvSetCurrentPage(__cvResolveUrl(__cvStr(url))); },
    },
    origin: {get() {
      try {
        const parsed = host.parseUrl(__cvCurrentPage.url);
        return parsed.scheme && parsed.host ? parsed.scheme + "://" + parsed.host : "";
      } catch (_) { return ""; }
    }},
    pathname: {get() {
      try { return host.parseUrl(__cvCurrentPage.url).path || "/"; }
      catch (_) { return "/"; }
    }},
    search: {get() {
      try {
        const query = host.parseUrl(__cvCurrentPage.url).query;
        return query ? "?" + query : "";
      } catch (_) { return ""; }
    }},
    hostname: {get() {
      try { return host.parseUrl(__cvCurrentPage.url).hostname || ""; }
      catch (_) { return ""; }
    }},
  });
  globalThis.location = location;
}
if (typeof globalThis.document === "undefined") {
  const emptyDoc = () => __cvWrapDocument(
    {tag: "html", attrs: {}, children: [{tag: "head", attrs: {}, children: []},
      {tag: "body", attrs: {}, children: []}]}, __cvCurrentPage.url);
  const documentFacade = {
    querySelector(selector) {
      return (__cvCurrentPage.doc || emptyDoc()).querySelector(selector);
    },
    querySelectorAll(selector) {
      return (__cvCurrentPage.doc || emptyDoc()).querySelectorAll(selector);
    },
    getElementById(id) {
      return (__cvCurrentPage.doc || emptyDoc()).getElementById(id);
    },
    getElementsByTagName(tag) {
      return (__cvCurrentPage.doc || emptyDoc()).getElementsByTagName(tag);
    },
    getElementsByClassName(name) {
      return (__cvCurrentPage.doc || emptyDoc()).getElementsByClassName(name);
    },
    fixUrl(value) { return __cvResolveUrl(value); },
    createElement(tag) { return emptyDoc().createElement(tag); },
  };
  Object.defineProperties(documentFacade, {
    title: {get() { return __cvCurrentPage.title; }},
    URL: {get() { return __cvCurrentPage.url; }},
    location: {get() { return globalThis.location; }},
    body: {get() { return (__cvCurrentPage.doc || emptyDoc()).body; }},
    head: {get() { return (__cvCurrentPage.doc || emptyDoc()).head; }},
    documentElement: {get() {
      return (__cvCurrentPage.doc || emptyDoc()).documentElement;
    }},
    cookie: {
      get() {
        return __cvCurrentPage.url ? __cvCookieJar().header(__cvCurrentPage.url) : "";
      },
      set(value) {
        if (__cvCurrentPage.url) {
          __cvCookieJar().store(__cvCurrentPage.url, [__cvStr(value)]);
        }
      },
    },
  });
  globalThis.document = documentFacade;
}
if (typeof globalThis.window === "undefined") globalThis.window = globalThis;

// ---- 五入口适配器：Spider -> 糖果标准模块函数 ----
function __cvStripHtml(text) {
  return __cvStr(text).replace(/<[^>]*>/g, "").trim();
}
function __cvDrama(vod) {
  const item = __cvObj(vod) ? vod : {};
  const sourceId = __cvStr(item.vod_id);
  return {
    id: host.dramaId(sourceId),
    sourceId,
    title: __cvStripHtml(item.vod_name),
    cover: __cvStr(item.vod_pic),
    remark: __cvStr(item.vod_remarks),
    category: __cvStr(item.vod_class || item.type_name),
    desc: __cvStripHtml(item.vod_content),
    score: __cvStr(item.vod_score),
    onlineDate: __cvStr(item.vod_year),
    episodes: Number(item.vod_total) || 0,
  };
}
function __cvPageResult(result, pg) {
  const data = __cvObj(result) ? result : {};
  const list = Array.isArray(data.list) ? data.list : [];
  const current = Number(data.page) || Number(pg) || 1;
  const pageCount = Number(data.pagecount) || 0;
  const limit = Number(data.limit) || 20;
  return {
    items: list.map(__cvDrama).filter((item) => item.sourceId && item.title),
    hasMore: pageCount > 0 ? current < pageCount : list.length >= limit,
  };
}
function __cvParseEntry(value) {
  if (typeof value === "string") {
    try { return JSON.parse(value); } catch (_) { return {}; }
  }
  return value;
}
function __catvodAdapt(SpiderClass, extend) {
  // 形态：Spider 子类（新）、__jsEvalReturn 工厂/五入口对象（旧）、
  // .wv.js 顶层函数（homeContent 等 + routes/baseUrl，由 Go 变换捕获）、
  // module.exports/exports 五入口对象。
  let spider = null;
  let routes = null;
  const isClass = typeof SpiderClass === "function" && SpiderClass.prototype &&
    (typeof SpiderClass.prototype.homeContent === "function" ||
     typeof SpiderClass.prototype.categoryContent === "function");
  if (isClass) {
    spider = new SpiderClass();
  } else {
    const entries = typeof SpiderClass === "function" ? SpiderClass() : SpiderClass;
    const hasEntry = __cvObj(entries) && [
      "home", "category", "homeContent", "categoryContent",
    ].some((name) => typeof entries[name] === "function");
    if (!hasEntry) {
      throw new Error("catvod 爬虫未默认导出 Spider 子类");
    }
    routes = __cvObj(entries.routes) ? entries.routes : null;
    if (typeof entries.baseUrl === "string" && entries.baseUrl &&
        !__cvCurrentPage.url) {
      __cvSetCurrentPage(entries.baseUrl);
    }
    const pick = function () {
      for (const name of arguments) {
        if (typeof entries[name] === "function") return entries[name];
      }
      return null;
    };
    const homeFn = pick("homeContent", "home");
    const homeVideoFn = pick("homeVideoContent", "homeVod");
    const categoryFn = pick("categoryContent", "category");
    const detailFn = pick("detailContent", "detail");
    const searchFn = pick("searchContent", "search");
    const playerFn = pick("playerContent", "play");
    spider = {
      init: (cfg) => entries.init ? entries.init(cfg) : undefined,
      homeContent: async (filter) => homeFn
        ? __cvParseEntry(await homeFn(filter)) : {class: []},
      homeVideoContent: async () => homeVideoFn
        ? __cvParseEntry(await homeVideoFn()) : {list: []},
      categoryContent: async (tid, pg, filter, ext) => categoryFn
        ? __cvParseEntry(await categoryFn(tid, pg, filter, ext))
        : {list: [], page: 1, pagecount: 1},
      detailContent: async (ids) => {
        if (!detailFn) return {list: []};
        // wv detailContent(ids 数组)；旧 detail(id 字符串)。
        const arg = detailFn === entries.detailContent ? ids : ids[0];
        return __cvParseEntry(await detailFn(arg));
      },
      searchContent: async (key, quick, pg) => searchFn
        ? __cvParseEntry(await searchFn(key, quick,
            pg === undefined || pg === null ? "1" : pg))
        : {list: [], page: 1, pagecount: 1},
      playerContent: async (flag, id, vipFlags) => {
        if (!playerFn) return {parse: 0, url: ""};
        // 旧 play(flag,id) 不传 vipFlags；新 playerContent 传完整数组。
        return __cvParseEntry(playerFn === entries.playerContent
          ? await playerFn(flag, id, vipFlags || [])
          : await playerFn(flag, id));
      },
      liveContent: async (url) => entries.liveContent
        ? await entries.liveContent(url) : "",
      proxy: async (params) => {
        const fn = entries.proxy || entries.proxy2 || entries.localProxy;
        return fn ? fn.call(entries, params || {})
          : [404, "text/plain", ""];
      },
      danmaku: async (id, emit) => entries.danmaku
        ? await entries.danmaku(id, emit) : function () {},
      action: async (value) => entries.action
        ? __cvParseEntry(await entries.action(value)) : {},
      manualVideoCheck: async () => entries.manualVideoCheck
        ? !!(await entries.manualVideoCheck())
        : entries.sniffer ? !!(await entries.sniffer()) : false,
      isVideoFormat: async (url) => entries.isVideoFormat
        ? !!(await entries.isVideoFormat(url))
        : entries.isVideo ? !!(await entries.isVideo(url)) : false,
      destroy: async () => { __cvWsCloseAll(); if (entries.destroy) await entries.destroy(); },
    };
  }
  let categoryIds = null;
  let vipFlags = [];
  let initialized = null;
  function ensureInit() {
    if (!initialized) {
      initialized = Promise.resolve().then(function () { return spider.init(extend); });
    }
    return initialized;
  }
  async function navigate(name, args) {
    // .wv.js routes：方法执行前先打开 route 页面。无 WebView 渲染，
    // 改为静态抓页并设为当前页，document/location/cookie 随之就位；
    // route 返回 false/null 或抛错则跳过，方法仍可自行 fetch。
    if (!routes || typeof routes[name] !== "function") return;
    let target;
    try {
      target = routes[name].apply(undefined, args);
    } catch (error) {
      __cvLog("[routes." + name + " 抛错，跳过导航]",
        String(error && error.message || error));
      return;
    }
    if (!target) return;
    const url = typeof target === "string" ? target : target.url;
    if (!url) return;
    try {
      await __cvHostPage.open(url,
        __cvObj(target) ? {headers: target.headers || target.header} : {});
    } catch (error) {
      __cvLog("[routes." + name + " 抓页失败，继续执行方法]",
        String(error && error.message || error));
    }
  }
  return {
    __init: async function () { await ensureInit(); return null; },
    liveContent: async function (url) {
      await ensureInit();
      return spider.liveContent ? spider.liveContent(url) : "";
    },
    proxy: async function (params) {
      await ensureInit();
      // 子类只写旧名 proxy2/localProxy 时基类 proxy 是默认 404，
      // 按覆写情况选入口（旧对象形态已在 spider.proxy 内归一）。
      let fn = spider.proxy;
      if (typeof SpiderClass === "function" && SpiderClass.prototype &&
          spider.proxy === Spider.prototype.proxy) {
        if (typeof spider.proxy2 === "function") fn = spider.proxy2;
        else if (typeof spider.localProxy === "function") fn = spider.localProxy;
      }
      const result = fn ? await fn.call(spider, params || {})
        : [404, "text/plain", ""];
      return __cvNormalizeProxy(result);
    },
    action: async function (value) {
      await ensureInit();
      return spider.action ? spider.action(value) : {};
    },
    destroy: async function () {
      __cvWsCloseAll();
      if (spider.destroy) await spider.destroy();
      return null;
    },
    validCategory: function (category) {
      const base = __cvStr(category).split("~f~")[0];
      return categoryIds === null || categoryIds.has(base);
    },
    categories: async function (force) {
      await ensureInit();
      await navigate("homeContent", [true]);
      const result = await spider.homeContent(true);
      const classes = __cvObj(result) && Array.isArray(result.class) ? result.class : [];
      const allFilters = __cvObj(result) && __cvObj(result.filters) ? result.filters : {};
      const categories = classes
        .map(function (item) {
          const id = __cvStr(item.type_id ?? item.id ?? item.tid);
          const groups = Array.isArray(allFilters[id]) ? allFilters[id] : [];
          const filters = groups.map(function (group) {
            return {
              key: __cvStr(group.key),
              name: __cvStr(group.name),
              values: (Array.isArray(group.value) ? group.value : []).map(function (v) {
                return {name: __cvStr(v.n), value: __cvStr(v.v)};
              }).filter((v) => v.name),
            };
          }).filter((g) => g.key && g.values.length > 0);
          return {id, name: __cvStr(item.type_name ?? item.name), filters};
        })
        .filter((item) => item.id && item.name);
      categoryIds = new Set(categories.map((item) => item.id));
      return categories;
    },
    catalogPage: async function (pg, category) {
      await ensureInit();
      let tid = __cvStr(category);
      let extend = {};
      const at = tid.indexOf("~f~");
      if (at >= 0) {
        try {
          const encoded = tid.slice(at + 3).replace(/-/g, "+").replace(/_/g, "/");
          extend = JSON.parse(host.utf8Decode(host.base64Decode(encoded)));
        } catch (_) { extend = {}; }
        tid = tid.slice(0, at);
      }
      if (!tid) {
        // 「全部」tid 为空：多数爬虫对空 tid 回空列表，解析首分类。
        try {
          const home = await spider.homeContent(true);
          const classes = __cvObj(home) && Array.isArray(home.class) ? home.class : [];
          for (const item of classes) {
            const id = __cvStr(item.type_id ?? item.id ?? item.tid);
            if (id) { tid = id; break; }
          }
        } catch (_) {}
      }
      await navigate("categoryContent", [tid, String(pg), true, extend]);
      const result = await spider.categoryContent(tid, String(pg), true, extend);
      return __cvPageResult(result, pg);
    },
    search: async function (pg, query) {
      await ensureInit();
      await navigate("searchContent", [__cvStr(query), false, String(pg)]);
      const result = await spider.searchContent(__cvStr(query), false, String(pg));
      return __cvPageResult(result, pg);
    },
    detail: async function (sourceId) {
      await ensureInit();
      await navigate("detailContent", [[__cvStr(sourceId)]]);
      const result = await spider.detailContent([__cvStr(sourceId)]);
      const list = __cvObj(result) && Array.isArray(result.list) ? result.list : [];
      if (list.length === 0) {
        throw new Error(__cvStr(result && result.msg) || "站源未返回详情");
      }
      const vod = list[0];
      const drama = __cvDrama(vod);
      if (!drama.sourceId) drama.sourceId = __cvStr(sourceId);
      if (!drama.id) drama.id = host.dramaId(drama.sourceId);
      const flags = __cvStr(vod.vod_play_from).split("$$$");
      vipFlags = flags.map((f) => f.trim()).filter(Boolean);
      const rawLines = __cvStr(vod.vod_play_url).split("$$$");
      const playLines = [];
      for (let i = 0; i < rawLines.length; i++) {
        if (!rawLines[i].trim()) continue;
        const flag = (flags[i] || "").trim();
        const chapters = rawLines[i].split("#").filter((part) => part.trim()).map(function (part, index) {
          const at = part.indexOf("$");
          const title = at < 0 ? "第" + (index + 1) + "集" : part.slice(0, at).trim();
          const playId = at < 0 ? part.trim() : part.slice(at + 1).trim();
          return {
            id: host.chapterId(drama.sourceId, flag + "|" + playId),
            title: title || "第" + (index + 1) + "集",
            videoUrl: JSON.stringify({flag, id: playId}),
            currentEpisode: index + 1,
          };
        });
        if (chapters.length === 0) continue;
        playLines.push({
          id: flag || "line-" + (playLines.length + 1),
          name: flag || "线路" + (playLines.length + 1),
          chapters,
        });
      }
      const chapters = playLines.length > 0 ? playLines[0].chapters : [];
      drama.episodes = chapters.length;
      return {drama, chapters, playLines};
    },
    resolveMedia: async function (task) {
      await ensureInit();
      let flag = "";
      let playId = "";
      try {
        const parsed = JSON.parse(__cvStr(task && task.chapter && task.chapter.videoUrl));
        flag = __cvStr(parsed.flag);
        playId = __cvStr(parsed.id);
      } catch (_) {
        playId = __cvStr(task && task.chapter && task.chapter.videoUrl);
      }
      await navigate("playerContent", [flag, playId, vipFlags]);
      __cvPendingPlayer = null;
      const result = await spider.playerContent(flag, playId, vipFlags);
      let data = __cvObj(result) ? result : {};
      // playerContent 内调用 host.player.open 而未回 url：接住待播。
      if (!data.url && __cvPendingPlayer && __cvPendingPlayer.url) {
        data = Object.assign({}, __cvPendingPlayer, data, {
          url: __cvPendingPlayer.url,
        });
        const hasHeader = (value) => __cvObj(value) &&
          Object.keys(value).length > 0;
        if (!hasHeader(data.header) && !hasHeader(data.headers) &&
            (__cvObj(__cvPendingPlayer.header) ||
             __cvObj(__cvPendingPlayer.headers))) {
          data.header = __cvPendingPlayer.header ||
            __cvPendingPlayer.headers;
        }
      }
      __cvPendingPlayer = null;
      // parse=1 / type=wvplayer 且非直链：url 是播放网页，标 parse 交
      // 宿主网页嗅探（Go 核心静态提取，见 provider_sniff.go）；
      // wvplayer 的 playerSelector/click/script 无 WebView 不执行。
      const needsSniff = (Number(data.parse) === 1 || data.type === "wvplayer") &&
        !/\.(m3u8|mp4|mkv|flv|ts|mov|webm)(\?|$)/i.test(__cvStr(data.url)) &&
        !/video\/tos\/|mime_type=video|mime=video/i.test(__cvStr(data.url));
      let url = data.url;
      if (__cvObj(url) && Array.isArray(url.values)) {
        const chosen = url.values[Number(url.position) || 0] || url.values[0] || {};
        url = chosen.v || chosen.url || "";
      }
      url = __cvStr(url);
      if (!url) throw new Error(__cvStr(data.msg) || "站源未返回播放地址");
      const headers = __cvObj(data.header) ? data.header
        : (__cvObj(data.headers) ? data.headers : {});
      let referer = "";
      const credentials = {};
      // 播放头全量透传：Authorization/自定义 token 等一律保留，
      // referer/cookie/UA/origin 另映射到专用字段供宿主既有逻辑使用。
      const playHeaders = {};
      for (const key of Object.keys(headers)) {
        const value = __cvStr(headers[key]).trim();
        if (!key.trim() || !value) continue;
        playHeaders[key.trim()] = value;
        const lower = key.trim().toLowerCase();
        if (lower === "referer") referer = value;
        else if (lower === "cookie") credentials.cookie = value;
        else if (lower === "user-agent") credentials.userAgent = value;
        // Origin 头是站点源、只进 playHeaders 透传；不能映射到
        // credentials.origin——那是 cookie 同源门控的媒体源，
        // 映射过去会让 cookie 因源不一致被宿主删掉。
      }
      if (Object.keys(playHeaders).length > 0) {
        credentials.headers = playHeaders;
      }
      // cookie 未给 origin 时按播放地址补源，宿主才会在同源媒体
      // 请求上带 cookie（跨源分片仍不带，防泄漏）。
      if (credentials.cookie && !credentials.origin) {
        try { credentials.origin = new URL(url).origin; } catch (_) {}
      }
      const media = {url, referer};
      if (needsSniff) media.parse = true;
      if (Object.keys(credentials).length > 0) media.credentials = credentials;
      // drm clearkey（唐三红果 type4 / 部分 py 站同形态）：
      // {type:"clearkey",key:"{\"keys\":[{\"k\":\"<base64url>\",\"kid\":...}]}"}
      // 或 key 直接是 hex/base64。取出 16 字节内容密钥转 cencKey，
      // 宿主流代理据此解密 CENC mp4；丢掉就是黑屏 0:00。
      const cencKey = __cvClearkeyBytes(data.drm);
      // 给 Go 的 CENCKey 是 []byte，只认 base64 字符串；直接塞 goja
      // Uint8Array 会被 JSON 序列化成索引对象，反序列化到 []byte 报错。
      if (cencKey) media.cencKey = host.base64Encode(cencKey);
      return media;
    },
  };
}
