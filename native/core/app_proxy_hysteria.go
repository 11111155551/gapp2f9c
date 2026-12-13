package core

// App 内代理：Hysteria2 出站。
//
// Hysteria2 跑在 QUIC 上（UDP）：先把 QUIC 连接建起来并做认证
// （向 https://hysteria/auth 发一次 HTTPS 请求），成功之后每个目标 TCP
// 连接只需要在这个 QUIC 连接上开一条双向流，流开头写目标地址。
// QUIC 连接建一次后复用，不必每个请求都重新握手。

import (
	"context"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"net"
	"strings"
	"sync"
	"time"

	"github.com/apernet/hysteria/core/v2/client"
)

type proxyHysteriaEntry struct {
	client   client.Client
	lastSeen time.Time
}

var (
	proxyHysteriaMu    sync.Mutex
	proxyHysteriaCache = map[string]*proxyHysteriaEntry{}
)

func proxyHysteriaClient(node proxyNode) (client.Client, error) {
	proxyHysteriaMu.Lock()
	defer proxyHysteriaMu.Unlock()
	if entry, ok := proxyHysteriaCache[node.ID]; ok {
		entry.lastSeen = time.Now()
		return entry.client, nil
	}
	serverAddr, err := net.ResolveUDPAddr("udp", node.address())
	if err != nil {
		return nil, errors.New("Hysteria2 服务器地址解析失败")
	}
	serverName := node.SNI
	if serverName == "" {
		serverName = node.Server
	}
	up := uint64(node.UpMbps) * 1000 * 1000 / 8
	down := uint64(node.DownMbps) * 1000 * 1000 / 8
	if up == 0 {
		up = 50 * 1000 * 1000 / 8
	}
	if down == 0 {
		down = 200 * 1000 * 1000 / 8
	}
	config := &client.Config{
		ServerAddr: serverAddr,
		Auth:       node.Password,
		TLSConfig: client.TLSConfig{
			ServerName:            serverName,
			InsecureSkipVerify:    true,
			VerifyPeerCertificate: proxyHysteriaVerifier(node.PinSHA256),
		},
		QUICConfig: client.QUICConfig{
			InitialStreamReceiveWindow:     8 * 1024 * 1024,
			MaxStreamReceiveWindow:         24 * 1024 * 1024,
			InitialConnectionReceiveWindow: 20 * 1024 * 1024,
			MaxConnectionReceiveWindow:     60 * 1024 * 1024,
			MaxIdleTimeout:                 30 * time.Second,
			KeepAlivePeriod:                10 * time.Second,
		},
		BandwidthConfig: client.BandwidthConfig{MaxTx: up, MaxRx: down},
	}
	instance, _, err := client.NewClient(config)
	if err != nil {
		return nil, err
	}
	proxyHysteriaCache[node.ID] = &proxyHysteriaEntry{client: instance, lastSeen: time.Now()}
	return instance, nil
}

// proxyHysteriaVerifier 按 pinSHA256 校验证书指纹；没配置就不校验。
func proxyHysteriaVerifier(pin string) func([][]byte, [][]*x509.Certificate) error {
	pin = strings.ToLower(strings.TrimSpace(pin))
	if pin == "" {
		return nil
	}
	want, err := hex.DecodeString(pin)
	if err != nil || len(want) != sha256.Size {
		if decoded, decodeErr := base64.RawStdEncoding.DecodeString(pin); decodeErr == nil {
			want = decoded
		}
	}
	return func(rawCerts [][]byte, _ [][]*x509.Certificate) error {
		if len(rawCerts) == 0 {
			return errors.New("Hysteria2 服务端没有提供证书")
		}
		sum := sha256.Sum256(rawCerts[0])
		if len(want) == sha256.Size && !equalBytes(sum[:], want) {
			return errors.New("Hysteria2 证书指纹不匹配")
		}
		return nil
	}
}

func equalBytes(a, b []byte) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}

func proxyHysteriaDrop(nodeID string) {
	proxyHysteriaMu.Lock()
	defer proxyHysteriaMu.Unlock()
	if entry, ok := proxyHysteriaCache[nodeID]; ok {
		_ = entry.client.Close()
		delete(proxyHysteriaCache, nodeID)
	}
}

// proxyHysteriaReset 在切换订阅、断开连接时清空已建立的 QUIC 连接。
func proxyHysteriaReset() {
	proxyHysteriaMu.Lock()
	defer proxyHysteriaMu.Unlock()
	for id, entry := range proxyHysteriaCache {
		_ = entry.client.Close()
		delete(proxyHysteriaCache, id)
	}
}

func dialHysteria2(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	instance, err := proxyHysteriaClient(node)
	if err != nil {
		return nil, err
	}
	conn, err := proxyHysteriaTCP(ctx, instance, target)
	if err != nil {
		// 连接可能随网络切换失效，丢掉缓存重连一次。
		proxyHysteriaDrop(node.ID)
		instance, retryErr := proxyHysteriaClient(node)
		if retryErr != nil {
			return nil, err
		}
		return proxyHysteriaTCP(ctx, instance, target)
	}
	return conn, nil
}

func proxyHysteriaTCP(ctx context.Context, instance client.Client, target string) (net.Conn, error) {
	type opened struct {
		conn net.Conn
		err  error
	}
	result := make(chan opened, 1)
	go func() {
		conn, err := instance.TCP(target)
		result <- opened{conn: conn, err: err}
	}()
	select {
	case value := <-result:
		return value.conn, value.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}