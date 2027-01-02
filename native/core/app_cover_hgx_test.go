package core

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"encoding/base64"
	"encoding/hex"
	"strings"
	"testing"
)

func encryptAES128CBC(t *testing.T, plain, key, iv []byte) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatal(err)
	}
	pad := aes.BlockSize - len(plain)%aes.BlockSize
	padded := append(append([]byte(nil), plain...), bytes.Repeat([]byte{byte(pad)}, pad)...)
	out := make([]byte, len(padded))
	cipher.NewCBCEncrypter(block, iv).CryptBlocks(out, padded)
	return out
}

func TestHgxPicCoverRoundTrip(t *testing.T) {
	key := []byte("0123456789abcdef")
	iv := []byte("fedcba9876543210")
	enc := func(b []byte) string { return base64.RawURLEncoding.EncodeToString(b) }
	address := "hgxpic://aes128cbc." + enc(key) + "." + enc(iv) + "." +
		enc([]byte("https://cdn.example.com/cover.jpg")) + "." + enc([]byte("https://site.example.com/"))
	realURL, referer, rules, ok := parseHgxPicCover(address)
	if !ok || realURL != "https://cdn.example.com/cover.jpg" || referer != "https://site.example.com/" {
		t.Fatalf("parse failed: %v %q %q", ok, realURL, referer)
	}
	jpeg := append([]byte{0xFF, 0xD8, 0xFF, 0xE0}, bytes.Repeat([]byte{1}, 64)...)
	jpeg = append(jpeg, 0xFF, 0xD9)
	sealed := encryptAES128CBC(t, jpeg, key, iv)
	if got := nativeDecodeCoverWith(sealed, rules); !bytes.Equal(got, jpeg) {
		t.Fatalf("hgxpic decrypt mismatch len=%d want=%d", len(got), len(jpeg))
	}
	if _, _, _, ok := parseHgxPicCover("hgxpic://aes128cbc.bad"); ok {
		t.Fatal("bad hgxpic accepted")
	}
	if _, _, _, ok := parseHgxPicCover("https://cdn.example.com/a.jpg"); ok {
		t.Fatal("plain url treated as hgxpic")
	}
}

func TestManifestImageDecryptRule(t *testing.T) {
	key := []byte("0123456789abcdef")
	manifest := ModuleManifest{
		Media: &ModuleMedia{ImageDecrypt: &ModuleImageDecrypt{
			Algorithm: "aes-128-cbc",
			Key:       string(key),
			IV:        base64.StdEncoding.EncodeToString([]byte("fedcba9876543210")),
		}},
		Network: &ModuleNetwork{Origins: []string{"https://site.example.com/"}},
	}
	rules := manifest.manifestImageDecryptRule()
	if len(rules) != 1 || rules[0].Type != "aes-cbc" ||
		rules[0].Key != hex.EncodeToString(key) {
		t.Fatalf("manifest rule wrong: %+v", rules)
	}
	if got := manifest.manifestCoverReferer(); got != "https://site.example.com/" {
		t.Fatalf("referer wrong: %q", got)
	}
	headers := manifest.coverHeadersWithReferer()
	if headers["Referer"] != "https://site.example.com/" {
		t.Fatalf("headers wrong: %v", headers)
	}
	manifest.Media.ImageDecrypt.Algorithm = "xor"
	if rules := manifest.manifestImageDecryptRule(); rules != nil {
		t.Fatal("unsupported algorithm produced rule")
	}
	if !strings.Contains("aes-128-cbc", "aes") {
		t.Fatal("unreachable")
	}
}
