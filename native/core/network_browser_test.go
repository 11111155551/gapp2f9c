package core

import (
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"testing"
)

func TestBrowserFingerprintFollowsLoadedModules(t *testing.T) {
	data := t.TempDir()
	directory := filepath.Join(data, moduleDirectory, "fingerprinttest")
	if err := os.MkdirAll(directory, 0o700); err != nil {
		t.Fatal(err)
	}
	manifest := `{"id":"fingerprinttest","name":"指纹测试","version":"1.0.0","runtime":"js","api":1,"adult":false,
"hosts":["fp.example.invalid","www.fp.example.invalid","*.cdn.example.invalid"],"aliases":["www.fp.example.invalid"],"hostSuffixes":["suffix.example.invalid"],
"baseUrl":"https://fp.example.invalid","browserFingerprint":true}`
	if err := os.WriteFile(filepath.Join(directory, moduleManifest), []byte(manifest), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(directory, moduleEntry), []byte(`module.exports = {};`), 0o600); err != nil {
		t.Fatal(err)
	}
	engine, err := newNativeEngine(data, t.TempDir(), "")
	if err != nil {
		t.Fatal(err)
	}
	defer Unregister("fingerprinttest")
	transport := engine.downloader.client.Transport.(*huangguoBrowserTransport)
	for _, host := range []string{"fp.example.invalid", "www.fp.example.invalid", "fp.example.invalid:443", "cdn12.cdn.example.invalid", "node.suffix.example.invalid"} {
		if source := transport.source(&url.URL{Scheme: "https", Host: host}); source != "fingerprinttest" {
			t.Fatalf("%s 未走浏览器指纹，得到 %q", host, source)
		}
	}
	if source := transport.source(&url.URL{Scheme: "https", Host: "other.example.invalid"}); source != "" {
		t.Fatalf("未声明的域名走了浏览器指纹：%q", source)
	}
	Unregister("fingerprinttest")
	if source := transport.source(&url.URL{Scheme: "https", Host: "fp.example.invalid"}); source != "" {
		t.Fatalf("卸载后的模块仍走浏览器指纹：%q", source)
	}
}

func TestHostSuffixMatches(t *testing.T) {
	cases := []struct {
		suffix, host string
		want         bool
	}{
		{".11yun.space", "cdn12.11yun.space", true},
		{"*.11yun.space", "cdn5.11yun.space", true},
		{"11yun.space", "cdn1.11yun.space", true},
		{".11yun.space", "11yun.space", false},
		{"*.11yun.space", "evil11yun.space", false},
		{"", "cdn12.11yun.space", false},
		{".11yun.space", "cdn12.other.space", false},
	}
	for _, c := range cases {
		if got := hostSuffixMatches(c.suffix, c.host); got != c.want {
			t.Fatalf("hostSuffixMatches(%q, %q) = %v, want %v", c.suffix, c.host, got, c.want)
		}
	}
}

func TestBrowserHeadersSecFetchSite(t *testing.T) {
	cases := []struct{ referer, host, want string }{
		{"https://kanav.ad/play", "cdn12.11yun.space", "cross-site"},
		{"https://www.example.invalid/play", "cdn.example.invalid", "same-site"},
		{"https://example.invalid/play", "example.invalid", "same-origin"},
		{"", "cdn.example.invalid", "none"},
	}
	for _, c := range cases {
		request, err := http.NewRequest(http.MethodGet, "https://"+c.host+"/v.m3u8", nil)
		if err != nil {
			t.Fatal(err)
		}
		if c.referer != "" {
			request.Header.Set("Referer", c.referer)
		}
		if got := huangguoBrowserHeaders(request)["sec-fetch-site"][0]; got != c.want {
			t.Fatalf("referer %q host %q sec-fetch-site = %q, want %q", c.referer, c.host, got, c.want)
		}
	}
}
