package core

import (
	"bytes"
	"context"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
)

func compatTestJPEG() []byte {
	return append([]byte{
		0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00,
		0xff, 0xdb, 0x00, 0x43, 0x00, 0x10, 0x0b, 0x0c, 0x0e, 0x0c, 0x0a, 0x10, 0x0e, 0x0d, 0x0e, 0x12, 0x11, 0x10, 0x13, 0x18,
		0x28, 0x1a, 0x18, 0x16, 0x16, 0x18, 0x31, 0x23, 0x25, 0x1d, 0x28, 0x3a, 0x33, 0x3d, 0x3c, 0x39, 0x33, 0x38, 0x37,
		0x40, 0x48, 0x5c, 0x4e, 0x40, 0x44, 0x57, 0x45, 0x37, 0x38, 0x50, 0x6d, 0x51, 0x57, 0x5f, 0x62, 0x67, 0x68, 0x67,
		0x3e, 0x4d, 0x71, 0x79, 0x70, 0x64, 0x78, 0x5c, 0x65, 0x67, 0x63,
		0xff, 0xc0, 0x00, 0x11, 0x08, 0x07, 0x80, 0x05, 0xa0, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
		0xff, 0xda, 0x00, 0x0c, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00,
	}, append(bytes.Repeat([]byte{0x13, 0x57, 0x9b, 0xdf}, 90), 0xff, 0xd9)...)
}

func compatEncrypt(jpeg, key []byte, limit int) []byte {
	encrypted := append([]byte(nil), jpeg...)
	for i := 0; i < limit && i < len(encrypted); i++ {
		encrypted[i] ^= key[i%len(key)]
	}
	return encrypted
}

// 首次探测成功学到规则；第二次（新缓存实例、规则从磁盘读回）
// 直接按已学规则解密。key 长 40 字节，通用探测推导不出来，
// 第二次能通只能是走了已学规则。
func TestCoverCompatLearnAndReuse(t *testing.T) {
	jpeg := compatTestJPEG()
	key := []byte("0123456789abcdefghijklmnopqrstuvwxyzABCD") // 40 字节
	encrypted := compatEncrypt(jpeg, key, 100)
	if _, ok := nativeDecodeCover(encrypted), nativeIsCoverImage(nativeDecodeCover(encrypted)); ok {
		t.Fatal("probe unexpectedly decoded 40-byte key cover; test premise broken")
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(encrypted)
	}))
	defer server.Close()
	const sourceID = "cover_compat_learn_test"
	manifest := `{"id":"` + sourceID + `","name":"CompatLearn","version":"1.0.0","runtime":"js","api":2,"adult":false,"hosts":["example.com"],"capabilities":["coverDecrypt"]}`
	code := `module.exports = {
		categories() { return []; },
		catalogPage() { return { items: [], hasMore: false }; },
		detail() { return { drama: {}, chapters: [] }; },
		resolveMedia() { return { url: "" }; },
		coverDecrypt(address) { return [{ type: "xor", key: "0123456789abcdefghijklmnopqrstuvwxyzABCD", limit: 100 }]; }
	};`
	module, err := parseModule([]byte(manifest), []byte(code))
	if err != nil {
		t.Fatal(err)
	}
	Register(module.descriptor(), module.provider)
	dir := t.TempDir()
	drama := LibraryDrama{ID: sourceID + ":1", Source: sourceID, Cover: server.URL + "/poster.jpg"}
	cache := newNativeCoverCache(dir, &Downloader{client: server.Client()})
	got, err := cache.loadMemory(context.Background(), drama, true)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("first load failed: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "cover-compat-rules.json"))
	if err != nil {
		t.Fatalf("learned rule file missing: %v", err)
	}
	if !strings.Contains(string(raw), hex.EncodeToString(key)) {
		t.Fatalf("learned rule does not contain key: %s", raw)
	}
	// 注销模块：第二次没有声明规则、探测也推不出 40 字节 key，
	// 只能靠已学规则；换一个模块标识同域名也要命中（适配所有来源）。
	Unregister(sourceID)
	cache2 := newNativeCoverCache(dir, &Downloader{client: server.Client()})
	drama2 := LibraryDrama{ID: "other_module:1", Source: "other_module", Cover: server.URL + "/poster2.jpg"}
	got, err = cache2.loadMemory(context.Background(), drama2, true)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("learned-rule load failed: %v", err)
	}
}

// 规则失效（上游换 key）时自动重新探测并更新已学规则。
func TestCoverCompatStaleRuleRelearns(t *testing.T) {
	jpeg := compatTestJPEG()
	keyA := []byte("2019ysapp7527")
	keyB := []byte("newkey2026xyz")
	var current atomic.Value
	current.Store(compatEncrypt(jpeg, keyA, 100))
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(current.Load().([]byte))
	}))
	defer server.Close()
	dir := t.TempDir()
	drama := LibraryDrama{ID: "compat_stale:1", Source: "compat_stale", Cover: server.URL + "/poster.jpg"}
	cache := newNativeCoverCache(dir, &Downloader{client: server.Client()})
	got, err := cache.loadMemory(context.Background(), drama, true)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("first load failed: %v", err)
	}
	// 上游换 key：已学规则失效，应重新探测并更新。
	current.Store(compatEncrypt(jpeg, keyB, 100))
	cache2 := newNativeCoverCache(dir, &Downloader{client: server.Client()})
	got, err = cache2.loadMemory(context.Background(), drama, true)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("relearn load failed: %v", err)
	}
	raw, err := os.ReadFile(filepath.Join(dir, "cover-compat-rules.json"))
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(raw), hex.EncodeToString(keyB)) ||
		strings.Contains(string(raw), hex.EncodeToString(keyA)) {
		t.Fatalf("rule not updated to new key: %s", raw)
	}
}

// 错误规则不能毒化：文件里的无效条目被过滤，数量有上限。
func TestCoverCompatRuleStoreValidationAndCap(t *testing.T) {
	dir := t.TempDir()
	store := newLearnedCoverRules(dir)
	store.learn(learnedCoverRule{Host: "bad host", Type: "xor", KeyHex: "zz"})
	store.learn(learnedCoverRule{Host: "ok.example", Type: "xor", KeyHex: hex.EncodeToString([]byte("k"))})
	if got := store.candidates("ok.example", "any"); len(got) != 1 {
		t.Fatalf("valid rule not stored: %v", got)
	}
	for i := 0; i < learnedCoverRuleCap+50; i++ {
		store.learn(learnedCoverRule{
			Host: "h" + strings.Repeat("x", i%7) + ".example", Source: "s",
			Type: "xor", KeyHex: hex.EncodeToString([]byte{byte(i), byte(i >> 8)}),
		})
	}
	store.mu.Lock()
	count := len(store.rules)
	store.mu.Unlock()
	if count > learnedCoverRuleCap {
		t.Fatalf("rule cap exceeded: %d", count)
	}
	// 错 key 规则解密结果不是真图片时不接受。
	jpeg := compatTestJPEG()
	encrypted := compatEncrypt(jpeg, []byte("2019ysapp7527"), 100)
	wrong := learnedCoverRule{Host: "x.example", Type: "xor", KeyHex: hex.EncodeToString([]byte("wrongkeywrong")), Limit: 100}
	if _, ok := applyLearnedCoverRule(encrypted, wrong); ok {
		t.Fatal("wrong learned rule accepted")
	}
}

// 瞬时失败自动重试：前两次 503，第三次成功，封面不占位。
func TestCoverDownloadTransientRetry(t *testing.T) {
	jpeg := compatTestJPEG()
	var calls atomic.Int32
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if calls.Add(1) < 3 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		_, _ = w.Write(jpeg)
	}))
	defer server.Close()
	cache := newNativeCoverCache(t.TempDir(), &Downloader{client: server.Client()})
	got, err := cache.loadMemory(context.Background(), LibraryDrama{
		ID: "compat_retry:1", Source: "compat_retry", Cover: server.URL + "/poster.jpg",
	}, true)
	if err != nil || !bytes.Equal(got, jpeg) {
		t.Fatalf("transient retry load failed: %v", err)
	}
	if calls.Load() != 3 {
		t.Fatalf("expected 3 attempts, got %d", calls.Load())
	}
}

// 仓库规则拉取合并 + 导出 + 坏规则不生效。
func TestCoverCompatRemoteRulesAndExport(t *testing.T) {
	key := []byte("2019ysapp7527")
	rulesJSON := `{"version":1,"rules":[{"host":"cdn.example","source":"demo","type":"xor","keyHex":"` +
		hex.EncodeToString(key) + `","limit":100},{"host":"bad host","type":"xor","keyHex":"zz"}]}`
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write([]byte(rulesJSON))
	}))
	defer server.Close()
	dir := t.TempDir()
	store := newLearnedCoverRules(dir)
	store.remoteURL = server.URL + "/compat-rules.json"
	store.refreshRemote(server.Client())
	candidates := store.candidates("cdn.example", "other_source")
	if len(candidates) != 1 {
		t.Fatalf("remote rule not merged: %v", candidates)
	}
	jpeg := compatTestJPEG()
	encrypted := compatEncrypt(jpeg, key, 100)
	if image, ok := applyLearnedCoverRule(encrypted, candidates[0]); !ok || !bytes.Equal(image, jpeg) {
		t.Fatal("remote rule did not decode cover")
	}
	// 断网/坏文件：缓存规则仍在。
	store2 := newLearnedCoverRules(dir)
	if got := store2.candidates("cdn.example", "demo"); len(got) != 1 {
		t.Fatalf("cached remote rule missing offline: %v", got)
	}
	// 导出本地已学规则。
	store.learn(learnedCoverRule{Host: "local.example", Source: "demo", Type: "xor", KeyHex: hex.EncodeToString(key), Limit: 100})
	exported, count := store.exportJSON()
	if count != 1 || !strings.Contains(exported, "local.example") {
		t.Fatalf("export failed count=%d body=%s", count, exported)
	}
}

// EXIF JPEG 封面探测：段长不定、TIFF 头固定，13 字节文本密钥
// （黄直连岭整批模块的共同写法）必须能自动探测解密。
func TestCoverProbeEXIFJPEG(t *testing.T) {
	base := compatTestJPEG() // JFIF 头 20 字节，其后 DQT/SOF/SOS
	exifHead := []byte{
		0xff, 0xd8, 0xff, 0xe1, 0x00, 0x18, 'E', 'x', 'i', 'f', 0x00, 0x00,
		'I', 'I', 0x2a, 0x00, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
		0x00, 0x00, 0x00, 0x00,
	}
	jpeg := append(exifHead, base[20:]...)
	key := []byte("2019ysapp7527")
	encrypted := compatEncrypt(jpeg, key, 100)
	decoded, gotKey, limit, ok := nativeDecodeRepeatingXORProbeWithRule(encrypted)
	if !ok || !bytes.Equal(decoded, jpeg) || !bytes.Equal(gotKey, key) || limit != 100 {
		t.Fatalf("EXIF probe failed: ok=%v key=%q limit=%d", ok, gotKey, limit)
	}
}

// cover 为空、只有 horizontalCover 时也要取到封面（黄果 2 张空封面根因）。
func TestNativeNormalizeHorizontalCoverFallback(t *testing.T) {
	drama := Drama{ID: "huangguo-old:abc", Title: "t", Cover: "",
		HorizontalCover: "https://zzzznnn.lkkwip.cn/cf230705/image/x/y.jpg"}
	if got := NativeNormalize(drama).Cover; got != "https://zzzznnn.lkkwip.cn/cf230705/image/x/y.jpg" {
		t.Fatalf("horizontalCover fallback failed: %q", got)
	}
	// 主封面优先于横版封面
	drama.Cover = "https://example.com/main.jpg"
	if got := NativeNormalize(drama).Cover; got != "https://example.com/main.jpg" {
		t.Fatalf("primary cover must win: %q", got)
	}
}

// 内置种子规则：仓库拉不到、本地没学到时已知域名也能适配。
func TestBundledCompatRuleCandidate(t *testing.T) {
	store := newLearnedCoverRules(t.TempDir())
	rules := store.candidates("zzzznnn.lkkwip.cn", "any-module")
	if len(rules) == 0 {
		t.Fatal("bundled seed rule missing from candidates")
	}
}

// EOI 后带填充字节的 JPEG 封面也要能探测/按规则解密。
func TestCoverTailPaddingAccepted(t *testing.T) {
	jpeg := append(compatTestJPEG(), 0x02, 0x02, 0x02, 0x02)
	key := []byte("2019ysapp7527")
	encrypted := compatEncrypt(jpeg, key, 100)
	if _, _, _, ok := nativeDecodeRepeatingXORProbeWithRule(encrypted); !ok {
		t.Fatal("probe rejected JPEG with trailing padding")
	}
	rule := learnedCoverRule{Host: "example.com", Type: "xor", KeyHex: hex.EncodeToString(key), Limit: 100}
	if _, ok := applyLearnedCoverRule(encrypted, rule); !ok {
		t.Fatal("learned rule rejected JPEG with trailing padding")
	}
}
