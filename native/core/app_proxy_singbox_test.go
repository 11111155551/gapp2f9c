//go:build with_utls

package core

import (
	"testing"
)

func TestSingboxEndpointConstruct(t *testing.T) {
	cases := []struct {
		name string
		node proxyNode
	}{
		{
			name: "vless-reality",
			node: proxyNode{
				ID:        "t1",
				Type:      "vless",
				Server:    "pq.aws55.yydjc.top",
				Port:      443,
				UUID:      "6ac499ec-d7ad-4a2e-8597-1e97f2bc530f",
				Flow:      "xtls-rprx-vision",
				Security:  "reality",
				SNI:       "iosapps.itunes.apple.com",
				PublicKey: "pR8CV43xvSgvzSXPVLCVomjw-yZvNyqU32kietO2pEc",
				ShortID:   "a6115a2c",
				Fingerprint: "ios",
			},
		},
		{
			name: "trojan-tls",
			node: proxyNode{
				ID:        "t2",
				Type:      "trojan",
				Server:    "example.com",
				Port:      443,
				Password:  "secret-password",
				Security:  "tls",
				SNI:       "example.com",
				Fingerprint: "chrome",
			},
		},
		{
			name: "shadowsocks",
			node: proxyNode{
				ID:      "t3",
				Type:    "ss",
				Server:  "example.com",
				Port:    8388,
				Cipher:  "aes-128-gcm",
				Password: "ss-password",
			},
		},
		{
			name: "vless-ws",
			node: proxyNode{
				ID:        "t4",
				Type:      "vless",
				Server:    "example.com",
				Port:      443,
				UUID:      "6ac499ec-d7ad-4a2e-8597-1e97f2bc530f",
				Security:  "tls",
				SNI:       "example.com",
				Fingerprint: "chrome",
				Network:   "ws",
				Path:      "/ws",
				Host:      "example.com",
			},
		},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			ep, err := newSingboxEndpoint(tc.node, "", func(string) {})
			if err != nil {
				t.Fatalf("newSingboxEndpoint: %v", err)
			}
			defer ep.close()
			if _, ok := ep.box.Outbound().Outbound(ep.tag); !ok {
				t.Fatal("出站未在管理器中注册")
			}
		})
	}
}
