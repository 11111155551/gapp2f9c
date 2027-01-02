package core

import (
	"context"
	"encoding/base64"
	"encoding/hex"
	"strings"
)

// HGhubX 源包的加密封面兼容（逻辑参考公开实现的做法，自己实现）：
// 1. manifest.media.imageDecrypt 声明 AES-128-CBC 参数，封面下载后
//    不是已知图片格式就按声明参数解一次；Referer 固定源站根地址。
// 2. 封面地址可能是 hgxpic://aes128cbc.<key>.<iv>.<url>[.<referer>]
//    形式（key/iv/url/referer 均为 base64url），认出后还原真实地址
//    下载并按地址里带的参数解密。

type coverRuleContextKey struct{}

func withCoverDecryptRules(ctx context.Context, rules []CoverDecrypt) context.Context {
	if len(rules) == 0 {
		return ctx
	}
	return context.WithValue(ctx, coverRuleContextKey{}, rules)
}

func coverDecryptRulesFromContext(ctx context.Context) []CoverDecrypt {
	if ctx == nil {
		return nil
	}
	rules, _ := ctx.Value(coverRuleContextKey{}).([]CoverDecrypt)
	return rules
}

// decode16CoverKey 按 HGhubX 口径解析 16 字节 key/iv：16 个可打印 ASCII
// 字符按字面量用，否则按 Base64 解且须恰好 16 字节。
func decode16CoverKey(raw string) ([]byte, bool) {
	text := strings.TrimSpace(raw)
	if text == "" {
		return nil, false
	}
	if len(text) == 16 {
		printable := true
		for i := 0; i < len(text); i++ {
			if text[i] < 0x20 || text[i] > 0x7e {
				printable = false
				break
			}
		}
		if printable {
			return []byte(text), true
		}
	}
	for _, encoding := range []*base64.Encoding{
		base64.StdEncoding, base64.RawStdEncoding,
		base64.URLEncoding, base64.RawURLEncoding,
	} {
		if decoded, err := encoding.DecodeString(text); err == nil && len(decoded) == 16 {
			return decoded, true
		}
	}
	return nil, false
}

func aes128CBCCoverRule(key, iv []byte) CoverDecrypt {
	return CoverDecrypt{
		Type:    "aes-cbc",
		Key:     hex.EncodeToString(key),
		IV:      hex.EncodeToString(iv),
		Padding: "pkcs7",
	}
}

// manifestImageDecryptRule 把 manifest.media.imageDecrypt 转成内部
// coverDecrypt 规则；算法或参数不支持时返回空，不影响模块加载。
func (manifest ModuleManifest) manifestImageDecryptRule() []CoverDecrypt {
	if manifest.Media == nil || manifest.Media.ImageDecrypt == nil {
		return nil
	}
	config := manifest.Media.ImageDecrypt
	if !strings.EqualFold(strings.TrimSpace(config.Algorithm), "aes-128-cbc") {
		return nil
	}
	key, keyOK := decode16CoverKey(config.Key)
	iv, ivOK := decode16CoverKey(config.IV)
	if !keyOK || !ivOK {
		return nil
	}
	return []CoverDecrypt{aes128CBCCoverRule(key, iv)}
}

// manifestCoverReferer 取 HGhubX 源包声明的源站根地址作封面 Referer。
func (manifest ModuleManifest) manifestCoverReferer() string {
	if manifest.Network == nil {
		return ""
	}
	for _, origin := range manifest.Network.Origins {
		base := strings.TrimRight(strings.TrimSpace(origin), "/")
		if strings.HasPrefix(base, "http://") || strings.HasPrefix(base, "https://") {
			return base + "/"
		}
	}
	return ""
}

// parseHgxPicCover 还原 hgxpic:// 封面地址。解析不了返回 ok=false，
// 交回原有链路（会按无效地址处理，不崩溃）。
func parseHgxPicCover(address string) (string, string, []CoverDecrypt, bool) {
	const scheme = "hgxpic://"
	if !strings.HasPrefix(address, scheme) {
		return "", "", nil, false
	}
	parts := strings.Split(strings.TrimPrefix(address, scheme), ".")
	if len(parts) != 4 && len(parts) != 5 {
		return "", "", nil, false
	}
	if parts[0] != "aes128cbc" {
		return "", "", nil, false
	}
	decode := func(text string) ([]byte, bool) {
		decoded, err := base64.RawURLEncoding.DecodeString(text)
		if err != nil {
			decoded, err = base64.URLEncoding.DecodeString(text)
		}
		return decoded, err == nil
	}
	key, keyOK := decode(parts[1])
	iv, ivOK := decode(parts[2])
	rawURL, urlOK := decode(parts[3])
	if !keyOK || !ivOK || !urlOK || len(key) != 16 || len(iv) != 16 {
		return "", "", nil, false
	}
	realURL := string(rawURL)
	if !strings.HasPrefix(realURL, "http://") && !strings.HasPrefix(realURL, "https://") {
		return "", "", nil, false
	}
	referer := ""
	if len(parts) == 5 {
		if rawReferer, ok := decode(parts[4]); ok {
			candidate := string(rawReferer)
			if strings.HasPrefix(candidate, "http://") || strings.HasPrefix(candidate, "https://") {
				referer = candidate
			}
		}
	}
	return realURL, referer, []CoverDecrypt{aes128CBCCoverRule(key, iv)}, true
}
