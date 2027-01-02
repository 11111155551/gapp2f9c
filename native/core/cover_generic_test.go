package core

import (
	"errors"
	"testing"
)

func TestIsTokenAuthError(t *testing.T) {
	for _, message := range []string{
		"黄果 API 错误 5009: invalid token",
		"token expired",
		"登录 token 已失效",
	} {
		if !isTokenAuthError(errors.New(message)) {
			t.Fatalf("expected token auth error: %q", message)
		}
	}
	for _, message := range []string{
		"网络超时",
		"token 字段缺失",
		"",
	} {
		if isTokenAuthError(errors.New(message)) {
			t.Fatalf("unexpected token auth error: %q", message)
		}
	}
	if isTokenAuthError(nil) {
		t.Fatal("nil error must not be a token auth error")
	}
}

func TestValidateCoverHeaders(t *testing.T) {
	if err := validateCoverHeaders(map[string]string{"Referer": "https://example.com/", "Cookie": "a=b"}); err != nil {
		t.Fatalf("valid coverHeaders rejected: %v", err)
	}
	if err := validateCoverHeaders(map[string]string{"Host": "evil.example"}); err == nil {
		t.Fatal("Host header must be rejected")
	}
	if err := validateCoverHeaders(map[string]string{"Referer": "https://example.com/\r\nX-Injected: 1"}); err == nil {
		t.Fatal("CRLF in header value must be rejected")
	}
}

func TestCoverRetryableError(t *testing.T) {
	for _, message := range []string{"海报请求失败：HTTP 403", "站源未返回有效海报"} {
		if !coverRetryableError(errors.New(message)) {
			t.Fatalf("expected retryable: %q", message)
		}
	}
	if coverRetryableError(errors.New("海报文件过大")) {
		t.Fatal("oversized cover must not retry with another referer")
	}
}

func TestParseManifestCoverHeadersAndDecrypt(t *testing.T) {
	manifest, caps, err := parseModuleManifest([]byte(`{"id":"demo","name":"Demo","version":"1.0.3","runtime":"js","api":2,"adult":true,"hosts":["example.com"],"capabilities":["cover","coverDecrypt"],"coverHeaders":{"Referer":"https://example.com/"}}`))
	if err != nil {
		t.Fatalf("manifest rejected: %v", err)
	}
	if manifest.CoverHeaders["Referer"] != "https://example.com/" {
		t.Fatalf("coverHeaders not parsed: %v", manifest.CoverHeaders)
	}
	if len(caps) == 0 {
		t.Fatal("capabilities empty")
	}
}
