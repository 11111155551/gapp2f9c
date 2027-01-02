package core

import (
	"bytes"
	"context"
	"encoding/hex"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"
)

// 真机回归：黄果模块 1.0.3 的 coverDecrypt 返回明文 imgKey，
// App 只认 hex 时整条规则被拒、封面永远占位图。
func TestCoverDecryptPlaintextXORKey(t *testing.T) {
	jpeg := append([]byte{
		0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00,
		0xff, 0xdb, 0x00, 0x43, 0x00, 0x10, 0x0b, 0x0c, 0x0e, 0x0c, 0x0a, 0x10, 0x0e, 0x0d, 0x0e, 0x12, 0x11, 0x10, 0x13, 0x18,
		0x28, 0x1a, 0x18, 0x16, 0x16, 0x18, 0x31, 0x23, 0x25, 0x1d, 0x28, 0x3a, 0x33, 0x3d, 0x3c, 0x39, 0x33, 0x38, 0x37,
		0x40, 0x48, 0x5c, 0x4e, 0x40, 0x44, 0x57, 0x45, 0x37, 0x38, 0x50, 0x6d, 0x51, 0x57, 0x5f, 0x62, 0x67, 0x68, 0x67,
		0x3e, 0x4d, 0x71, 0x79, 0x70, 0x64, 0x78, 0x5c, 0x65, 0x67, 0x63,
		0xff, 0xc0, 0x00, 0x11, 0x08, 0x07, 0x80, 0x05, 0xa0, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
		0xff, 0xda, 0x00, 0x0c, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00,
	}, append(bytes.Repeat([]byte{0x13, 0x57, 0x9b, 0xdf}, 90), 0xff, 0xd9)...)
	key := []byte("2019ysapp7527")
	encrypted := append([]byte(nil), jpeg...)
	for i := 0; i < 100; i++ {
		encrypted[i] ^= key[i%len(key)]
	}
	// 明文 key（模块 1.0.3 的写法）
	rules := []CoverDecrypt{{Type: "xor", Key: string(key), Limit: 100}}
	if err := validateCoverDecryptRules(rules); err != nil {
		t.Fatalf("plaintext xor key rejected: %v", err)
	}
	if got := nativeDecodeCoverWith(encrypted, rules); !bytes.Equal(got, jpeg) {
		t.Fatal("plaintext xor key did not decode cover")
	}
	// hex key（模块 1.0.4 的写法）同样要通
	hexRules := []CoverDecrypt{{Type: "xor", Key: hex.EncodeToString(key), Limit: 100}}
	if err := validateCoverDecryptRules(hexRules); err != nil {
		t.Fatalf("hex xor key rejected: %v", err)
	}
	if got := nativeDecodeCoverWith(encrypted, hexRules); !bytes.Equal(got, jpeg) {
		t.Fatal("hex xor key did not decode cover")
	}
	// 无声明时通用探测也要能解（旧模块/协议缓存过期兜底）
	if got := nativeDecodeCover(encrypted); !bytes.Equal(got, jpeg) {
		t.Fatal("generic repeating-xor probe did not decode cover")
	}
}

func TestCoverDecryptCapabilityAPI1AndAPI2(t *testing.T) {
	for _, api := range []string{"1", "2"} {
		manifest := `{"id":"demo","name":"Demo","version":"1.0.0","runtime":"js","api":` + api +
			`,"adult":false,"hosts":["example.com"],"capabilities":["cover","coverDecrypt"],"coverHeaders":{"Referer":"https://example.com/"}}`
		_, caps, err := parseModuleManifest([]byte(manifest))
		if err != nil {
			t.Fatalf("api %s coverDecrypt manifest rejected: %v", api, err)
		}
		if !caps[reflect.TypeFor[CoverDecryptProvider]()] {
			t.Fatalf("api %s coverDecrypt capability missing", api)
		}
	}
}

// API1 模块实跑封面链：明文 key 声明也要生效。
func TestCoverCacheAPI1ModulePlaintextKey(t *testing.T) {
	jpeg := append([]byte{
		0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 'J', 'F', 'I', 'F', 0x00, 0x01, 0x01, 0x01, 0x00, 0x48, 0x00, 0x48, 0x00, 0x00,
		0xff, 0xdb, 0x00, 0x43, 0x00, 0x10, 0x0b, 0x0c, 0x0e, 0x0c, 0x0a, 0x10, 0x0e, 0x0d, 0x0e, 0x12, 0x11, 0x10, 0x13, 0x18,
		0x28, 0x1a, 0x18, 0x16, 0x16, 0x18, 0x31, 0x23, 0x25, 0x1d, 0x28, 0x3a, 0x33, 0x3d, 0x3c, 0x39, 0x33, 0x38, 0x37,
		0x40, 0x48, 0x5c, 0x4e, 0x40, 0x44, 0x57, 0x45, 0x37, 0x38, 0x50, 0x6d, 0x51, 0x57, 0x5f, 0x62, 0x67, 0x68, 0x67,
		0x3e, 0x4d, 0x71, 0x79, 0x70, 0x64, 0x78, 0x5c, 0x65, 0x67, 0x63,
		0xff, 0xc0, 0x00, 0x11, 0x08, 0x07, 0x80, 0x05, 0xa0, 0x03, 0x01, 0x22, 0x00, 0x02, 0x11, 0x01, 0x03, 0x11, 0x01,
		0xff, 0xda, 0x00, 0x0c, 0x03, 0x01, 0x00, 0x02, 0x11, 0x03, 0x11, 0x00, 0x3f, 0x00,
	}, append(bytes.Repeat([]byte{0x13, 0x57, 0x9b, 0xdf}, 90), 0xff, 0xd9)...)
	key := []byte("2019ysapp7527")
	encrypted := append([]byte(nil), jpeg...)
	for i := 0; i < 100; i++ {
		encrypted[i] ^= key[i%len(key)]
	}
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, _ = w.Write(encrypted)
	}))
	defer server.Close()
	const sourceID = "cover_api1_test"
	manifest := `{"id":"` + sourceID + `","name":"CoverAPI1","version":"1.0.0","runtime":"js","api":1,"adult":false,"hosts":["example.com"],"capabilities":["coverDecrypt"]}`
	code := `module.exports = {
		categories() { return []; },
		catalogPage() { return { items: [], hasMore: false }; },
		detail() { return { drama: {}, chapters: [] }; },
		resolveMedia() { return { url: "" }; },
		coverDecrypt(address) { return [{ type: "xor", key: "2019ysapp7527", limit: 100 }]; }
	};`
	module, err := parseModule([]byte(manifest), []byte(code))
	if err != nil {
		t.Fatal(err)
	}
	Register(module.descriptor(), module.provider)
	t.Cleanup(func() { Unregister(sourceID) })
	cache := newNativeCoverCache(t.TempDir(), &Downloader{client: server.Client()})
	got, err := cache.loadMemory(context.Background(), LibraryDrama{
		ID: sourceID + ":1", Cover: server.URL + "/poster.jpg",
	}, true)
	if err != nil {
		t.Fatalf("api1 cover load failed: %v", err)
	}
	if !bytes.Equal(got, jpeg) {
		t.Fatal("api1 cover mismatch")
	}
}

// 毒化缓存：非图片字节落盘后，扫描时应被清掉而不是一直命中。
func TestCoverCachePoisonCleanup(t *testing.T) {
	dir := t.TempDir()
	cache := newNativeCoverCache(dir, &Downloader{})
	if err := os.MkdirAll(cache.directory, 0700); err != nil {
		t.Fatal(err)
	}
	drama := LibraryDrama{ID: "hongguo:9", Source: "hongguo", Cover: "https://example.com/a.jpg"}
	key, _, _, ok := cache.coverKey(drama)
	if !ok {
		t.Fatal("coverKey failed")
	}
	poison := bytes.Repeat([]byte{0x11, 0x22, 0x33}, 40)
	if err := os.WriteFile(filepath.Join(cache.directory, key+".img"), poison, 0600); err != nil {
		t.Fatal(err)
	}
	good := append([]byte{0xff, 0xd8, 0xff, 0xe0}, bytes.Repeat([]byte{0x42}, 60)...)
	goodKey := "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
	if err := os.WriteFile(filepath.Join(cache.directory, goodKey+".img"), good, 0600); err != nil {
		t.Fatal(err)
	}
	now := time.Now()
	_ = os.Chtimes(filepath.Join(cache.directory, key+".img"), now, now)
	cache.scan()
	if _, err := os.Stat(filepath.Join(cache.directory, key+".img")); !os.IsNotExist(err) {
		t.Fatal("poisoned cover cache file was not removed")
	}
	if _, err := os.Stat(filepath.Join(cache.directory, goodKey+".img")); err != nil {
		t.Fatal("valid cover cache file was removed")
	}
	if _, found := cache.entries[key]; found {
		t.Fatal("poisoned cover entry still indexed")
	}
}
