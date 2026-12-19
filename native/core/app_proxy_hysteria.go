package core

// App 内代理：Hysteria2 出站。
//
// Hysteria2 跑在 QUIC 上（UDP）：先把 QUIC 连接建起来并做认证
// （向 https://hysteria/auth 发一次 HTTPS 请求），成功之后每个目标 TCP
// 连接只需要在这个 QUIC 连接上开一条双向流，流开头写目标地址。
// QUIC 连接建一次后复用，不必每个请求都重新握手。

import (
	"bufio"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/x509"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"io"
	"net"
	"strconv"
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
	config, err := proxyHysteriaConfig(node)
	if err != nil {
		return nil, err
	}
	// 库 NewClient 内部 connect 用 context.Background()，不接受外部 ctx，
	// 握手卡住时外层无法取消。这里包 goroutine 套超时兜底：超时判失败、
	// 不写缓存，下次拨号（端口跳跃）会换另一个 UDP 端口重建；后台迟到的
	// 成功实例直接 Close，避免泄漏 QUIC 连接。
	type hy2NewResult struct {
		instance client.Client
		err      error
	}
	ch := make(chan hy2NewResult, 1)
	go func() {
		instance, _, newErr := client.NewClient(config)
		select {
		case ch <- hy2NewResult{instance, newErr}:
		default:
			if instance != nil {
				instance.Close()
			}
		}
	}()
	var instance client.Client
	select {
	case r := <-ch:
		if r.err != nil {
			return nil, r.err
		}
		instance = r.instance
	case <-time.After(proxyDialTimeout):
		return nil, errors.New("Hysteria2 握手超时（QUIC 无响应）")
	}
	proxyHysteriaCache[node.ID] = &proxyHysteriaEntry{client: instance, lastSeen: time.Now()}
	return instance, nil
}

// hy2DialPort 选 Hysteria2 实际拨号的 UDP 端口。配置了端口跳跃区间
// （mport=min-max）时在区间内随机取一个，绕开运营商对单一 UDP 端口的
// 限速/丢包；未配置区间则用固定端口。
func (node proxyNode) hy2DialPort() int {
	if node.PortMax > node.PortMin {
		n := node.PortMax - node.PortMin + 1
		var b [1]byte
		_, _ = rand.Read(b[:])
		return node.PortMin + int(b[0])%n
	}
	return node.Port
}

// proxyHysteriaConfig 由节点参数生成 Hysteria2 客户端配置。
func proxyHysteriaConfig(node proxyNode) (*client.Config, error) {
	serverAddr, err := net.ResolveUDPAddr("udp", net.JoinHostPort(node.Server, strconv.Itoa(node.hy2DialPort())))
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
	return &client.Config{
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
			// 真机蜂窝网络兜底：GSO 分段卸载在部分移动网/虚拟化环境会让 UDP
			// 大包被截断或发不出去；PMTU 探测依赖 ICMP，蜂窝中间盒常丢 ICMP，
			// 探测黑洞会拖慢甚至卡死 QUIC 握手。关掉二者用保守分段与 MTU，
			// 吞吐略降，换取握手/连通更稳。
			DisableGSO:               true,
			DisablePathMTUDiscovery:  true,
		},
		BandwidthConfig: client.BandwidthConfig{MaxTx: up, MaxRx: down},
	}, nil
}

// proxyMeasureHysteria 握手认证成功后，经隧道对探测站发一次 HTTP 请求，
// 看有没有状态行回来：握手通不代表会转发，和其它出站同一口径。
func proxyMeasureHysteria(node proxyNode, measureURL string) (int, string) {
	config, err := proxyHysteriaConfig(node)
	if err != nil {
		return 0, proxyMeasureReason(err)
	}
	target := proxyParseProbeURL(measureURL)
	type probed struct {
		delay int
		err   string
	}
	result := make(chan probed, 1)
	start := time.Now()
	go func() {
		instance, _, dialErr := client.NewClient(config)
		if dialErr != nil {
			result <- probed{err: proxyMeasureReason(dialErr)}
			return
		}
		defer instance.Close()
		conn, err := instance.TCP(target.addr)
		if err != nil {
			result <- probed{err: proxyMeasureReason(err)}
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(proxyMeasureTimeout))
		if _, err := io.WriteString(conn,
			"GET "+target.path+" HTTP/1.1\r\nHost: "+target.hostHead+"\r\n"+
				"User-Agent: Mozilla/5.0\r\nConnection: close\r\n\r\n"); err != nil {
			result <- probed{err: "节点不转发（写入失败）"}
			return
		}
		reader := bufio.NewReader(io.LimitReader(conn, 512))
		line, err := reader.ReadString('\n')
		if err != nil || !strings.HasPrefix(line, "HTTP/") {
			result <- probed{err: "节点不通（隧道无响应）"}
			return
		}
		result <- probed{delay: int(time.Since(start).Milliseconds())}
	}()
	select {
	case value := <-result:
		if value.err != "" {
			return 0, value.err
		}
		if value.delay <= 0 {
			value.delay = 1
		}
		return value.delay, ""
	case <-time.After(proxyMeasureTimeout):
		return 0, "UDP 无响应（HY2）"
	}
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