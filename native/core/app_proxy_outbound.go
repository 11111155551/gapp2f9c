package core

// App 内代理的出站实现：把 vless / trojan / ss 三种协议直接落成 net.Conn。
// 只做「本机 -> 节点 -> 目标」的最小隧道，不含分流规则、不含 TUN。

import (
	"bufio"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"crypto/md5"
	"crypto/rand"
	"crypto/sha1"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	utls "github.com/bogdanfinn/utls"
	"io"
	"net"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"

	"golang.org/x/crypto/chacha20poly1305"
	"golang.org/x/crypto/hkdf"
	"golang.org/x/net/idna"
)

// normalizeIDNHost 把中文/国际化域名归一化为 ASCII punycode。
// Go 的 resolver、TLS SNI、拨号 host 都要求 ASCII；Safari 会自动做 IDN
// 转换，App 侧不转就会在系统 DNS 查询 / SNI 阶段失败，表现为拉订阅超时。
// 已是 ASCII（含 punycode、纯 IP）时原样返回。
func normalizeIDNHost(host string) string {
	host = strings.TrimSpace(host)
	if host == "" {
		return host
	}
	if net.ParseIP(host) != nil {
		return host
	}
	if ascii, err := idna.Lookup.ToASCII(host); err == nil && ascii != "" {
		return ascii
	}
	return host
}

// proxyDialTimeout 单次拨号上限。12 秒太长：节点半死时每个请求都要干等，
// 页面上就是「一直转圈」。8 秒足够跨洋握手，失败也能更快换下一条。
const proxyDialTimeout = 8 * time.Second

func dialProxyNode(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	if !node.supported() {
		return nil, errors.New(node.Unsupported)
	}
	switch node.Type {
	case "vless":
		return dialVLESS(ctx, node, target)
	case "trojan":
		return dialTrojan(ctx, node, target)
	case "ss":
		return dialShadowsocks(ctx, node, target)
	case "hysteria2":
		return dialHysteria2(ctx, node, target)
	}
	return nil, errors.New("不支持的节点类型")
}

// proxyTargetAddr 生成 SOCKS5 形式的目标地址（被各协议复用）。
func proxyTargetAddr(target string) ([]byte, error) {
	host, portText, err := net.SplitHostPort(target)
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port <= 0 || port > 65535 {
		return nil, errors.New("目标端口无效")
	}
	buffer := make([]byte, 0, 1+1+len(host)+2)
	if ip := net.ParseIP(host); ip != nil {
		if v4 := ip.To4(); v4 != nil {
			buffer = append(buffer, 0x01)
			buffer = append(buffer, v4...)
		} else {
			buffer = append(buffer, 0x03)
			buffer = append(buffer, ip.To16()...)
		}
	} else {
		if len(host) > 255 {
			return nil, errors.New("目标域名过长")
		}
		buffer = append(buffer, 0x02, byte(len(host)))
		buffer = append(buffer, host...)
	}
	buffer = binary.BigEndian.AppendUint16(buffer, uint16(port))
	return buffer, nil
}

// proxyProbeTiming 测速时由调用方塞进 ctx，拨号成功后把「TCP 建连往返」
// 单独记下来：延迟数字用这个值（和小火箭的 TCP 测速同口径），
// 后面 TLS/ws/协议头握手只用来判断节点到底能不能用。
type proxyProbeTiming struct {
	tcpRTT int64
}

type proxyProbeKey struct{}

func proxyProbeFrom(ctx context.Context) *proxyProbeTiming {
	timing, _ := ctx.Value(proxyProbeKey{}).(*proxyProbeTiming)
	return timing
}

func proxyDialNetwork(ctx context.Context, network, address string) (net.Conn, error) {
	dialer := &net.Dialer{Timeout: proxyDialTimeout, KeepAlive: 30 * time.Second}
	if deadline, ok := ctx.Deadline(); ok {
		dialer.Deadline = deadline
	}
	return dialer.DialContext(ctx, network, address)
}

// proxyTuneConn 放大 socket 收发缓冲：到日本/新加坡这种长肥管道
// 默认几十 KB 的窗口撑不住，视频分片会明显掉速。
func proxyTuneConn(conn net.Conn) {
	tcp, ok := conn.(*net.TCPConn)
	if !ok {
		return
	}
	_ = tcp.SetNoDelay(true)
	_ = tcp.SetReadBuffer(1 << 20)
	_ = tcp.SetWriteBuffer(1 << 20)
}

// proxyDialTCP 先把域名解析成 IP 再拨号：延迟数字只算「TCP 建连往返」，
// 不含 DNS 查询（DNS 每次几百毫秒，是小火箭测速数字偏高的主要原因）。
// 解析结果缓存 5 分钟，一轮测速 60 个节点不会反复查同一个域名。
func proxyDialTCP(ctx context.Context, address string) (net.Conn, error) {
	host, port, err := net.SplitHostPort(address)
	if err != nil {
		return proxyDialNetwork(ctx, "tcp4", address)
	}
	// 上一次量出来的最快入口：直接用，省掉一轮并发试探。
	if cached, ok := proxyBestIP.Load(host); ok {
		if ip, _ := cached.(string); ip != "" {
			start := time.Now()
			conn, dialErr := proxyDialNetwork(ctx, "tcp4", net.JoinHostPort(ip, port))
			if dialErr == nil {
				proxyTuneConn(conn)
				proxyNoteRTT(ctx, start)
				return conn, nil
			}
			proxyBestIP.Delete(host)
		}
	}
	hosts := proxyResolveNodeHosts(ctx, host)
	// 解析出多台机器时并发拨、谁先通就用谁。
	// 以前是串行从第一个往下试：机场域名经常解析出好几台落地，
	// 第一个通的未必是离你最近的那台，表现出来就是
	// 「同一个节点，小火箭 60ms，这里 180ms」——差的那 100 多毫秒
	// 不是握手慢，是拨到了绕路的入口。
	if len(hosts) > 1 {
		if conn, ip := proxyDialFastest(ctx, hosts, port); conn != nil && ip != "" {
			proxyBestIP.Store(host, ip)
			return conn, nil
		}
	}
	var lastErr error
	for _, candidate := range hosts {
		network := "tcp4"
		if strings.Contains(candidate, ":") {
			network = "tcp6"
		}
		start := time.Now()
		conn, dialErr := proxyDialNetwork(ctx, network, net.JoinHostPort(candidate, port))
		if dialErr == nil {
			proxyTuneConn(conn)
			proxyNoteRTT(ctx, start)
			return conn, nil
		}
		lastErr = dialErr
		if ctx.Err() != nil {
			break
		}
	}
	// 系统解析出来的地址全军覆没：换 DoH 再要一份，只对失败的节点生效。
	if ctx.Err() == nil && net.ParseIP(host) == nil {
		tried := make(map[string]bool, len(hosts))
		for _, ip := range hosts {
			tried[ip] = true
		}
		if resolved := proxyDoHResolve(ctx, host); len(resolved) > 0 {
			fresh := make([]string, 0, len(resolved))
			for _, ip := range resolved {
				if !tried[ip] {
					fresh = append(fresh, ip)
				}
			}
			if len(fresh) > 1 {
				if conn, ip := proxyDialFastest(ctx, fresh, port); conn != nil && ip != "" {
					proxyBestIP.Store(host, ip)
					return conn, nil
				}
			}
			for _, candidate := range fresh {
				network := "tcp4"
				if strings.Contains(candidate, ":") {
					network = "tcp6"
				}
				conn, dialErr := proxyDialNetwork(ctx, network, net.JoinHostPort(candidate, port))
				if dialErr == nil {
					proxyTuneConn(conn)
					proxyNoteRTT(ctx, time.Now())
					return conn, nil
				}
				lastErr = dialErr
				if ctx.Err() != nil {
					break
				}
			}
			// DoH 拿到过地址就算解析成功，避免误报「域名解析失败」。
			if lastErr != nil && len(fresh) > 0 {
				lastErr = nil
			}
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no such host")
	}
	return nil, lastErr
}

// proxyNoteRTT 记录一次纯 TCP 建连耗时，供测速显示。
func proxyNoteRTT(ctx context.Context, start time.Time) {
	timing := proxyProbeFrom(ctx)
	if timing == nil {
		return
	}
	rtt := time.Since(start).Milliseconds()
	if rtt <= 0 {
		rtt = 1
	}
	timing.tcpRTT = rtt
}

// proxyBestIP 记住每个节点域名实测最快的那条入口。
var proxyBestIP sync.Map

// proxyDialFastest 把所有候选入口同时拨一遍，第一条连上的就是最快的。
func proxyDialFastest(ctx context.Context, hosts []string, port string) (net.Conn, string) {
	if len(hosts) == 0 {
		return nil, ""
	}
	child, cancel := context.WithCancel(ctx)
	defer cancel()
	type outcome struct {
		conn net.Conn
		ip   string
		rtt  int64
	}
	results := make(chan outcome, len(hosts))
	for _, candidate := range hosts {
		go func(ip string) {
			network := "tcp4"
			if strings.Contains(ip, ":") {
				network = "tcp6"
			}
			start := time.Now()
			conn, dialErr := proxyDialNetwork(child, network, net.JoinHostPort(ip, port))
			if dialErr != nil {
				results <- outcome{ip: ip}
				return
			}
			results <- outcome{conn: conn, ip: ip, rtt: time.Since(start).Milliseconds()}
		}(candidate)
	}
	var winner *outcome
	for i := 0; i < len(hosts); i++ {
		got := <-results
		if got.conn == nil {
			continue
		}
		if winner == nil {
			copied := got
			winner = &copied
			// 已经有更快的连上了，剩下的没必要再等。
			cancel()
			continue
		}
		_ = got.conn.Close()
	}
	if winner == nil {
		return nil, ""
	}
	proxyTuneConn(winner.conn)
	timing := proxyProbeFrom(ctx)
	if timing != nil {
		rtt := winner.rtt
		if rtt <= 0 {
			rtt = 1
		}
		timing.tcpRTT = rtt
	}
	return winner.conn, winner.ip
}

// proxyResolveNodeHosts 取节点域名的全部候选入口：
// 系统 DNS 与中国大陆 DoH 同时问，合并去重。
// 系统 DNS 对机场域名有时只给一台、甚至给一台绕路的机器，
// 而 DoH 那边往往是另一批地址；两边合并后并发拨，才能落到最快入口。
func proxyResolveNodeHosts(ctx context.Context, host string) []string {
	host = normalizeIDNHost(host)
	if ip := net.ParseIP(host); ip != nil {
		return []string{host}
	}
	if cached, ok := proxyDNSCache.Load(host); ok {
		entry := cached.(proxyResolvedIPs)
		if time.Now().Before(entry.expires) && len(entry.list) > 0 {
			return entry.list
		}
	}
	systemCh := make(chan []string, 1)
	dohCh := make(chan []string, 1)
	go func() {
		lookupCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
		defer cancel()
		addresses, err := net.DefaultResolver.LookupIPAddr(lookupCtx, host)
		if err != nil || len(addresses) == 0 {
			systemCh <- nil
			return
		}
		list := make([]string, 0, len(addresses))
		for _, address := range addresses {
			if address.IP.To4() != nil {
				list = append(list, address.IP.String())
			}
		}
		systemCh <- list
	}()
	go func() {
		dohCtx, cancel := context.WithTimeout(ctx, 2500*time.Millisecond)
		defer cancel()
		dohCh <- proxyDoHResolve(dohCtx, host)
	}()
	seen := make(map[string]bool, 8)
	list := make([]string, 0, 8)
	collect := func(ips []string) {
		for _, ip := range ips {
			if !isValidUnicastIP(ip) || seen[ip] {
				continue
			}
			seen[ip] = true
			list = append(list, ip)
		}
	}
	// 2.5 秒内能拿到多少算多少：拿不到就先用已有的，别让首连僵住。
	deadline := time.After(2500 * time.Millisecond)
	pending := 2
	for pending > 0 {
		select {
		case ips := <-systemCh:
			collect(ips)
			pending--
		case ips := <-dohCh:
			collect(ips)
			pending--
		case <-deadline:
			pending = 0
		}
	}
	if len(list) == 0 {
		return []string{host}
	}
	proxyDNSCache.Store(host, proxyResolvedIPs{list: list, expires: time.Now().Add(5 * time.Minute)})
	return list
}

// isValidUnicastIP 过滤 DNS 污染/劫持常返回的无效地址：0.0.0.0 未指定、
// 环回、链路本地、组播、广播、240/4 保留段，以及非法格式。这类地址拨上去
// 必然 connection refused，留着只会把拨号拖到无效 IP 上。
func isValidUnicastIP(s string) bool {
	ip := net.ParseIP(s)
	if ip == nil {
		return false
	}
	if ip.IsUnspecified() || ip.IsLoopback() || ip.IsLinkLocalUnicast() ||
		ip.IsLinkLocalMulticast() || ip.IsMulticast() {
		return false
	}
	v4 := ip.To4()
	if v4 == nil {
		return true // 合法 IPv6 全局地址
	}
	if v4[0] == 0 || v4[0] >= 240 { // 0.0.0.0/8 本网络段；240.0.0.0/4 保留，含 255.255.255.255
		return false
	}
	return true
}

type proxyResolvedIPs struct {
	list    []string
	expires time.Time
}

var proxyDNSCache sync.Map

// proxyResolveHostList 返回 IPv4 优先的地址列表；解析失败时退回原始域名，
// 交给系统拨号器再试一次。
func proxyResolveHostList(ctx context.Context, host string) []string {
	if ip := net.ParseIP(host); ip != nil {
		return []string{host}
	}
	if cached, ok := proxyDNSCache.Load(host); ok {
		entry := cached.(proxyResolvedIPs)
		if time.Now().Before(entry.expires) && len(entry.list) > 0 {
			return entry.list
		}
	}
	lookupCtx, cancel := context.WithTimeout(ctx, 5*time.Second)
	defer cancel()
	addresses, err := net.DefaultResolver.LookupIPAddr(lookupCtx, host)
	if err != nil || len(addresses) == 0 {
		return []string{host}
	}
	v4 := make([]string, 0, len(addresses))
	v6 := make([]string, 0, len(addresses))
	for _, address := range addresses {
		if address.IP.To4() != nil {
			v4 = append(v4, address.IP.String())
		} else {
			v6 = append(v6, address.IP.String())
		}
	}
	list := append(v4, v6...)
	proxyDNSCache.Store(host, proxyResolvedIPs{list: list, expires: time.Now().Add(5 * time.Minute)})
	return list
}

// ---- DoH 兜底解析 ----

// 系统 DNS 对机场域名经常给回黑洞地址（污染或运营商的「不存在」占位），
// 表现就是「TCP 连不上 -> 连接超时」，而同一个节点在小火箭里因为走的是
// 自己的 DoH 通道一切正常。这里只在系统解析出来的 IP 全部拨号失败时才
// 用 DoH 再要一份地址，正常节点不为它付任何延迟代价。
var proxyDoHEndpoints = []struct {
	url  string
	sni  string
	host string
}{
	{"https://223.5.5.5/resolve", "dns.alidns.com", "223.5.5.5:443"},
	{"https://1.12.12.12/dns-query", "doh.pub", "1.12.12.12:443"},
	{"https://120.53.53.53/dns-query", "doh.pub", "120.53.53.53:443"},
}

// proxyDoHResolve 三个端点并发问，谁先给出答案就用谁的。
// 串行问的话，前两个端点被墙时要干等 8 秒，起播全卡在这里。
func proxyDoHResolve(ctx context.Context, host string) []string {
	results := make(chan []string, len(proxyDoHEndpoints))
	for index := range proxyDoHEndpoints {
		go func(index int) {
			endpoint := proxyDoHEndpoints[index]
			results <- proxyDoHQuery(ctx, endpoint.url, endpoint.sni, endpoint.host, host)
		}(index)
	}
	for range proxyDoHEndpoints {
		if ips := <-results; len(ips) > 0 {
			return ips
		}
		if ctx.Err() != nil {
			return nil
		}
	}
	return nil
}

func proxyDoHQuery(ctx context.Context, endpoint, sni, dialAddr, host string) []string {
	queryCtx, cancel := context.WithTimeout(ctx, 4*time.Second)
	defer cancel()
	transport := &http.Transport{
		ForceAttemptHTTP2:   false,
		DisableKeepAlives:   true,
		TLSClientConfig:     &tls.Config{ServerName: sni, MinVersion: tls.VersionTLS12},
		TLSHandshakeTimeout: 4 * time.Second,
		DialContext: func(dialCtx context.Context, network, _ string) (net.Conn, error) {
			return proxyDialNetwork(dialCtx, "tcp4", dialAddr)
		},
	}
	client := &http.Client{Transport: transport}
	defer transport.CloseIdleConnections()
	request, err := http.NewRequestWithContext(queryCtx, http.MethodGet,
		endpoint+"?name="+url.QueryEscape(host)+"&type=A", nil)
	if err != nil {
		return nil
	}
	request.Header.Set("Accept", "application/dns-json")
	response, err := client.Do(request)
	if err != nil {
		return nil
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil
	}
	var payload struct {
		Answer []struct {
			Type int    `json:"type"`
			Data string `json:"data"`
		} `json:"Answer"`
	}
	if err := json.NewDecoder(io.LimitReader(response.Body, 1<<16)).Decode(&payload); err != nil {
		return nil
	}
	out := make([]string, 0, len(payload.Answer))
	for _, answer := range payload.Answer {
		if answer.Type != 1 {
			continue
		}
		if ip := net.ParseIP(strings.TrimSpace(answer.Data)); ip != nil && ip.To4() != nil {
			out = append(out, ip.String())
		}
	}
	return out
}

var proxyTLSSessionCache = utls.NewLRUClientSessionCache(256)

func proxyDialTLS(ctx context.Context, node proxyNode) (net.Conn, error) {
	raw, err := proxyDialTCP(ctx, node.address())
	if err != nil {
		return nil, err
	}
	raw = fragmentTLS(raw)
	serverName := node.SNI
	if serverName == "" {
		serverName = node.Server
	}
	// 用 uTLS 按节点指纹生成 ClientHello：服务端（尤其 Cloudflare）认浏览器指纹，
	// Go 原生的 TLS 指纹会被直接 403 或直接掐断。指纹缺省回落到 Chrome。
	utlsConfig := &utls.Config{
		ServerName:         serverName,
		InsecureSkipVerify: true,
		MinVersion:         utls.VersionTLS12,
		NextProtos:         []string{"http/1.1"},
		ClientSessionCache: proxyTLSSessionCache,
	}
	conn := utls.UClient(raw, utlsConfig, proxyUTLSFingerprint(node.Fingerprint), false, true, true)
	utlsErr := conn.HandshakeContext(ctx)
	if utlsErr == nil {
		return conn, nil
	}
	raw.Close()
	// uTLS 挂了就退回 Go 原生 TLS 再试一次：指纹差，会被部分 CDN 挑出来，
	// 但总比整条链路直接放弃好，也不会把一个能连的节点误判成死节点。
	fallback, err := proxyDialTCP(ctx, node.address())
	fallback = fragmentTLS(fallback)
	if err != nil {
		return nil, fmt.Errorf("TLS 握手被重置：uTLS（%v），重连也失败：%w", utlsErr, err)
	}
	std := tls.Client(fallback, &tls.Config{
		ServerName:         serverName,
		InsecureSkipVerify: true,
		MinVersion:         tls.VersionTLS12,
		NextProtos:         []string{"http/1.1"},
	})
	if err := std.HandshakeContext(ctx); err != nil {
		fallback.Close()
		return nil, fmt.Errorf("TLS 握手被重置：uTLS（%v），原生 TLS（%v）", utlsErr, err)
	}
	return std, nil
}

// proxyDialTransport 按节点的 network/security 建链：tcp、tcp+tls、ws、ws+tls。
func proxyDialTransport(ctx context.Context, node proxyNode) (net.Conn, error) {
	var base net.Conn
	var err error
	switch node.Security {
	case "reality":
		base, err = proxyDialReality(ctx, node)
	case "tls":
		base, err = proxyDialTLS(ctx, node)
	default:
		base, err = proxyDialTCP(ctx, node.address())
	}
	if err != nil {
		return nil, err
	}
	if node.Network != "ws" {
		return base, nil
	}
	host := node.Host
	if host == "" {
		host = node.SNI
	}
	if host == "" {
		host = node.Server
	}
	path := node.Path
	if path == "" {
		path = "/"
	}
	conn, err := proxyWebSocketHandshake(base, host, path)
	if err != nil {
		base.Close()
		return nil, err
	}
	return conn, nil
}

// ---- WebSocket（客户端，binary frame，RFC6455）----

type proxyWSConn struct {
	net.Conn
	reader *bufio.Reader
	mu     sync.Mutex
	buffer []byte
	closed bool
}

// source 有缓冲就读缓冲：websocket 帧头很小，逐字节直接读 conn
// 会产生大量系统调用，视频分片吞吐会明显掉。
func (conn *proxyWSConn) source() io.Reader {
	if conn.reader != nil {
		return conn.reader
	}
	return conn.Conn
}

func proxyWebSocketHandshake(conn net.Conn, host, path string) (*proxyWSConn, error) {
	if !strings.HasPrefix(path, "/") {
		path = "/" + path
	}
	key := make([]byte, 16)
	if _, err := rand.Read(key); err != nil {
		return nil, err
	}
	request := "GET " + path + " HTTP/1.1\r\n" +
		"Host: " + host + "\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Key: " + base64.StdEncoding.EncodeToString(key) + "\r\n" +
		"Sec-WebSocket-Version: 13\r\n\r\n"
	conn.SetDeadline(time.Now().Add(proxyDialTimeout))
	if _, err := io.WriteString(conn, request); err != nil {
		return nil, err
	}
	reader := bufio.NewReader(conn)
	status, err := reader.ReadString('\n')
	if err != nil {
		return nil, err
	}
	if !strings.Contains(status, " 101") {
		return nil, fmt.Errorf("节点 WebSocket 握手失败：%s", strings.TrimSpace(status))
	}
	for {
		line, err := reader.ReadString('\n')
		if err != nil {
			return nil, err
		}
		if line == "\r\n" || line == "\n" {
			break
		}
	}
	conn.SetDeadline(time.Time{})
	// 沿用握手用的 bufio.Reader：里面可能已经缓存了服务端发来的首帧，
	// 同时让后续读帧走缓冲，避免每帧 2 字节一次系统调用。
	return &proxyWSConn{Conn: conn, reader: reader}, nil
}

// wsFramePool 复用 WebSocket 写缓冲。
//
// 视频播放时这块内存每秒要过几十次，每帧 make 一次就是持续的 GC 压力，
// 表现是播一会儿就掉帧、卡一下。池化后写路径基本零分配。
var wsFramePool = sync.Pool{
	New: func() any {
		buffer := make([]byte, 0, 64<<10)
		return &buffer
	},
}

func (conn *proxyWSConn) Write(payload []byte) (int, error) {
	if len(payload) == 0 {
		return 0, nil
	}
	conn.mu.Lock()
	defer conn.mu.Unlock()
	holder := wsFramePool.Get().(*[]byte)
	frame := (*holder)[:0]
	if cap(frame) < len(payload)+14 {
		frame = make([]byte, 0, len(payload)+14)
	}
	frame = append(frame, 0x82)
	switch {
	case len(payload) < 126:
		frame = append(frame, byte(0x80|len(payload)))
	case len(payload) <= 0xFFFF:
		frame = append(frame, 0x80|126, byte(len(payload)>>8), byte(len(payload)))
	default:
		frame = append(frame, 0x80|127)
		frame = binary.BigEndian.AppendUint64(frame, uint64(len(payload)))
	}
	var mask [4]byte
	_, _ = rand.Read(mask[:])
	frame = append(frame, mask[:]...)
	offset := len(frame)
	frame = append(frame, payload...)
	// 掩码按 4 字节整体异或，逐字节的写法在视频码率下白白烧 CPU。
	dst := frame[offset:]
	word := binary.LittleEndian.Uint32(mask[:])
	bulk := len(dst) &^ 3
	for index := 0; index < bulk; index += 4 {
		binary.LittleEndian.PutUint32(dst[index:],
			binary.LittleEndian.Uint32(dst[index:])^word)
	}
	for index := bulk; index < len(dst); index++ {
		dst[index] ^= mask[index%4]
	}
	_, err := conn.Conn.Write(frame)
	*holder = frame[:0]
	wsFramePool.Put(holder)
	if err != nil {
		return 0, err
	}
	return len(payload), nil
}

func (conn *proxyWSConn) Read(payload []byte) (int, error) {
	for {
		if len(conn.buffer) > 0 {
			copied := copy(payload, conn.buffer)
			conn.buffer = conn.buffer[copied:]
			return copied, nil
		}
		opcode, data, err := conn.readFrame()
		if err != nil {
			return 0, err
		}
		switch opcode {
		case 0x8:
			return 0, io.EOF
		case 0x9:
			conn.writeControl(0xA, data)
			continue
		case 0xA:
			continue
		}
		if len(data) == 0 {
			continue
		}
		conn.buffer = data
	}
}

func (conn *proxyWSConn) readFrame() (byte, []byte, error) {
	src := conn.source()
	header := make([]byte, 2)
	if _, err := io.ReadFull(src, header); err != nil {
		return 0, nil, err
	}
	opcode := header[0] & 0x0F
	masked := header[1]&0x80 != 0
	length := int64(header[1] & 0x7F)
	switch length {
	case 126:
		extended := make([]byte, 2)
		if _, err := io.ReadFull(src, extended); err != nil {
			return 0, nil, err
		}
		length = int64(binary.BigEndian.Uint16(extended))
	case 127:
		extended := make([]byte, 8)
		if _, err := io.ReadFull(src, extended); err != nil {
			return 0, nil, err
		}
		length = int64(binary.BigEndian.Uint64(extended))
	}
	if length < 0 || length > 1<<20 {
		return 0, nil, errors.New("节点数据帧异常")
	}
	var mask []byte
	if masked {
		mask = make([]byte, 4)
		if _, err := io.ReadFull(src, mask); err != nil {
			return 0, nil, err
		}
	}
	data := make([]byte, length)
	if _, err := io.ReadFull(src, data); err != nil {
		return 0, nil, err
	}
	if masked {
		for index := range data {
			data[index] ^= mask[index%4]
		}
	}
	return opcode, data, nil
}

func (conn *proxyWSConn) writeControl(opcode byte, payload []byte) {
	frame := make([]byte, 0, len(payload)+6)
	frame = append(frame, 0x80|opcode, byte(0x80|len(payload)))
	mask := make([]byte, 4)
	_, _ = rand.Read(mask)
	frame = append(frame, mask...)
	for index, value := range payload {
		frame = append(frame, value^mask[index%4])
	}
	conn.mu.Lock()
	conn.Conn.Write(frame)
	conn.mu.Unlock()
}

// ---- 响应头剥离 ----

// proxyHeaderReader 先吞掉协议自身的响应头，再把裸流交给上层。
type proxyHeaderReader struct {
	net.Conn
	peek    func() error
	started bool
}

func (conn *proxyHeaderReader) Read(payload []byte) (int, error) {
	if !conn.started {
		conn.started = true
		if err := conn.peek(); err != nil {
			return 0, err
		}
	}
	return conn.Conn.Read(payload)
}

// ---- VLESS ----

func dialVLESS(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	uuid, err := proxyParseUUID(node.UUID)
	if err != nil {
		return nil, errors.New("节点 uuid 无效")
	}
	address, err := proxyTargetAddr(target)
	if err != nil {
		return nil, err
	}
	_, portText, err := net.SplitHostPort(target)
	if err != nil {
		return nil, err
	}
	port, err := strconv.Atoi(portText)
	if err != nil || port <= 0 || port > 65535 {
		return nil, errors.New("目标端口无效")
	}
	conn, err := proxyDialTransport(ctx, node)
	if err != nil {
		return nil, err
	}
	// Vision 节点：VLESS 请求的 addons 里必须声明 flow，服务端才肯收流量。
	flow := ""
	if node.Vision {
		flow = "xtls-rprx-vision"
	}
	addons := visionAddons(flow)
	// VLESS 头的顺序是「命令、端口、地址类型、地址」，端口在地址之前。
	body := address[:len(address)-2]
	header := make([]byte, 0, 1+16+1+len(addons)+1+2+len(body))
	header = append(header, 0)                 // 版本
	header = append(header, uuid...)           // 用户 id
	header = append(header, byte(len(addons))) // 附加数据长度
	header = append(header, addons...)         // 附加数据（flow）
	header = append(header, 0x01)              // 命令：TCP
	header = binary.BigEndian.AppendUint16(header, uint16(port))
	header = append(header, body...)
	conn.SetWriteDeadline(time.Now().Add(proxyDialTimeout))
	if _, err := conn.Write(header); err != nil {
		conn.Close()
		return nil, fmt.Errorf("写 VLESS 请求头失败：%w", err)
	}
	conn.SetWriteDeadline(time.Time{})
	// 服务端在收到请求、第一次有数据要回时，才写响应头
	// （version + addonsLen + addons）。这里同步读掉，后面才是纯数据。
	if err := proxyReadVLESSResponseHeader(conn); err != nil {
		conn.Close()
		return nil, fmt.Errorf("读响应头失败：%w", err)
	}
	if flow != "" {
		return newVisionConn(conn, uuid), nil
	}
	return conn, nil
}

// proxyReadVLESSResponseHeader 读掉 VLESS 响应头。
//
// Xray 服务端在 getResponse 里先写 [version][addonsLen][addons]，再写数据，
// 所以客户端必须先吃掉这一小段；漏读就会把 2 个字节当数据，TLS 记录头
// 直接被破坏，表现是「握手成功但一个字节都不转发」。
func proxyReadVLESSResponseHeader(conn net.Conn) error {
	head := make([]byte, 2)
	if err := conn.SetReadDeadline(time.Now().Add(proxyDialTimeout)); err != nil {
		return err
	}
	defer conn.SetReadDeadline(time.Time{})
	if _, err := io.ReadFull(conn, head); err != nil {
		return err
	}
	// head[0] 是 VLESS 响应版本，规范值为 0；非 0 说明对端回的不是 VLESS 隧道
	// （常见于节点前置 ALB/CDN 把流量转到伪装站，回了 HTTP 首字节）。这里必须
	// 拦下，否则伪装站响应会被当成代理数据继续读，拨号/测速把死节点误判成可用。
	if head[0] != 0 {
		return fmt.Errorf("VLESS 响应版本不符（收到 0x%02X，期望 0x00）：对端未走代理隧道", head[0])
	}
	if head[1] == 0 {
		return nil
	}
	_, err := io.CopyN(io.Discard, conn, int64(head[1]))
	return err
}

func proxyParseUUID(value string) ([]byte, error) {
	clean := strings.ReplaceAll(strings.TrimSpace(value), "-", "")
	if len(clean) != 32 {
		return nil, errors.New("长度不符")
	}
	return hex.DecodeString(clean)
}

// ---- Trojan ----

func dialTrojan(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	address, err := proxyTargetAddr(target)
	if err != nil {
		return nil, err
	}
	conn, err := proxyDialTransport(ctx, node)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum224([]byte(node.Password))
	header := make([]byte, 0, 56+1+len(address)+2)
	header = append(header, []byte(hex.EncodeToString(sum[:]))...)
	header = append(header, '\r', '\n')
	header = append(header, 0x01) // 命令：连接
	header = append(header, address...)
	header = append(header, '\r', '\n')
	conn.SetWriteDeadline(time.Now().Add(proxyDialTimeout))
	if _, err := conn.Write(header); err != nil {
		conn.Close()
		return nil, err
	}
	conn.SetWriteDeadline(time.Time{})
	return &proxyHeaderReader{Conn: conn, peek: func() error {
		buffer := make([]byte, 2)
		_, err := io.ReadFull(conn, buffer)
		return err
	}}, nil
}

// ---- Shadowsocks（AEAD）----

func dialShadowsocks(ctx context.Context, node proxyNode, target string) (net.Conn, error) {
	address, err := proxyTargetAddr(target)
	if err != nil {
		return nil, err
	}
	keyLength := 0
	switch strings.ToLower(node.Cipher) {
	case "aes-128-gcm":
		keyLength = 16
	case "aes-192-gcm":
		keyLength = 24
	default:
		keyLength = 32
	}
	masterKey := proxyEVPBytesToKey(node.Password, keyLength)
	raw, err := proxyDialTCP(ctx, node.address())
	if err != nil {
		return nil, err
	}
	conn, err := newProxySSConn(raw, node.Cipher, masterKey)
	if err != nil {
		raw.Close()
		return nil, err
	}
	if _, err := conn.Write(address); err != nil {
		conn.Close()
		return nil, err
	}
	return conn, nil
}

type proxySSConn struct {
	net.Conn
	cipher     string
	masterKey  []byte
	writeAEAD  cipher.AEAD
	readAEAD   cipher.AEAD
	writeSalt  []byte
	writeNonce []byte
	readNonce  []byte
	writeLock  sync.Mutex
	readLock   sync.Mutex
	saltSent   bool
	readReady  bool
}

func newProxySSConn(conn net.Conn, cipherName string, masterKey []byte) (*proxySSConn, error) {
	ss := &proxySSConn{Conn: conn, cipher: strings.ToLower(cipherName), masterKey: masterKey}
	ss.writeNonce = make([]byte, 12)
	ss.readNonce = make([]byte, 12)
	return ss, nil
}

func (conn *proxySSConn) newAEAD(salt []byte) (cipher.AEAD, error) {
	keyLength := len(conn.masterKey)
	stream := hkdf.New(sha1.New, conn.masterKey, salt, []byte("ss-subkey"))
	subkey := make([]byte, keyLength)
	if _, err := io.ReadFull(stream, subkey); err != nil {
		return nil, err
	}
	switch conn.cipher {
	case "chacha20-ietf-poly1305":
		return chacha20poly1305.New(subkey)
	default:
		block, err := aes.NewCipher(subkey)
		if err != nil {
			return nil, err
		}
		return cipher.NewGCM(block)
	}
}

func proxyNextNonce(nonce []byte) {
	for index := 0; index < len(nonce); index++ {
		nonce[index]++
		if nonce[index] != 0 {
			break
		}
	}
}

func (conn *proxySSConn) Write(payload []byte) (int, error) {
	conn.writeLock.Lock()
	defer conn.writeLock.Unlock()
	if !conn.saltSent {
		salt := make([]byte, len(conn.masterKey))
		if _, err := rand.Read(salt); err != nil {
			return 0, err
		}
		aead, err := conn.newAEAD(salt)
		if err != nil {
			return 0, err
		}
		conn.writeAEAD, conn.writeSalt, conn.saltSent = aead, salt, true
		if _, err := conn.Conn.Write(salt); err != nil {
			return 0, err
		}
	}
	written := 0
	for len(payload) > 0 {
		size := len(payload)
		if size > 0x3FFF {
			size = 0x3FFF
		}
		chunk := payload[:size]
		length := make([]byte, 2)
		binary.BigEndian.PutUint16(length, uint16(size))
		sealedLength := conn.writeAEAD.Seal(nil, conn.writeNonce, length, nil)
		proxyNextNonce(conn.writeNonce)
		sealedChunk := conn.writeAEAD.Seal(nil, conn.writeNonce, chunk, nil)
		proxyNextNonce(conn.writeNonce)
		if _, err := conn.Conn.Write(append(sealedLength, sealedChunk...)); err != nil {
			return written, err
		}
		written += size
		payload = payload[size:]
	}
	return written, nil
}

func (conn *proxySSConn) Read(payload []byte) (int, error) {
	conn.readLock.Lock()
	defer conn.readLock.Unlock()
	if !conn.readReady {
		salt := make([]byte, len(conn.masterKey))
		if _, err := io.ReadFull(conn.Conn, salt); err != nil {
			return 0, err
		}
		aead, err := conn.newAEAD(salt)
		if err != nil {
			return 0, err
		}
		conn.readAEAD, conn.readReady = aead, true
	}
	for {
		header := make([]byte, 2+conn.readAEAD.Overhead())
		if _, err := io.ReadFull(conn.Conn, header); err != nil {
			return 0, err
		}
		plain, err := conn.readAEAD.Open(nil, conn.readNonce, header, nil)
		if err != nil {
			return 0, errors.New("节点数据解密失败")
		}
		proxyNextNonce(conn.readNonce)
		size := int(binary.BigEndian.Uint16(plain))
		if size == 0 {
			continue
		}
		body := make([]byte, size+conn.readAEAD.Overhead())
		if _, err := io.ReadFull(conn.Conn, body); err != nil {
			return 0, err
		}
		data, err := conn.readAEAD.Open(nil, conn.readNonce, body, nil)
		if err != nil {
			return 0, errors.New("节点数据解密失败")
		}
		proxyNextNonce(conn.readNonce)
		copied := copy(payload, data)
		if copied < len(data) {
			return copied, errors.New("节点数据块超出缓冲")
		}
		return copied, nil
	}
}

// proxyEVPBytesToKey 对应 OpenSSL EVP_BytesToKey(MD5)，Shadowsocks 用它派生主密钥。
func proxyEVPBytesToKey(password string, keyLength int) []byte {
	key := make([]byte, 0, keyLength+16)
	var previous []byte
	for len(key) < keyLength {
		hash := md5.New()
		hash.Write(previous)
		hash.Write([]byte(password))
		previous = hash.Sum(nil)
		key = append(key, previous...)
	}
	return key[:keyLength]
}
