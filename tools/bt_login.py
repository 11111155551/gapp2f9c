import base64, hashlib, json, ssl, sys, time, uuid, urllib.request, urllib.parse

KEY = b"433204914B1B8C53EAA43267A3AEE87D"
IV  = b"433204914B1B8C53"
ALPHA = "GHI9+JKLxyz012MNOPYbcRSTUVW8/ABCw3DEZaFXefghijklm7=nopqrsdQtuv456"
BASES = ["https://103.44.236.131:8001", "https://211.154.21.150:8020", "https://byapi.h8h4h.com"]

from Crypto.Cipher import AES

def aes_enc(raw: bytes) -> bytes:
    pad = 16 - len(raw) % 16
    data = raw + bytes([pad]) * pad
    return AES.new(KEY, AES.MODE_CBC, IV).encrypt(data)

def aes_dec(raw: bytes) -> bytes:
    out = AES.new(KEY, AES.MODE_CBC, IV).decrypt(raw)
    if not out: return b""
    pad = out[-1]
    if 1 <= pad <= 16 and out[-pad:] == bytes([pad]) * pad:
        return out[:-pad]
    return out

def permutations(keys):
    seen, out = set(), []
    def add(a):
        k = ",".join(a)
        if k not in seen:
            seen.add(k); out.append(list(a))
    add(keys); add(list(reversed(keys)))
    for i in range(1, len(keys)):
        add(keys[i:] + keys[:i])
    seed = 1234567
    def rnd():
        nonlocal seed
        seed = (seed * 1103515245 + 12345) & 0x7fffffff
        return seed / 0x7fffffff
    for _ in range(22):
        if len(keys) <= 1: break
        a = list(keys)
        for j in range(len(a) - 1, 0, -1):
            m = int(rnd() * (j + 1))
            a[j], a[m] = a[m], a[j]
        add(a)
    return out

def req_encode(obj):
    keys = list(obj.keys())
    for perm in permutations(keys):
        ordered = {k: obj[k] for k in perm}
        base = json.dumps(ordered, ensure_ascii=False, separators=(",", ":"))
        for sp in range(25):
            js = base if sp == 0 else "{" + " " * sp + base[1:]
            enc = base64.b64encode(aes_enc(js.encode())).decode()
            if "+" not in enc:
                return enc
    return base64.b64encode(aes_enc(json.dumps(obj, ensure_ascii=False, separators=(",", ":")).encode())).decode()

def md5(s): return hashlib.md5(s.encode()).hexdigest()

def sign():
    ts = str(int(time.time()))
    return {"version": "1.2.11", "auth": md5(ts + "kk_baoyu"),
            "once": md5(ts + "once" + str(uuid.uuid4())),
            "auth_timestamp_s": ts, "os": "android"}

def decode_response(text):
    clean = (text or "").strip().strip('"')
    if not clean: return None
    if clean.startswith("{"):
        try: v = json.loads(clean)
        except Exception: return None
        if isinstance(v, dict) and isinstance(v.get("data"), str) and v["data"].strip():
            inner = decrypt_text(v["data"].strip())
            if inner is not None:
                return inner if "code" in inner else {**v, "data": inner.get("data", inner)}
        return v
    return decrypt_text(clean)

def decrypt_text(clean):
    for cand in (clean, "".join(clean.split()), clean.replace(" ", "+")):
        try: sealed = base64.b64decode(cand, validate=False)
        except Exception: continue
        if not sealed or len(sealed) % 16: continue
        raw = aes_dec(sealed)
        for t in (raw, ):
            try:
                v = json.loads(t.decode("utf-8").rstrip("\x00"))
                if isinstance(v, dict): return v
            except Exception: pass
    return None

def post(url, body, headers=None):
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    req = urllib.request.Request(url, data=body.encode(), method="POST")
    req.add_header("User-Agent", "Dart/3.3 (dart:io)")
    req.add_header("Accept", "*/*")
    req.add_header("Accept-Language", "zh-CN,zh;q=0.9,en;q=0.8")
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items(): req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=8, context=ctx) as r:
            return r.status, r.read().decode("utf-8", "ignore")
    except Exception as e:
        return 0, f"ERR {e}"

def get(url, headers=None):
    ctx = ssl.create_default_context(); ctx.check_hostname = False; ctx.verify_mode = ssl.CERT_NONE
    req = urllib.request.Request(url, method="GET")
    req.add_header("User-Agent", "Dart/3.3 (dart:io)")
    req.add_header("Accept", "*/*")
    for k, v in (headers or {}).items(): req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=8, context=ctx) as r:
            return r.status, r.read().decode("utf-8", "ignore")
    except Exception as e:
        return 0, f"ERR {e}"

def main():
    device = str(uuid.uuid4())
    body = json.dumps({"data": req_encode({"source": "android", "pid": "0", "device": device})}, separators=(",", ":"))
    q = urllib.parse.urlencode(sign())
    for base in BASES:
        st, txt = post(f"{base}/api/tourist_login?{q}", body)
        print(f"[login] {base} status={st} body={txt[:180]!r}")
        parsed = decode_response(txt)
        print(f"[login] parsed={json.dumps(parsed, ensure_ascii=False)[:240] if parsed else None}")

main()
