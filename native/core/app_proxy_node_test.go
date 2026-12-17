package core

import "testing"

// 订阅器自定义参数名（peer / fingerprint / xtls / tls=1 / remarks / user:uuid）。
const fixtureVLESSAlias = "vless://bnone:6ac499ec-d7ad-4a2e-8597-1e97f2bc530f@pq.aws53.yydjc.top:443?remarks=%F0%9F%87%AF%F0%9F%87%B5AWS%E6%97%A5%E6%9C%AC06&tls=1&peer=iosapps.itunes.apple.com&udp=1&xtls=2&pbk=pR8CV43xvSgvzSXPVLCVomjw-yZvNyqU32kietO2pEc&sid=a6115a2c&fingerprint=ios"

func TestParseVLESSAliasParams(t *testing.T) {
	node, err := parseVLESS(fixtureVLESSAlias)
	if err != nil {
		t.Fatal(err)
	}
	checks := map[string]string{
		"UUID":        node.UUID,
		"Security":    node.Security,
		"SNI":         node.SNI,
		"Fingerprint": node.Fingerprint,
		"PublicKey":   node.PublicKey,
		"ShortID":     node.ShortID,
		"Network":     node.Network,
		"Flow":        node.Flow,
	}
	want := map[string]string{
		"UUID":        "6ac499ec-d7ad-4a2e-8597-1e97f2bc530f",
		"Security":    "reality",
		"SNI":         "iosapps.itunes.apple.com",
		"Fingerprint": "ios",
		"PublicKey":   "pR8CV43xvSgvzSXPVLCVomjw-yZvNyqU32kietO2pEc",
		"ShortID":     "a6115a2c",
		"Network":     "tcp",
		"Flow":        "xtls-rprx-vision",
	}
	for key, got := range checks {
		if got != want[key] {
			t.Errorf("%s = %q, want %q", key, got, want[key])
		}
	}
	if !node.Vision {
		t.Error("Vision 未按 xtls=2 标记")
	}
	if node.Unsupported != "" {
		t.Errorf("Unsupported = %q", node.Unsupported)
	}
	if node.Name == "" || node.Name != "🇯🇵AWS日本06" {
		t.Errorf("Name = %q", node.Name)
	}
}

func TestParseVLESSRealityStandard(t *testing.T) {
	uri := "vless://11111111-2222-3333-4444-555555555555@reality.example.com:443?security=reality&sni=www.apple.com&fp=chrome&pbk=ABCdef1234567890abcdef1234567890abcdef123456&sid=436299c6&flow=xtls-rprx-vision&type=tcp#标准Reality"
	node, err := parseVLESS(uri)
	if err != nil {
		t.Fatal(err)
	}
	if node.UUID != "11111111-2222-3333-4444-555555555555" {
		t.Errorf("UUID = %q", node.UUID)
	}
	if node.Security != "reality" || !node.Vision || node.SNI != "www.apple.com" {
		t.Errorf("security/vision/sni = %q %v %q", node.Security, node.Vision, node.SNI)
	}
	if node.Fingerprint != "chrome" || node.PublicKey == "" || node.ShortID == "" {
		t.Errorf("fp/pbk/sid = %q %q %q", node.Fingerprint, node.PublicKey, node.ShortID)
	}
	if node.Name != "标准Reality" {
		t.Errorf("Name = %q", node.Name)
	}
}

func TestParseVLESSTLSWebSocket(t *testing.T) {
	uri := "vless://11111111-2222-3333-4444-555555555555@ws.example.com:443?security=tls&type=ws&host=cdn.example.com&path=%2Fws&sni=ws.example.com#TLS-WS"
	node, err := parseVLESS(uri)
	if err != nil {
		t.Fatal(err)
	}
	if node.Security != "tls" || node.Network != "ws" {
		t.Errorf("security/network = %q %q", node.Security, node.Network)
	}
	if node.Host != "cdn.example.com" || node.Path != "/ws" || node.SNI != "ws.example.com" {
		t.Errorf("host/path/sni = %q %q %q", node.Host, node.Path, node.SNI)
	}
	if node.Unsupported != "" {
		t.Errorf("Unsupported = %q", node.Unsupported)
	}
}

func TestNormalizeIDNHost(t *testing.T) {
	cases := map[string]string{
		"dasho.赔钱.com":        "dasho.xn--cp3a08l.com",
		"dasho.xn--cp3a08l.com": "dasho.xn--cp3a08l.com",
		"pq.aws53.yydjc.top":    "pq.aws53.yydjc.top",
		"1.2.3.4":              "1.2.3.4",
		"":                     "",
	}
	for in, want := range cases {
		if got := normalizeIDNHost(in); got != want {
			t.Errorf("normalizeIDNHost(%q) = %q, want %q", in, got, want)
		}
	}
}
